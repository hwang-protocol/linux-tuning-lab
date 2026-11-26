# 第 2 章：CPU 调优——C-state、调度策略、绑核、超线程、cgroup

> 本章回答一个问题：**一个线程从"该运行了"到"真的在运行"，中间会被什么耽误？**
> 答案有五个：CPU 在深度睡眠要先醒来（C-state）、核被别人占着（调度）、核被兄弟超线程分走（SMT）、时间片配额用完（cgroup）、内核自己的中断和定时器。本章逐个测出来。

环境：c7i.xlarge，4 vCPU。拓扑如下，后面会反复用到：

```text
$ lscpu -e
CPU NODE SOCKET CORE L1d:L1i:L2:L3 ONLINE
  0    0      0    0 0:0:0:0          yes
  1    0      0    1 1:1:1:0          yes
  2    0      0    0 0:0:0:0          yes
  3    0      0    1 1:1:1:0          yes

$ cat /sys/devices/system/cpu/cpu{0,1}/topology/thread_siblings_list
0,2
1,3
```

**物理核 0 = 逻辑 CPU 0 和 2；物理核 1 = 逻辑 CPU 1 和 3**。不同机器的编号规则不同（有的是 0/1 一对），**绑核前一定先查 `thread_siblings_list`**。

原始记录：[raw/02a-cpu.txt](raw/02a-cpu.txt)、[raw/02b-cpu-fix.txt](raw/02b-cpu-fix.txt)、[raw/02c-sched.txt](raw/02c-sched.txt)。

测量工具 **cyclictest**（rt-tests 包）：让一个线程每隔固定时间（`-i` 微秒）睡下去再醒来，测"预定醒来时刻"到"真正运行"的差值。这正是"唤醒延迟"——交易系统收到行情、音频系统处理缓冲区、控制系统响应传感器，本质上都是这个延迟。

```text
cyclictest -m -q -i 200 -D 10 -t1 -a3 -p90
  -m      mlockall，锁住内存避免缺页
  -q      只在结束时打印汇总
  -i 200  每 200 微秒醒一次
  -D 10   跑 10 秒
  -t1     1 个测量线程
  -a3     绑到 CPU 3
  -p90    SCHED_FIFO 优先级 90；不写 -p 并加 --policy=other 才是普通调度
输出：Min / Act(最后一次) / Avg / Max，单位微秒
```

---

## 2.1 频率调节（cpufreq）——云上看不到

```text
$ ls /sys/devices/system/cpu/cpu0/cpufreq
ls: cannot access '/sys/devices/system/cpu/cpu0/cpufreq': No such file or directory
$ grep MHz /proc/cpuinfo
cpu MHz		: 3641.182
cpu MHz		: 3693.076
cpu MHz		: 3695.719
cpu MHz		: 2400.000
```

物理机上最常见的第一步调优是把 governor 设成 `performance`：

```bash
cpupower frequency-set -g performance      # 或
echo performance | tee /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor
```

| | 说明 |
|---|---|
| 为什么 | `powersave`/`schedutil` 在负载来时才升频，升频需要时间（几十微秒到毫秒），突发请求的前几个会很慢 |
| Pros | 频率始终最高，延迟稳定 |
| Cons | 功耗和发热上升；在功耗墙下可能反而少了 Turbo 余量 |
| 云上 | EC2 的频率由 Nitro 管理，客户机没有 cpufreq 接口，`perf stat` 显示 c7i 实际跑在 ~3.6 GHz。只有 metal 实例和少数大机型能控制 P-state/C-state |

---

## 2.2 C-state：CPU 睡得越深，醒得越慢

这台机器能看到 C-state（c7i 允许客户机控制 C-state，很多云实例不行）：

```text
$ cat /sys/devices/system/cpu/cpuidle/current_driver
intel_idle
$ for s in /sys/devices/system/cpu/cpu3/cpuidle/state*; do ... done
state0 POLL  latency=0us usage=616
state1 C1    latency=1us usage=829
state2 C1E   latency=2us usage=49907
state3 C6    latency=190us usage=103655
```

