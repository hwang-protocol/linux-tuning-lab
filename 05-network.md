# 第 5 章：网络调优——延迟、吞吐、丢包，三件不同的事

> 网络调优最重要的一步是先分清目标：**要低延迟（一来一回要快）、要高吞吐（单位时间传得多）、还是要不丢包**。三者的调法经常互相矛盾：中断合并、GRO 提高吞吐但增加延迟；busy poll 降低延迟但烧 CPU。

环境：两台机器在同一个可用区、同一个**集群置放群组**里：

| | 角色 | 实例 | 内网 IP |
|---|---|---|---|
| tr2 | 客户端 | c7i.xlarge（4 vCPU） | 172.31.12.156 |
| ex1 | 服务端 | c7i.large（2 vCPU） | 172.31.10.43 |

网卡都是 AWS ENA（驱动 `ena`），MTU 9001。输出里 `[tr2]$` / `[ex1]$` 表示命令在哪台机器上执行。
原始记录：[raw/05-network.txt](raw/05-network.txt)、[raw/05b-network-fix.txt](raw/05b-network-fix.txt)；脚本：[scripts/05-network-local.sh](scripts/05-network-local.sh)、[scripts/05b-network-fix.sh](scripts/05b-network-fix.sh)。

> 说明：ex1 在本章实验期间开着 tuned 的 `virtual-guest` 预设（装 tuned 时自动启用）。这个预设只改 `vm.dirty_ratio`、`vm.swappiness`，不涉及网络参数。

工具：

- **iperf3**：测吞吐。`-P 4` 多条并行流；`-C bbr` 指定拥塞控制算法；`-u -b 3G` 发 UDP。
- **sockperf ping-pong**：测延迟。客户端发一个 64 字节消息，服务端原样返回，重复 10 秒。**sockperf 报告的是单程延迟 = RTT / 2**，单位微秒。重点看 p99 / p99.9，而不是平均值。

---

## 5.1 先看网卡现状

```text
[tr2]$ ethtool -i enp39s0 | head -n 3
driver: ena
version: 6.8.0-1069-aws

[tr2]$ ethtool -l enp39s0              # 队列（通道）数
Pre-set maximums:   Combined:	4
Current hardware settings:   Combined:	4

[tr2]$ ethtool -g enp39s0              # 环形缓冲区大小
Pre-set maximums:   RX: 8192   TX: 1024
Current hardware settings:   RX: 1024   TX: 1024

[tr2]$ ethtool -c enp39s0              # 中断合并
rx-usecs: 0
tx-usecs: 64

[tr2]$ ethtool -k enp39s0              # offload
rx-checksumming: on
tx-checksumming: on
scatter-gather: on
tcp-segmentation-offload: off
generic-segmentation-offload: on
generic-receive-offload: on
large-receive-offload: off [fixed]
receive-hashing: on

[tr2]$ grep -E 'ena|enp39s0' /proc/interrupts    # CPU0 CPU1 CPU2 CPU3
66: 880 76 0 1432 ena-mgmnt@pci:0000:27:00.0
67: 0 0 1185 4698 enp39s0-Tx-Rx-0
68: 558 0 0 365 enp39s0-Tx-Rx-1
69: 153 167 10243 0 enp39s0-Tx-Rx-2
70: 0 10056 0 0 enp39s0-Tx-Rx-3

[tr2]$ sysctl ...
net.core.rmem_max = 16777216          # 这台机器之前为另一个实验调大过（默认 212992）
net.core.wmem_max = 16777216
net.core.rmem_default = 212992
net.ipv4.tcp_rmem = 4096	131072	6291456
net.ipv4.tcp_wmem = 4096	16384	4194304
net.core.netdev_max_backlog = 1000
net.core.somaxconn = 4096
net.ipv4.tcp_max_syn_backlog = 512
net.ipv4.tcp_congestion_control = cubic
net.ipv4.tcp_available_congestion_control = reno cubic
net.core.default_qdisc = fq_codel
net.core.busy_read = 0
net.core.busy_poll = 0
```

怎么读：

| 项 | 含义 | 本机情况 |
|---|---|---|
| Combined 4 | 4 个收发队列，每个队列一个中断，可以分给不同 CPU | 4 vCPU 对应 4 个队列 |
| RX ring 1024 / 最大 8192 | 网卡 DMA 环能存多少个包；突发流量时环满就丢包 | 可以调大 `ethtool -G enp39s0 rx 4096` |
| rx-usecs 0 | 收到包后立刻中断（不合并） | ENA 默认开启自适应合并 |
| TSO off | **ENA 不支持硬件 TCP 分段**，由内核软件做（GSO） | 和 Intel/Mellanox 网卡不同 |
| LRO off [fixed] | 不支持硬件合并收包，用软件 GRO 代替 | |
| `/proc/interrupts` | 每个队列的中断在哪个 CPU 上处理 | irqbalance 把 4 个队列分到了 4 个 vCPU |

> **放到广告系统里**
> - **什么时候遇到**：曝光监测集群晚高峰偶尔丢请求，客户端那边的上报有缺口。服务端 CPU 不高，带宽也没到实例上限。
> - **会看到什么**：监测请求都是很小的包，问题往往不在带宽，而在每秒包数。`ethtool -S` 里 ENA 的 `pps_allowance_exceeded` 在涨，说明被 AWS 按包数限速了；或者 `rx_dropped` 在涨，说明网卡环满了。
> - **怎么用这个结论**：小包、高包率的服务，先看这一节的几项现状：队列数、环大小、ENA 的限额计数器。环小就用 `ethtool -G` 调大；碰到 PPS 限额只能换更大的实例或者加机器分摊。

---

## 5.2 吞吐基线：单流 vs 多流

