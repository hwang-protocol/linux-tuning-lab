# Linux 性能调优实战课（AWS EC2 实测）

用真实机器、真实命令、真实输出学习 Linux 调优。每一个调优项都回答四个问题：

1. **为什么**要调——它解决的是什么等待、什么瓶颈？
2. **怎么调**——完整命令，可以照着敲。
3. **效果多大**——改之前、改之后的实测数字。
4. **代价是什么**——Pros / Cons，什么场景该用，什么场景不该用。

所有实验都在 AWS EC2 上实际跑过。文档里的输出就是机器上的原始输出，完整记录在 [raw/](raw/) 目录，脚本在 [scripts/](scripts/) 目录。

## 课程目录

| 章 | 内容 | 亮点实测 |
|---|---|---|
| [01 观测](01-observability.md) | USE 方法、vmstat/mpstat/pidstat/iostat、PSI、perf stat/record/sched、nstat | 云盘 IOPS 精确卡在 3000；80 万次/秒上下文切换 |
| [02 CPU](02-cpu.md) | C-state、调度策略、timer slack、超线程、nice、RT 限流、cgroup CPU、IPI | 禁止 C6 后最大唤醒延迟 184µs → 7µs；满载下普通线程 4952µs vs FIFO 37µs；超线程兄弟拖慢 58% |
| [03 内存](03-memory.md) | THP / hugetlbfs、页缓存、脏页回写、swap/swappiness、MemoryHigh、overcommit、OOM、NUMA | 大页缺页次数少 500 倍；脏页上限让 sync 从 9.2s 变成 0.37s |
| [04 磁盘](04-disk-io.md) | fio 基准、I/O 调度器、预读、fsync、atime、cgroup io.max、ionice | 预读 8KB 时顺序读慢 6.5 倍；fsync 让写 IOPS 掉到 1% |
| [05 网络](05-network.md) | 网卡队列/中断合并/offload、BDP 与 TCP 缓冲、BBR vs CUBIC、busy poll、MTU、UDP 丢包、accept 队列、IRQ 亲和 | C-state + busy poll 让 p99 从 281µs 降到 23µs；TCP 缓冲让跨地域吞吐差 158 倍；有丢包时 BBR 比 CUBIC 快 58 倍 |
| [06 资源限制与追踪](06-limits-systemd-tracing.md) | ulimit / fd 上限、systemd 服务调优、strace vs perf trace、ftrace、off-CPU 分析 | strace 让程序慢 89 倍；limits.conf 对 systemd 服务无效 |
| [07 内核启动参数](07-kernel-boot.md) | isolcpus / nohz_full / rcu_nocbs / irqaffinity、mitigations=off | 满载下隔离核最大延迟 4952µs → 63µs；nohz_full 让时钟中断从 1000 次/秒降到 0 |
| [08 tuned](08-tuned.md) | tuned 预设到底改了什么、network-latency 实测 | 一条命令让 p99 从 313µs 降到 21µs；但很多预设参数在新内核上静默失效 |
| [09 Kubernetes](09-kubernetes.md) | cgroup 驱动、requests/limits 到 cgroup 的映射、CPU 限流、QoS 与 OOM、Allocatable、驱逐、CPU Manager、Pod sysctl、DNS ndots、conntrack、kube-proxy 模式 | CPU limit 让 p99 从 6.8ms 涨到 18.2ms；独占核让邻居干扰下的 p99 从 20.0ms 回到 10.6ms；一次外部域名解析变成 5 次查询 |
| [10 模拟广告竞价](10-ad-bidding.md) | 用 OpenRTB 协议跑通 ADX → 竞价服务 → 拍卖 → 赢标通知 → 曝光 → 点击的完整流程，附全部请求、响应 payload；单机容量、过载保护、10k QPS 容量规划 | 先过滤再精排让每请求 CPU 降到 1/8，4 vCPU 在 p99 < 10ms 下从 500 QPS 提到 8000 QPS；过载时按等待时间丢弃，让超时从 99% 降到 0 |
| **[总结](SUMMARY.md)** | **所有调优项一张表、调优流程、按场景的配置方案** | |

建议按顺序读：01 的工具在后面每一章都会用到。只想要结论的话，直接看 [SUMMARY.md](SUMMARY.md)。

## 贯穿全课的例子：一个广告系统

单纯记"这个参数调了快多少"很难记住，也不知道什么时候该用。所以每个实验后面都有一段 **"放到广告系统里"**：这个问题在真实业务里什么时候出现、指标上会看到什么、实验结论怎么用。

广告系统几乎覆盖了所有类型的性能问题：有要求毫秒级响应的在线服务，有每秒几十万次的小请求，有大内存的模型，有海量日志写盘，有跨地域传数据，还有和钱相关、一条都不能丢的计费。课程里会反复提到下面这几个部分：

