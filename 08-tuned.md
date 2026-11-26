# 第 8 章：tuned——预设调优方案到底改了什么

> tuned 是 Red Hat 开发的调优守护进程，把前面几章的很多调优打包成"预设"（profile），一条命令切换。它很方便，但**不能盲用**：要知道每个预设改了什么、在你的内核上是否真的生效。

环境：c7i.xlarge（tr2）+ c7i.large（ex1）。
原始记录：[raw/08-tuned.txt](raw/08-tuned.txt)、[raw/08b-tuned-diff.txt](raw/08b-tuned-diff.txt)；脚本：[scripts/08-tuned-local.sh](scripts/08-tuned-local.sh)、[scripts/08b-tuned-diff.sh](scripts/08b-tuned-diff.sh)。

---

## 8.1 装上就生效了

```text
$ sudo apt-get install -y tuned
$ systemctl is-active tuned
active
$ sudo tuned-adm active
Current active profile: virtual-guest
```

**在 Ubuntu 上装 tuned，它会立刻启动并应用推荐的预设**（虚拟机上是 `virtual-guest`）。这会改掉你的基线——本课程第 1 章之前就先把它关掉了（`systemctl disable --now tuned`）。做性能对比实验时一定要知道机器上有没有 tuned 在运行。

## 8.2 有哪些预设

```text
$ tuned-adm list
- accelerator-performance     - Throughput performance based tuning with disabled higher latency STOP states
- balanced                    - General non-specialized tuned profile
- cpu-partitioning            - Optimize for CPU partitioning
- hpc-compute                 - Optimize for HPC compute workloads
- latency-performance         - Optimize for deterministic performance at the cost of increased power consumption
- network-latency             - Optimize for deterministic performance at the cost of increased power consumption, focused on low latency network performance
- network-throughput          - Optimize for streaming network throughput, generally only necessary on older CPUs or 40G+ networks
- postgresql                  - Optimize for PostgreSQL server
- powersave                   - Optimize for low power consumption
- realtime                    - Optimize for realtime workloads
- throughput-performance      - Broadly applicable tuning that provides excellent performance across a variety of common server workloads
- virtual-guest               - ...
...（共 30 多个）

$ tuned-adm recommend
virtual-guest
```

预设之间可以继承（`include=`），比如 `network-latency` 继承 `latency-performance`。

## 8.3 预设的配置文件

```text
$ cat /usr/lib/tuned/latency-performance/tuned.conf
[main]
summary=Optimize for deterministic performance at the cost of increased power consumption
[cpu]
force_latency=cstate.id_no_zero:1|3
governor=performance
energy_perf_bias=performance
min_perf_pct=100
[sysctl]
kernel.sched_min_granularity_ns=3000000
kernel.sched_wakeup_granularity_ns=4000000
vm.dirty_ratio=10
vm.dirty_background_ratio=3
vm.swappiness=10
kernel.sched_migration_cost_ns=5000000

$ cat /usr/lib/tuned/network-latency/tuned.conf
[main]
include=latency-performance
[vm]
transparent_hugepages=never
[sysctl]
net.core.busy_read=50
net.core.busy_poll=50
net.ipv4.tcp_fastopen=3
kernel.numa_balancing=0
[bootloader]
cmdline_network_latency=skew_tick=1

$ cat /usr/lib/tuned/throughput-performance/tuned.conf
[cpu]
governor=performance
energy_perf_bias=performance
min_perf_pct=100
[disk]
readahead=>4096
[sysctl]
kernel.sched_min_granularity_ns = 10000000
kernel.sched_wakeup_granularity_ns = 15000000
vm.dirty_ratio = 40
vm.dirty_background_ratio = 10
vm.swappiness=10
...
```

每一项都对应前面的章节：