```text
[tr2]$ ping -c 5 -q 172.31.10.43
rtt min/avg/max/mdev = 0.358/0.758/2.207/0.725 ms

[tr2]$ iperf3 -c 172.31.10.43 -t 10
[  5]   0.00-10.00  sec  11.1 GBytes  9.53 Gbits/sec    0             sender

[tr2]$ iperf3 -c 172.31.10.43 -t 10 -P 4
[SUM]   0.00-10.00  sec  14.4 GBytes  12.4 Gbits/sec    0             sender

[tr2]$ iperf3 -c 172.31.10.43 -t 10 -P 8
[SUM]   0.00-10.00  sec  14.5 GBytes  12.4 Gbits/sec    0             sender
```

| 流数 | 吞吐 |
|---|---|
| 1 | 9.53 Gbit/s |
| 4 | 12.4 Gbit/s |
| 8 | 12.4 Gbit/s |

- **AWS 对单条流（同一个五元组）限速**：同一集群置放群组内约 10 Gbit/s，跨置放群组约 5 Gbit/s。所以单流 9.53 已经到顶，内核怎么调都不会更快。
- c7i.large 的标称带宽是"最高 12.5 Gbit/s"，4 流达到 12.4 就是实例上限。注意"最高"是**突发**值：小实例的持续基线带宽低得多（c7i.large 约 0.78 Gbit/s），突发额度用完会被降速。
- 结论：**云上的吞吐上限先由实例规格和单流限制决定**。要单流更快，只能换更大的实例或用多条连接（很多下载工具、对象存储 SDK 都是多连接并行的原因）。

> **放到广告系统里**
> - **什么时候遇到**：
>   - 每天凌晨要把几 TB 的日志从日志机器传到数据仓库，用的是一个 `rsync` 或 `scp`，单条连接，怎么调都只有几 Gbit/s。
>   - 为了省钱，日志机器选了小规格实例。白天高峰时传输速度突然掉到原来的几分之一，日志开始堆积。
> - **会看到什么**：第一种是单流限速，和实验里单流 9.53、4 流 12.4 一样。第二种是突发带宽额度用完了，降到了基线带宽。
> - **怎么用这个结论**：大批量传输用多连接并行（`aws s3 cp` 本身就是分片并行上传）。选实例时看"基线带宽"而不是"最高带宽"，持续传输的服务按基线带宽算容量。

---

## 5.3 延迟：一步一步把 p99 从 281µs 压到 23µs

这是本章最重要的实验。每一步都在上一步基础上叠加：

```text
### ① 基线（UDP）
[tr2]$ sockperf ping-pong -i 172.31.10.43 -p 11111 -t 10 -m 64
====> avg-latency=43.978 (std-dev=56.622)
---> <MAX> observation =  414.422
---> percentile 99.900 =  327.410
---> percentile 99.000 =  281.391
---> percentile 50.000 =   27.567
---> <MIN> observation =   20.900

### 基线（TCP）
[tr2]$ sockperf ping-pong --tcp -i 172.31.10.43 -p 11112 -t 10 -m 64
====> avg-latency=36.821 (std-dev=45.300)
---> <MAX> observation = 1798.026
---> percentile 99.900 =  312.264
---> percentile 99.000 =  255.949
---> percentile 50.000 =   26.129

### ② 客户端绑核
[tr2]$ taskset -c 3 sockperf ping-pong -i 172.31.10.43 -p 11111 -t 10 -m 64
====> avg-latency=66.299 (std-dev=81.521)
---> percentile 99.900 =  347.563
---> percentile 99.000 =  301.536
---> percentile 50.000 =   28.054

### ③ 两端都禁止 CPU 深睡（程序打开 /dev/cpu_dma_latency 写 0 并保持）
[tr2]$ taskset -c 3 sockperf ping-pong -i 172.31.10.43 -p 11111 -t 10 -m 64
====> avg-latency=24.674 (std-dev=11.071)
---> <MAX> observation = 4832.941
---> percentile 99.900 =   45.908
---> percentile 99.000 =   28.425
---> percentile 50.000 =   24.554

### ④ 再加 busy poll（两端 net.core.busy_read=50, net.core.busy_poll=50）
[tr2]$ taskset -c 3 sockperf ping-pong -i 172.31.10.43 -p 11111 -t 10 -m 64
====> avg-latency=18.521 (std-dev=1.268)
---> <MAX> observation =   77.613
---> percentile 99.900 =   25.919
---> percentile 99.000 =   22.656
---> percentile 50.000 =   18.304
---> <MIN> observation =   16.090

[tr2]$ mpstat -P 3 1 3 | tail -n 1     # busy poll 时 CPU 3 的占用
Average:       3    0.33    0.00   29.43    0.00    0.00    0.00    0.00    0.00    0.00   70.23
```

| 步骤 | p50 | p99 | p99.9 | 平均 | 标准差 |
|---|---|---|---|---|---|
| ① 基线 | 27.6 | 281.4 | 327.4 | 44.0 | 56.6 |
| ② + 绑核 | 28.1 | 301.5 | 347.6 | 66.3 | 81.5 |
| ③ + 禁止 C-state | 24.6 | **28.4** | 45.9 | 24.7 | 11.1 |
| ④ + busy poll | **18.3** | **22.7** | **25.9** | **18.5** | **1.3** |

（单位：微秒，单程）

解读：

1. **基线 p99 是 p50 的 10 倍**：大部分请求 27µs，但 1% 的请求要 281µs 以上。平均值 44µs 掩盖了这一点，所以看延迟一定要看分位数。
2. **只绑核没有用，甚至更差**：绑核解决的是"进程被迁移到别的核"，但这里的主要问题不在这儿。这说明调优要一个变量一个变量地测，不能想当然。
3. **禁止 C-state 让 p99 从 281 降到 28µs（10 倍）**：每秒约 2 万次 ping-pong，每次之间 CPU 空闲几十微秒，就会进入 C6（退出延迟 190µs，见第 2 章）。收到包时 CPU 要先醒来。两端都有这个问题。
4. **busy poll 让 p50 再降 6µs，标准差从 11 降到 1.3**：`recvmsg` 没有数据时，不是睡下去等中断，而是在内核里直接轮询网卡队列 50µs。省掉了"中断 → 软中断 → 唤醒进程"这一整段。代价是 CPU 3 的 sys 占用到了 29%（只是在等包）。
5. ③ 的最大值 4833µs 是偶发事件（10 秒 40 万次里的 1 次）。要消除这种离群值需要第 7 章的 CPU 隔离。

