# 第 7 章：内核启动参数——CPU 隔离（isolcpus / nohz_full / rcu_nocbs）与漏洞缓解开关

> 有些调优只能在开机时决定：哪些 CPU 不归调度器管、哪些 CPU 不要时钟中断、要不要为了性能关掉安全补丁。这一章改启动参数、重启、验证，再改回去。

环境：c7i.xlarge。拓扑见第 2 章：**物理核 0 = CPU 0、2；物理核 1 = CPU 1、3**。本章把整个物理核 1（CPU 1 和 3）隔离出来，CPU 0、2 作为"杂务核"（housekeeping）。
原始记录：[raw/06b-fd-root+07a.txt](raw/06b-fd-root+07a.txt)（写入参数）、[raw/07b-isolated.txt](raw/07b-isolated.txt)、[raw/07b2-isolated-cyclictest.txt](raw/07b2-isolated-cyclictest.txt)、[raw/07c-mitigations.txt](raw/07c-mitigations.txt)。

> 装工具时 `linux-tools-aws` 顺带把内核升级到了 6.8.0-1070，所以本章重启后内核是 1070（前几章是 1069）。

---

## 7.1 怎么改启动参数（Ubuntu）

```text
$ cat /proc/cmdline
BOOT_IMAGE=/boot/vmlinuz-6.8.0-1069-aws root=PARTUUID=... ro console=tty1 console=ttyS0 nvme_core.io_timeout=4294967295 panic=-1

$ ls /etc/default/grub.d/
40-force-partuuid.cfg
50-cloudimg-settings.cfg
init-select.cfg
$ cat /etc/default/grub.d/50-cloudimg-settings.cfg | grep CMDLINE
GRUB_CMDLINE_LINUX_DEFAULT="console=tty1 console=ttyS0 nvme_core.io_timeout=4294967295"
```

**云镜像的坑**：Ubuntu 云镜像的启动参数不在 `/etc/default/grub`，而在 `/etc/default/grub.d/50-cloudimg-settings.cfg`，后者会覆盖前者。直接改 `/etc/default/grub` 不生效。正确做法是新建一个编号更大的文件，**在原值后面追加**：

```text
$ echo 'GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT isolcpus=managed_irq,domain,1,3 nohz_full=1,3 rcu_nocbs=1,3 irqaffinity=0,2"' \
    | sudo tee /etc/default/grub.d/99-lt-tuning.cfg

$ sudo update-grub
...
done

$ grep -m1 'linux.*vmlinuz' /boot/grub/grub.cfg
	  linux	/boot/vmlinuz-6.8.0-1070-aws root=... ro  console=tty1 console=ttyS0 nvme_core.io_timeout=4294967295 isolcpus=managed_irq,domain,1,3 nohz_full=1,3 rcu_nocbs=1,3 irqaffinity=0,2

$ sudo systemctl reboot
```

**重启前一定先检查 grub.cfg 里的结果**。参数写错可能导致无法启动；在云上没有控制台的话（EC2 有串口控制台，但默认要额外开启），只能把磁盘挂到别的机器上修。要撤销，删掉这个文件、`update-grub`、重启。

| 参数 | 作用 |
|---|---|
| `isolcpus=managed_irq,domain,1,3` | CPU 1、3 不参与调度器的负载均衡（`domain`），并尽量不放托管中断（`managed_irq`）。普通进程默认不会被放上去 |
| `nohz_full=1,3` | 这些核上只有一个可运行任务时，停掉周期性时钟中断（adaptive-tick） |
| `rcu_nocbs=1,3` | RCU 回调不在这些核上执行，交给 `rcuo` 内核线程在杂务核上做 |
| `irqaffinity=0,2` | 所有中断默认只发到 CPU 0、2 |

---

## 7.2 重启后验证

```text
$ cat /proc/cmdline
BOOT_IMAGE=/boot/vmlinuz-6.8.0-1070-aws root=... ro console=tty1 console=ttyS0 nvme_core.io_timeout=4294967295 isolcpus=managed_irq,domain,1,3 nohz_full=1,3 rcu_nocbs=1,3 irqaffinity=0,2 panic=-1

$ cat /sys/devices/system/cpu/isolated /sys/devices/system/cpu/nohz_full
1,3
1,3

$ for c in 0 1 2 3; do printf 'cpu%s threads=%s\n' $c $(ps -eLo psr | awk -v c=$c '$1==c' | wc -l); done
cpu0 threads=102
cpu1 threads=6
cpu2 threads=94
cpu3 threads=6
```

