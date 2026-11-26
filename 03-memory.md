# 第 3 章：内存调优——大页、页缓存、脏页、swap、overcommit、OOM

> 内存调优的核心矛盾：**内核想尽量把内存用满（缓存越多越快），应用想要随时拿得到内存**。所有参数都是在这两者之间找平衡。

环境：c7i.xlarge，7.6 GiB 内存，单 NUMA 节点，默认无 swap。
原始记录：[raw/03-memory.txt](raw/03-memory.txt)，脚本：[scripts/03-memory.sh](scripts/03-memory.sh)、[scripts/tlb.c](scripts/tlb.c)、[scripts/overcommit.c](scripts/overcommit.c)。

## 3.0 现状

```text
$ grep -E 'MemTotal|MemAvailable|^Cached|Dirty|...' /proc/meminfo
MemTotal:        7966756 kB
MemAvailable:    7440688 kB
Cached:          1165016 kB
Dirty:              1092 kB
CommitLimit:     3983376 kB
Committed_AS:     499056 kB
AnonHugePages:         0 kB
HugePages_Total:       0
Hugepagesize:       2048 kB

$ sysctl vm.swappiness vm.dirty_ratio ...
vm.swappiness = 60
vm.dirty_ratio = 20
vm.dirty_background_ratio = 10
vm.dirty_expire_centisecs = 3000
vm.overcommit_memory = 0
vm.overcommit_ratio = 50
vm.min_free_kbytes = 67584
vm.vfs_cache_pressure = 100
vm.zone_reclaim_mode = 0
vm.nr_hugepages = 0

$ numactl -H
available: 1 nodes (0)
node 0 cpus: 0 1 2 3
node 0 size: 7780 MB
node distances:
node   0
  0:  10
```

---

## 3.1 大页：减少 TLB 未命中和缺页

### 原理

CPU 访问内存要先把虚拟地址翻译成物理地址，翻译结果缓存在 **TLB** 里。TLB 只有几千个条目：

- 4 KB 页：几千个条目 × 4 KB ≈ 只能覆盖几十 MB
- 2 MB 页：同样条目数能覆盖几 GB

数据集比 TLB 覆盖范围大时，每次随机访问都可能 TLB 未命中，要走 4 级页表（4 次额外内存访问）。另外，4 GB 用 4K 页要触发 **100 万次缺页**，用 2M 页只要 2048 次。

Linux 有两种大页：

| | 透明大页 THP | 显式大页 hugetlbfs |
|---|---|---|
| 怎么用 | 内核自动；或程序 `madvise(MADV_HUGEPAGE)` | 预先保留 `vm.nr_hugepages`，程序用 `MAP_HUGETLB` 或挂载 hugetlbfs |
| 开关 | `/sys/kernel/mm/transparent_hugepage/enabled` | `vm.nr_hugepages`、内核参数 `hugepages=` |
| 是否会被换出 | 可以拆分后换出 | 不会 |
| 典型用户 | JVM（`-XX:+UseTransparentHugePages`）、一般程序 | DPDK、数据库（Oracle、PostgreSQL `huge_pages=on`）、KVM |

### 实验：4 GB 内存，先写满，再随机读 5000 万次

```text
$ cat /sys/kernel/mm/transparent_hugepage/enabled /sys/kernel/mm/transparent_hugepage/defrag
always [madvise] never
always defer defer+madvise [madvise] never

### THP = never
$ sudo perf stat -e page-faults,dTLB-load-misses,dTLB-store-misses ./tlb 4096 0
mode=0 size=4096MB touch=1.586s random_50M=0.782s (15.6 ns/access)
AnonHugePages:         0 kB
           1048638      page-faults
          51001150      dTLB-load-misses
          15551128      dTLB-store-misses

### THP = always
mode=0 size=4096MB touch=0.716s random_50M=0.607s (12.1 ns/access)
AnonHugePages:   4194304 kB
              2110      page-faults
          28747355      dTLB-load-misses
             56255      dTLB-store-misses

### THP = madvise，程序不调用 madvise（mode 0）
mode=0 size=4096MB touch=1.584s random_50M=0.781s (15.6 ns/access)
AnonHugePages:         0 kB
           1048637      page-faults

### THP = madvise，程序调用 madvise(MADV_HUGEPAGE)（mode 1）
mode=1 size=4096MB touch=0.716s random_50M=0.608s (12.2 ns/access)
AnonHugePages:   4194304 kB
              2110      page-faults

### 显式大页：先保留 2100 个 2MB 页，程序用 MAP_HUGETLB（mode 2）
$ sudo sysctl -w vm.nr_hugepages=2100; grep -E 'HugePages_(Total|Free)' /proc/meminfo; free -m | head -n 2
vm.nr_hugepages = 2100
HugePages_Total:    2100
HugePages_Free:     2100
               total        used        free      shared  buff/cache   available
Mem:            7780        4642        1899           2        1238        2867
mode=2 size=4096MB touch=0.568s random_50M=0.606s (12.1 ns/access)
              2109      page-faults
```