| 调优 | Pros | Cons |
|---|---|---|
| 禁止 C-state | 延迟尾部大幅收敛，零代码改动 | 功耗高；影响整颗 CPU 的 Turbo 余量 |
| busy poll（`busy_read`/`busy_poll`） | 再降几微秒、抖动极小 | 每个在等包的线程都会烧 CPU；只对阻塞读和 poll/epoll 生效 |
| `SO_BUSY_POLL` 套接字选项 | 只对需要的 socket 开 | 要改代码 |
| 内核旁路（DPDK、Onload、AF_XDP） | 再降一个数量级（个位数微秒） | 完全不同的编程模型，独占网卡或队列 |

> **放到广告系统里**
> - **什么时候遇到**：竞价服务处理一个请求，要并发调用很多内部服务：去特征服务的几十个分片取用户特征，去模型服务的多个分片打分。每个内部调用 p50 只有几十微秒，可是竞价服务整体的 p99 却比预想的高很多。
> - **会看到什么**：这是"扇出放大尾延迟"。一个请求要等所有并发调用都回来，只要其中一个落在 p99 上，整个请求就慢了。假设扇出 50 次，每次有 1% 的概率慢，那么至少碰上一次慢调用的概率是 1 − 0.99⁵⁰ ≈ 40%。**单次调用的 p99，在扇出以后会变成整体的 p60 左右**。所以基线里 p99 是 p50 的 10 倍这件事，对广告系统影响非常大。
> - **怎么用这个结论**：
>   - 扇出多的内部服务（特征、模型、索引分片），最值得做的就是第 ③ 步：禁止 CPU 深睡，零代码改动，p99 降了 10 倍。
>   - busy poll 每个等包的线程都要烧 CPU，在线程很多的服务上代价很高，先在少数关键服务上试。
>   - 应用层也要配合：给每个内部调用设超时，部分分片没回来就用已有结果先出价，或者对慢的分片发备份请求（hedged request）。

---

## 5.4 中断合并（interrupt coalescing）

中断合并：网卡收到包后不立即中断，而是等一段时间（`rx-usecs`）或攒够几个包（`rx-frames`）再中断一次。

```text
### 两端禁止深睡，默认 rx-usecs 0
[ex1]$ ethtool -c enp39s0 | egrep 'Adaptive|rx-usecs:'
Adaptive RX: off  TX: n/a
rx-usecs: 0
[tr2]$ taskset -c 3 sockperf ping-pong ...
====> avg-latency=24.125 (std-dev=11.929)
---> percentile 99.900 =   33.532
---> percentile 99.000 =   28.185
---> percentile 50.000 =   24.232

### 服务端 rx-usecs 100
[ex1]$ sudo ethtool -C enp39s0 adaptive-rx off rx-usecs 100
[tr2]$ taskset -c 3 sockperf ping-pong ...
====> avg-latency=24.608 (std-dev=3.078)
---> percentile 99.900 =   31.440
---> percentile 99.000 =   28.026
---> percentile 50.000 =   24.550

[ex1]$ sudo ethtool -C enp39s0 rx-usecs 0 adaptive-rx on      # 恢复
```

**结果：在 ENA 上把 rx-usecs 从 0 改成 100，延迟没有变化。** 在 Intel/Mellanox 网卡上，同样的设置会让每个包多等最多 100µs。

为什么？ENA 是虚拟化网卡，中断合并的实现和物理网卡不同，在这种一次只有一个包在路上的低速率请求-应答流量下，合并定时器没有起作用。这是一个很好的教训：**同一个参数在不同网卡、不同驱动上效果可能完全不同，不要照抄别人的配置，要在自己的硬件上测**。

（第一次实验没有禁止 C-state，数据被 C6 唤醒噪声淹没，看不出任何结论——见 raw/05-network.txt 的 3d 节。**控制变量**是做调优实验的基本功。）

| 设置 | Pros | Cons | 适合 |
|---|---|---|---|
| rx-usecs 0 / adaptive off | 每个包立即处理，延迟最低 | 高包率时中断风暴，CPU 被中断吃掉 | 低延迟交易 |
| rx-usecs 50~100 | 中断次数大幅减少，吞吐和 CPU 效率高 | 每个包可能多等 rx-usecs | 吞吐型服务器 |
| adaptive-rx on | 驱动根据流量自动调 | 行为不确定，延迟有波动 | 通用（多数驱动默认） |

> **放到广告系统里**
> - **什么时候遇到**：两类服务的需求正好相反。曝光监测、Kafka 这类包很多的服务，CPU 被中断吃掉一大块；竞价服务的内部 RPC 包不多，但每个都想立刻处理。有人从网上抄了一份"低延迟网卡配置"，在所有机器上统一关掉了中断合并。
> - **会看到什么**：在物理网卡上，监测集群的中断和 `%soft` 明显上升，同样流量要多用 CPU。在 ENA 上可能什么都没变，就像这个实验。
> - **怎么用这个结论**：按服务类型分开设置：高包率、看吞吐的集群保持合并或自适应；延迟敏感的集群再考虑关。改之前在自己的网卡上先测，ENA 和物理网卡的表现不一样。

---

## 5.5 长肥管道：BDP 与 TCP 缓冲区

**带宽时延积（BDP）** = 带宽 × RTT，是"管道里能装多少数据"。TCP 发送方最多能有"接收窗口"这么多数据在路上。窗口小于 BDP，就跑不满带宽：

> 吞吐上限 ≈ 窗口大小 / RTT

用 tc netem 模拟远距离（只对发往 ex1 的包加 25ms 延迟，不影响 SSH）：