隔离核上只剩 6 个线程，都是每个 CPU 必须有的内核线程（`ksoftirqd/N`、`migration/N`、`cpuhp/N`、`kworker/N` 等），其他 190 多个线程都在 0、2 上。

```text
$ ps -eo pid,psr,comm | grep -E 'rcuo|rcu_'
     17   0 rcuog/0
     18   0 rcuos/0
     28   0 rcuos/1          ← CPU 1 的 RCU 回调线程跑在 CPU 0 上

$ for i in $(awk -F: '/PCI-MSIX/ {print $1}' /proc/interrupts); do echo irq$i affinity=... effective=...; done
irq24 affinity=0,2 effective=2
irq25 affinity=0,2 effective=0
...
irq65 affinity=1,3 effective=3        ← 例外
irq66 affinity=0,2 effective=2
...
$ grep ' 65:' /proc/interrupts
 65:          0          0          0          0  PCI-MSIX-0000:00:04.0   2-edge      nvme0q2
```

几乎所有中断都只在 0、2 上。例外是 `nvme0q2`：NVMe 驱动为每个 CPU 分配一个队列（托管中断），属于 CPU 1/3 的队列中断仍然指向它们。`managed_irq` 只是"尽量"：**只有在隔离核上的进程自己发起 I/O 时，这个中断才会触发**（计数一直是 0）。所以隔离核上的低延迟线程不要做磁盘 I/O。

### 坑：普通启动的进程连隔离核都"看不见"

```text
$ sudo cyclictest -m -q -i 200 -D 3 -t1 -a3 -p90
WARN: Couldn't setaffinity in main thread: Invalid argument
FATAL: No allowable cpus to run on

$ taskset -cp $$; grep Cpus_allowed_list /proc/1/status
pid 1311's current affinity list: 0,2
Cpus_allowed_list:	0,2
```

`isolcpus` 让 init（PID 1）的 CPU 亲和变成 0,2，所有子进程继承。cyclictest 先检查"我被允许用哪些核"，发现 3 不在里面就退出了。**要把程序放到隔离核上，必须显式指定**：`taskset -c 3 程序`、systemd 的 `CPUAffinity=3`、或程序里调用 `sched_setaffinity`。

---

## 7.3 效果一：不绑核的负载不会碰隔离核

```text
$ stress-ng --cpu 8 --timeout 30 -q &        # 8 个计算进程，不指定 CPU
$ mpstat -P ALL 1 2 | grep Average
Average:     CPU    %usr   ...   %idle
Average:     all   50.00   ...   50.00
Average:       0  100.00   ...    0.00
Average:       1    0.00   ...  100.00
Average:       2  100.00   ...    0.00
Average:       3    0.00   ...  100.00
```

8 个进程全挤在 0、2 上，1、3 完全空闲。

## 7.4 效果二：满载时隔离核上的延迟

```text
### 满载（8 个计算进程在 0/2 上），隔离核 3 上的普通线程
$ sudo taskset -c 3 cyclictest -m -q -i 200 -D 15 -t1 -a3 --policy=other
T: 0 ( 1327) P: 0 I:200 C:  75000 Min:      5 Act:   53 Avg:   53 Max:      63

### 同上，FIFO 90
$ sudo taskset -c 3 cyclictest -m -q -i 200 -D 15 -t1 -a3 -p90
T: 0 ( 1332) P:90 I:200 C:  75000 Min:      3 Act:    4 Avg:    3 Max:      25

### 对照：非隔离核 2（和计算进程挤在一起）上的 FIFO 90
$ sudo cyclictest -m -q -i 200 -D 15 -t1 -a2 -p90
T: 0 ( 1337) P:90 I:200 C:  75000 Min:      4 Act:    5 Avg:    4 Max:      29
```

和第 2 章（未隔离）对比，满载条件下普通调度的线程：

| 配置 | Avg | Max |
|---|---|---|
| 不隔离，和噪声混在一起（第 2 章） | 63 µs | **4952 µs** |
| 不隔离，噪声用 taskset 绑到 0/2（第 2 章） | 53 µs | 647 µs |
| **isolcpus + nohz_full + rcu_nocbs** | 53 µs | **63 µs** |

