# Linux 调优总结

本文是整个课程的浓缩版：调优的方法、每一个调优项的作用和代价、按场景的配置方案（包括按广告系统组件反查，见场景 G），以及实验中踩过的坑。每一条都可以点回对应章节，看完整的命令和实测输出。

---

## 一、调优的方法

### 1. 七步流程

1. **定义目标**：要降低延迟（看 p99/p99.9）、提高吞吐（看每秒处理量）、还是降低资源占用？目标不同，调法常常相反。
2. **测基线**：在改任何东西之前，用同样的负载、同样的工具测一遍，保存原始输出。
3. **找瓶颈**：USE 方法——对每种资源看使用率、饱和度、错误（[第 1 章](01-observability.md)）。
4. **一次只改一个变量**：改完立刻用同一个工具复测。
5. **确认改动真的生效**：查运行中的值（`sysctl`、`/proc/PID/*`、`cat /sys/...`），而不是只看配置文件。
6. **记录代价**：功耗、内存、CPU、安全性、可维护性。
7. **持久化**：写进 sysctl.d / systemd unit / udev / grub，并在重启后再验证一次。

### 2. 实验中学到的原则

| 原则 | 证据 |
|---|---|
| 平均值会骗人，看分位数 | 网络延迟平均 44µs，p99 却是 281µs（[5.3](05-network.md)） |
| 先确认硬件 / 云平台的上限 | 磁盘 IOPS 精确卡在 3000、单流带宽卡在 9.5 Gbit/s：内核怎么调都没用（[4.2](04-disk-io.md)、[5.2](05-network.md)） |
| 控制变量 | 中断合并实验第一次被 C-state 噪声淹没，什么也看不出来（[5.4](05-network.md)） |
| 想当然的优化可能变差 | 只绑核，延迟反而从 44 变成 66µs；两个进程挤一个核反而快 2.6 倍（[5.3](05-network.md)、[2.8](02-cpu.md)） |
| 同一个参数在不同硬件上效果不同 | rx-usecs 100 在 ENA 上没有影响；mitigations=off 在新 CPU 上只快 2~4%（[5.4](05-network.md)、[7.8](07-kernel-boot.md)） |
| 测试要够长 | 0.6 秒的 dd 读出 347 MB/s，15 秒的 fio 只有 133 MB/s（[4.7](04-disk-io.md)） |
| 工具本身有开销 | strace 让程序慢 89 倍（[6.4](06-limits-systemd-tracing.md)） |
| 预设方案可能静默失效 | tuned 里的调度参数在 6.8 内核上不存在，也不报错（[8.4](08-tuned.md)） |

### 3. 常用观测命令

```bash
uptime; vmstat 1; mpstat -P ALL 1; pidstat -u -w 1      # CPU 与调度
cat /proc/pressure/{cpu,memory,io}                      # PSI：等了多久
free -m; grep -E 'Dirty|AnonHuge|Huge' /proc/meminfo    # 内存
iostat -xz 1                                            # 磁盘
ss -s; ss -tin; nstat; sar -n DEV 1; ethtool -S eth0    # 网络
perf stat -e cycles,instructions,dTLB-load-misses CMD   # 硬件计数器
perf record -g; perf report                             # 热点函数
perf sched record; perf sched latency                   # 调度延迟
dmesg | grep -i -E 'oom|error|drop'                     # 内核日志
```

---

## 二、本课程的关键实测数据