| 方式 | 缺页次数 | 首次写满 4GB | 随机访问 | dTLB load miss |
|---|---|---|---|---|
| 4K 页（THP never） | 1,048,638 | 1.586 s | 15.6 ns | 5100 万 |
| THP always | 2,110 | 0.716 s | 12.1 ns | 2875 万 |
| THP madvise + 程序调用 madvise | 2,110 | 0.716 s | 12.2 ns | 3018 万 |
| hugetlbfs 显式大页 | 2,109 | **0.568 s** | 12.1 ns | 2898 万 |

结论：

- 大页让**缺页次数减少 500 倍**，首次初始化快 2.2~2.8 倍，随机访问快约 22%。
- 显式大页初始化最快（内存已经预留好、不需要内核临时去找连续的 2MB 物理内存）。
- `madvise` 模式（Ubuntu 默认）下，**程序不主动要就不给**。这是比 `always` 更安全的默认值。
- 注意 `free` 的输出：保留 2100 个大页后，`used` 立刻涨了 4.1 GB，`available` 只剩 2.8 GB——**显式大页一旦保留，别的程序就不能用了，哪怕没人在用它**。

### THP 的坑

| 问题 | 原因 | 表现 |
|---|---|---|
| 延迟毛刺 | `defrag=always` 时，缺页时如果找不到连续 2MB，会**同步做内存规整** | 偶发几十毫秒的停顿 |
| 内存膨胀 | 程序只用了 4KB，也分配了 2MB | RSS 远大于预期（Redis、jemalloc 常见） |
| khugepaged 占 CPU | 后台线程扫描合并小页 | 不定时的 CPU 消耗 |
| fork 慢 | 写时复制以 2MB 为单位 | Redis 的 BGSAVE 延迟 |

这就是为什么 **Redis、MongoDB、Oracle 官方文档都建议关闭 THP**（`never`），而 JVM、大内存分析程序喜欢开 THP。

| THP 设置 | Pros | Cons | 适合 |
|---|---|---|---|
| `always` | 不改程序就有收益 | 毛刺、膨胀 | 专用的大内存计算节点 |
| `madvise`（推荐默认） | 需要的程序自己要，其他程序不受影响 | 程序得会调 madvise | 通用服务器 |
| `never` | 行为最可预测 | 失去大页收益 | Redis、对延迟极敏感的服务 |
| hugetlbfs | 无缺页、不会被换出、无规整开销 | 要预留、浪费、配置复杂 | DPDK、数据库、虚拟机 |

```bash
# 持久化
echo 'vm.nr_hugepages = 1024' > /etc/sysctl.d/90-hugepages.conf            # 开机后保留（可能凑不够连续内存）
# 更可靠：内核参数，开机时就保留
GRUB_CMDLINE_LINUX_DEFAULT="... hugepagesz=2M hugepages=1024 transparent_hugepage=madvise"
```