普通线程的最大延迟从 4952µs 降到 63µs，而且最大值和平均值几乎一样（53 → 63），**抖动基本消失**。平均 53µs 仍是第 2 章说过的 50µs timer slack，和隔离无关。

FIFO 线程在隔离核和非隔离核上都很好（25 vs 29µs），因为实时调度本来就能抢占普通任务。**隔离的价值主要在于：让不能或不想用实时调度的线程也有稳定的延迟，并且去掉内核自己的干扰**（下一节）。

> **放到广告系统里**
> - **什么时候遇到**：大多数广告系统用不到启动参数级别的 CPU 隔离。竞价的预算以毫秒计，第 2 章的做法（在线机器留余量、把杂活用 cgroup 分到别的 CPU）已经能把毫秒级的毛刺压下去。少数可能用到的情况，是自己用 DPDK 一类技术做的高性能网关，比如在最前面接收海量曝光监测请求的那一层。
> - **会看到什么**：如果真用了，效果就是上面这张表，满载下最大延迟从几毫秒降到几十微秒。
> - **怎么用这个结论**：要理解这张表，但不要因为"效果惊人"就把它用到竞价服务上。隔离出来的核其他程序都用不了，在一个按 QPS 算成本的业务里，这是很贵的代价。先确认毛刺真的来自同一个核上的其他任务和内核干扰，再考虑它。

## 7.5 效果三：nohz_full 让时钟中断消失

```text
### CPU 3 上只有一个计算任务，5 秒
LOC: 50102 571 38849 573 Local timer interrupts
LOC: 55106 571 38918 573 Local timer interrupts
       CPU0: +5004    CPU3: +0

### CPU 3 上有两个计算任务，5 秒
LOC: 60134 571 39009 2579 Local timer interrupts
LOC: 65137 571 39072 7581 Local timer interrupts
       CPU0: +5003    CPU3: +5002
```

| CPU 3 上的情况 | 5 秒内时钟中断 |
|---|---|
| 未启用 nohz_full，1 个忙任务（第 2 章） | 5013 |
| **nohz_full，1 个忙任务** | **0** |
| nohz_full，2 个忙任务 | 5002 |

只有一个任务时，调度器不需要做时间片轮转，nohz_full 就把时钟中断完全停了。一旦有第二个任务，就必须靠时钟中断来切换，中断又回来了。所以 **nohz_full 只对"一个核一个忙等线程"的设计有用**。

> 注意 CPU 0 在 5 秒里有 5004 次中断：nohz_full 要求至少有一个杂务核保持时钟中断，负责全局计时。

## 7.6 坑：隔离核之间没有负载均衡

```text
### 两个计算进程，允许在隔离核 1、3 上运行
$ taskset -c 1,3 stress-ng --cpu 2 -t 10 -q &
$ ps -o pid,psr,pcpu,comm -C stress-ng
    PID PSR %CPU COMMAND
   1116   1 49.6 stress-ng
   1117   1 49.6 stress-ng
$ mpstat -P 1,3 1 2 | grep Average
Average:       1  100.00 ...    0.00
Average:       3    0.00 ...  100.00

### 对照：普通核 0、2
$ taskset -c 0,2 stress-ng --cpu 2 -t 10 -q &
$ ps -o pid,psr,pcpu,comm -C stress-ng
   1124   2  100 stress-ng
   1125   0  100 stress-ng
```

允许两个进程在 1、3 上运行，结果**两个都挤在 CPU 1 上各拿 50%，CPU 3 完全空闲**。因为 `isolcpus=domain` 把隔离核移出了调度域，调度器不会在它们之间搬任务。在普通核上，两个进程自动分开，各 100%。

**结论：隔离核上的每个线程都必须精确地绑到一个核上**（`taskset -c 3`，而不是 `taskset -c 1,3`）。线程池、Go 运行时、JVM 这类自己创建很多线程的程序，放进隔离核集合会出问题。

> 新内核更推荐用 cgroup v2 的 cpuset 分区（`cpuset.cpus.partition = isolated`）代替 isolcpus，可以运行时调整，不用重启。