| 调优 | 改之前 | 改之后 | 章节 |
|---|---|---|---|
| 禁止 C6（唤醒间隔 5ms） | 最大唤醒延迟 184 µs | 7 µs | [2.2](02-cpu.md) |
| 满载下用 SCHED_FIFO | 最大延迟 4952 µs | 37 µs | [2.3](02-cpu.md) |
| isolcpus + nohz_full（满载，普通调度） | 最大延迟 4952 µs | 63 µs | [7.4](07-kernel-boot.md) |
| nohz_full（单任务核） | 1000 次/秒时钟中断 | 0 次 | [7.5](07-kernel-boot.md) |
| 超线程兄弟同时满载 | 468.8 ops/s | 198.2 ops/s（-58%） | [2.4](02-cpu.md) |
| CPUQuota=50% | — | 每个 100ms 周期都被限流 | [2.7](02-cpu.md) |
| 透明大页（4GB 随机访问） | 104.9 万次缺页，15.6 ns/次 | 2110 次，12.1 ns/次 | [3.1](03-memory.md) |
| 脏页上限 64MB | 之后 sync 9.21 s | 0.37 s | [3.3](03-memory.md) |
| 页缓存 | 冷读 134 MB/s | 热读 7.1 GB/s | [3.2](03-memory.md) |
| read_ahead_kb 8 → 128 | 顺序读 22.7 MB/s | 149 MB/s | [4.4](04-disk-io.md) |
| 每次写都 fsync | 34600 IOPS | 331 IOPS | [4.5](04-disk-io.md) |
| cgroup io.max 20MB/s | 347 MB/s | 20.1 MB/s | [4.7](04-disk-io.md) |
| 禁止 C-state + busy poll | 网络 p99 281 µs | 22.7 µs | [5.3](05-network.md) |
| TCP 缓冲上限 256KB → 64MB（RTT 25ms） | 57.9 Mbit/s | 9.16 Gbit/s | [5.5](05-network.md) |
| CUBIC → BBR（1% 丢包，RTT 25ms） | 105 Mbit/s | 6.09 Gbit/s | [5.6](05-network.md) |
| 关闭 GRO（MTU 1500） | CPU 空闲 62% | 25% | [5.8](05-network.md) |
| UDP 接收缓冲 128K → 8M | 丢包 8.4% | 0.035% | [5.9](05-network.md) |
| listen backlog 16 → 1024 | 17/300 连接成功 | 300/300 | [5.10](05-network.md) |
| strace | 0.14 s | 12.67 s（慢 89 倍） | [6.4](06-limits-systemd-tracing.md) |
| mitigations=off（Sapphire Rapids） | — | 快 2~4% | [7.8](07-kernel-boot.md) |
| tuned network-latency | 网络 p99 313 µs | 20.7 µs | [8.5](08-tuned.md) |
| K8s `limits.cpu=1`（平均负载 0.7 CPU，4 线程） | 不设 limit：p99 6.81 ms | p99 18.22 ms，max 49.92 ms | [9.3](09-kubernetes.md) |
| 同上，线程数对齐成 1 | — | 限流消失，p99 反而 40.82 ms | [9.3](09-kubernetes.md) |
| 共享池里的邻居跑满 CPU → CPU Manager 独占物理核 | p99 20.03 ms | 10.55 ms（无邻居时 9.76 ms） | [9.8](09-kubernetes.md) |
| 只独占 1 个超线程，兄弟线程被邻居占满 | 1799 Mops/s | 1580 Mops/s（-12%） | [9.8](09-kubernetes.md) |
| Pod 默认 `ndots:5` → 结尾加点 | 一次外部域名解析 5 次查询 | 1 次 | [9.10](09-kubernetes.md) |
| conntrack 上限 131072 → 2000（3200 个短连接） | 1.9 s，全部成功 | 209 s，79 个失败（多数是 DNS 解析失败） | [9.11](09-kubernetes.md) |
| kube-proxy iptables → nftables（1000 个 Service） | 每次同步 59 ms，全量 289 ms | 18 ms，全量 100 ms | [9.12](09-kubernetes.md) |
| 竞价服务先过滤、粗排取前 20 再精排 | 每请求 CPU 3.16 ms，p99<10ms 时约 500 QPS | 0.375 ms，约 8000 QPS（4 vCPU） | [10.4](10-ad-bidding.md) |
| 超过容量、没有过载保护 | — | 98%~100% 请求超时 | [10.3](10-ad-bidding.md) |
| 过载时按等待时间丢弃（-maxage 20ms） | naive 1500 QPS：有效出价 0 次/秒 | 833 次/秒，超时 0 | [10.5](10-ad-bidding.md) |

---

## 三、全部调优项速查

每行：调什么、怎么调、为什么、好处、代价、什么时候用。

### CPU 与调度（[第 2 章](02-cpu.md)、[第 7 章](07-kernel-boot.md)）

