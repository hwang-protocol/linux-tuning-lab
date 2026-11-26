# 第 4 章：磁盘与文件系统调优——先认识你的盘，再谈调度器和参数

> 磁盘调优最容易犯的错误：在一块被云厂商限速的盘上调内核参数，然后宣布"调了没用"。**第一步永远是测出这块盘的真实上限**，然后才知道瓶颈在盘、在内核还是在应用。

环境：c7i.xlarge，根盘 40 GB **gp3 EBS**（默认 3000 IOPS、125 MiB/s），ext4。
原始记录：[raw/04-disk.txt](raw/04-disk.txt)、[raw/04b-disk-fix.txt](raw/04b-disk-fix.txt)，脚本：[scripts/04-disk.sh](scripts/04-disk.sh)。

## 4.1 设备和队列参数

```text
$ lsblk -o NAME,SIZE,TYPE,MOUNTPOINT,FSTYPE
nvme0n1         40G disk
├─nvme0n1p1   39.9G part /                            ext4
├─nvme0n1p14     4M part
└─nvme0n1p15   106M part /boot/efi                    vfat

$ D=/sys/block/nvme0n1/queue; for f in scheduler nr_requests read_ahead_kb rotational max_sectors_kb nomerges; do ...; done
scheduler        [none] mq-deadline
nr_requests      63
read_ahead_kb    128
rotational       0
max_sectors_kb   256
nomerges         0

$ findmnt -no OPTIONS /
rw,relatime,discard,errors=remount-ro
```

| 参数 | 含义 |
|---|---|
| `scheduler` | I/O 调度器，方括号里是当前值。NVMe 默认 `none` |
| `nr_requests` | 每个硬件队列能排多少请求 |
| `read_ahead_kb` | 顺序读时预读多少 |
| `rotational` | 0 = SSD，1 = 机械盘。内核和一些程序（如 MySQL）会据此改变策略 |
| `max_sectors_kb` | 单个请求最大多大 |

EBS 在实例里表现为 NVMe 设备，但背后是**网络存储**：每次 I/O 都要走网络到存储节点，所以单次延迟比本地 NVMe（约 0.1 ms）高很多。

---

## 4.2 先认识这块盘：fio 基准

### 4K 随机读，队列深度 1（看单次延迟）

```text
$ sudo fio --filename=/home/ubuntu/fio.dat --size=4G --ioengine=libaio --direct=1 --time_based --runtime=15 \
    --name=rr1 --rw=randread --bs=4k --iodepth=1
  read: IOPS=1432, BW=5729KiB/s (5866kB/s)(83.9MiB/15001msec)
    clat (usec): min=407, max=1767, avg=684.19, stdev=78.99
     | 99.00th=[  947], 99.50th=[ 1037], 99.90th=[ 1319], 99.95th=[ 1385],
```

### 4K 随机读，队列深度 32（看 IOPS 上限）

```text
  read: IOPS=3197, BW=12.5MiB/s (13.1MB/s)(187MiB/15011msec)
    clat (usec): min=434, max=20695, avg=9996.49, stdev=2511.27
     | 99.00th=[11076], 99.50th=[11731], 99.90th=[12256], 99.95th=[14353],
```

### 1M 顺序读（看带宽上限）

```text
  read: IOPS=133, BW=133MiB/s (140MB/s)(2015MiB/15117msec)
```

| 测试 | 结果 | 说明 |
|---|---|---|
| 4K 随机读 QD1 | 1432 IOPS，平均 **0.68 ms** | 单次延迟由网络往返决定 |
| 4K 随机读 QD32 | **3197 IOPS**，平均 10 ms | 被 gp3 的 3000 IOPS 限速 |
| 1M 顺序读 | **133 MiB/s** | 被 gp3 的 125 MiB/s 限速（略有突发余量） |

关键结论：