> **放到广告系统里**
> - **什么时候遇到**：
>   - 模型打分服务把几十 GB 的 embedding 表放在内存里，每个请求要随机查几千次。`perf stat` 显示 IPC 不到 1，`dTLB-load-misses` 很高。
>   - 每天凌晨加载新模型，光是把几十 GB 内存写一遍就要好几十秒，期间这台机器不能接流量。
>   - 反过来，存用户画像和频控计数的 Redis 在 THP `always` 的机器上，内存占用比数据量大很多，做持久化（BGSAVE）时延迟抖动。
> - **会看到什么**：前两种对应上面实验里的"4K 页"那一行：缺页上百万次、随机访问慢约 20%。第三种对应"THP 的坑"表格里的内存膨胀和 fork 慢。
> - **怎么用这个结论**：
>   - 一台机器上不同服务对大页的需求是相反的，所以系统默认用 `madvise`，谁需要谁自己申请。
>   - 模型服务在分配 embedding 表的地方调用 `madvise(MADV_HUGEPAGE)`；专用的模型机器可以直接用 hugetlbfs。
>   - Redis 所在的机器设成 `never`。

---

## 3.2 页缓存：同一个文件，冷读和热读差 50 倍

```text
$ sync; echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null; fincore /home/ubuntu/big.bin
RES PAGES SIZE FILE
 0B     0   2G /home/ubuntu/big.bin

$ dd if=/home/ubuntu/big.bin of=/dev/null bs=1M 2>&1 | tail -n 1
2147483648 bytes (2.1 GB, 2.0 GiB) copied, 16.0544 s, 134 MB/s

$ fincore /home/ubuntu/big.bin
RES  PAGES SIZE FILE
 2G 524288   2G /home/ubuntu/big.bin

$ dd if=/home/ubuntu/big.bin of=/dev/null bs=1M 2>&1 | tail -n 1
2147483648 bytes (2.1 GB, 2.0 GiB) copied, 0.302968 s, 7.1 GB/s
```

- 冷读 134 MB/s = EBS gp3 的带宽上限（125 MiB/s）。
- 热读 7.1 GB/s：直接从内存拷贝。
- `fincore`（util-linux 自带）能看一个文件有多少在页缓存里。
- `drop_caches`：`1` 清页缓存，`2` 清 dentry/inode，`3` 都清。**只用于测试**，生产环境清缓存只会让系统变慢；写之前一定先 `sync`。

> `free` 里 `buff/cache` 很大不是问题，那是内核在"免费"帮你加速。真正要关注的是 `available`。

`vm.vfs_cache_pressure`（默认 100）：控制回收 dentry/inode 缓存的积极程度。文件数量极多的系统（几千万小文件）调低到 50 可以保留目录缓存，让 `ls`/`stat` 更快；内存紧张时调高。

> **放到广告系统里**
> - **什么时候遇到**：大促前临时扩容了一批竞价机器。新机器一接入流量，前一两分钟超时率明显偏高，之后自己恢复。广告索引、词表这些文件是用 `mmap` 读的。
> - **会看到什么**：新机器的页缓存是空的，第一批请求读到的索引页都要从云盘读，就是实验里的"冷读"，比热读慢几十倍。`fincore` 能看到索引文件在缓存里的比例从 0 慢慢涨上去。
> - **怎么用这个结论**：新机器接流量之前先预热，把索引文件读一遍（`cat 文件 > /dev/null` 或 `vmtouch -t`），或者先只给它导一小部分流量。另外，看到有人在生产机器上用 `drop_caches` "释放内存"要拦住，那样只会让服务变慢。

---

## 3.3 脏页回写：写得快 vs 刷得快

写文件时，数据先写进页缓存（变成"脏页"），由后台线程异步刷到磁盘。两个阈值：

| 参数 | 默认 | 含义 |
|---|---|---|
| `vm.dirty_background_ratio` / `_bytes` | 10% | 脏页超过这个比例，后台开始刷 |
| `vm.dirty_ratio` / `_bytes` | 20% | 超过这个比例，**写进程自己被阻塞**，必须等刷盘 |
| `vm.dirty_expire_centisecs` | 3000 | 脏页存在超过 30 秒就必须刷 |
| `vm.dirty_writeback_centisecs` | 500 | 后台线程每 5 秒醒一次 |

`_ratio` 和 `_bytes` 互斥，设置一个会把另一个清零。

### 实验：写 1.5 GB 文件，然后 sync

