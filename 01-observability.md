# 第 1 章：先观测，再调优

> 调优的第一条规矩：**没有测量就没有调优**。改参数之前，先用工具说清楚"慢在哪里"；改完以后，用同一个工具证明"确实变快了"。

本章所有输出来自 AWS EC2 `c7i.xlarge`（4 vCPU = 2 物理核 × 2 超线程，Xeon Platinum 8488C，7.6 GiB 内存，40 GB gp3 EBS，Ubuntu 22.04，内核 6.8.0-1069-aws）。
原始记录：[raw/01-observe.txt](raw/01-observe.txt)，脚本：[scripts/01-observe.sh](scripts/01-observe.sh)。

---

## 1.1 方法论：USE 和"四类等待"

Brendan Gregg 的 **USE 方法**：对每一种资源（CPU、内存、磁盘、网卡）问三个问题：

| 问题 | 含义 | CPU 上看什么 | 磁盘上看什么 |
|---|---|---|---|
| **U**tilization 使用率 | 忙的时间占比 | `mpstat` 的 %usr+%sys | `iostat` 的 %util |
| **S**aturation 饱和度 | 排队等待的量 | `vmstat` 的 `r` 列、PSI cpu | `iostat` 的 aqu-sz、PSI io |
| **E**rrors 错误 | 出错次数 | （少见） | dmesg 里的 I/O error |

一个关键认识：**使用率 100% 不一定是问题，饱和（排队）才是**。CPU 100% 但没有任务在排队，说明刚好用满；`r` 列远大于核数，说明有任务在等 CPU，延迟一定变差。

常用工具对照：

| 层次 | 工具 | 一句话 |
|---|---|---|
| 全局 | `uptime`、`vmstat 1`、`top` | 先看个大概 |
| CPU | `mpstat -P ALL 1`、`pidstat -u 1`、`perf top`、`perf sched` | 哪个核忙、哪个进程忙、在忙什么函数、谁在排队 |
| 内存 | `free -m`、`/proc/meminfo`、`vmstat` 的 si/so、PSI memory | 剩多少、在不在换页、有没有回收压力 |
| 磁盘 | `iostat -xz 1`、`fio`、PSI io | IOPS / 带宽 / 延迟 / 队列 |
| 网络 | `ss -s`、`ss -tin`、`nstat`、`sar -n DEV 1`、`ethtool -S` | 连接数、重传、丢包、带宽 |
| 追踪 | `perf`、`trace-cmd`(ftrace)、`strace`、bpftrace | 看到函数级、事件级细节 |

---

## 1.2 第一眼：uptime / lscpu / free

```text
$ uptime
 11:04:05 up 2 min,  0 users,  load average: 0.16, 0.09, 0.03

$ nproc; lscpu | egrep 'Model name|Socket|Core|Thread|NUMA|L1d|L2|L3'
4
Model name:                              Intel(R) Xeon(R) Platinum 8488C
Thread(s) per core:                      2
Core(s) per socket:                      2
Socket(s):                               1
L1d cache:                               96 KiB (2 instances)
L2 cache:                                4 MiB (2 instances)
L3 cache:                                105 MiB (1 instance)
NUMA node(s):                            1
NUMA node0 CPU(s):                       0-3

$ free -h
               total        used        free      shared  buff/cache   available
Mem:           7.6Gi       203Mi       6.2Gi       2.0Mi       1.2Gi       7.1Gi
Swap:             0B          0B          0B
```

怎么读：

- **load average** 三个数是 1/5/15 分钟平均的"正在运行 + 等待运行 + 不可中断睡眠（通常是等磁盘）"的任务数。要和逻辑 CPU 数（这里 4 个 vCPU）比较：长期大于 4 说明在排队。注意 Linux 的 load 包含 D 状态（等 I/O）的任务，所以 load 高不一定是 CPU 不够。
- **4 个 CPU 其实只有 2 个物理核**（`Thread(s) per core: 2`）。Linux 里说的"CPU"（`top`、`mpstat` 里的 CPU0、CPU1……）都是**逻辑 CPU**；AWS 的 1 vCPU = 1 个逻辑 CPU = 半个物理核（一个超线程）。本课程说"4 个 vCPU"就是这 4 个逻辑 CPU。超线程的两个逻辑核共享执行单元，后面第 2 章会测出它们互相拖慢 58%。
- `free` 里真正要看的是 **available**，不是 free。`buff/cache` 是页缓存，内核在需要时会回收，所以 available ≈ free + 可回收缓存。
- EC2 默认 **没有 swap**。