- **QD1 只能跑到 1432 IOPS**，是因为一次只发一个请求，每个要等 0.68ms：1 / 0.68ms ≈ 1470。单线程同步 I/O 的程序永远到不了 3000 IOPS。
- **QD32 时 IOPS 到顶，延迟从 0.68ms 涨到 10ms**。Little 定律：延迟 = 队列深度 / IOPS = 32 / 3200 = 10 ms。队列再深也不会更快，只会更慢。
- 这台机器上，**内核参数怎么调都不可能超过 3000 IOPS / 125 MiB/s**。要更快，只能在 EBS 上加购 IOPS/吞吐（gp3 最高 16000 IOPS / 1000 MiB/s），或换成带本地 NVMe 的实例（c7gd、i4i）。

> **放到广告系统里**
> - **什么时候遇到**：频控服务每来一个请求，就同步读一次本地 KV 查"这个用户今天看过几次"。压测 QPS 卡在 1400 左右上不去，加购了 IOPS 也没用。
> - **会看到什么**：和 QD1 那一行一样：程序一次只发一个 I/O，每个等 0.68ms，最多每秒 1400 多次，盘的额度根本没用满。
> - **怎么用这个结论**：
>   - 选型和扩容之前先用 fio 测出这块盘的单次延迟和上限。单次延迟决定单线程能跑多快，上限决定加多少并发都没用的那条线。
>   - 卡在单次延迟上，就改程序：并发发 I/O、批量读、或者把热数据放进内存。
>   - 卡在上限上，就加购额度或换盘，调内核参数没用。

fio 参数解释：

| 参数 | 含义 |
|---|---|
| `--direct=1` | 绕过页缓存（O_DIRECT），测的是盘不是内存 |
| `--ioengine=libaio` | Linux 异步 I/O，能维持队列深度；`io_uring` 更新更快 |
| `--iodepth=32` | 同时在飞的请求数 |
| `--bs=4k` | 每个请求大小 |
| `--time_based --runtime=15` | 固定跑 15 秒 |
| `clat` | 完成延迟（提交到完成），`lat` = slat + clat |

---

## 4.3 I/O 调度器：none vs mq-deadline

### 纯随机读，QD32

```text
[none] mq-deadline
  read: IOPS=3197, ... clat avg=9996.42
     | 99.00th=[11207], 99.90th=[12387]

none [mq-deadline]
  read: IOPS=3053, ... clat avg=10467.32
     | 99.00th=[11338], 99.90th=[12911]
```

### 混合负载：后台 1M 顺序写（QD64）+ 前台 4K 随机读（QD1），看前台读延迟

```text
[none] mq-deadline
  read: IOPS=12, BW=50.6KiB/s
    clat (usec): min=384, max=222003, avg=79053.59
     | 99.00th=[122160], 99.50th=[221250]

none [mq-deadline]
  read: IOPS=6, BW=24.8KiB/s
    clat (msec): min=51, max=369, avg=158.42
     | 99.00th=[  372]
```

| 场景 | none | mq-deadline |
|---|---|---|
| 纯随机读 IOPS | 3197 | 3053（-4.5%） |
| 混合负载下前台读平均延迟 | 79 ms | 158 ms |
| 混合负载下前台读 p99 | 122 ms | 372 ms |

结论：

- 在这块云盘上，**mq-deadline 两项都更差**。真正的排队发生在 EBS 那一侧（3000 IOPS 限速），内核调度器在客户机里重排请求没有意义，只会多一层开销。
- 混合负载下前台读延迟从 0.68ms 涨到 79ms：**后台的大顺序写把限速额度占满了**。这是云盘上最常见的"数据库突然变慢"——同一块盘上有人在做备份或写日志。解决办法是**分盘**，或者用 cgroup io.max 给后台任务限速（4.7）。

调度器选择：