```text
[tr2]$ sudo systemd-run --quiet --on-active=1200 /usr/sbin/tc qdisc del dev enp39s0 root   # 保险：20 分钟后自动删除
[tr2]$ sudo tc qdisc add dev enp39s0 root handle 1: prio
[tr2]$ sudo tc qdisc add dev enp39s0 parent 1:3 handle 30: netem delay 25ms
[tr2]$ sudo tc filter add dev enp39s0 protocol ip parent 1:0 prio 1 u32 match ip dst 172.31.10.43/32 flowid 1:3
[tr2]$ tc qdisc show dev enp39s0
qdisc prio 1: root refcnt 5 bands 3 priomap 1 2 2 2 1 2 0 0 1 1 1 1 1 1 1 1
qdisc netem 30: parent 1:3 limit 1000 delay 25ms

[tr2]$ ping -c 4 -q 172.31.10.43
rtt min/avg/max/mdev = 25.466/25.516/25.601/0.050 ms
```

> **技巧**：直接 `tc qdisc add dev eth0 root netem delay 25ms` 会让所有流量（包括你的 SSH）都变慢，`loss` 设错了甚至会把自己锁在外面。用 `prio` + `u32 filter` 只对特定目的地址生效，再用 `systemd-run --on-active` 设置定时自动删除，是在远程机器上做 netem 实验的安全做法。

现在 RTT 25.5ms。10 Gbit/s × 25.5ms = **32 MB**，这就是需要的窗口大小。

```text
### 默认缓冲（tcp_rmem 最大 6MB，tcp_wmem 最大 4MB）
[tr2]$ iperf3 -c 172.31.10.43 -t 10
[  5]   0.00-10.04  sec  1.39 GBytes  1.19 Gbits/sec                  receiver

### 两端缓冲上限压到 256KB
net.ipv4.tcp_rmem = 4096	131072	262144
net.ipv4.tcp_wmem = 4096	16384	262144
[  5]   0.00-10.04  sec  69.2 MBytes  57.9 Mbits/sec                  receiver

### 两端缓冲上限放到 64MB（rmem_max/wmem_max 也要调）
net.ipv4.tcp_rmem = 4096	131072	67108864
net.ipv4.tcp_wmem = 4096	16384	67108864
[  5]   0.00-10.05  sec  10.7 GBytes  9.16 Gbits/sec                  receiver

[tr2]$ ss -tin dst 172.31.10.43     # 传输中看连接内部状态
rtt:37.229/0.161 cwnd:5277 bytes_sent:4254308163 ...
```

| 缓冲上限 | 实测吞吐 | 理论上限（窗口 / RTT） |
|---|---|---|
| 256 KB | **57.9 Mbit/s** | 256KB / 25.5ms ≈ 80 Mbit/s |
| 默认 6 MB | 1.19 Gbit/s | 6MB / 25.5ms ≈ 1.9 Gbit/s |
| 64 MB | **9.16 Gbit/s** | 已到单流上限 |

**同样的网络，只改缓冲区上限，吞吐差 158 倍。**

- 实测比理论值低，因为内核只把缓冲区的一部分用作窗口（`tcp_adv_win_scale`），另一部分留给 sk_buff 开销。
- `ss -tin` 里 `cwnd:5277`（拥塞窗口 5277 个 MSS ≈ 46 MB）、`rtt:37.2`（排队后实际 RTT 37ms）。这是排查单连接慢的利器。
- 内核会**自动调节**缓冲区（`net.ipv4.tcp_moderate_rcvbuf=1`），从 `tcp_rmem` 中间值开始，最多涨到最大值。所以只需要调大最大值，不需要调默认值。
- 程序如果自己调用 `setsockopt(SO_RCVBUF)`，**会关闭自动调节**，而且受 `net.core.rmem_max` 限制。很多程序设了一个小的固定值，反而限制了性能。

| 设置 | Pros | Cons | 适合 |
|---|---|---|---|
| 调大 `tcp_rmem`/`tcp_wmem` 最大值 | 长距离、高带宽连接能跑满 | 每个连接可能占用几十 MB 内存；连接数多的服务器要算总量（`net.ipv4.tcp_mem`） | 跨地域复制、备份、大文件传输 |
| 保持默认 | 内存占用少 | 跨地域吞吐受限 | 同机房、短连接 |

```bash
# /etc/sysctl.d/90-network.conf —— 常见的长肥管道配置
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.ipv4.tcp_rmem = 4096 131072 67108864
net.ipv4.tcp_wmem = 4096 16384 67108864
```

> **放到广告系统里**
> - **什么时候遇到**：为了离各地的 ADX 近，竞价服务部署在东京、新加坡、美东好几个地域，但数据仓库和模型训练只在一个地域。每天要把各地的日志传回来，再把新训练的模型（几十 GB）分发出去。两台机器带宽都是 10 Gbit/s 以上，一条连接却只能跑几十到几百 Mbit/s，模型要好几个小时才能发完。
> - **会看到什么**：跨地域 RTT 几十到上百毫秒，正好是实验里的情况。`ss -tin` 里 `rtt` 很大，窗口却被缓冲区上限卡住，吞吐约等于"缓冲上限 / RTT"。
> - **怎么用这个结论**：负责跨地域传输的机器调大 `tcp_rmem`/`tcp_wmem` 的最大值，两端都要调。检查传输程序有没有自己用 `setsockopt` 设了固定的小缓冲区，有的话去掉。同机房、连接数很多的服务不要跟着调大，内存会被连接缓冲吃掉。

---

## 5.6 拥塞控制：CUBIC vs BBR（有丢包时）

在 25ms 延迟的基础上再加 1% 随机丢包：