---

## 1.3 vmstat：一行看全局

### 空闲时

```text
$ vmstat 1 3
procs -----------memory---------- ---swap-- -----io---- -system-- ------cpu-----
 r  b   swpd   free   buff  cache   si   so    bi    bo   in   cs us sy id wa st
 0  0      0 6545776  35452 1177584    0    0   980  1797  212  344  3  2 93  2  0
 0  0      0 6545776  35452 1177608    0    0     0     0   66   55  0  0 100  0  0
 0  0      0 6545776  35452 1177608    0    0     0     0   25   53  0  0 100  0  0
```

> **注意第一行**：它是"开机以来的平均值"，不是当前值。看 vmstat 永远从第二行开始看。

### 6 个计算进程抢 4 个 vCPU（`stress-ng --cpu 6`）

```text
$ vmstat 1 3
 r  b   swpd   free   buff  cache   si   so    bi    bo   in   cs us sy id wa st
 6  0      0 6526120  35460 1179784    0    0   938  1720  225  333  5  2 92  2  0
 6  0      0 6526120  35460 1179784    0    0     0     0 4023  725 100  0  0  0  0
 6  0      0 6526120  35460 1179784    0    0     0     0 4060  822 100  0  0  0  0
```

- `r=6`：6 个任务可运行，但只有 4 个 vCPU → 2 个在排队。**这就是饱和**。
- `us=100`：全在用户态计算。
- `in≈4000`：每秒 4000 次中断，这是 4 个 vCPU × 每秒 1000 次时钟中断（内核 `CONFIG_HZ=1000`）。空闲时时钟中断会停掉（tickless），所以空闲时只有几十次。

### 上下文切换风暴（`stress-ng --pipe 4`，进程间通过管道来回传消息）

```text
$ vmstat 1 3
 r  b   swpd   free   buff  cache   si   so    bi    bo   in   cs us sy id wa st
 7  0      0 6502676  37868 1186800    0    0     0     0 4024 807659 26 74  0  0  0
 7  0      0 6504396  37868 1186808    0    0     0     0 4006 805916 26 74  0  0  0
```

- `cs≈80 万/秒`，`sy=74%`：大部分 CPU 花在内核里做切换和管道读写，真正的计算只有 26%。
- 这是"CPU 很忙但活儿没干多少"的典型样子。看到 `sy` 很高、`cs` 很高，就要怀疑锁竞争、过多线程、小消息频繁 syscall。

### 磁盘随机写（fio，4K，队列深度 32）

```text
$ vmstat 1 3
 r  b   swpd   free   buff  cache   si   so    bi    bo   in   cs us sy id wa st
 0  2      0 6507288  38656 1189536    0    0     0 12788 3976 12361  0  1 99  0  0
 0  0      0 6506560  38752 1189744    0    0     0 12148 3995 12442  0  2 98  1  0
```

- `bo≈12000`：每秒写出约 12 MB（单位 KB）。
- `b=2`：有任务处于不可中断睡眠（D 状态），通常在等磁盘。
- `wa` 很低：异步 I/O（libaio）不会让 CPU 处于 iowait。**wa 低不代表磁盘不忙**——要看 iostat。

| vmstat 列 | 含义 | 什么时候要警惕 |
|---|---|---|
| r | 可运行任务数 | 持续 > 核数 |
| b | D 状态任务数 | 持续 > 0（等 I/O 或内核锁） |
| si/so | 每秒换入/换出 KB | 持续非 0：内存不够 |
| in / cs | 中断 / 上下文切换每秒次数 | 和基线比，突然暴涨 |
| us/sy/id/wa/st | 用户/内核/空闲/等 I/O/被虚拟机偷走 | sy 高：syscall/锁；st 高：宿主机超卖 |

> `st`（steal）在 EC2 上要特别注意。T 系列突发型实例 CPU 积分用完、或宿主机超卖时 st 会升高，这时调什么都没用，只能换机型。c7i 是固定性能实例，这里 st 一直是 0。

---

## 1.4 mpstat / pidstat / top：哪个核忙、哪个进程忙