| 调度器 | 原理 | 适合 | 不适合 |
|---|---|---|---|
| `none` | 不排序，直接下发 | NVMe、云盘、硬件 RAID（设备自己有队列和调度） | 机械盘 |
| `mq-deadline` | 按扇区排序合并，读请求有截止时间（默认 500ms），防止被写饿死 | 机械盘、SATA SSD | 高速 NVMe（多余开销） |
| `bfq` | 按进程公平分配带宽，支持 ionice | 桌面、多用户共享一块慢盘 | 高 IOPS 设备（CPU 开销大） |
| `kyber` | 按目标延迟限制队列深度 | 快速 SSD 上要控制读延迟 | — |

```bash
# 持久化：udev 规则
cat > /etc/udev/rules.d/60-iosched.rules <<'EOF'
ACTION=="add|change", KERNEL=="nvme[0-9]*n[0-9]*", ATTR{queue/scheduler}="none"
ACTION=="add|change", KERNEL=="sd[a-z]", ATTR{queue/rotational}=="1", ATTR{queue/scheduler}="mq-deadline"
EOF
```

> **放到广告系统里**
> - **什么时候遇到**：频控服务的 RocksDB 和日志归档放在同一块云盘上。每小时整点打包上传上一小时的日志，那几分钟频控查询从 1ms 变成几十到上百毫秒，竞价跟着超时。
> - **会看到什么**：和混合负载实验一样，后台大块顺序写把云盘的额度占满了，前台小的随机读排在后面。有人试着把调度器换成 `mq-deadline`，结果更差。
> - **怎么用这个结论**：延迟敏感的数据和日志、备份分到不同的盘上，这是最有效的办法。分不开就用 4.7 节的 cgroup 给归档任务限速。云盘上不要指望靠换 I/O 调度器解决。

---

## 4.4 预读 read_ahead_kb

### 顺序读（每次读 4K，缓冲 I/O，读 1 GB）

```text
read_ahead_kb=8     1073741824 bytes copied, 47.3752 s, 22.7 MB/s
read_ahead_kb=128   1073741824 bytes copied, 7.19 s,    149 MB/s
read_ahead_kb=4096  1073741824 bytes copied, 8.12975 s, 132 MB/s
```

### 随机读（每次读 4K，缓冲 I/O，10 秒）

```text
read_ahead_kb=8     read: IOPS=1435  disk_read_MB=66
read_ahead_kb=4096  read: IOPS=1444  disk_read_MB=87
```

| read_ahead_kb | 顺序读 | 随机读 IOPS | 随机读时实际从盘读了 |
|---|---|---|---|
| 8 | **22.7 MB/s** | 1435 | 66 MB |
| 128（默认） | **149 MB/s** | — | — |
| 4096 | 132 MB/s | 1444 | 87 MB（多读 32%） |

- 预读太小（8KB），程序每次读 4K 都要等一次网络往返（0.68ms），顺序读只有 22.7 MB/s——**慢 6.5 倍**。
- 默认 128KB 已经能把带宽跑满。再大（4MB）没有收益，在这块限速盘上反而略慢。
- 随机读时预读是浪费：程序用到的数据量一样（约 56 MB），但 4MB 预读让磁盘多读了 32%。在 IOPS/带宽限速的云盘上，浪费的就是别人的额度。

| 设置 | Pros | Cons | 适合 |
|---|---|---|---|
| 调大（1~4 MB） | 大文件顺序读、高延迟存储（网络盘、机械盘）吞吐更高 | 随机读浪费带宽和缓存 | 视频流、日志扫描、HDFS |
| 调小（16~64 KB） | 随机读不浪费 | 顺序读变慢 | 数据库数据盘（MongoDB 建议 8~32KB） |
| 程序自己控制 | `posix_fadvise(FADV_SEQUENTIAL / FADV_RANDOM)` 只影响这个文件 | 要改代码 | 最佳方式 |

```bash
blockdev --getra /dev/nvme0n1          # 单位是 512 字节扇区：256 = 128 KB
blockdev --setra 8192 /dev/nvme0n1     # 4 MB
echo 4096 > /sys/block/nvme0n1/queue/read_ahead_kb
```