| 组件 | 做什么 | 最怕什么 |
|---|---|---|
| **竞价服务（Bidder）** | 广告交易平台（ADX）发来竞价请求，必须在规定时间内（OpenRTB 的 `tmax` 常见 100ms 左右）回复出价。扣掉公网往返，留给服务内部的时间往往只有 10~30ms | **尾延迟**（p99/p999）。超时的请求直接作废，等于这次流量白白丢了 |
| **模型打分服务（CTR 预估）** | 对每个请求的几百个候选广告预估点击率，再排序 | **CPU 不够、内存访问慢**。模型和特征表动辄几十 GB，全部放在内存里随机访问 |
| **特征 / 用户画像缓存** | 存用户标签、频控计数（同一个用户今天看过几次这个广告），常见 Redis 或本地 KV | 内存、随机读写延迟 |
| **曝光 / 点击监测（Tracking）** | 广告每展示一次、被点一次，浏览器或 App 就发一个小 HTTP 请求过来 | **海量短连接**，晚高峰、大促时流量突增 |
| **日志管道** | 把竞价、曝光、点击日志写盘、送进 Kafka，再同步到数据仓库 | **磁盘写入、跨机房带宽** |
| **计费与预算** | 按曝光或点击扣广告主的钱，预算花完要立刻停投 | **数据不能丢**（必须 fsync），也不能多扣 |
| **离线训练与报表** | 每天用日志训练新模型、出报表，经常和在线服务部署在同一批机器上 | 抢占在线服务的 CPU、内存、磁盘 |

这些场景是按行业里常见的情况写的，用来帮你把实验和真实问题对应起来。其中的数字是举例，不是实测，实测数字只出现在各实验的输出里。

## 实验环境

| 角色 | 实例 | 配置 |
|---|---|---|
| 主实验机 | c7i.xlarge | 4 vCPU（2 物理核 × 超线程），Intel Xeon Platinum 8488C（Sapphire Rapids），7.6 GiB 内存，40 GB gp3 EBS |
| 网络对端 | c7i.large | 2 vCPU，同一可用区、同一个集群置放群组（cluster placement group） |
| 系统 | Ubuntu 22.04 | 内核 6.8.0-1069-aws（HWE），网卡 ENA，磁盘 NVMe（EBS） |

为什么用云主机做实验：大部分人的生产环境就是云主机。云上有一些物理机上没有的限制（调不了频率、磁盘被限速、没有组播、PMU 事件不全），这些限制本身就是要学的内容。

## 怎么复现

```bash
# 1. 两台 Ubuntu 22.04 实例，装工具
sudo apt-get install -y sysstat linux-tools-$(uname -r) linux-tools-aws fio iperf3 netperf sockperf \
    rt-tests stress-ng tuned numactl hwloc-nox ethtool trace-cmd gcc
# tuned 装完会自动启动并应用 virtual-guest 预设，做基线前先关掉
sudo systemctl disable --now tuned

# 2. 上传脚本（本地 Git Bash）
bash scripts/push.sh <主机别名> 01-observe.sh

# 3. 远程执行并保存输出
ssh <主机别名> 'bash ~/lt/01-observe.sh > ~/lt/out/01.txt 2>&1'
```

每个脚本里 `run "命令"` 会先打印 `$ 命令`，再打印输出，所以原始记录可以直接对照阅读。第 5、8 章需要两台机器配合，脚本在本地运行、分别 ssh 到两台机器，输出里用 `[tr2]$` / `[ex1]$` 标明命令在哪台机器上执行。

第 10 章的模拟器在 `scripts/adsim/`，编译和运行方法见第 10 章末尾。

第 9 章先用 `09a-k8s-install.sh` 在主实验机上装一个单节点 K8s（kubeadm），后面的脚本都在这台机器上用 kubectl 跑，`09lib.sh` 是这一章共用的函数。用到的三个小程序（`reqsim.c`、`hog.c`、`spin.c`）要先在实验机上编译好放到 `/opt/lt-bin`，Pod 通过 hostPath 挂载使用，编译命令写在每个 .c 文件开头。

**注意**：脚本会修改内核参数、往磁盘写几 GB 测试文件、第 7 章会改启动参数并重启。只在实验机上运行，不要在生产机器上跑。

## 费用

第 1~8 章两台机器开了约 2 小时，第 9 章只用主实验机，又开了约 3 小时，第 10 章两台机器（都临时升到 c7i.xlarge）又开了约 1 小时。按东京区按需价格，合计约 2.5 美元。做完记得停机：

```bash
aws ec2 stop-instances --instance-ids <id1> <id2>
```

## 目录结构

```text
.
├── README.md                  本文件
├── SUMMARY.md                 总结：全部调优项、流程、场景方案
├── 01-observability.md … 10-ad-bidding.md
├── scripts/                   实验脚本（lib.sh 是记录工具，09lib.sh 是第 9 章的 Pod 工具函数）
│   ├── tlb.c                  测 TLB/大页的小程序
│   ├── overcommit.c           测 overcommit 的小程序
│   ├── reqsim.c               第 9 章：模拟请求到达、统计延迟分位数和 CPU 限流
│   ├── hog.c                  第 9 章：按指定大小吃内存
│   ├── spin.c                 第 9 章：单线程浮点计算，测 CPU 速度
│   └── adsim/                 第 10 章：广告竞价模拟器（竞价服务 + ADX + 压测，Go 标准库）
└── raw/                       每个实验的原始输出
```