> **放到广告系统里**
> - **什么时候遇到**：有人看了上面的效果，把机器的一半 CPU 隔离出来，再用 `taskset -c 隔离核列表` 启动 Go 写的竞价服务，期望延迟大幅下降。
> - **会看到什么**：结果比原来更差。就像实验里那样，隔离核之间没有负载均衡，Go 运行时的几十个线程挤在第一个隔离核上，其他隔离核空着。如果启动时没有显式指定 CPU，进程还会因为"看不见"隔离核而根本用不上它们（7.2 的坑）。
> - **怎么用这个结论**：isolcpus 只适合"一个核一个线程、每个线程单独绑核"的程序。Go、Java 这类自己管理很多线程的服务，要划分 CPU 就用 cgroup cpuset（systemd 的 `AllowedCPUs=`），它保留了负载均衡。

## 7.7 CPU 隔离方案对比

| 方案 | 需要重启 | 隔离程度 | Pros | Cons |
|---|---|---|---|---|
| `taskset` / `CPUAffinity=` 把其他进程挪走 | 否 | 低：新进程、内核线程、中断仍会来 | 简单 | 要管住每一个进程 |
| cgroup cpuset（systemd `AllowedCPUs=`） | 否 | 中：按服务划分 | 可动态调整 | 内核线程、中断不受控 |
| `isolcpus` | 是 | 高：调度器不放任务 | 干净 | 隔离核间无负载均衡；不能运行时改 |
| + `nohz_full` | 是 | 去掉时钟中断 | 忙等线程零中断 | 进出内核的开销略增；需要一个杂务核；只对单任务核有效 |
| + `rcu_nocbs` | 是 | 去掉 RCU 回调 | | 杂务核负担增加 |
| + `irqaffinity` / 手动设中断亲和 | 是 / 否 | 去掉设备中断 | | 杂务核要处理所有中断 |
| tuned `cpu-partitioning` 预设 | 是 | 自动配置以上全部 | 省事 | 要理解它做了什么 |

**代价总结**：隔离出来的核，平时其他进程用不了。4 核机器隔离 2 核，等于通用算力少了一半。这只对"少数几个线程的延迟比整体吞吐重要得多"的系统才值得（交易、工控、电信 5G 基带、音频）。

---

## 7.8 mitigations=off：为了性能关掉 CPU 漏洞缓解

2018 年 Meltdown / Spectre 之后，内核加了很多缓解措施（页表隔离 KPTI、retpoline、IBRS 等），主要代价是**每次系统调用、上下文切换都变慢**。`mitigations=off` 一次关掉全部。

### 开着时（默认）

```text
$ grep -r . /sys/devices/system/cpu/vulnerabilities/ | sed 's#.*/##'
meltdown:Not affected
mds:Not affected
l1tf:Not affected
retbleed:Not affected
spec_store_bypass:Mitigation: Speculative Store Bypass disabled via prctl
spectre_v1: ...swapgs barriers and __user pointer sanitization
spectre_v2: ... Automatic IBRS; IBPB: conditional; PBRSB-eIBRS: SW sequence; BHI: BHI_DIS_S
...（其余都是 Not affected）

$ perf bench syscall basic
       0.101609 usecs/op
$ taskset -c 0 perf bench sched pipe -l 300000
       2.678293 usecs/op
$ dd if=/dev/zero of=/dev/null bs=64 count=3000000
192000000 bytes (192 MB, 183 MiB) copied, 0.887636 s, 216 MB/s
```

### 加上 mitigations=off 重启后

```text
$ grep -r . /sys/devices/system/cpu/vulnerabilities/ | grep -v 'Not affected'
spectre_v2:Vulnerable; IBPB: disabled; STIBP: disabled; PBRSB-eIBRS: Vulnerable; BHI: Vulnerable
spec_store_bypass:Vulnerable
spectre_v1:Vulnerable: __user pointer sanitization and usercopy barriers only; no swapgs barriers

$ perf bench syscall basic
       0.099526 usecs/op
$ taskset -c 0 perf bench sched pipe -l 300000
       2.562793 usecs/op
$ dd if=/dev/zero of=/dev/null bs=64 count=3000000
192000000 bytes (192 MB, 183 MiB) copied, 0.868082 s, 221 MB/s
```

| 测试 | 开缓解 | 关缓解 | 提升 |
|---|---|---|---|
| 系统调用（getppid） | 0.1016 µs | 0.0995 µs | 2.1% |
| 管道上下文切换 | 2.678 µs | 2.563 µs | 4.3% |
| dd 64 字节小块 | 216 MB/s | 221 MB/s | 2.3% |