- `POLL`：不睡，空转。
- `C1/C1E`：停时钟，1~2 微秒就能醒。
- `C6`：关掉核的电源、刷掉 L1/L2 缓存，**退出延迟 190 微秒**。

### 实验：每 5ms 醒一次（给 CPU 足够时间进入 C6）

```text
### 允许深睡（--laptop：cyclictest 不去锁 /dev/cpu_dma_latency）
$ sudo cyclictest -m -q -i 5000 -D 20 -t1 -a3 -p90 --laptop
T: 0 ( 3997) P:90 I:5000 C:   4000 Min:      5 Act:   13 Avg:   29 Max:     184
C6_entries=9246

### 禁止深睡（cyclictest 默认往 /dev/cpu_dma_latency 写 0）
$ sudo cyclictest -m -q -i 5000 -D 20 -t1 -a3 -p90
T: 0 ( 4004) P:90 I:5000 C:   4000 Min:      3 Act:    4 Avg:    3 Max:       7
C6_entries=6

### 只关 C6（sysfs disable）
$ echo 1 | sudo tee /sys/devices/system/cpu/cpu3/cpuidle/state3/disable
$ sudo cyclictest -m -q -i 5000 -D 20 -t1 -a3 -p90 --laptop
T: 0 ( 4013) P:90 I:5000 C:   4000 Min:      3 Act:    4 Avg:    5 Max:      10
```

| 配置 | Avg | Max | 进入 C6 次数 |
|---|---|---|---|
| 允许所有 C-state | 29 µs | **184 µs** | 9246 |
| `/dev/cpu_dma_latency = 0` | 3 µs | 7 µs | 6 |
| 只禁用 C6 | 5 µs | 10 µs | — |

**同一台机器，什么都不改，只是不让 CPU 深睡，最大延迟从 184µs 降到 7µs，相差 26 倍。** 184µs 和 C6 标称退出延迟 190µs 基本一致。

> 第一次实验用的是 200µs 间隔，三种配置测出来没区别（Max 15/103/16）。原因是间隔太短，空闲时间不够长，`menu`/`teo` 调度器根本不会选 C6。**低负载、请求稀疏的系统反而最容易受 C-state 影响**——这就是"压测时很快，半夜一个请求反而慢"的原因之一。

### 四种关 C-state 的方法

| 方法 | 命令 | 范围 | 何时生效 |
|---|---|---|---|
| PM QoS（推荐） | 程序打开 `/dev/cpu_dma_latency` 写入 0 并**保持打开** | 全局，进程退出即恢复 | 立刻 |
| sysfs 单核单状态 | `echo 1 > /sys/devices/system/cpu/cpuN/cpuidle/stateX/disable` | 单个核 | 立刻 |
| 内核参数 | `intel_idle.max_cstate=1 processor.max_cstate=1` 或 `idle=poll` | 全局 | 重启 |
| tuned | `latency-performance` 等预设里的 `force_latency` | 全局 | 立刻（第 8 章） |

| | 说明 |
|---|---|
| Pros | 消除几十到几百微秒的唤醒延迟；对稀疏请求效果最明显 |
| Cons | 功耗上升；**同一物理 CPU 上 Turbo 余量下降**（其他核不睡，整颗芯片功耗预算被占用，单核最高睿频可能降低）；`idle=poll` 会让核一直 100% 空转，还会拖慢超线程兄弟 |
| 适合 | 低延迟交易、实时音视频、工业控制 |
| 不适合 | 吞吐型批处理、按电费计费的大集群 |

---

## 2.3 调度策略：SCHED_OTHER vs SCHED_FIFO

### 意外发现：普通线程的定时器有 50µs "松弛"