| 调优项 | 命令 / 位置 | 为什么 | Pros | Cons | 适用场景 |
|---|---|---|---|---|---|
| 禁止深度 C-state | 程序保持打开 `/dev/cpu_dma_latency` 并写入 0；`cpuidle/stateN/disable`；`intel_idle.max_cstate=1` | 深睡的 CPU 醒来要上百微秒 | 唤醒延迟稳定 | 功耗、Turbo 余量下降 | 低延迟、请求稀疏 |
| `idle=poll` | 启动参数 | 完全不睡 | 唤醒最快 | 100% 空转、拖慢超线程兄弟 | 极端低延迟 |
| 频率 governor | `cpupower frequency-set -g performance` | 避免升频滞后 | 频率稳定 | 功耗；云上通常不可用 | 物理机 |
| 实时调度 | `chrt -f 50`、`CPUSchedulingPolicy=fifo` | 就绪立即抢占 | 满载下延迟仍低 | 忙等会饿死同核其他线程 | 关键线程 |
| RT 限流 | `kernel.sched_rt_runtime_us=-1` | 默认实时任务每秒被强停 50ms | 消除 50ms 毛刺 | 忙等 RT 线程可能锁死系统 | 必须配合隔离核 |
| timer slack | `prctl(PR_SET_TIMERSLACK, 1)` | 普通线程定时器有 50µs 松弛 | 定时更准，无需特权 | 略增唤醒次数 | 普通线程的精确定时 |
| 绑核 | `taskset -c`、`CPUAffinity=`、`sched_setaffinity` | 避免迁移，保持缓存热 | 缓存命中高 | 失去负载均衡 | 关键线程 |
| 关闭 SMT | `/sys/devices/system/cpu/smt/control`、`nosmt` | 超线程兄弟共享执行单元 | 线程独占物理核 | 逻辑核减半 | 延迟优先 |
| nice | `nice -n 19`、`Nice=` | 调整 CPU 份额 | 简单、无风险 | 不改善延迟 | 后台任务降级 |
| cgroup CPU 配额 | `CPUQuota=`、`cpu.max` | 限制资源 | 多租户隔离 | 限流造成延迟毛刺 | 容器、多租户 |
| cgroup CPU 权重 | `CPUWeight=`、`cpu.weight` | 按比例分配 | 不会限流 | 不是硬上限 | 代替 quota |
| cgroup cpuset | `AllowedCPUs=`、`cpuset.cpus` | 给服务划分核 | 动态可调 | 不管内核线程和中断 | 服务分区 |
| isolcpus | `isolcpus=managed_irq,domain,N` | 调度器不放任务 | 干净隔离 | 隔离核间无负载均衡；需重启 | 交易、工控 |
| nohz_full | `nohz_full=N` | 单任务核停掉时钟中断 | 零中断 | 进出内核略慢；需杂务核 | 忙等线程 |
| rcu_nocbs | `rcu_nocbs=N` | RCU 回调挪走 | 减少干扰 | 杂务核负担增加 | 配合隔离 |
| irqaffinity | `irqaffinity=0,2`、`/proc/irq/N/smp_affinity_list` | 设备中断不打扰关键核 | 减少干扰 | 杂务核要扛所有中断 | 配合隔离 |
| 关闭漏洞缓解 | `mitigations=off` | 缓解措施拖慢系统调用 | 老 CPU 上提升明显 | **安全风险** | 仅限单租户可信环境 |

### 内存（[第 3 章](03-memory.md)）

| 调优项 | 命令 / 位置 | 为什么 | Pros | Cons | 适用场景 |
|---|---|---|---|---|---|
| THP madvise | `/sys/kernel/mm/transparent_hugepage/enabled` | 需要的程序自己申请大页 | 安全的默认值 | 程序要调 `madvise` | 通用 |
| THP always | 同上 | 所有程序自动用大页 | 不改程序就有收益 | 规整停顿、内存膨胀 | 大内存计算 |
| THP never | 同上、`transparent_hugepage=never` | 行为可预测 | 无规整停顿 | 失去大页收益 | Redis、MongoDB、低延迟 |
| hugetlbfs | `vm.nr_hugepages`、`hugepages=`、`MAP_HUGETLB` | 预留大页 | 无缺页、不换出 | 预留后别人不能用 | DPDK、数据库、KVM |
| 脏页阈值（字节） | `vm.dirty_bytes`、`vm.dirty_background_bytes` | 避免积累大量脏数据 | fsync/sync 快、可预测 | 突发写变慢 | 数据库、大内存机器 |
| swappiness | `vm.swappiness` | 回收时换出匿名页 vs 丢文件缓存的权重 | 保护进程内存 | 不是阈值，效果依赖负载 | 数据库设 1~10 |
| 不用 swap + mlock | `swapoff`、`mlockall()`、`LimitMEMLOCK=` | 避免换页延迟 | 延迟可预测 | 内存不够直接 OOM | 低延迟 |
| MemoryHigh | `MemoryHigh=`、`memory.high` | 超过软上限就节流 | 先变慢而不是被杀 | 被节流的服务变慢 | 配合 MemoryMax |
| MemoryMax | `MemoryMax=`、`memory.max` | 硬上限 | 保护整机 | 超了就 OOM | 多租户 |
| overcommit | `vm.overcommit_memory=0/1/2` | 控制申请多于物理内存 | 2：malloc 失败而不是之后 OOM | 2：很多程序启动失败 | Redis 用 1；严格系统用 2 |
| OOM 优先级 | `oom_score_adj`、`OOMScoreAdjust=` | 指定先杀谁 | 保护关键服务 | 被保护的服务内存泄漏会拖垮别人 | 关键守护进程 |
| NUMA 绑定 | `numactl --cpunodebind --membind`、`NUMAPolicy=` | 本地内存更快 | 延迟低 | 只能用一个节点的资源 | 多路服务器 |
| 关闭 NUMA 自动平衡 | `kernel.numa_balancing=0` | 页迁移造成抖动 | 延迟稳定 | 要手动绑定 | 低延迟 |
| min_free_kbytes | `vm.min_free_kbytes` | 给原子分配留余量 | 突发收包不失败 | 浪费内存 | 高包率网络 |
| vfs_cache_pressure | `vm.vfs_cache_pressure` | 目录项缓存的回收力度 | 调低保留目录缓存 | 内存紧张时更难回收 | 海量小文件 |
| max_map_count | `vm.max_map_count` | 映射区数量上限 | — | — | Elasticsearch 要求 262144 |