```text
[tr2]$ sudo tc qdisc change dev enp39s0 parent 1:3 handle 30: netem delay 25ms loss 1%

### CUBIC（默认）
[tr2]$ nstat -n; iperf3 -c 172.31.10.43 -t 15 -C cubic; nstat TcpRetransSegs
[  5]   0.00-15.05  sec   189 MBytes   105 Mbits/sec                  receiver
TcpRetransSegs                  161

### BBR
[tr2]$ sudo modprobe tcp_bbr; sysctl net.ipv4.tcp_available_congestion_control
net.ipv4.tcp_available_congestion_control = reno cubic bbr
[tr2]$ nstat -n; iperf3 -c 172.31.10.43 -t 15 -C bbr; nstat TcpRetransSegs
[  5]   0.00-15.04  sec  10.7 GBytes  6.09 Gbits/sec                  receiver
TcpRetransSegs                  13068
```

| 算法 | 吞吐 | 重传段数 |
|---|---|---|
| CUBIC | **105 Mbit/s** | 161 |
| BBR | **6.09 Gbit/s**（58 倍） | 13068 |

为什么差这么多：

- **CUBIC 是基于丢包的**：把丢包当成拥塞信号，每丢一次就把窗口砍掉 30%。1% 的随机丢包（不是真拥塞，比如无线信号差、跨洋链路误码）让窗口永远长不大。重传少（161 次），是因为它几乎不敢发。
- **BBR 是基于模型的**：持续测量瓶颈带宽和最小 RTT，按测出来的带宽发送，不把随机丢包当拥塞。所以吞吐高，重传也多（丢 1% 就要重传 1%）。

| 算法 | Pros | Cons | 适合 |
|---|---|---|---|
| CUBIC（默认） | 成熟，和其他流公平共享带宽 | 有随机丢包、长 RTT 时性能差 | 数据中心内部 |
| BBR | 高丢包、长距离链路吞吐高很多；排队延迟低 | BBRv1 和 CUBIC 混跑时会抢带宽（不公平）；浅缓冲交换机下重传多 | 面向互联网的服务器、视频、跨地域传输 |

```bash
# 启用 BBR（4.9 以上内核）
echo tcp_bbr > /etc/modules-load.d/bbr.conf
cat >> /etc/sysctl.d/90-network.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
```

BBR 推荐配合 `fq` 队列规则，用它做精确的发送节奏控制（pacing）。

> **放到广告系统里**
> - **什么时候遇到**：
>   - App 里的广告 SDK 通过移动网络拉取广告和素材（图片、视频），用户在地铁里、信号差，下载经常很慢，广告位来不及展示就被跳过了。
>   - 海外地域的日志跨洋传回国内，链路有少量丢包，传输速度只有带宽的零头。
> - **会看到什么**：服务端 `nstat TcpRetransSegs` 有重传，吞吐远低于带宽。和实验一样，1% 的丢包就足以让 CUBIC 一直不敢加速。
> - **怎么用这个结论**：面向互联网、移动端的广告和素材服务器，以及跨地域传输的机器，换成 BBR + `fq`。机房内部的服务之间保持默认的 CUBIC 就好。

---

## 5.7 MTU：巨帧 9001 vs 1500

AWS VPC 内部支持 9001 字节的巨帧，出 VPC（互联网、VPN、部分对等连接）是 1500。不用改网卡 MTU（改网卡 MTU 会让 ENA 重置），可以只对某个目的地址改路由 MTU：

```text
[tr2]$ tracepath -n 172.31.10.43
 1:  172.31.10.43                                          0.117ms reached
     Resume: pmtu 9001 hops 1 back 1

[tr2]$ iperf3 -c 172.31.10.43 -t 8                        # MTU 9001
[  5]   0.00-8.04   sec  8.88 GBytes  9.48 Gbits/sec                  receiver

[tr2]$ sudo ip route add 172.31.10.43/32 dev enp39s0 mtu 1500
[tr2]$ ip route get 172.31.10.43
172.31.10.43 dev enp39s0 src 172.31.12.156 uid 1000
    cache mtu 1500
[tr2]$ iperf3 -c 172.31.10.43 -t 8                        # MTU 1500
[  5]   0.00-8.04   sec  8.54 GBytes  9.12 Gbits/sec                  receiver
[tr2]$ mpstat 1 3 | tail -n 1
Average:     all    0.17    0.00    4.87    0.00    0.00   13.52    0.00    0.00    0.00   81.44

[tr2]$ sudo ip route del 172.31.10.43/32
```

单流吞吐只差 4%（9.48 vs 9.12），因为都接近单流上限。MTU 的真正影响在**包数和 CPU**：同样的数据，1500 MTU 要多 6 倍的包，每个包都要走一遍协议栈。下一节 GRO 实验会看到这个 CPU 代价。

| MTU | Pros | Cons |
|---|---|---|
| 9001 巨帧 | 包数少、CPU 省、吞吐高 | 路径上任何一跳不支持就要分片或丢包；PMTU 发现被防火墙挡住会导致连接"能建立但大包卡死" |
| 1500 | 到哪里都通 | 包多、CPU 开销大 |

> **放到广告系统里**
> - **什么时候遇到**：云上的竞价服务通过 VPN 或专线访问自建机房里的预算服务。小请求一切正常，但返回内容大一点的请求（比如批量拉取广告计划）会卡住直到超时。
> - **会看到什么**：VPC 内部 MTU 是 9001，出 VPC 的路径只有 1500。如果中间设备把"需要分片"的 ICMP 消息过滤掉了，大包就会被悄悄丢弃。连接能建立，小包能通，大包传不过去，这就是 PMTU 黑洞。
> - **怎么用这个结论**：出 VPC 的路径用 `tracepath` 确认 MTU。像实验里那样只对这些目的地址设置路由 MTU 1500，VPC 内部继续用巨帧。

---

## 5.8 GRO：接收端把多个小包合成一个大包

GRO（Generic Receive Offload）在驱动收包后、进入协议栈前，把同一条流的连续包合并成一个大包，后面的 TCP/IP 处理只做一次。

先在 9001 巨帧下试（包已经很大，合并的意义不大）：