```text
### 默认（dirty_ratio=20% ≈ 1.5GB）
$ dd if=/dev/zero of=/home/ubuntu/w.bin bs=1M count=1500
1572864000 bytes (1.6 GB, 1.5 GiB) copied, 2.26282 s, 695 MB/s
Dirty:           1175740 kB
Writeback:         16384 kB
sync took 9.21s

### 限制脏页：dirty_bytes=64MB，dirty_background_bytes=16MB
$ sudo sysctl -w vm.dirty_bytes=67108864 vm.dirty_background_bytes=16777216
$ dd if=/dev/zero of=/home/ubuntu/w.bin bs=1M count=1500
1572864000 bytes (1.6 GB, 1.5 GiB) copied, 11.4835 s, 137 MB/s
Dirty:             36884 kB
Writeback:         12288 kB
sync took 0.37s
```

| 设置 | dd 显示速度 | dd 结束时脏页 | 之后 sync |
|---|---|---|---|
| 默认 20% | **695 MB/s** | 1.15 GB | **9.21 s** |
| 64 MB 上限 | 137 MB/s | 36 MB | 0.37 s |

- 默认设置下 dd "看起来"写了 695 MB/s，其实只是写进了内存，1.15 GB 脏数据还没落盘。之后任何人调用 `sync`/`fsync`（包括数据库提交、关机）都要等 9 秒。
- 限制成 64MB 后，dd 速度就是磁盘真实速度 137 MB/s，但系统里永远不会积累大量脏数据。

| 设置 | Pros | Cons | 适合 |
|---|---|---|---|
| 默认（比例） | 写突发很快 | 大内存机器上 20% 可能是几十 GB 脏数据，刷盘时 I/O 风暴、fsync 卡死、断电丢得多 | 桌面、普通服务器 |
| 用 `_bytes` 设小 | 写延迟可预测，fsync 快，不会突然卡住 | 突发写入吞吐变低 | 数据库服务器、大内存机器、低延迟系统 |
| 设大 | 合并更多写、吞吐高 | 断电丢数据多、停顿长 | 临时数据、可重算的批处理 |

**大内存机器尤其要改**：256 GB 内存 × 20% = 51 GB 脏数据，按 125 MB/s 要刷 7 分钟。

> **放到广告系统里**
> - **什么时候遇到**：一台 128GB 内存的机器同时跑日志收集和计费服务。日志写得很快，看起来都很顺；但每隔一段时间，计费服务的一次 `fsync` 会卡好几秒，扣费请求堆积。
> - **会看到什么**：`/proc/meminfo` 里的 `Dirty` 积累到几十 GB，然后突然开始大量回写，`iostat` 的写带宽打满。计费服务的 fsync 只想刷自己的一点数据，却要和这一大批日志脏页抢同一块盘。
> - **怎么用这个结论**：大内存机器用 `vm.dirty_bytes` 和 `vm.dirty_background_bytes` 把脏页上限设成固定的几百 MB，让日志匀速落盘，不要攒成一次风暴。更彻底的办法是把计费这种必须 fsync 的数据放到单独的盘上。

---

## 3.4 swap 与 swappiness

### 实验：先用 4+2 GB 文件把页缓存填满，再申请 5.5 GB 匿名内存

```text
$ sudo fallocate -l 2G /swapfile && sudo chmod 600 /swapfile && sudo mkswap /swapfile && sudo swapon /swapfile

### swappiness = 100
$ free -m（填满缓存后）
Mem:            7780         261        1122           2        6396        7213
Swap:           2047           0        2047
$ free -m（申请 5.5G 后）
Mem:            7780        5721         195           4        1862        1803
Swap:           2047           1        2046

### swappiness = 1
Mem:            7780         234        1256           2        6289        7292
Swap:           2047           0        2047
（申请 5.5G 后）
Mem:            7780        5716         213           4        1850        1809
Swap:           2047          27        2020
```

结果和很多人的直觉相反：swappiness=1 反而多用了 27 MB swap（=100 时只用了 1 MB）。

为什么？