```text
$ mpstat -P ALL 1 1 | tail -n 6      # 满载时
Average:     CPU    %usr   %nice    %sys %iowait    %irq   %soft  %steal  %guest  %gnice   %idle
Average:     all  100.00    0.00    0.00    0.00    0.00    0.00    0.00    0.00    0.00    0.00
Average:       0  100.00    0.00    0.00    0.00    0.00    0.00    0.00    0.00    0.00    0.00
...

$ pidstat -u 1 1 | head -n 12
11:04:14      UID       PID    %usr %system  %guest   %wait    %CPU   CPU  Command
11:04:15     1000      3158   68.32    0.00    0.00   31.68   68.32     3  stress-ng
11:04:15     1000      3159   62.38    0.00    0.00   37.62   62.38     1  stress-ng
11:04:15     1000      3160   66.34    0.00    0.00   34.65   66.34     0  stress-ng
...
```

**`%wait` 是 pidstat 里最有用却最容易被忽略的一列**：进程"想运行但在排队"的时间比例。这里每个 stress-ng 有 30%+ 的时间在等 CPU——6 个进程分 4 个 vCPU，每个平均只能拿到 4/6 ≈ 67%。

- `mpstat -P ALL`：看是不是某一个核特别忙（比如所有网卡中断都压在 CPU0 上，第 5 章会演示）。
- `pidstat -u`：每个进程的 CPU，加 `-t` 看线程。
- `pidstat -w`：每个进程每秒的自愿（cswch）/非自愿（nvcswch）上下文切换：

```text
$ pidstat -w 1 1 | sort -k5 -n -r | head
Average:     1000      3181  30357.84  68315.69  stress-ng
```

自愿切换 = 进程自己睡下去（等 I/O、等锁、等管道）；**非自愿切换 = 时间片用完被抢走**。非自愿切换多，说明 CPU 不够用或线程太多。

---

## 1.5 PSI：内核直接告诉你"等了多久"

PSI（Pressure Stall Information，内核 4.20+）是比 load average 更精确的饱和度指标：

```text
$ cat /proc/pressure/cpu        # 6 个进程抢 4 核时
some avg10=19.63 avg60=4.13 avg300=0.98 total=4267477
full avg10=0.00 avg60=0.00 avg300=0.00 total=0

$ cat /proc/pressure/io         # fio 随机写之后
some avg10=0.03 avg60=0.71 avg300=0.82 total=4197354
full avg10=0.00 avg60=0.61 avg300=0.76 total=3934040
```

- `some avg10=19.63`：过去 10 秒里，有 19.63% 的时间"至少有一个任务因为等 CPU 而停着"。
- `full`：所有非空闲任务同时都在等（CPU 的 full 在系统级没有意义，所以是 0）。
- 每个 cgroup 目录下也有 `cpu.pressure / memory.pressure / io.pressure`，可以看某个服务的压力（第 3 章 MemoryHigh 实验会用到）。

**为什么用 PSI**：load average 混合了 CPU 和 I/O，也不区分"排队"和"正在运行"；PSI 直接给出百分比，systemd-oomd、Kubernetes 和 Android 的内存管理都用它做决策。

---

## 1.6 iostat：磁盘的真实状态

```text
$ iostat -xz 1 2 | tail -n 5     # fio 4K 随机写，iodepth=32
Device   r/s  rkB/s ... w/s      wkB/s     ... w_await wareq-sz ... aqu-sz  %util
nvme0n1  0.00 0.00  ... 3000.00  12000.00  ... 10.62   4.00     ... 31.87   93.90
```

- **w/s 正好 3000.00**：这是 gp3 卷的默认 IOPS 上限（3000 IOPS）。数字整齐到小数点，说明被限流了，不是磁盘"性能波动"。
- `aqu-sz=31.87`：平均队列长度 ≈ fio 的 iodepth 32，说明请求在排队。
- `w_await=10.62ms`：每个请求平均等 10.6ms。根据 Little 定律：延迟 = 队列长度 / 吞吐 = 32 / 3000 ≈ 10.7ms，和实测吻合。
- `%util=93.9`：对 NVMe/云盘，%util 只代表"有请求在处理的时间比例"，**不能代表饱和**——NVMe 可以并行处理很多请求。判断饱和要看 await 和 aqu-sz。

---

## 1.7 内存压力与 OOM

在 1.5G 限额的 cgroup 里申请 2G 内存：

```text
$ sudo systemd-run --quiet --wait --collect -p MemoryMax=1500M -p MemorySwapMax=0 \
    stress-ng --vm 1 --vm-bytes 2G --timeout 8 -q; echo done
done

$ sudo dmesg | grep -i -m3 'killed process\|oom-kill'
[  189.967445] stress-ng invoked oom-killer: gfp_mask=0xcc0(GFP_KERNEL), order=0, oom_score_adj=1000
[  189.967595] oom-kill:constraint=CONSTRAINT_MEMCG,...,oom_memcg=/system.slice/run-u41.service,...
[  189.967604] Memory cgroup out of memory: Killed process 3243 (stress-ng) total-vm:2244364kB, anon-rss:1528924kB, ...
```