```text
[ex1]$ (GRO on)  mpstat → %sys 18.59  %soft 19.79  %idle 60.24    吞吐 12.3 Gbits/sec
[ex1]$ (GRO off) mpstat → %sys 16.32  %soft 20.45  %idle 61.86    吞吐 12.3 Gbits/sec
```

几乎没有差别。改成 MTU 1500（包数多 6 倍）再试：

```text
[tr2]$ sudo ip route add 172.31.10.43/32 dev enp39s0 mtu 1500

[ex1]$ sudo ethtool -K enp39s0 gro on
[ex1]$ mpstat 1 4 | tail -n 1
Average:     all    0.63    0.00   15.30    0.00    0.00   22.12    0.00    0.00    0.00   61.95
[SUM]   0.00-10.04  sec  13.5 GBytes  11.5 Gbits/sec                  receiver

[ex1]$ sudo ethtool -K enp39s0 gro off
[ex1]$ mpstat 1 4 | tail -n 1
Average:     all    1.49    0.00   26.39    0.00    0.00   46.72    0.00    0.00    0.00   25.40
[SUM]   0.00-10.04  sec  13.5 GBytes  11.5 Gbits/sec                  receiver
```

| | 吞吐 | %soft（软中断） | %sys | %idle |
|---|---|---|---|---|
| MTU 1500 + GRO on | 11.5 Gbit/s | 22.1 | 15.3 | **62.0** |
| MTU 1500 + GRO off | 11.5 Gbit/s | **46.7** | 26.4 | **25.4** |

吞吐一样（被实例带宽限制），但**关掉 GRO 后，接收同样的数据要多花一倍多的 CPU**，空闲从 62% 降到 25%。如果 CPU 更少或者流量更大，吞吐就会掉下来。

| GRO | Pros | Cons |
|---|---|---|
| on（默认） | 大幅降低高吞吐接收的 CPU 开销 | 合并会让少量包多等一会儿；做抓包分析时看到的是合并后的"超大包" |
| off | 每个包立即单独上送 | CPU 开销大 |

**只在调试（tcpdump 看真实包）、或者路由/转发场景（GRO 后的大包要重新分段）时才考虑关**。低延迟场景关 GRO 的收益通常小于 busy poll。

> **放到广告系统里**
> - **什么时候遇到**：有人为了用 tcpdump 排查日志丢失，在 Kafka 机器上关掉了 GRO，排查完忘了打开。几天后有人发现这批机器的 CPU 莫名其妙涨了一截，流量高峰时开始跟不上。
> - **会看到什么**：和实验一样，吞吐没变，`%soft` 翻倍，空闲 CPU 少了一大半。
> - **怎么用这个结论**：GRO 保持默认开启。临时关掉做调试的，排查完马上恢复，最好写进排查清单。CPU 突然上涨时，用 `ethtool -k` 检查一下 offload 设置有没有被改过。

---

## 5.9 UDP 接收缓冲：太小就丢包

UDP 没有流量控制，发得比收得快，多出来的包就被内核丢掉。

```text
[ex1]$ sysctl net.core.rmem_default net.core.rmem_max
net.core.rmem_default = 212992
net.core.rmem_max = 16777216

### 3 Gbit/s，接收缓冲 128 KB
[tr2]$ iperf3 -c 172.31.10.43 -u -b 3G -l 8000 -t 8 -w 128K
[  5]   0.00-8.00   sec  2.79 GBytes  3.00 Gbits/sec  0.000 ms  0/374964 (0%)  sender
[  5]   0.00-8.04   sec  2.56 GBytes  2.73 Gbits/sec  0.002 ms  31673/374964 (8.4%)  receiver
[ex1]$ nstat UdpRcvbufErrors UdpInErrors
UdpInErrors                     31662
UdpRcvbufErrors                 31662

### 3 Gbit/s，接收缓冲 8 MB
[tr2]$ iperf3 -c 172.31.10.43 -u -b 3G -l 8000 -t 8 -w 8M
[  5]   0.00-8.04   sec  2.79 GBytes  2.98 Gbits/sec  0.004 ms  131/374962 (0.035%)  receiver
[ex1]$ nstat UdpRcvbufErrors UdpInErrors
（无增量）
```

| 接收缓冲 | 丢包率 | `UdpRcvbufErrors` |
|---|---|---|
| 128 KB | **8.4%** | 31662 |
| 8 MB | 0.035% | 0 |

- `UdpRcvbufErrors` 和 iperf3 报告的丢包数几乎完全一致——**丢包发生在本机 socket 缓冲区，不是网络上**。
- 剩下 0.035%（131 个）没有计入 RcvbufErrors，可能丢在更早的环节（网卡环满、`netdev_max_backlog`），可以用 `ethtool -S enp39s0` 和 `/proc/net/softnet_stat` 第二列查。
- 程序用 `setsockopt(SO_RCVBUF, 8MB)` 申请大缓冲，但**实际上限受 `net.core.rmem_max` 限制**，默认只有 212992。这就是行情接收程序、日志收集（syslog/statsd）常要求调大 `rmem_max` 的原因。

丢包排查顺序（从网卡往上）：

| 位置 | 看什么 | 调什么 |
|---|---|---|
| 网卡环 | `ethtool -S` 里 `rx_dropped`/`rx_no_buffer`；ENA 有 `bw_in_allowance_exceeded`、`pps_allowance_exceeded`（被 AWS 限速） | `ethtool -G rx 4096` |
| 软中断处理不过来 | `/proc/net/softnet_stat` 第 2 列（dropped）、第 3 列（time_squeeze） | `netdev_max_backlog`、`netdev_budget`、RPS |
| socket 缓冲区 | `nstat UdpRcvbufErrors` | `rmem_max` + 程序 `SO_RCVBUF` |
| 应用 | 读得太慢 | 多线程、`recvmmsg` 批量读、`SO_REUSEPORT` 多 socket |