- **swappiness 不是"内存用到百分之多少开始换页"的阈值**，这是最常见的误解。它是一个**相对权重**（0~200），表示回收内存时"换出匿名页"和"丢弃文件页"的成本比。
- 这个实验里有 6 GB 干净的页缓存，丢弃它们几乎没有成本，所以两种设置下内核都主要是丢缓存，swap 用量都很小，差别在噪声范围内。
- swappiness 的作用要在**页缓存已经很少、必须在"换出匿名页"和"丢掉热文件缓存"之间选**的时候才明显。

| 设置 | 效果 | 适合 |
|---|---|---|
| 60（默认） | 平衡 | 通用 |
| 10 或 1 | 尽量保留进程内存，优先丢文件缓存 | 数据库（自己管缓存）、低延迟应用 |
| 0 | 新内核里表示"除非万不得已不换出"（不是完全禁用） | 同上 |
| 100~200 | 积极换出匿名页 | 用 zram/zswap 做内存压缩时 |

**要不要 swap？**

| | Pros | Cons |
|---|---|---|
| 无 swap | 行为可预测，内存不够直接 OOM，不会"慢慢卡死" | 冷的匿名页（启动后不再用的内存）不能挪走，可用内存变少；OOM 来得突然 |
| 有少量 swap | 冷页可以挪出去；给 OOM 前一点缓冲 | 内存紧张时进程会卡在换页上，延迟暴涨（"swap death"） |
| zram | 在内存里压缩，比磁盘快很多 | 占 CPU |

低延迟系统一般不开 swap，并且用 `mlockall()` 锁住进程内存（cyclictest 的 `-m` 就是这个）。

> **放到广告系统里**
> - **什么时候遇到**：竞价服务的机器开了 swap。夜里离线特征任务在同一台机器上跑，把内存挤满，竞价服务里一些夜间用不到的数据（比如白天才用的广告计划）被换到了 swap。第二天早高峰，第一批请求访问这些数据，p99 从十几毫秒跳到几百毫秒。
> - **会看到什么**：`vmstat` 的 `si` 不为 0，说明在从 swap 换入。有人把 `swappiness` 调成 1 想解决，结果没用，因为它并不是"内存用到多少才开始换"的开关，实验里已经看到了。
> - **怎么用这个结论**：在线服务的机器不开 swap，关键服务用 `mlockall()` 锁住内存，或者给它的 cgroup 设置 `MemorySwapMax=0`。在线和离线混部时，真正要做的是限制离线任务的内存，见下面的 MemoryHigh。

### MemoryHigh：超过软上限时被节流，而不是被杀

```text
$ sudo systemd-run --unit=lt-high -p MemoryHigh=300M stress-ng --vm 1 --vm-bytes 600M --vm-keep --timeout 15 -q
$ cd /sys/fs/cgroup/system.slice/lt-high.service
memory.current=313974784 swap.current=632307712
high 1805
some avg10=5.79 avg60=1.93 avg300=0.44 total=1391247
full avg10=5.79 avg60=1.93 avg300=0.44 total=1391247
```

- 进程想要 600 MB，cgroup 软上限 300 MB。内存被压在 **314 MB**，多出来的被换到 swap（603 MB）。
- `memory.events` 里 `high 1805`：触发了 1805 次超限回收。
- `memory.pressure`：这个服务有 5.79% 的时间完全停着在等内存。
- 和第 1 章的 `MemoryMax`（硬上限，直接 OOM 杀进程）对比：**MemoryHigh 是"让它变慢"，MemoryMax 是"让它死"**。生产上常见的组合是：MemoryHigh 设在 MemoryMax 的 80~90%，先节流报警，最后才杀。

> **放到广告系统里**
> - **什么时候遇到**：离线特征计算任务在在线机器上利用夜间空闲资源。它的内存用量跟当天数据量有关，大促后的第二天可能翻倍。直接设硬上限，任务跑到一半被杀，白干几个小时。
> - **会看到什么**：给离线任务设 `MemoryHigh` 以后，超出时它会变慢，`memory.events` 的 `high` 计数在涨，`memory.pressure` 升高，但它不会被杀，也不会挤到在线服务。
> - **怎么用这个结论**：离线任务设 `MemoryHigh`（变慢、报警）加更高一点的 `MemoryMax`（最后的保险）；用它的 `memory.pressure` 告警，告诉负责人"今天数据量大，任务会跑得慢"。