| 配置项 | 含义 | 见 |
|---|---|---|
| `force_latency=cstate.id_no_zero:1\|3` | 通过 `/dev/cpu_dma_latency` 限制 C-state，只允许到 C1 | 第 2 章 2.2 |
| `governor=performance` | CPU 调频策略 | 第 2 章 2.1 |
| `vm.dirty_ratio` / `dirty_background_ratio` | 脏页阈值 | 第 3 章 3.3 |
| `vm.swappiness=10` | 减少换出 | 第 3 章 3.4 |
| `transparent_hugepages=never` | 关 THP | 第 3 章 3.1 |
| `busy_read` / `busy_poll` | 网络忙轮询 | 第 5 章 5.3 |
| `kernel.numa_balancing=0` | 关自动 NUMA 迁移 | 第 3 章 3.7 |
| `readahead=>4096` | 预读至少 4096 KB | 第 4 章 4.4 |
| `skew_tick=1` | 启动参数，错开各核时钟中断 | 第 7 章 |

## 8.4 实测：每个预设在这台机器上真正改了什么

方法：关掉 tuned 时把 `sysctl -a`、THP、预读设置存一份，切换到每个预设后再存一份，做 diff：

```text
### throughput-performance
  vm.dirty_ratio = 40
  vm.swappiness = 10

### latency-performance
  vm.dirty_background_ratio = 3
  vm.dirty_ratio = 10
  vm.swappiness = 10
  （另外：5 秒内 CPU 3 进入 C6 的次数从 1381 变成 0）

### network-latency
  net.core.busy_poll = 50
  net.core.busy_read = 50
  net.ipv4.tcp_fastopen = 3
  thp.enabled = always madvise [never]
  vm.dirty_background_ratio = 3
  vm.dirty_ratio = 10
  vm.min_free_kbytes = 11218
  vm.swappiness = 10

### tuned-adm off 之后
$ diff /tmp/base.txt /tmp/after.txt && echo 'identical to baseline'
identical to baseline
```

和配置文件对照，**很多项没有生效**：

| 配置项 | 结果 | 原因 |
|---|---|---|
| `kernel.sched_min_granularity_ns` 等 4 个调度参数 | **没有生效** | 内核 5.13 起这些参数从 sysctl 挪到了 debugfs；6.6 起调度器换成 EEVDF，这些参数整个被删掉了。tuned 写不进去，也不报错 |
| `governor=performance` | 没有生效 | EC2 没有 cpufreq 接口（第 2 章） |
| `readahead=>4096` | 没有生效（预读仍是 128） | `[disk]` 插件没有匹配上 EBS 的 NVMe 设备 |
| `kernel.numa_balancing=0` | 没有出现在 diff | 单 NUMA 节点的机器上没有这个参数 |
| `force_latency` | **生效** | C6 进入次数从 1381 降到 0 |
| `vm.*`、`net.*`、THP | **生效** | |
| `vm.min_free_kbytes = 11218` | 意外的变化 | 不是 tuned 直接改的：开启 THP 时内核会自动调高 min_free_kbytes（为了更容易凑出 2MB 连续内存），关掉 THP 后回落到正常值 |

**教训**：tuned 的预设是为 RHEL 写的，很多是多年前的老参数。在新内核和云主机上，相当一部分配置会静默失效。用 `tuned-adm verify` 也不一定能发现（这里 verify 只输出了"详见日志"）。**判断有没有生效，最可靠的方法就是像这样做前后 diff**。

另一个好消息：`tuned-adm off` 之后所有值都恢复到了基线，tuned 会记住原值并回滚。

> **放到广告系统里**
> - **什么时候遇到**：团队给所有日志机器统一启用了 `throughput-performance`，因为配置文件里写了把预读调到 4MB 以上，大家认为每天凌晨扫描日志出报表会变快。几周后发现报表的耗时一点没变。
> - **会看到什么**：做一次前后 diff 就会发现，预读还是 128KB。`[disk]` 插件没有匹配上 EBS 的 NVMe 设备，tuned 也没有报错。
> - **怎么用这个结论**：启用任何预设以后，都像这一节一样做前后 diff，确认你在意的那几项真的变了。不要因为配置文件里写了，就以为已经生效。

## 8.5 实测：network-latency 对网络延迟的效果

两台机器同时切换预设，用 sockperf 测 15 秒：