> **放到广告系统里**
> - **什么时候遇到**：各服务用 UDP 往 statsd 这类指标收集服务发计数（每次竞价、每次曝光加 1）。大促当天监控显示的曝光数比计费系统统计的少了好几个百分点，对账对不上，大家怀疑计费出了错。
> - **会看到什么**：指标收集服务所在机器的 `UdpRcvbufErrors` 一直在涨。流量突增时它读不过来，包在本机的 socket 缓冲区就被丢了，网络上其实一个都没丢。
> - **怎么用这个结论**：用 UDP 收数据的服务，调大 `net.core.rmem_max`，并让程序设置足够大的 `SO_RCVBUF`；把 `UdpRcvbufErrors` 接进监控。另外要记住，和钱有关的数字不能依赖 UDP 指标，要以计费流水为准。

---

## 5.10 accept 队列溢出

TCP 三次握手完成后，连接放进监听 socket 的 **accept 队列**，等应用调用 `accept()` 取走。队列长度 = `min(listen(backlog), net.core.somaxconn)`。

服务端程序只 `listen()` 不 `accept()`，客户端快速发起 300 个连接：

```text
[ex1]$ cat /tmp/slow.py
import socket,sys,time
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
s.bind(('0.0.0.0',9000)); s.listen(int(sys.argv[1])); time.sleep(30)   # 只 listen，不 accept

[ex1]$ sysctl net.core.somaxconn net.ipv4.tcp_max_syn_backlog net.ipv4.tcp_syncookies net.ipv4.tcp_abort_on_overflow
net.core.somaxconn = 4096
net.ipv4.tcp_max_syn_backlog = 256
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_abort_on_overflow = 0

### backlog = 16
[ex1]$ ss -lnt sport = :9000
State  Recv-Q Send-Q Local Address:Port Peer Address:PortProcess
LISTEN 0      16           0.0.0.0:9000      0.0.0.0:*
[tr2]$ python3 -c "...300 次 connect，每次超时 1 秒..."
connect ok: 17 of 300; last error: ConnectionRefusedError(111, 'Connection refused') ; took 25.1s
[ex1]$ nstat TcpExtListenOverflows TcpExtListenDrops
TcpExtListenOverflows           26
TcpExtListenDrops               26

### backlog = 1024
[ex1]$ ss -lnt sport = :9000
LISTEN 0      1024         0.0.0.0:9000      0.0.0.0:*
[tr2]$ python3 -c "..."
connect ok: 300 of 300; last error: None ; took 0.1s
[ex1]$ ss -lnt sport = :9000
LISTEN 300    1024         0.0.0.0:9000      0.0.0.0:*
```

| backlog | 成功连接 | 耗时 | ListenOverflows |
|---|---|---|---|
| 16 | **17 / 300** | 25.1 s | 26 |
| 1024 | 300 / 300 | 0.1 s | 0 |

怎么读：

- **`ss -lnt` 对监听 socket 的含义特殊**：`Send-Q` = accept 队列上限，`Recv-Q` = 当前排队数。backlog 1024 那次 `Recv-Q 300` 就是 300 个连接在排队等 accept。
- backlog 16 时成功了 17 个（backlog + 1）。队列满了以后，服务端**直接丢弃**客户端握手的最后一个 ACK（`tcp_abort_on_overflow=0`），客户端以为连上了或在等 SYN-ACK 重传，表现为**连接超时**——每个都要等 1 秒，这就是 25 秒的来源。最后的 `Connection refused` 是服务端程序 30 秒后退出、端口关闭造成的。
- 在线上，这表现为"服务 CPU 不高，但客户端偶发连接超时 1 秒、3 秒（SYN 重传间隔）"。看到这种症状先查 `nstat TcpExtListenOverflows`。

| 设置 | 说明 |
|---|---|
| `listen(fd, backlog)` | 程序里的值。Nginx `listen 80 backlog=4096`，Redis `tcp-backlog 511` |
| `net.core.somaxconn` | 系统上限，5.4 内核起默认 4096（以前是 128，老教程说调大就是这个原因） |
| `net.ipv4.tcp_max_syn_backlog` | 半连接（SYN_RECV）队列 |
| `tcp_abort_on_overflow=1` | 队列满时回 RST，客户端立刻失败而不是超时。便于发现问题，但会把短暂突发变成错误 |

**根本解决办法是让应用 accept 得更快**（更多 worker、`SO_REUSEPORT` 多个监听 socket），调大队列只是给突发流量提供缓冲。

> **放到广告系统里**
> - **什么时候遇到**：大促零点、或者 App 刚推送完一条消息，几秒内大量用户同时打开 App，开屏广告的曝光监测请求瞬间涌进来，每个都是新连接。
> - **会看到什么**：监测服务 CPU 不高，应用日志里请求量反而比预期少；客户端在重试，延迟出现 1 秒、3 秒这样的台阶。`nstat TcpExtListenOverflows` 在涨。
> - **为什么严重**：监测请求丢了，这次曝光就没记上。很多广告按曝光计费，**没记上的曝光就是没收到的钱**，广告主和媒体两边的数据也会对不上。
> - **怎么用这个结论**：监测服务把 backlog 设大（比如 Nginx `listen ... backlog=4096`）来扛住突发，同时用 `SO_REUSEPORT` 和足够多的 worker 加快 accept；把 `ListenOverflows` 加进告警。

---

## 5.11 中断亲和与 RPS

ex1 有 2 个队列。默认 irqbalance 把两个队列的中断分到两个核上：

```text
[ex1]$ for i in $(awk -F: '/enp39s0-Tx-Rx/ {print $1}' /proc/interrupts); do ...; done
irq66 enp39s0-Tx-Rx-0 affinity=1
irq67 enp39s0-Tx-Rx-1 affinity=0

[tr2]$ iperf3 -c 172.31.10.43 -t 10 -P 4
[ex1]$ mpstat -P ALL 1 4 | grep Average
Average:     CPU    %usr   %nice    %sys %iowait    %irq   %soft  %steal  %guest  %gnice   %idle
Average:     all    0.63    0.00   13.17    0.00    0.00   14.18    0.00    0.00    0.00   72.02
Average:       0    1.01    0.00   18.64    0.00    0.00   18.89    0.00    0.00    0.00   61.46
Average:       1    0.25    0.00    7.75    0.00    0.00    9.50    0.00    0.00    0.00   82.50
[SUM]   0.00-10.04  sec  14.4 GBytes  12.4 Gbits/sec                  receiver
```