- `constraint=CONSTRAINT_MEMCG`：是 cgroup 限额触发的 OOM，不是整机内存耗尽。整机 OOM 会写 `CONSTRAINT_NONE`。
- 杀进程很快，所以系统级 `/proc/pressure/memory` 几乎没变化（没有长时间回收）。如果有 swap，进程会先在回收中挣扎，PSI memory 会明显升高——第 3 章的 MemoryHigh 实验能看到。
- **排查"进程莫名其妙消失"时第一件事就是 `dmesg | grep -i oom`**。

---

## 1.8 perf：硬件计数器和热点函数

在虚拟机里能不能用 perf 硬件计数器，取决于虚拟化平台。c7i（Nitro）暴露了基本的 PMU 事件，但不是全部：

```text
$ sudo perf stat -e task-clock,context-switches,cpu-migrations,page-faults,cycles,instructions,branch-misses \
    -- stress-ng --cpu 1 --cpu-method matrixprod --timeout 3 -q

           3024.04 msec task-clock                       #    0.999 CPUs utilized
                12      context-switches                 #    3.968 /sec
                 0      cpu-migrations                   #    0.000 /sec
              1169      page-faults                      #  386.569 /sec
       10850582761      cycles                           #    3.588 GHz
       24774528233      instructions                     #    2.28  insn per cycle
            484172      branch-misses

$ sudo perf stat -e cycles,instructions,LLC-load-misses,dTLB-load-misses -- stress-ng --vm 1 ...
       10956667468      cycles
       38899669345      instructions                     #    3.55  insn per cycle
   <not supported>      LLC-load-misses
             57882      dTLB-load-misses
```

怎么读：

- **IPC（insn per cycle）**：每个时钟周期完成多少条指令。现代 x86 理论上限约 4~6。IPC < 1 通常说明在等内存（cache miss、TLB miss）；IPC > 2 说明计算密集、内存访问友好。
- `3.588 GHz`：实际运行频率。EC2 上看不到 cpufreq 调频接口（第 2 章），只能从这里看。
- `LLC-load-misses <not supported>`：这台虚拟机没暴露末级缓存事件。**在云上用 perf，先确认事件是否支持**。dTLB 事件可用，第 3 章用它测大页的效果。

热点函数采样：

```text
$ sudo perf record -F 999 -g -o /tmp/perf.data -- stress-ng --cpu 1 --cpu-method fft --timeout 3 -q
[ perf record: Captured and wrote 0.208 MB /tmp/perf.data (3009 samples) ]

$ sudo perf report -i /tmp/perf.data --stdio --no-children --sort comm,dso,symbol
    49.65%  stress-ng  libm.so.6             [.] sincosf32x
    17.68%  stress-ng  libm.so.6             [.] cexpf32x
     2.06%  stress-ng  libm.so.6             [.] __exp_finite@plt
     1.80%  stress-ng  stress-ng             [.] cexp@plt
```

- `-F 999`：每秒采样 999 次（用奇数避免和定时器同步造成偏差）。
- `-g`：记录调用栈，可以生成火焰图（`perf script | stackcollapse-perf.pl | flamegraph.pl`）。
- 结论：FFT 一半时间在算 sin/cos。真实项目里这一步告诉你"该优化哪个函数"。

`perf sched` 看调度延迟（谁在等 CPU、等了多久），6 个计算进程抢 4 个 vCPU 时：

```text
$ sudo perf sched record -o /tmp/sched.data -- sleep 3
$ sudo perf sched latency -i /tmp/sched.data --sort max | head
  Task                  |   Runtime ms  | Switches | Avg delay ms    | Max delay ms    |
  stress-ng:(6)         |  12015.701 ms |     2045 | avg:   2.941 ms | max:   6.069 ms |
  sleep:3815            |      1.342 ms |        2 | avg:   1.412 ms | max:   2.817 ms |
  kworker/u8:0-ev:11    |      0.542 ms |       22 | avg:   0.070 ms | max:   1.393 ms |
```

连只想跑 1ms 的 `sleep` 进程都要等 2.8ms 才能拿到 CPU。这就是"CPU 饱和导致延迟"的直接证据。