> **放到广告系统里**
> - **什么时候遇到**：
>   - 有人按"数据库调优建议"把整台机器的预读调成了 8KB。同一台机器上每天凌晨扫描日志出报表的任务，从 1 小时变成了 6 个多小时，早上报表出不来。
>   - 反过来，频控 RocksDB 所在的盘预读开得很大，随机读时每次多读一大块，白白用掉云盘额度。
> - **会看到什么**：第一种就是实验里 8KB 那一行，顺序读慢 6.5 倍。第二种是盘的读带宽比应用实际需要的高出一截。
> - **怎么用这个结论**：预读是按盘设置的，一台机器上顺序读和随机读的负载最好分盘，各设各的。更好的办法是在程序里对具体文件用 `posix_fadvise` 声明访问方式，不影响别人。

---

## 4.5 fsync 的代价

```text
### 每次 4K 写都不 fsync
  write: IOPS=34.6k, BW=135MiB/s
### 每次写后 fsync
  write: IOPS=331, BW=1327KiB/s
    sync (usec): min=1172, max=4273, avg=2995.47
### 每次写后 fdatasync
  write: IOPS=974, BW=3900KiB/s
```

| 方式 | IOPS | 相对 |
|---|---|---|
| 不 fsync（写进页缓存） | 34,600 | 100% |
| fdatasync | 974 | 2.8% |
| fsync | 331 | **1%** |

- 不 fsync 时写的是内存，34600 IOPS 是假象（数据没落盘）。
- `fsync` 要把数据**和元数据**（文件大小、修改时间，还要写 ext4 日志）都刷下去，一次约 3ms（几次网络往返）。
- `fdatasync` 只在元数据影响读取（如文件变大）时才刷元数据，快 3 倍。**预先分配好文件大小（fallocate）后再用 fdatasync，效果最好**——这就是数据库预分配 WAL 文件的原因。

数据库调优里的"组提交"（group commit）就是为了这个：攒多个事务一起 fsync 一次。

| 做法 | Pros | Cons |
|---|---|---|
| 每次提交都 fsync（MySQL `innodb_flush_log_at_trx_commit=1`） | 断电不丢已提交的数据 | 吞吐受 fsync 延迟限制 |
| 每秒 fsync 一次（`=2`） | 吞吐高很多 | 断电可能丢 1 秒 |
| 挂载 `nobarrier` / 禁用写缓存刷新 | 快 | **断电可能损坏文件系统**，新内核已移除 nobarrier |

> **放到广告系统里**
> - **什么时候遇到**：计费服务每收到一条扣费记录，就写一条流水并 fsync，保证机器断电也不丢钱。平时没事，大促时扣费请求开始堆积，预算扣减跟不上，广告主的钱花超了还在投。
> - **会看到什么**：每块盘每秒最多几百次 fsync，就像实验里的 331 IOPS。CPU 和盘的带宽都很闲，瓶颈全在每次 fsync 要等几毫秒。
> - **怎么用这个结论**：
>   - 组提交：攒 1~2ms 内到达的扣费记录，一起写、一起 fsync 一次，一次 fsync 摊给几十上百条记录。
>   - 预分配流水文件，用 `fdatasync` 代替 `fsync`。
>   - 区分哪些数据真的需要每条都 fsync。扣费流水需要；曝光、点击日志一般靠 Kafka 多副本保证不丢，不需要每条都刷盘。

---

## 4.6 atime：每次读文件都要写一次 inode 吗？

```text
$ findmnt -no OPTIONS /       # 默认 relatime
atime=2026-11-26 11:25:07.278285752 +0000
atime after read=2026-11-26 11:25:08.283288012 +0000         ← 第一次读更新了（atime 早于 mtime）
atime after 2nd read=2026-11-26 11:25:08.283288012 +0000     ← 第二次读没更新

$ sudo mount -o remount,strictatime /
strictatime: 2026-11-26 11:25:09.310290319 +0000
strictatime 2nd: 2026-11-26 11:25:10.314292565 +0000         ← 每次读都更新

$ sudo mount -o remount,noatime /
noatime: 2026-11-26 11:25:10.314292565 +0000                 ← 读了也不变
```