```text
$ cat /proc/self/timerslack_ns
50000
$ sudo chrt -f 10 cat /proc/self/timerslack_ns
0
```

普通线程（SCHED_OTHER）默认 `timerslack = 50µs`：内核允许把它的定时器推迟最多 50µs，好把多个定时器合并成一次唤醒、省电。实时线程的 slack 是 0。所以**空闲机器上**也能测出差别：

```text
### 空闲 + SCHED_OTHER
$ sudo cyclictest -m -q -i 200 -D 15 -t1 -a3 --policy=other
T: 0 ( 4275) P: 0 I:200 C:  75000 Min:     18 Act:   53 Avg:   46 Max:     175

### 空闲 + SCHED_FIFO 90
$ sudo cyclictest -m -q -i 200 -D 15 -t1 -a3 -p90
T: 0 ( 4280) P:90 I:200 C:  75000 Min:      3 Act:    4 Avg:    3 Max:       8
```

普通线程平均 46µs ≈ 50µs slack。可以用 `prctl(PR_SET_TIMERSLACK, 1)` 把它改成 1ns，不需要实时权限。

> 小坑：cyclictest 写 `-p0` 并不会变成普通调度，它会打印 `defaulting realtime priority to 2` 然后用 FIFO 2。要测普通调度必须**不写 -p**，只写 `--policy=other`。第一次实验就踩了这个坑（见 raw/02b）。

### 机器满载时（stress-ng --cpu 8，8 个计算进程抢 4 个 vCPU）

```text
### 满载 + SCHED_OTHER
$ sudo cyclictest -m -q -i 200 -D 15 -t1 -a3 --policy=other
T: 0 ( 4295) P: 0 I:200 C:  71790 Min:      4 Act:   55 Avg:   63 Max:    4952

### 满载 + SCHED_FIFO 90
$ sudo cyclictest -m -q -i 200 -D 15 -t1 -a3 -p90
T: 0 ( 4300) P:90 I:200 C:  75000 Min:      3 Act:    4 Avg:    4 Max:      37

### 噪声绑在 CPU 0/2，SCHED_OTHER 独占 CPU 3
$ taskset -c 0,2 stress-ng --cpu 8 ... &
$ sudo cyclictest -m -q -i 200 -D 15 -t1 -a3 --policy=other
T: 0 ( 4317) P: 0 I:200 C:  74995 Min:     16 Act:   54 Avg:   53 Max:     647
```

| 场景 | Avg | Max | 样本数（应为 75000） |
|---|---|---|---|
| 空闲，普通调度 | 46 µs | 175 µs | 75000 |
| 空闲，FIFO 90 | 3 µs | 8 µs | 75000 |
| **满载，普通调度** | 63 µs | **4952 µs** | **71790（少了 4%）** |
| 满载，FIFO 90 | 4 µs | 37 µs | 75000 |
| 满载，噪声隔开，普通调度 | 53 µs | 647 µs | 74995 |

解读：

- 满载时普通线程最大延迟接近 **5 毫秒**，还有 4% 的周期根本没来得及跑（C 只有 71790）。CFS（6.6 以后是 EEVDF）调度器追求公平，新唤醒的线程要和 2 个计算进程分时间片。
- **SCHED_FIFO 只要一就绪就抢占所有普通线程**，所以满载下最大延迟也只有 37µs。
- 把噪声挪走（绑核）后普通线程最大 647µs，比混在一起好很多，但还不如 FIFO——因为还有 timer slack，以及内核线程、中断仍会来这个核。

调度策略对照：