---

## 1.9 网络计数器：ss / nstat / sar

```text
$ ss -s
Total: 157
TCP:   5 (estab 1, closed 0, orphaned 0, timewait 0)

$ nstat -az | egrep 'TcpRetransSegs|TcpExtListenOverflows|TcpExtTCPTimeouts|UdpRcvbufErrors|UdpInErrors'
TcpRetransSegs                  0                  0.0
UdpInErrors                     0                  0.0
UdpRcvbufErrors                 0                  0.0
TcpExtListenOverflows           0                  0.0
TcpExtTCPTimeouts               0                  0.0
```

最值得记住的 5 个计数器（第 5 章逐个制造出来）：

| 计数器 | 含义 | 常见原因 |
|---|---|---|
| `TcpRetransSegs` | TCP 重传段数 | 丢包、拥塞 |
| `TcpExtListenOverflows` | accept 队列满被丢的连接 | 应用 accept 太慢、backlog 太小 |
| `UdpRcvbufErrors` | UDP 接收缓冲满被丢 | 应用读得慢、`rmem` 太小 |
| `TcpExtTCPTimeouts` | RTO 超时次数 | 严重丢包 |
| `UdpInErrors` | UDP 接收错误总数 | 包含上面的缓冲满 |

`nstat` 默认输出"上次调用以来的增量"，`nstat -n` 只重置不输出——做实验前 `nstat -n`，做完再 `nstat`，就是这段时间的增量。

---

## 1.10 关于 eBPF 工具（bcc / bpftrace）

eBPF 工具（`runqlat`、`biolatency`、`tcpretrans` ……）是 Linux 性能分析最强的工具，但**这台 Ubuntu 22.04 + 6.8 内核上，系统仓库里的版本都用不了**：

```text
$ sudo runqlat-bpfcc -m 5 1
/virtual/main.c:54:15: error: no member named 'state' in 'struct task_struct'; did you mean 'stats'?
Exception: Failed to compile BPF module <text>

$ sudo biolatency-bpfcc -m 3 1
cannot attach kprobe, Invalid argument
Exception: Failed to attach BPF program b'trace_req_done' to kprobe b'blk_account_io_done'

$ sudo timeout -s INT 4 bpftrace /usr/sbin/runqlat.bt
ERROR: Could not resolve symbol: /proc/self/exe:BEGIN_trigger
```

原因：

- bcc 0.18（22.04 自带）按旧内核结构体写的。内核 5.14 把 `task_struct.state` 改名为 `__state`；`blk_account_io_done` 在新内核里被内联，kprobe 挂不上。
- bpftrace 0.14 的 Ubuntu 包被 strip 了符号，`BEGIN` 块找不到触发点（Ubuntu 上的已知打包问题）。

**教训**：HWE 内核（6.8）配老用户态工具很常见。解决办法是升级到 Ubuntu 24.04，或者使用上游发布的新版 bpftrace / bcc（libbpf-tools）。本课程改用内核自带、版本永远匹配的 **perf** 和 **ftrace（trace-cmd）**，它们能完成同样的分析：

| eBPF 工具 | 本课替代 |
|---|---|
| runqlat | `perf sched latency`（本章 1.8） |
| biolatency | `fio` 延迟分位数、`iostat` await（第 4 章） |
| syscount | `perf trace -s`、`perf stat -e 'syscalls:*'`（第 6 章） |
| funcgraph | `trace-cmd -p function_graph`（第 6 章） |
| offcputime | `perf record -e sched:sched_switch -g`（第 6 章） |

---

## 本章小结

| 想知道 | 用 | 关键列 |
|---|---|---|
| 系统整体是不是在排队 | `vmstat 1`、`/proc/pressure/*` | r、b、PSI some |
| 哪个核/进程忙 | `mpstat -P ALL 1`、`pidstat -u 1` | %usr %sys %soft、%wait |
| 切换是否过多 | `vmstat` cs、`pidstat -w` | nvcswch |
| 磁盘是不是到顶了 | `iostat -xz 1` | r/s w/s、await、aqu-sz |
| CPU 在干什么 | `perf top`、`perf record -g` | 热点函数、IPC |
| 谁在等 CPU | `perf sched latency` | Max delay |
| 网络有没有丢 | `nstat`、`ss -tin` | Retrans、Overflows、RcvbufErrors |
| 进程为什么没了 | `dmesg \| grep -i oom` | constraint、Killed process |