> 顺带一个观察：第 2 章没有任何启动参数时，同一个系统调用测试是 0.0913µs；本章加了 nohz_full 等隔离参数后是 0.1016µs（慢约 11%）。nohz_full 需要在每次进出内核时做额外的上下文跟踪，这就是 7.7 表里说的"进出内核的开销略增"。两次测试之间内核小版本也不同（1069 / 1070），所以这个数字仅供参考。

**只快了 2~4%**。原因看第一段输出：这颗 Sapphire Rapids CPU 对 Meltdown、MDS、L1TF、Retbleed 全部 `Not affected`，硬件已经修好了，内核根本没开最贵的缓解（KPTI）。剩下的 Spectre v2 用的是硬件自带的 eIBRS，本身就很便宜。

在 2018~2019 年的 CPU（Skylake、Cascade Lake）上，KPTI 会让系统调用密集的负载慢 10~30%，那时 `mitigations=off` 的收益要大得多。**所以这个参数值不值得开，取决于 CPU 代际——先看 `/sys/devices/system/cpu/vulnerabilities/`**。

| | 说明 |
|---|---|
| Pros | 系统调用、上下文切换、虚拟化变快；在老 CPU 上效果明显 |
| Cons | **重新暴露侧信道漏洞**：同一台机器上的其他进程/虚拟机可能读到你的内存（密钥、密码） |
| 可以考虑 | 专用的单租户物理机、只运行自己可信代码、不对外提供多租户服务（如交易专用机） |
| 不要用 | 多租户、公有云宿主机、运行不可信代码（浏览器、用户上传的脚本）、合规要求的系统 |
| 折中 | 只关某一个：`nopti`、`spectre_v2=off`、`nosmt` 等，按需选择 |

> **放到广告系统里**
> - **什么时候遇到**：曝光监测网关的请求非常密集，系统调用、上下文切换都多。有人提议把 `mitigations=off` 加到所有机器上，"能白拿性能"。
> - **会看到什么**：在云上的新一代 CPU 上，收益只有实验里的 2~4%。在自建机房、几年前采购的老 CPU 上，收益可能有 10% 以上。
> - **怎么用这个结论**：先看 `/sys/devices/system/cpu/vulnerabilities/`，新 CPU 上基本不值得做。另外，广告系统处理的是用户数据和广告主的账户，监测网关还直接面对互联网，安全和合规的要求通常比这几个百分点重要。云上的多租户环境更不应该关。

---

## 7.9 恢复

```text
$ sudo rm /etc/default/grub.d/99-lt-tuning.cfg && sudo update-grub && sudo systemctl reboot
$ cat /proc/cmdline
BOOT_IMAGE=/boot/vmlinuz-6.8.0-1070-aws root=... ro console=tty1 console=ttyS0 nvme_core.io_timeout=4294967295 panic=-1
$ cat /sys/devices/system/cpu/isolated
（空）
```

## 其他常用启动参数

| 参数 | 作用 | 代价 |
|---|---|---|
| `intel_idle.max_cstate=1 processor.max_cstate=1` | 限制 C-state（第 2 章） | 功耗 |
| `idle=poll` | CPU 空闲时空转，不进入任何 C-state | 功耗最大、拖慢超线程兄弟 |
| `nosmt` | 关闭超线程（第 2 章） | 逻辑核减半 |
| `transparent_hugepage=never` | 开机就关 THP（第 3 章） | 失去大页收益 |
| `hugepagesz=1G hugepages=8` | 开机预留 1GB 大页（运行时很难凑出连续 1GB） | 内存被占 |
| `skew_tick=1` | 错开各核的时钟中断，减少锁竞争（tuned network-latency 会加） | 几乎没有 |
| `tsc=reliable` / `clocksource=tsc` | 固定时钟源，避免切到慢的 HPET | 某些硬件上 TSC 不可靠 |
| `audit=0` | 关闭审计子系统 | 失去审计日志 |
| `nowatchdog nmi_watchdog=0` | 关闭软/硬锁死检测（会周期性打断 CPU） | 系统锁死时不会自动报告 |
| `numa_balancing=disable` | 关闭自动 NUMA 迁移 | 需要手动绑定 NUMA |