| 策略 | 命令 | 行为 | 适合 |
|---|---|---|---|
| SCHED_OTHER | 默认；`nice -n` 调权重 | 公平分时 | 绝大多数程序 |
| SCHED_BATCH | `chrt -b 0 cmd` | 不抢占，适合后台批量计算 | 编译、离线任务 |
| SCHED_IDLE | `chrt -i 0 cmd` | 只在 CPU 空闲时运行 | 极低优先级 |
| SCHED_FIFO | `chrt -f 50 cmd` | 就绪即运行，直到主动让出或被更高优先级抢占 | 低延迟关键线程 |
| SCHED_RR | `chrt -r 50 cmd` | 同 FIFO，但同优先级之间轮转 | 多个同级实时线程 |
| SCHED_DEADLINE | `chrt -d --sched-runtime ...` | 按截止时间调度 | 周期性实时任务 |

| SCHED_FIFO | 说明 |
|---|---|
| Pros | 延迟极低且稳定，不受普通负载影响 |
| Cons | **忙等的 FIFO 线程会饿死同核的所有普通线程**，包括 ksoftirqd、kworker（可能导致网络、磁盘卡住）；需要 root 或 `CAP_SYS_NICE` / `LimitRTPRIO` |
| 保险丝 | `kernel.sched_rt_runtime_us`（见 2.6） |

---

## 2.4 超线程（SMT）：兄弟线程互相拖慢

同一个计算任务（矩阵乘）绑在 CPU 3，分别在旁边放干扰：

```text
$ stress-ng --cpu 1 --cpu-method matrixprod --metrics-brief -t 6 --taskset 3
stress-ng: info:  [3706] cpu   2813  6.00  6.00  0.00  468.75  468.83

### 兄弟线程 CPU 1 也在算
stress-ng: info:  [3713] cpu   1189  6.00  6.00  0.00  198.04  198.17

### 另一个物理核 CPU 0 在算
stress-ng: info:  [3720] cpu   2812  6.00  6.00  0.00  468.59  468.67
```

| 干扰位置 | bogo ops/s | 相对独占 |
|---|---|---|
| 无 | 468.8 | 100% |
| **同一物理核的兄弟（CPU 1）** | 198.2 | **42%** |
| 另一个物理核（CPU 0） | 468.7 | 100% |

两个超线程共享执行单元、L1、L2。矩阵乘这种把浮点单元用满的任务，被兄弟抢走了 58%。另一个物理核上的负载**完全没影响**。

这也解释了云上计价：**AWS 的 1 vCPU = 半个物理核**。c7i.xlarge 的"4 核"只有 2 个物理核的算力。

| 做法 | 命令 | Pros | Cons |
|---|---|---|---|
| 关闭 SMT | `echo off > /sys/devices/system/cpu/smt/control` 或内核参数 `nosmt` | 每个线程独占物理核，延迟稳定；也能缓解 L1TF/MDS 类侧信道 | 逻辑核数减半，总吞吐下降（吞吐型负载通常因 SMT 多得 10~30%） |
| 隔离整个物理核 | 把兄弟线程一起放进 isolcpus（第 7 章） | 不关 SMT 也能保护关键线程 | 浪费一个逻辑核 |
| 只用一个兄弟 | 关键线程绑 CPU 3，CPU 1 上不放任何东西 | 灵活 | 需要严格管理所有进程的亲和性 |

---

## 2.5 nice：普通调度下的权重

两个死循环绑在同一个核上，一个 nice 0，一个 nice 19：

```text
$ ps -o pid,ni,psr,pcpu,comm -C stress-ng --sort=-pcpu | head -n 5
    PID  NI PSR %CPU COMMAND
   3726   0   1 98.5 stress-ng
   3727  19   1  1.0 stress-ng

$ pidstat -u -C stress-ng 2 1 | grep Average
Average:     1000      3726   98.51    0.00    0.00    1.49   98.51     -  stress-ng
Average:     1000      3727    1.49    0.00    0.00  101.99    1.49     -  stress-ng
```

CFS 用权重表：nice 0 的权重是 1024，nice 19 的权重是 15，比例约 98.5% : 1.5%，和实测完全一致。每差 1 级 nice，CPU 份额差约 10%。