```text
### 两端都关闭 tuned
[tr2]$ tuned-adm active; sockperf ping-pong -i 172.31.10.43 -p 11111 -t 15 -m 64
No current active profile.
====> avg-latency=77.819 (std-dev=90.017)
---> <MAX> observation =  471.111
---> percentile 99.900 =  353.502
---> percentile 99.000 =  312.905
---> percentile 50.000 =   25.752

### 两端都是 network-latency
[ex1]$ tuned-adm active
Current active profile: network-latency
[tr2]$ tuned-adm active; sockperf ping-pong -i 172.31.10.43 -p 11111 -t 15 -m 64
Current active profile: network-latency
====> avg-latency=17.385 (std-dev=7.313)
---> <MAX> observation = 4354.271
---> percentile 99.900 =   24.631
---> percentile 99.000 =   20.704
---> percentile 50.000 =   17.197
```

| | p50 | p99 | p99.9 | 平均 |
|---|---|---|---|---|
| 关闭 tuned | 25.8 | 312.9 | 353.5 | 77.8 |
| network-latency | **17.2** | **20.7** | **24.6** | **17.4** |

一条命令，p99 从 313µs 降到 21µs（15 倍），和第 5 章手动"禁止 C-state + busy poll"的结果（p99 22.7µs）基本一样——**因为它做的正是这两件事**。

偶发的最大值（4354µs）仍然存在，这需要第 7 章的 CPU 隔离来解决（tuned 的 `cpu-partitioning` 预设可以配置）。

## 8.6 怎么用 tuned

```bash
tuned-adm list                      # 列出预设
tuned-adm recommend                 # 推荐的预设
tuned-adm profile network-latency   # 切换
tuned-adm active                    # 当前预设
tuned-adm off                       # 关闭并回滚
```

自定义预设（推荐做法：继承一个现成的，再改需要的项）：

```ini
# /etc/tuned/my-trading/tuned.conf
[main]
summary=My low latency profile
include=network-latency

[sysctl]
net.core.rmem_max=16777216
kernel.sched_rt_runtime_us=-1

[vm]
transparent_hugepages=madvise

[disk]
devices=nvme0n1
readahead=128

[bootloader]
cmdline_my=isolcpus=managed_irq,domain,1,3 nohz_full=1,3 rcu_nocbs=1,3
```

```bash
sudo tuned-adm profile my-trading
```

| tuned | 说明 |
|---|---|
| Pros | 一条命令应用一整套调优；切换和回滚都容易；预设之间可继承；可以统一管理 sysctl、sysfs、启动参数、中断亲和 |
| Cons | 预设针对 RHEL，部分参数在新内核/云上静默失效；守护进程常驻（动态调优模式下还会周期性监控）；和手工 sysctl 配置可能互相覆盖，难排查"这个值是谁改的" |
| 适合 | 想要标准化配置的团队；RHEL / Rocky 系（默认装好） |
| 建议 | 用之前看配置文件、用之后做 diff；生产环境用自定义预设，不要直接用内置预设 |

> **放到广告系统里**
> - **什么时候遇到**：竞价服务要调用的特征服务、模型服务对内部 RPC 延迟很敏感，有人直接在这批机器上执行了 `tuned-adm profile network-latency`。网络 p99 确实像 8.5 节那样大幅下降，但模型服务的打分反而慢了，CPU 用量也上去了。
> - **会看到什么**：`network-latency` 顺手把 THP 设成了 `never`，模型服务在第 3 章靠大页拿到的收益没了。`busy_poll` 又让每个等包的线程都在空转，线程多的服务 CPU 涨得很明显。
> - **怎么用这个结论**：按服务角色写自定义预设，继承一个现成预设，再改掉不合适的项：
>   - 模型、特征服务：继承 `network-latency`，THP 改回 `madvise`，`busy_poll` 视 CPU 余量决定开不开。
>   - 日志、Kafka 机器：继承 `throughput-performance`，再把脏页改成按字节限制（第 3 章 3.3）。
>   - 离线训练机器：保持默认。

## 8.7 还原

```text
[tr2]$ sudo tuned-adm off; sudo systemctl disable --now tuned
inactive
always [madvise] never
net.core.busy_read = 0
```

两台机器都已关闭 tuned，THP 恢复为 madvise，busy_read 恢复为 0。