---

## 3.5 overcommit：申请不等于使用

Linux 默认允许程序申请比实际可用更多的内存（只有真正写入时才分配物理页）。

```text
$ grep -E 'CommitLimit|Committed_AS' /proc/meminfo
CommitLimit:     3983376 kB
Committed_AS:     499644 kB

### 模式 0（默认，启发式）
$ ./overcommit 5; ./overcommit 20
mmap 5G: OK
mmap 20G: FAILED (Cannot allocate memory)

### 模式 1（永远允许）
mmap 5G: OK
mmap 20G: OK

### 模式 2（严格：CommitLimit = swap + 物理内存 × overcommit_ratio%）
CommitLimit:     3983376 kB
mmap 3G: OK
mmap 5G: FAILED (Cannot allocate memory)
```

| 模式 | 行为 | Pros | Cons | 适合 |
|---|---|---|---|---|
| 0 启发式 | 拒绝明显离谱的申请（比 RAM+swap 还大） | 平衡 | 仍可能 OOM | 默认 |
| 1 总是允许 | 怎么申请都行 | 稀疏数组、fork 大进程不会失败 | 最后用的时候 OOM | Redis（官方建议，BGSAVE fork 需要）、科学计算 |
| 2 严格 | 承诺总量不超过 CommitLimit | **malloc 会返回失败而不是之后被 OOM 杀**，可预测 | 很多程序预留大量虚拟内存（JVM、浏览器），会启动失败；要配合调 `overcommit_ratio` | 要求可预测的嵌入式、金融系统 |

> **放到广告系统里**
> - **什么时候遇到**：存用户画像的 Redis 占了 20GB 内存，机器总共 32GB。它定期 fork 一个子进程把数据存盘（BGSAVE），某天日志里出现 `Can't save in background: fork: Cannot allocate memory`，持久化一直失败。
> - **会看到什么**：fork 在账面上要再"申请"一份 20GB（实际用写时复制，只会多用一小部分）。默认模式 0 估算下来不够，直接拒绝，就像实验里 `mmap 20G: FAILED`。
> - **怎么用这个结论**：Redis 机器按 Redis 官方的建议设 `vm.overcommit_memory=1`。反过来，像计费这样宁可申请失败、也不愿运行中途被杀的服务，可以考虑模式 2。

---

## 3.6 OOM 优先级

```text
$ for p in sshd systemd bash; do ...; done
sshd       score=0 adj=-1000
systemd    score=0 adj=0
bash       score=666 adj=0
```

- `oom_score`（0~1000）：内核杀谁的依据，主要按内存占用比例算。
- `oom_score_adj`（-1000~1000）：人为加减。**-1000 表示永远不杀**（sshd 默认如此，保证 OOM 时还能登录）。
- systemd unit 里用 `OOMScoreAdjust=-900` 保护关键服务；用 `OOMPolicy=` 控制被杀后的行为。

> **放到广告系统里**
> - **什么时候遇到**：一台机器上跑着竞价服务（占内存最多）、日志 agent、离线任务。某次整机内存耗尽，内核按"谁占得多杀谁"，杀掉了竞价服务，而真正把内存吃光的是刚启动的离线任务。
> - **会看到什么**：`dmesg` 里被杀的是竞价服务，`oom_score` 它最高，因为它平时内存就占得最多。
> - **怎么用这个结论**：给在线服务设负的 `OOMScoreAdjust`（如 -500），给离线任务设正值（如 500），让内核先杀离线任务。不要设成 -1000，否则真出现内存泄漏时，内核会去杀别的进程，甚至让整机卡死。

---

## 3.7 NUMA（这台机器只有 1 个节点）

多路服务器上，每个 CPU 插槽有自己的本地内存，访问远端内存要慢 30~100%。