把两个队列的中断都压到 CPU0（模拟"所有网卡中断都在 CPU0"这个常见问题）：

```text
[ex1]$ sudo systemctl stop irqbalance       # 不停的话它会改回去
[ex1]$ for i in ...; do echo 0 | sudo tee /proc/irq/$i/smp_affinity_list; done
irq66 affinity=0
irq67 affinity=0
[ex1]$ mpstat -P ALL 1 4 | grep Average
Average:       0    0.00    0.00    1.75    0.00    0.00   28.57    0.00    0.00    0.00   69.67
Average:       1    1.02    0.00   22.51    0.00    0.00    0.00    0.00    0.00    0.00   71.82
[SUM]   0.00-10.04  sec  14.4 GBytes  12.4 Gbits/sec                  receiver
```

再打开 RPS（Receive Packet Steering），由软件把协议栈处理分给 CPU1（`rps_cpus` 是 CPU 位掩码，`2` = 二进制 10 = CPU1）：

```text
[ex1]$ for q in /sys/class/net/enp39s0/queues/rx-*; do echo 2 | sudo tee $q/rps_cpus; done
/sys/class/net/enp39s0/queues/rx-0 rps_cpus=2
/sys/class/net/enp39s0/queues/rx-1 rps_cpus=2
[ex1]$ mpstat -P ALL 1 4 | grep Average
Average:       0    0.76    0.00   24.05    0.00    0.00   19.75    0.00    0.00    0.00   55.44
Average:       1    0.00    0.00    1.55    0.00    0.00    8.01    0.00    0.00    0.00   90.44
```

| 配置 | CPU0 %soft | CPU1 %soft | 吞吐 |
|---|---|---|---|
| irqbalance 分散 | 18.9 | 9.5 | 12.4 Gbit/s |
| 中断全在 CPU0 | **28.6** | **0** | 12.4 Gbit/s |
| 中断在 CPU0 + RPS 到 CPU1 | 19.8 | 8.0 | 12.4 Gbit/s |

- 中断压到 CPU0 后，**所有收包软中断都在 CPU0**，CPU1 一点软中断都没有。这里吞吐没掉，是因为 2 个 vCPU、12.4 Gbit/s 的负载 CPU0 还扛得住；在 32 核、100G 网卡的机器上，单核软中断打满（`%soft` 接近 100%）就会成为瓶颈，表现为"总 CPU 很闲，但网络上不去、丢包"。
- RPS 把一部分工作挪到了 CPU1。但 RPS 是软件分发，要额外发 IPI，不如多队列硬件分发高效。**有多队列网卡时优先用多队列（RSS），RPS 用于队列数少于核数的情况**。

| 技术 | 做什么 | 配置 |
|---|---|---|
| RSS | 网卡硬件按流哈希分到多个队列 | `ethtool -L eth0 combined N` |
| IRQ 亲和 | 每个队列的中断在哪个核处理 | `/proc/irq/N/smp_affinity_list`，或 irqbalance |
| RPS | 软件把收包处理分到其他核 | `/sys/class/net/eth0/queues/rx-N/rps_cpus` |
| RFS | 把包送到"正在读这个 socket 的应用所在的核" | `net.core.rps_sock_flow_entries` + `rps_flow_cnt` |
| XPS | 发包时选哪个队列 | `/sys/class/net/eth0/queues/tx-N/xps_cpus` |

低延迟场景的典型做法正好相反：**把网卡中断固定到一个专门的核，应用线程绑在另一个隔离核上（或同一个核上做 busy poll）**，并停掉 irqbalance，避免它在运行中移动中断。

> **放到广告系统里**
> - **什么时候遇到**：曝光监测或 Kafka 换到了 32 核的大机器上，结果流量上不去，还偶尔丢包。整机 CPU 使用率只有 20%，看起来很闲。
> - **会看到什么**：`mpstat -P ALL` 显示一两个核的 `%soft` 接近 100%，其他核几乎没事干。可能是网卡队列数比核数少，或者 irqbalance 被关掉以后，所有中断都留在了 CPU0 上。
> - **怎么用这个结论**：看网络问题时一定要用 `mpstat -P ALL` 看每个核，不要只看总的 CPU。队列数能调大就用 `ethtool -L` 调到和核数匹配；调不了就打开 RPS，把协议栈处理分摊到其他核。

---

## 本章小结

| 目标 | 先看 | 主要手段 | 本章实测 |
|---|---|---|---|
| 降低延迟尾部 | sockperf p99 | 禁止 C-state、busy poll、绑核、隔离 | p99 281 → 23 µs |
| 跨地域吞吐 | `ss -tin` 的 rtt/cwnd | 调大 `tcp_rmem`/`tcp_wmem` 最大值 | 57.9 Mbit/s → 9.16 Gbit/s |
| 有丢包的链路 | `nstat TcpRetransSegs` | BBR + fq | 105 Mbit/s → 6.09 Gbit/s |
| 降低接收 CPU | `mpstat` %soft | GRO 开着、巨帧、RSS 多队列 | 关 GRO 后 CPU 多用一倍多 |
| UDP 不丢包 | `nstat UdpRcvbufErrors` | 调大 `rmem_max` + `SO_RCVBUF` | 8.4% → 0.035% |
| 连接超时 | `nstat ListenOverflows`、`ss -lnt` | 调大 backlog、加快 accept | 17/300 → 300/300 |
| 单核软中断打满 | `mpstat -P ALL` %soft | 多队列、IRQ 亲和、RPS | |