| | 说明 |
|---|---|
| Pros | 简单、不需要特权（调高 nice）、不会饿死任何人 |
| Cons | 只影响"分多少"，**不影响"等多久"**——nice -20 的线程被唤醒时仍可能要等别人跑完一个时间片；不能解决延迟问题 |
| 适合 | 把备份、压缩、日志归档调成 nice 19 |

---

## 2.6 实时调度的保险丝：sched_rt_runtime_us

```text
$ sysctl kernel.sched_rt_period_us kernel.sched_rt_runtime_us
kernel.sched_rt_period_us = 1000000
kernel.sched_rt_runtime_us = 950000

$ sudo taskset -c 1 chrt -f 50 stress-ng --cpu 1 -t 8 -q &
$ ps -eo pid,cls,rtprio,psr,comm | grep -E 'CLS|stress-ng'
    PID CLS RTPRIO PSR COMMAND
   3738  FF     50   1 stress-ng
$ pidstat -u -C stress-ng 3 1 | grep Average
Average:        0      3738   95.00    0.00    0.00    5.33   95.00     -  stress-ng
```

一个 FIFO 死循环只拿到了 **95.00%**：每 1 秒里，实时任务最多跑 0.95 秒，剩下 0.05 秒强制留给普通任务。这是防止写错的实时程序把系统锁死的保险。

| 设置 | 效果 | 风险 |
|---|---|---|
| 默认 950000 | 实时任务最多 95% | 忙等的实时线程每秒会被强制暂停 50ms——**对低延迟程序这是 50ms 的毛刺** |
| `-1` | 不限制 | 忙等的 FIFO 线程会永远霸占核，同核的 ksoftirqd/kworker 饿死，可能导致系统挂起 |

低延迟系统的通常做法：关掉限制（`-1`），**同时**用 isolcpus 把忙等线程放在一个没有其他任务的隔离核上（第 7 章）。两者必须一起用。

---

## 2.7 cgroup v2：CPUQuota 和 AllowedCPUs

```text
$ sudo systemd-run --unit=lt-quota -p CPUQuota=50% -p AllowedCPUs=2 stress-ng --cpu 1 -t 10 -q
$ systemctl show lt-quota -p CPUQuotaPerSecUSec -p AllowedCPUs
CPUQuotaPerSecUSec=500ms
AllowedCPUs=2
$ cat /sys/fs/cgroup/system.slice/lt-quota.service/cpu.max /sys/fs/cgroup/system.slice/lt-quota.service/cpuset.cpus
50000 100000
2
$ pidstat -u -C stress-ng 3 1 | grep Average
Average:        0      3749   50.00    0.00    0.00   50.00   50.00     -  stress-ng
$ cat /sys/fs/cgroup/system.slice/lt-quota.service/cpu.stat
usage_usec 3550424
nr_periods 70
nr_throttled 70
throttled_usec 3453039
```

- `cpu.max = 50000 100000`：每 100ms 周期最多用 50ms。
- `nr_throttled 70 / nr_periods 70`：**每一个周期都被限流了**。被限流时，进程要等到下一个 100ms 周期开始才能再跑。
- 这就是 Kubernetes `resources.limits.cpu` 的实现。

| | 说明 |
|---|---|
| Pros | 精确控制资源份额，防止一个服务吃光整机 |
| Cons | **限流会造成延迟毛刺**：一个请求处理到一半配额用完，要等下一个周期（最长 100ms）。容器里的 Java/Go 程序会因为 GC 线程多而频繁触发限流，表现为 p99 延迟高但平均 CPU 使用率很低 |
| 排查 | 看 `cpu.stat` 的 `nr_throttled`、`throttled_usec`。在增长就说明被限流了 |
| 缓解 | 用 `cpu.weight`（相对权重，不硬限）代替 `cpu.max`；或者调大周期（`cpu.max = 200000 200000`）；或者开启 `cpu.max.burst` |

---

## 2.8 上下文切换的代价：同核 vs 跨核