```bash
numactl -H                                      # 看节点和距离矩阵
numastat -p <pid>                               # 进程的内存分布在哪个节点
numactl --cpunodebind=0 --membind=0 ./app       # 进程和内存都绑在节点 0
sysctl kernel.numa_balancing                    # 自动 NUMA 平衡（会迁移页面，造成延迟抖动）
sysctl vm.zone_reclaim_mode                     # 0：本节点不够就用远端（推荐）
```

| 做法 | Pros | Cons |
|---|---|---|
| 绑定节点 | 全部本地访问，延迟最低 | 只能用一个节点的内存和核 |
| `kernel.numa_balancing=1`（默认） | 自动把页迁到访问它的节点 | 迁移有开销，延迟敏感应用通常关掉（tuned 的 latency 预设会关） |
| `zone_reclaim_mode=1` | 优先本地 | 本节点内存紧张时宁可回收缓存也不用远端，常导致性能更差 |

c7i.xlarge 是单节点，`numactl -H` 只有 node 0。要做 NUMA 实验需要 c7i.24xlarge 以上或 metal 实例。

> **放到广告系统里**
> - **什么时候遇到**：模型打分服务从小机器迁到两路的大机器上，单进程用满所有核。CPU 数翻倍了，吞吐却远没有翻倍。
> - **会看到什么**：`numastat -p <pid>` 显示 embedding 表大部分在 node 0 的内存里（加载模型的线程在 node 0 上跑，内存就分配在那边），node 1 上的线程每次查表都是远端访问。
> - **怎么用这个结论**：大内存、随机访问的服务在多路机器上，每个 NUMA 节点跑一个进程，用 `numactl --cpunodebind=N --membind=N` 绑定，每个进程各自加载一份模型。多用一份内存，换来全部本地访问。

---

## 3.8 其他内存参数

| 参数 | 默认 | 作用 | 什么时候改 |
|---|---|---|---|
| `vm.min_free_kbytes` | 67584（按内存大小算） | 内核保留的最低空闲内存 | 网络收包突发多（GFP_ATOMIC 分配失败）时调大；太大浪费内存 |
| `vm.watermark_scale_factor` | 10 | kswapd 提前多少开始回收 | 经常发生直接回收（allocstall）时调大，让后台早点回收 |
| `vm.max_map_count` | 65530 | 每个进程的内存映射区数量上限 | Elasticsearch 要求 262144 |
| `kernel.numa_balancing` | 1 | 自动 NUMA 迁移 | 延迟敏感时关 |
| `vm.compaction_proactiveness` | 20 | 主动内存规整 | 大页分配失败多时调大 |

查看是否发生了直接回收（进程自己被拉去回收内存，会造成延迟）：

```bash
grep -E 'allocstall|pgscan_direct|pgsteal_direct|compact_stall' /proc/vmstat
```

> **放到广告系统里**
> - **什么时候遇到**：日志机器的页缓存长期是满的，同一台机器上的竞价服务偶尔出现几十毫秒的毛刺。
> - **会看到什么**：`allocstall` 在涨。竞价服务申请内存时空闲内存不够，只能自己动手回收页缓存（直接回收），回收的这段时间里请求就卡着。
> - **怎么用这个结论**：调大 `vm.watermark_scale_factor`，让后台的 kswapd 提前开始回收，保持一定的空闲内存，在线服务就不用自己去回收了。

---

## 本章小结

| 现象 | 可能原因 | 调整 |
|---|---|---|
| 大数组随机访问慢，`dTLB-load-misses` 高 | TLB 覆盖不够 | THP（madvise）或 hugetlbfs |
| 启动时初始化内存很慢，page-faults 上百万 | 4K 缺页 | 大页；或预先 touch |
| 偶发几十毫秒停顿，`compact_stall` 增长 | THP 同步规整 | `defrag=defer` 或 `madvise`，或关 THP |
| fsync/sync 偶尔卡几秒 | 脏页积累太多 | `vm.dirty_bytes` / `dirty_background_bytes` 设小 |
| 进程被莫名杀掉 | OOM | `dmesg`；调 MemoryMax / oom_score_adj |
| 系统越来越卡、si/so 非 0 | 换页 | 加内存、降 swappiness、关 swap + mlock |
| malloc 成功但后来被 OOM | overcommit | 模式 2，或在 cgroup 里限制 |