### 磁盘与文件系统（[第 4 章](04-disk-io.md)）

| 调优项 | 命令 / 位置 | 为什么 | Pros | Cons | 适用场景 |
|---|---|---|---|---|---|
| I/O 调度器 none | `/sys/block/X/queue/scheduler`、udev 规则 | 设备自己会调度 | 开销最小 | 机械盘上读写不公平 | NVMe、云盘 |
| mq-deadline | 同上 | 排序合并，读有截止时间 | 防止读被写饿死 | 快速设备上多余 | 机械盘、SATA |
| bfq | 同上 | 按进程公平，支持 ionice | 交互性好 | CPU 开销大 | 桌面、慢盘 |
| 预读 | `read_ahead_kb`、`blockdev --setra`、`posix_fadvise` | 顺序读提前取数据 | 顺序读快 | 随机读浪费 | 大文件扫描调大；数据库调小 |
| 队列深度 | 应用的异步 I/O / 线程数 | 单线程同步 I/O 到不了上限 | 吞吐高 | 延迟随队列变长 | 高 IOPS |
| fdatasync + 预分配 | `fallocate` + `fdatasync()` | 省掉元数据刷盘 | 比 fsync 快约 3 倍 | 要改程序 | 日志、WAL |
| 组提交 | 数据库配置 | 合并多个 fsync | 吞吐高 | 单个提交延迟略增 | 数据库 |
| noatime | `/etc/fstab` 挂载选项 | 读文件不写 inode | 少写 | 依赖 atime 的程序失效 | 读密集 |
| discard → fstrim | 去掉 `discard`，启用 `fstrim.timer` | 在线 TRIM 可能卡顿 | 删除时平稳 | TRIM 延迟到每周 | 大量删除 |
| cgroup io.max | `IOReadBandwidthMax=`、`IOWriteIOPSMax=` | 给后台任务限速 | 精确限速 | 被限速的任务变慢 | 备份、导入 |
| 分盘 | — | 后台写会拖慢前台读 | 根本解决 | 成本 | 数据库日志和数据分开 |

### 网络（[第 5 章](05-network.md)）

| 调优项 | 命令 / 位置 | 为什么 | Pros | Cons | 适用场景 |
|---|---|---|---|---|---|
| busy poll | `net.core.busy_read/busy_poll=50`、`SO_BUSY_POLL` | 不等中断，直接轮询 | 延迟再降几 µs、抖动极小 | 烧 CPU | 低延迟 |
| 中断合并 | `ethtool -C eth0 rx-usecs N adaptive-rx on/off` | 合并中断 | 大值：省 CPU、高吞吐 | 大值：延迟高 | 按目标选 |
| 环形缓冲区 | `ethtool -G eth0 rx 4096` | 突发流量不丢包 | 少丢包 | 内存、缓存占用 | 突发流量 |
| 多队列 / RSS | `ethtool -L eth0 combined N` | 多核并行收包 | 扩展性 | — | 高包率 |
| IRQ 亲和 | `/proc/irq/N/smp_affinity_list`、irqbalance | 控制中断在哪个核 | 可控 | 要手动管理 | 低延迟时停掉 irqbalance 手动设 |
| RPS / RFS / XPS | `/sys/class/net/eth0/queues/*/rps_cpus` 等 | 软件分发 | 队列少时也能多核处理 | 额外 IPI | 队列数 < 核数 |
| GRO / GSO / TSO | `ethtool -K eth0 gro on` | 批量处理包 | 大幅省 CPU | 调试时看到的是合并后的包 | 一般保持开启 |
| 巨帧 | `ip link set eth0 mtu 9001`、路由 MTU | 包数少 | CPU 省 | 路径不支持就出问题 | VPC / 数据中心内部 |
| TCP 缓冲上限 | `net.core.rmem_max/wmem_max`、`net.ipv4.tcp_rmem/tcp_wmem` | 窗口要大于 BDP | 长距离跑满带宽 | 每连接内存多 | 跨地域、大文件 |
| 拥塞控制 BBR | `net.ipv4.tcp_congestion_control=bbr`、`default_qdisc=fq` | 不把随机丢包当拥塞 | 丢包链路吞吐高 | 与 CUBIC 混跑不公平 | 面向互联网 |
| UDP 接收缓冲 | `net.core.rmem_max` + `SO_RCVBUF` | 缓冲满就丢 | 少丢包 | 内存 | 行情、日志、DNS |
| netdev_max_backlog | `net.core.netdev_max_backlog` | 软中断入队上限 | 突发不丢 | 排队延迟 | 高包率 |
| accept 队列 | `net.core.somaxconn` + `listen(backlog)` | 连接排队 | 突发不超时 | 掩盖 accept 慢 | 高并发短连接 |
| SYN 队列 | `tcp_max_syn_backlog`、`tcp_syncookies` | 半连接排队 | 抗 SYN 洪水 | — | 对外服务 |
| 端口与 TIME_WAIT | `ip_local_port_range`、`tcp_tw_reuse=1` | 短连接耗尽端口 | 客户端可复用端口 | — | 大量出站短连接 |
| TCP Fast Open | `net.ipv4.tcp_fastopen=3` | 握手时带数据 | 省一个 RTT | 中间设备可能不支持 | 重复连接 |