`perf bench sched pipe`：两个进程通过管道互相发消息，每次都要唤醒对方：

```text
$ perf bench sched pipe -l 200000                  # 不绑核
       6.731795 usecs/op
         148548 ops/sec
$ taskset -c 1 perf bench sched pipe -l 200000     # 两个进程绑同一个核
       2.620070 usecs/op
         381669 ops/sec
$ perf bench sched pipe -l 200000 -T               # 线程而不是进程
       6.421175 usecs/op
         155734 ops/sec
```

**反直觉：两个进程挤在同一个核上反而快 2.6 倍。** 跨核唤醒需要发 IPI（核间中断），目标核如果在睡眠还要先醒来，数据还要在两个核的缓存之间搬运。同核时只是一次普通的上下文切换，数据都在 L1/L2 里。

这说明：**绑核不等于"一个线程一个核"**。生产者-消费者频繁交互的两个线程，有时放在一起（或放在超线程兄弟上，共享 L2）比分开更快；如果两边都要忙等，才必须分开。

---

## 2.9 时钟中断（LOC）

```text
### 空闲 5 秒
LOC: 156573 170650 154696 535842 Local timer interrupts
LOC: 156614 170701 154747 535908 Local timer interrupts
     → 每个核 5 秒约 35~66 次

### CPU 3 上跑一个死循环，5 秒
LOC: 156645 170727 154751 536915 Local timer interrupts
LOC: 156695 170767 154786 541928 Local timer interrupts
     → CPU 3 5 秒 5013 次 ≈ 每秒 1000 次
```

- 内核是 `CONFIG_HZ=1000` + `NO_HZ_IDLE`：**空闲时**停掉时钟中断，**忙时**每毫秒打断一次，用来做调度记账、检查时间片。
- 每次时钟中断要花几微秒，还会污染缓存。对忙等的低延迟线程，这就是每毫秒一次的抖动。
- 解决办法是 `nohz_full`（第 7 章）：核上只有一个任务时，连忙时的时钟中断也停掉。

---

## 2.10 本章参数速查

| 调优项 | 命令 / 位置 | 什么时候用 | 主要代价 |
|---|---|---|---|
| 禁止 C-state | `/dev/cpu_dma_latency`、`cpuidle/stateN/disable`、`intel_idle.max_cstate=` | 稀疏请求、要求低尾延迟 | 功耗、Turbo 余量 |
| 频率 governor | `cpupower frequency-set -g performance` | 物理机低延迟 | 功耗（云上不可用） |
| 实时调度 | `chrt -f 50`、systemd `CPUSchedulingPolicy=fifo` | 关键线程 | 可能饿死同核其他线程 |
| RT 限流 | `kernel.sched_rt_runtime_us` | 配合隔离核使用 `-1` | 系统可能被锁死 |
| timer slack | `prctl(PR_SET_TIMERSLACK, 1)` | 普通线程也要精确定时 | 略增功耗 |
| 绑核 | `taskset -c`、`numactl --physcpubind`、`sched_setaffinity` | 避免迁移、保持缓存热 | 失去负载均衡 |
| 关 SMT | `smt/control=off`、`nosmt` | 延迟比吞吐重要 | 逻辑核减半 |
| nice | `nice -n 19`、`renice` | 降低后台任务份额 | 不能改善延迟 |
| cgroup 配额 | `CPUQuota=`、`cpu.max` | 多租户隔离 | 限流毛刺 |
| cgroup 绑核 | `AllowedCPUs=`、`cpuset.cpus` | 给服务划分核 | 需要规划 |

**持久化**：

- sysctl → `/etc/sysctl.d/90-xxx.conf`
- sysfs（C-state、SMT）→ systemd oneshot 服务或 tuned
- 进程调度 / 绑核 → 写进 systemd unit（第 6 章有完整例子）
- 内核参数 → `/etc/default/grub.d/*.cfg` + `update-grub`（第 7 章）