| 选项 | 行为 | Pros | Cons |
|---|---|---|---|
| `strictatime` | 每次读都写 atime | 精确 | 每次读都产生一次写，读多的负载很浪费 |
| `relatime`（默认） | 只有 atime 早于 mtime/ctime 或超过 24 小时才更新 | 兼顾 | 仍有少量写 |
| `noatime` | 从不更新 | 读不会产生写 | 依赖 atime 的程序（mutt 判断新邮件、tmpwatch 清理旧文件）行为会变 |
| `lazytime` | atime/mtime 只在内存更新，定期写回 | 减少元数据写入 | 崩溃时时间戳可能丢 |

现代系统默认 relatime，差别已经不大。读密集、文件多的场景（Web 静态文件、编译缓存）用 `noatime`。

```bash
# /etc/fstab
UUID=... /data ext4 defaults,noatime 0 2
```

> **放到广告系统里**
> - **什么时候遇到**：广告素材服务或监测代码（JS 文件）直接从本地磁盘读小文件，读取量非常大，几乎不写。
> - **会看到什么**：在 `strictatime` 下每次读都会带出一次 inode 写，一个纯读的服务也有持续的写 I/O。默认的 `relatime` 已经去掉了绝大部分。
> - **怎么用这个结论**：这类读多写少、文件多的数据盘挂载时加 `noatime`。收益不大但几乎没代价，属于顺手就做的设置。

---

## 4.7 cgroup io.max：给一个服务限速

```text
### 不限速
$ sudo dd if=/home/ubuntu/fio.dat of=/dev/null bs=1M count=200 iflag=direct
209715200 bytes (210 MB, 200 MiB) copied, 0.603838 s, 347 MB/s

### 限制读带宽 20 MB/s
$ sudo systemd-run -P --quiet -p IOReadBandwidthMax='/dev/nvme0n1 20M' dd if=/home/ubuntu/fio.dat of=/dev/null bs=1M count=200 iflag=direct
209715200 bytes (210 MB, 200 MiB) copied, 10.4284 s, 20.1 MB/s

### 限制读 IOPS 500
$ sudo systemd-run -P --quiet -p IOReadIOPSMax='/dev/nvme0n1 500' fio --name=lim ... --rw=randread --bs=4k --iodepth=32 ...
  read: IOPS=503, BW=2013KiB/s

### 对应的 cgroup 文件
$ cat /sys/fs/cgroup/system.slice/lt-io.service/io.max
259:0 rbps=20000000 wbps=max riops=max wiops=max
```

> 不限速那次 dd 跑出了 347 MB/s，超过 gp3 标称的 125 MiB/s。这是很短（0.6 秒）的读，EBS 允许短暂超出；前面 15 秒的 fio 测试显示持续带宽是 133 MiB/s。**做基准测试一定要跑够时间**，几秒的测试会被突发和缓存误导。

- 限速非常精确：20 MB/s → 20.1 MB/s，500 IOPS → 503 IOPS。
- 这是解决 4.3 "后台写拖慢前台读"的标准办法：给备份、日志归档、数据导入服务加 `IOWriteBandwidthMax=`。
- 在 cgroup v2 下，缓冲写在后台回写时也会记到发起写入的 cgroup 头上，同样受限速。cgroup v1 时代回写不受控，是个老问题。

| systemd 属性 | cgroup 文件 | 作用 |
|---|---|---|
| `IOReadBandwidthMax=` / `IOWriteBandwidthMax=` | `io.max` rbps/wbps | 带宽硬上限 |
| `IOReadIOPSMax=` / `IOWriteIOPSMax=` | `io.max` riops/wiops | IOPS 硬上限 |
| `IOWeight=` | `io.weight` | 相对权重（需要 BFQ 或 io.cost） |
| `IODeviceLatencyTargetSec=` | `io.latency` | 保护某个 cgroup 的延迟目标 |

### ionice 为什么没用