### 进程与资源限制（[第 6 章](06-limits-systemd-tracing.md)）

| 调优项 | 命令 / 位置 | 为什么 | Pros | Cons |
|---|---|---|---|---|
| fd 上限 | `LimitNOFILE=`、`limits.conf`、`fs.nr_open` | 高并发需要大量 fd | 不再 Too many open files | 软限制超过 1024 时 select() 的程序会出错 |
| 进程 / 线程数 | `LimitNPROC=`、`TasksMax=`、`kernel.threads-max`、`pid_max` | 线程多的程序 | — | 失控的 fork 炸弹影响更大 |
| 内存锁定 | `LimitMEMLOCK=infinity` | mlock、DPDK、RDMA | — | 锁定的内存不能回收 |
| 实时优先级权限 | `LimitRTPRIO=` | 非 root 用 chrt | 不必用 root 运行 | — |
| inotify | `fs.inotify.max_user_watches/instances` | 文件监控 | — | 每个 watch 占内核内存 |

### Kubernetes（[第 9 章](09-kubernetes.md)）

| 调优项 | 命令 / 位置 | 为什么 | Pros | Cons |
|---|---|---|---|---|
| cgroup 驱动一致 | containerd `SystemdCgroup = true`，kubelet `cgroupDriver: systemd` | 两个管理者各管一棵 cgroup 树 | 资源统计、限制一致 | 改驱动要重建节点上的 Pod |
| CPU limit 留余量或不设 | Pod `resources.limits.cpu` | 配额太紧造成 CFS 限流，p99 暴涨 | 去掉限流毛刺 | 不设 limit 时邻居可能用满空闲 CPU |
| 预留资源 | kubelet `kubeReserved`、`systemReserved` | 保护 kubelet、containerd、sshd | 节点不会被 Pod 拖垮 | 可分配资源变少 |
| 驱逐阈值 | kubelet `evictionHard`/`evictionSoft` | 先驱逐、后 OOM | 有序、可预测 | 阈值太高浪费内存 |
| 独占 CPU | kubelet `cpuManagerPolicy: static`、`reservedSystemCPUs`、`full-pcpus-only` | 邻居抢 CPU、超线程干扰 | p99 回到无邻居水平 | 共享池变小；改策略要腾空节点 |
| Pod sysctl | Pod `securityContext.sysctls`，kubelet `allowedUnsafeSysctls` | 网络参数按命名空间隔离 | 每个服务单独调 | 不安全的 sysctl 要在节点上放行 |
| DNS ndots | Pod `dnsConfig.options`、域名结尾加点、NodeLocal DNSCache | 外部域名一次解析变 5~10 次查询 | CoreDNS 负载下降 | 短名字跨命名空间访问失效 |
| conntrack 上限 | kube-proxy `conntrack.maxPerCore`、`min` | 表满丢包 | 不再丢新连接 | 每条记录约 300 字节内存 |
| kube-proxy 模式 | kube-proxy `mode: nftables` | Service 多时 iptables 规则多、同步慢 | 规则少、增量更新 | 需要较新的内核和 K8s；部分网络插件不兼容 |

---

## 四、按场景的配置方案

> 以下是起点，不是标准答案。每一项都要在自己的机器上测过再用。

### 场景 A：低延迟交易 / 实时系统

目标：p99.9 和最大值尽可能低且稳定，可以牺牲吞吐、功耗和通用性。