```text
$ ionice -p $$; cat /sys/block/nvme0n1/queue/scheduler
none: prio 0
[none] mq-deadline
```

`ionice` 设置的 I/O 优先级**只有 BFQ（以前的 CFQ）调度器认**。在 `none` 和 `mq-deadline` 下几乎没有效果。很多老教程里的 `ionice -c3 备份命令` 在现代 NVMe 服务器上是无效的，应该用 cgroup io.max。

> **放到广告系统里**
> - **什么时候遇到**：要把一批历史数据回灌到频控服务所在的机器上（比如修复一次计数错误），或者在线机器上要做一次数据导出。运维按老习惯用 `ionice -c3` 运行，以为不会影响线上，结果频控延迟照样飙升。
> - **会看到什么**：`ionice` 在 `none` 调度器下没有效果，回灌任务照样占满云盘额度。
> - **怎么用这个结论**：在线机器上跑任何批量读写任务，都用 `systemd-run -p IOWriteBandwidthMax=...` 或 `IOReadIOPSMax=...` 限速，就像实验里那样，限多少就是多少。这比"挑凌晨跑、祈祷别出事"可靠得多。

---

## 4.8 文件系统参数

```text
$ sudo tune2fs -l /dev/nvme0n1p1 | egrep 'Filesystem features|Reserved block count|Block size'
Filesystem features:      has_journal ext_attr resize_inode dir_index filetype needs_recovery extent 64bit flex_bg sparse_super large_file huge_file dir_nlink extra_isize metadata_csum
Reserved block count:     0
Block size:               4096

$ cat /proc/fs/ext4/*/options
rw bsddf ... dioread_nolock discard delalloc ... journal_checksum barrier auto_da_alloc ... commit=5 ... data=ordered ...
```

| 选项 | 默认 | 说明 | 调整 |
|---|---|---|---|
| `data=ordered` | 是 | 先写数据再提交元数据日志 | `writeback` 更快但崩溃后文件可能有旧数据 |
| `commit=5` | 5 秒 | 日志提交间隔 | 调大减少写入，崩溃丢更多 |
| `discard` | 云镜像默认开 | 删除文件时立即发 TRIM | 大量删除时可能卡顿；可改为每周 `fstrim.timer` |
| `delalloc` | 是 | 延迟分配，合并成大块 | 一般不动 |
| `barrier` | 是 | 保证日志顺序落盘 | **不要关** |
| Reserved blocks | 云镜像设为 0 | 给 root 预留的空间 | 数据盘可以设 0（`tune2fs -m 0`） |

XFS vs ext4：大文件、高并发、大目录用 XFS（RHEL 默认）；通用和小文件用 ext4。两者在大多数场景差别小于盘本身的差别。

> **放到广告系统里**
> - **什么时候遇到**：日志机器上有一个定时任务，每小时删除超过保留期的日志文件，一次删几十 GB。删除的那一会儿，写日志的进程出现明显卡顿。
> - **会看到什么**：挂载选项里有 `discard`，删除文件时会同步向盘发 TRIM 命令，一次删得多就会卡住其他 I/O。
> - **怎么用这个结论**：大量删除文件的盘去掉 `discard`，改用 `fstrim.timer` 每周集中做一次 TRIM。

---

## 本章小结

| 现象 | 先查 | 可能的调整 |
|---|---|---|
| IOPS 卡在某个整数（3000、16000） | 云盘配置 | 买更高规格，不是调内核 |
| 单线程 I/O 慢，加线程就变快 | 队列深度 | 应用用异步 I/O / 多线程 |
| 混合负载时读延迟暴涨 | 谁在写（`iotop`、`pidstat -d`） | 分盘、cgroup io.max |
| 顺序读慢 | `read_ahead_kb` | 调大，或程序用 `posix_fadvise` |
| 数据库提交慢 | fsync 延迟 | 组提交、fdatasync + 预分配、更快的盘 |
| `ionice` 没效果 | 调度器 | 用 cgroup io.max |