```bash
# 1. 启动参数（/etc/default/grub.d/99-lowlat.cfg）—— 隔离一个或多个完整的物理核
GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT isolcpus=managed_irq,domain,1,3 nohz_full=1,3 rcu_nocbs=1,3 irqaffinity=0,2 intel_idle.max_cstate=1 processor.max_cstate=1 transparent_hugepage=never skew_tick=1 nowatchdog"
# 可选：nosmt（关超线程）、mitigations=off（仅限单租户专用机）

# 2. sysctl（/etc/sysctl.d/90-lowlat.conf）
kernel.sched_rt_runtime_us = -1          # 只在隔离核上跑 RT 忙等线程时
kernel.numa_balancing = 0
vm.swappiness = 1
vm.dirty_bytes = 67108864
vm.dirty_background_bytes = 16777216
net.core.busy_read = 50
net.core.busy_poll = 50
net.core.rmem_max = 16777216             # 行情 UDP
net.core.netdev_max_backlog = 10000

# 3. 网卡
systemctl disable --now irqbalance
ethtool -C eth0 adaptive-rx off rx-usecs 0
# 把网卡队列中断固定到杂务核（或和应用同核做 busy poll）

# 4. 服务（systemd unit）
CPUAffinity=3
CPUSchedulingPolicy=fifo
CPUSchedulingPriority=50
LimitMEMLOCK=infinity      # 程序里 mlockall()
```

| 本课程中的效果 | |
|---|---|
| 唤醒延迟最大值 | 4952 µs → 25~63 µs |
| 网络 p99 | 281 µs → 21~23 µs |
| 代价 | 一个物理核专用（4 vCPU 的机器少一半算力）、功耗高、配置复杂 |

更进一步：内核旁路（DPDK、OpenOnload、AF_XDP）、PTP 时间同步、FPGA。

### 场景 B：高吞吐 Web / API 服务

目标：每秒处理更多请求，p99 可接受即可。

```bash
# sysctl
net.core.somaxconn = 65535
net.ipv4.tcp_max_syn_backlog = 65535
net.core.netdev_max_backlog = 16384
net.ipv4.ip_local_port_range = 1024 65535
net.ipv4.tcp_tw_reuse = 1                    # 作为客户端调用下游时
net.ipv4.tcp_fin_timeout = 15
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr        # 面向公网
fs.inotify.max_user_watches = 524288

# 服务
LimitNOFILE=1048576
# Nginx: listen 443 backlog=65535 reuseport;
```

保持 irqbalance、GRO、中断合并（自适应）开启；THP 用 madvise；不要用 CPU 配额（用 CPUWeight）。

### 场景 C：数据库服务器（MySQL / PostgreSQL）

```bash
# sysctl
vm.swappiness = 1
vm.dirty_background_bytes = 67108864
vm.dirty_bytes = 268435456
vm.overcommit_memory = 2              # PostgreSQL 官方建议之一；先确认 CommitLimit 够用
vm.overcommit_ratio = 90
vm.nr_hugepages = <shared_buffers / 2MB + 余量>     # PostgreSQL huge_pages=on

# THP: never（多数数据库建议）
# 磁盘：数据盘和日志盘分开；scheduler none（NVMe）；数据盘预读调小；noatime
# 备份任务：IOWriteBandwidthMax= 限速
```

### 场景 D：Redis

```bash
vm.overcommit_memory = 1        # BGSAVE fork 时需要
net.core.somaxconn = 65535      # 配合 tcp-backlog
# THP: never（Redis 启动时会警告）
# 关 swap 或 swappiness=1；maxmemory 留出 fork 的写时复制余量
```

### 场景 E：大数据 / 批处理 / HPC

```bash
# THP always 或 madvise；预读调大（4~16MB）；脏页比例可以调大（dirty_ratio 40）
# 不需要 C-state / 隔离；CPU governor performance（物理机）
# 网络：巨帧、大 TCP 缓冲、多流并行
# tuned: throughput-performance 或 hpc-compute（先 diff 看实际改了什么）
```

### 场景 F：Kubernetes / 容器宿主机

```bash
fs.inotify.max_user_watches = 1048576
fs.inotify.max_user_instances = 8192
kernel.pid_max = 4194304
vm.max_map_count = 262144
net.core.somaxconn = 32768
net.ipv4.ip_forward = 1
net.netfilter.nf_conntrack_max = 1048576     # 大量 Service / 连接时；kube-proxy 只会往上调，不会往下调
# 关键：查容器的 cpu.stat nr_throttled；延迟敏感的 Pod 用 CPU Manager static 策略（独占核）、不设 CPU limit 或设得足够大
```

kubelet 和 Pod 这一层的配置见 [第 9 章](09-kubernetes.md) 末尾的“推荐配置”。最重要的几条：

- containerd 的 `SystemdCgroup = true`，和 kubelet 的 `cgroupDriver: systemd` 一致（[9.1](09-kubernetes.md)）。
- 必设 `kubeReserved`、`systemReserved`，`evictionHard: memory.available` 调到 500Mi 以上（[9.6](09-kubernetes.md)、[9.7](09-kubernetes.md)）。
- 延迟敏感服务：Guaranteed + 整数 CPU + `cpuManagerPolicy: static`，超线程机器加 `full-pcpus-only`（[9.8](09-kubernetes.md)）。
- CPU limit 留 2 倍左右余量，或者只设 requests（[9.3](09-kubernetes.md)）。
- 网络参数要在 Pod 的 `securityContext.sysctls` 里设，宿主机上调了 Pod 里看不到（[9.9](09-kubernetes.md)）。
- 调外部域名多的服务设 `ndots: 2`，或部署 NodeLocal DNSCache（[9.10](09-kubernetes.md)）。

### 场景 G：广告系统，按组件反查

各章每个实验后面都有一段"放到广告系统里"。下面这张表反过来按组件整理：负责某个组件时，先看哪几节、最常见的问题是什么。组件的介绍见 [README](README.md)。

| 组件 | 最常见的问题 | 先看这几节 |
|---|---|---|
| 竞价服务 | 单机容量和 10k QPS 规划；过载时全部超时；K8s CPU 限额造成 p99 毛刺；和离线任务混部被抢 CPU；线程太多导致上下文切换风暴；fd 上限；Pod 里 somaxconn 没生效；DNS 查询放大 | [第 10 章](10-ad-bidding.md)、[9.3](09-kubernetes.md)、[9.8](09-kubernetes.md)、[2.7](02-cpu.md)、[1.4](01-observability.md)、[1.3](01-observability.md)、[6.1](06-limits-systemd-tracing.md)、[9.9](09-kubernetes.md)、[9.10](09-kubernetes.md) |
| 特征 / 模型服务 | 扇出放大尾延迟；大页和 TLB；超线程兄弟拖慢；NUMA 远端访问；tuned 预设误关 THP | [5.3](05-network.md)、[3.1](03-memory.md)、[2.4](02-cpu.md)、[3.7](03-memory.md)、[8.6](08-tuned.md) |
| 频控 / 画像缓存（Redis、RocksDB） | 云盘 IOPS 上限；和日志共用一块盘；THP 膨胀；fork 失败 | [1.6](01-observability.md)、[4.2](04-disk-io.md)、[4.3](04-disk-io.md)、[3.1](03-memory.md)、[3.5](03-memory.md) |
| 曝光 / 点击监测 | accept 队列溢出（丢曝光就是丢钱）；PPS 限额；单核软中断打满；K8s 节点 conntrack 表被短连接占满 | [5.10](05-network.md)、[5.1](05-network.md)、[5.11](05-network.md)、[1.9](01-observability.md)、[9.11](09-kubernetes.md) |
| 日志管道 / Kafka | 脏页积累造成刷盘风暴；单流和突发带宽限制；跨地域缓冲区；GRO 被关 | [3.3](03-memory.md)、[5.2](05-network.md)、[5.5](05-network.md)、[5.8](05-network.md)、[4.8](04-disk-io.md) |
| 计费与预算 | 每条 fsync 限制吞吐；和日志抢盘；UDP 指标丢包导致对账不平 | [4.5](04-disk-io.md)、[3.3](03-memory.md)、[5.9](05-network.md) |
| 离线训练与报表 | 抢占在线服务的 CPU、内存、磁盘；预读被误调小；OOM 被杀；K8s 上 QoS 和驱逐顺序没设对，在线服务先被杀 | [2.5](02-cpu.md)、[3.4](03-memory.md)、[4.7](04-disk-io.md)、[4.4](04-disk-io.md)、[3.6](03-memory.md)、[9.4](09-kubernetes.md)、[9.7](09-kubernetes.md) |

**广告系统一般不需要的**：时钟中断（[2.9](02-cpu.md)）、启动参数级的 CPU 隔离（[第 7 章](07-kernel-boot.md)）、新 CPU 上的 `mitigations=off`。这些是为以微秒计的系统准备的，竞价的预算以毫秒计，投入产出比太低。

---

## 五、持久化方法汇总

| 调优类型 | 临时生效 | 持久化 |
|---|---|---|
| sysctl | `sysctl -w key=value` | `/etc/sysctl.d/90-xxx.conf`，`sysctl --system` 加载 |
| 启动参数 | 不能 | `/etc/default/grub.d/99-xxx.cfg`（Ubuntu 云镜像）或 `/etc/default/grub`，然后 `update-grub`；RHEL 用 `grubby --update-kernel=ALL --args="..."` |
| sysfs（THP、C-state、预读、调度器） | `echo X > /sys/...` | udev 规则（块设备）、systemd oneshot 服务、tuned、启动参数 |
| 网卡（ethtool） | `ethtool -C/-G/-K/-L` | NetworkManager / netplan 配置、udev 规则、systemd 服务 |
| 中断亲和 | `/proc/irq/N/smp_affinity_list` | 停用 irqbalance + systemd 服务；或 irqbalance 的 `IRQBALANCE_BANNED_CPULIST` |
| 进程调度 / 绑核 / 限制 | `chrt`、`taskset`、`ulimit` | systemd unit（`systemctl edit` 写 drop-in） |
| cgroup 资源 | `systemd-run -p` | unit 文件的 `CPUQuota=`、`MemoryMax=`、`IO*Max=` |
| 挂载选项 | `mount -o remount,noatime` | `/etc/fstab` |
| 一整套 | — | tuned 自定义预设 |

**重启后一定再验证一次**：`cat /proc/cmdline`、`sysctl key`、`cat /sys/...`、`/proc/PID/status`。

---

## 六、实验中踩过的坑

| 坑 | 现象 | 正确做法 |
|---|---|---|
| vmstat 第一行 | 第一行是开机以来的平均值 | 从第二行开始看 |
| cyclictest `-p0` | 显示 `defaulting realtime priority to 2`，并不是普通调度 | 不加 `-p`，只加 `--policy=other` |
| cyclictest `--laptop` | 默认会锁 `/dev/cpu_dma_latency=0`，测不出 C-state 影响 | 测 C-state 时加 `--laptop` |
| C-state 实验间隔太短 | 200µs 间隔时 CPU 根本不进 C6 | 用 5ms 间隔 |
| isolcpus 后程序启动失败 | `No allowable cpus to run on` | 用 `taskset -c N 程序` 启动 |
| isolcpus 多核绑定 | `taskset -c 1,3` 两个线程挤在一个核上 | 每个线程单独绑一个核 |
| Ubuntu 云镜像改 grub | 改 `/etc/default/grub` 不生效 | 在 `/etc/default/grub.d/` 下新建编号更大的文件，追加参数 |
| limits.conf 对服务无效 | 服务仍报 Too many open files | 用 systemd `LimitNOFILE=` |
| `systemd-run --wait` 没有输出 | 看不到命令输出 | 用 `systemd-run -P` |
| ionice 无效 | NVMe 上用 `none` 调度器 | 用 cgroup io.max |
| tuned 安装后自动启用 | 基线被改了 | 做实验前 `systemctl disable --now tuned` |
| tuned 参数静默失效 | 调度参数在新内核不存在 | 前后做 sysctl diff |
| 22.04 的 bcc / bpftrace | 编译失败或 BEGIN_trigger 错误 | 升级系统或用上游新版本，或改用 perf / ftrace |
| netem 把 SSH 也拖慢 | 远程机器失联 | 用 `prio` + `u32 filter` 只匹配目标地址，并用 `systemd-run --on-active` 定时删除 |
| 远程 `pkill -f 名字` | 把自己的 ssh 命令也杀了 | 模式写成 `[n]ame`，并且不要在同一条命令里再出现这个名字 |
| 后台守护进程让 ssh 不退出 | `sockperf --daemonize` 占着 ssh 的输出 | `>/dev/null 2>&1 </dev/null` |
| `echo irq$i -> ...` | `->` 被当成重定向，生成了一个叫 `0` 的文件 | 输出文本要加引号 |
| perf 事件在虚拟机上不支持 | `<not supported>` | 先确认事件可用 |
| 短时间基准测试 | 被突发额度、缓存误导 | 测试至少跑 10~15 秒以上 |
| 程序自己改了设置 | OOM 分数不是配置的值 | 检查运行中进程的实际值 |
| containerd 默认 `SystemdCgroup = false` | kubelet 配了 systemd 驱动，实际却用 cgroupfs | 改 containerd 配置，kubelet 以 CRI 报告的驱动为准 |
| `reservedSystemCPUs=0,2` | 可分配 CPU 从 4 变成 2，2 CPU 的 Pod 一直 Pending | 小节点留 1 个 CPU；它会覆盖 kube/systemReserved 的 CPU |
| 改 `cpuManagerPolicy` | kubelet 起不来 | 先腾空节点，删掉 `/var/lib/kubelet/cpu_manager_state` |
| 宿主机上调 somaxconn | Pod 里还是 4096 | 在 Pod 的 `securityContext.sysctls` 里设，kubelet 放行 `allowedUnsafeSysctls` |
| 手动调小 `nf_conntrack_max` | kube-proxy 重启后被改回 | kube-proxy 用 `conntrack.maxPerCore` / `min` 控制 |
| busybox 里 `time ( … )` | 没有输出 | 在宿主机上计时 |
| 按并发数做过载保护 | 拒绝的请求本身也超时，效果很差 | 按请求的等待时间丢弃（X-Request-Start），客户端断开就停止计算 |
| 低负载时测每请求 CPU | 满载时成本高 44%（超线程互相抢） | 在接近目标利用率的负载下测 |
| 远程 `pkill -f "adsim bidder"` | 把 ssh 自己的 shell 也杀了 | `pkill -x 进程名` |
