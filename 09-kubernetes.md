# 第 9 章：Kubernetes 调优——每个 YAML 字段落到内核里是什么

> K8s 没有发明新的调优手段。`requests`、`limits`、QoS、CPU Manager、驱逐，背后全是前 8 章讲过的 cgroup、调度器、OOM、sysctl。**搞清楚每个字段最后变成了哪个内核设置，就知道它为什么会出问题、该怎么调。** 本章在一个真实的单节点集群上逐个验证。

环境：c7i.xlarge（4 vCPU = 2 物理核 × 2 超线程，7.6 GiB），Ubuntu 22.04，内核 6.8.0-1070-aws。
K8s **v1.37.3**（kubeadm 安装，单节点），containerd 2.2.1，runc 1.3.4，网络插件 flannel，kube-proxy 默认的 iptables 模式。
原始记录：[raw/09a-k8s-install.txt](raw/09a-k8s-install.txt) 到 [raw/09g-kube-proxy.txt](raw/09g-kube-proxy.txt)（conntrack 表满的实验在 [raw/09f2-conntrack.txt](raw/09f2-conntrack.txt) 里重测过）；脚本：[scripts/09a-k8s-install.sh](scripts/09a-k8s-install.sh) 等，公用函数在 [scripts/09lib.sh](scripts/09lib.sh)。

本章用到三个自己写的小程序（静态编译，通过 hostPath 挂进 `ubuntu:22.04` 容器，不用另外做镜像）：

| 程序 | 做什么 | 源码 |
|---|---|---|
| `reqsim` | 模拟一个在线服务：请求按泊松分布到达，每个请求消耗固定的 CPU 时间，由 N 个工作线程处理。输出延迟的 p50/p99/p99.9/max，以及程序看到的 CPU 数和 cgroup 的限流计数 | [scripts/reqsim.c](scripts/reqsim.c) |
| `hog` | 申请并写满指定大小的内存，然后一直占着 | [scripts/hog.c](scripts/hog.c) |
| `spin` | 单线程浮点计算，输出每秒完成多少百万次运算 | [scripts/spin.c](scripts/spin.c) |

`reqsim` 的延迟从"请求计划到达的时刻"开始算，而不是从"线程开始处理"开始算。这样即使生成请求的线程自己被卡住，卡住的时间也会算进延迟里，不会被漏掉。

K8s 字段和前几章的对应关系：

| K8s 里的设置 | 落到内核里是 | 前面的章节 |
|---|---|---|
| `resources.requests.cpu` | cgroup `cpu.weight`（CPU 紧张时按权重分） | 2.5 nice、2.7 cgroup |
| `resources.limits.cpu` | cgroup `cpu.max`（每 100ms 最多用多少） | 2.7 CPUQuota |
| `resources.limits.memory` | cgroup `memory.max` | 1.7 MemoryMax |
| QoS 等级 | 进程的 `oom_score_adj` | 3.6 OOM 优先级 |
| CPU Manager static | cgroup `cpuset.cpus`（绑核） | 2.4 超线程、7.7 隔离方案 |
| `kubeReserved` / `systemReserved` | kubepods 这一层 cgroup 的上限 | 2.7、3.4 |
| Pod `securityContext.sysctls` | Pod 所在网络命名空间里的 sysctl | 5.10 accept 队列 |
| kube-proxy、Service | iptables / nftables 规则、conntrack | 5.x |

---

## 9.1 安装时的第一个坑：cgroup 驱动不一致

kubeadm 的配置里明确写了 `cgroupDriver: systemd`，containerd 用的是 `containerd config default` 生成的默认配置：

```text
$ sudo grep cgroupDriver /var/lib/kubelet/config.yaml
cgroupDriver: systemd

$ grep -n 'SystemdCgroup' /etc/containerd/config.toml
109:            SystemdCgroup = false

$ sudo journalctl -u kubelet --no-pager | grep -m1 'cgroup driver setting received from the CRI'
... "Using cgroup driver setting received from the CRI runtime" cgroupDriver="cgroupfs"

$ ls -d /sys/fs/cgroup/kubepods* ; systemctl list-units --type=slice --no-legend | grep -c kubepods
/sys/fs/cgroup/kubepods
0
```

集群装好了，所有 Pod 都是 Running，表面上看不出任何问题。但是：

- **kubelet 没有用自己配置文件里的值**。新版 kubelet 会向容器运行时询问该用哪个 cgroup 驱动，containerd 回答 `cgroupfs`，kubelet 就照着用了，配置文件里写的 `systemd` 被忽略。
- 结果是 Pod 的 cgroup 建在 `/sys/fs/cgroup/kubepods` 下面，由 kubelet 直接写文件管理；而系统里其他服务的 cgroup 由 systemd 管理。**一台机器上有两个"管理者"各管一摊**，K8s 官方文档明确不推荐这样做：资源紧张时两边对资源的看法不一致，会出现难以解释的不稳定。

修正：containerd 也改用 systemd 驱动，然后重建集群。

```text
$ sudo sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
$ sudo systemctl restart containerd
（kubeadm reset 后重新 init）

$ sudo journalctl -u kubelet --no-pager | grep "cgroup driver setting received" | tail -n 1
... "Using cgroup driver setting received from the CRI runtime" cgroupDriver="systemd"

$ systemctl list-units --type=slice --no-legend | grep kubepods | head -n 3
  kubepods-besteffort-pod7ee02faf_0201_4bee_a029_5831e377cbf8.slice loaded active active ...
  kubepods-besteffort.slice                                         loaded active active ...
  kubepods-burstable-pod1239243547061461d840b036a15ae87c.slice      loaded active active ...
```

现在每个 Pod 都是 systemd 里的一个 slice，`systemctl status`、`systemd-cgtop` 都能直接看到。

**教训**：装好集群以后，第一件事是确认 kubelet 实际用的驱动（看 kubelet 日志里的 `received from the CRI`，或者看 `/sys/fs/cgroup` 下是 `kubepods.slice` 还是 `kubepods`）。不要只看配置文件。

**kubelet 的默认配置**（后面所有实验的基线）：

```text
cpuManagerPolicy = none
memoryManagerPolicy = None
topologyManagerPolicy = none
kubeReserved = None
systemReserved = None
evictionHard = {'imagefs.available': '15%', 'imagefs.inodesFree': '5%', 'memory.available': '100Mi', 'nodefs.available': '10%', 'nodefs.inodesFree': '5%'}
podPidsLimit = -1
maxPods = 110
cpuCFSQuota = True
cpuCFSQuotaPeriod = 100ms
allowedUnsafeSysctls = None
failSwapOn = True
```

几个值得注意的默认值：**不给系统预留任何资源**；内存驱逐阈值只有 100Mi；**不限制每个 Pod 的进程数**（`podPidsLimit = -1`，一个 fork 炸弹就能拖垮整个节点）；CPU 限额按 100ms 周期计算。

> **放到广告系统里**
> - **什么时候遇到**：团队用自动化脚本批量搭建 K8s 节点，containerd 用默认配置。平时一切正常，但大促时节点内存紧张，偶尔有节点状态异常、Pod 被莫名重启，排查很久找不到规律。
> - **会看到什么**：kubelet 日志里写着 `cgroupDriver="cgroupfs"`，而配置文件里写的是 `systemd`。
> - **怎么用这个结论**：节点初始化脚本里显式设置 containerd 的 `SystemdCgroup = true`，并在节点加入集群后自动检查一次 kubelet 实际用的驱动。

---

## 9.2 requests 和 limits 在 cgroup 里变成了什么

三个 Pod，只有 CPU 设置不同：

```text
$ kubectl exec req250 -- ...      # requests.cpu=250m
req250 qos=Burstable
cpu.weight=35 cpu.max=max 100000 nproc=4

$ kubectl exec req1 -- ...        # requests.cpu=1
req1 qos=Burstable
cpu.weight=100 cpu.max=max 100000 nproc=4

$ kubectl exec lim1 -- ...        # requests.cpu=1, limits.cpu=1
lim1 qos=Burstable
cpu.weight=100 cpu.max=100000 100000 nproc=4
```

| 设置 | 变成 | 作用 |
|---|---|---|
| `requests.cpu` | `cpu.weight` | **CPU 不够时**按权重分。CPU 有空闲时，谁都可以多用，不受限制 |
| `limits.cpu` | `cpu.max = 配额 周期` | **任何时候**每 100ms 最多用这么多 CPU 时间，用完就停，等下一个周期 |
| 不设 limit | `cpu.max = max` | 不限 |

几个容易误解的地方：

- **request 不是"保证给你这么多"的硬预留**。它只在 CPU 紧张时起作用，决定按什么比例分。所以只设 request 的 Pod，空闲时可以用满整台机器。
- **容器里的 `nproc` 永远是 4**，不管 request 和 limit 设多少。程序如果按 `nproc` 开线程（很多语言运行时和线程池默认都这样），设了 `limits.cpu: 1` 的容器也会开 4 个线程。下一节会看到这有什么后果。
- `lim1` 设了 CPU limit 却还是 Burstable：Guaranteed 要求**每个容器的 CPU 和内存都设了 request 且等于 limit**，这里没设内存。
- 1 核的 request 对应 `cpu.weight=100`。按以前的换算公式（`1 + (shares − 2) × 9999 / 262142`），1024 shares 应该是 39。这个版本的 runc 用了新的换算方式，让 1 核正好等于 cgroup 的默认权重 100。看到不同版本的数字对不上，原因在这里。

---

## 9.3 CPU limit 限流：平均只用了 70%，p99 却涨了 3 倍

这是 K8s 上最常见、也最难察觉的延迟问题。同一个服务：每秒 140 个请求，每个请求消耗 5ms CPU，**平均只需要 0.7 个 CPU**。分别放在不同的配置下跑 30 秒：

```text
### 2A. 只设 requests.cpu=1，不设 limit，4 个工作线程
nproc(online)=4  affinity_cpus=4  cgroup cpu.max="max 100000"
requests=4200  p50=5.10ms  p90=5.31ms  p99=6.81ms  p99.9=8.26ms  max=9.50ms
cgroup cpu.stat delta: nr_periods=0 nr_throttled=0 throttled=0.0ms

### 2B. limits.cpu=1，4 个工作线程（线程数按整机核数开）
nproc(online)=4  affinity_cpus=4  cgroup cpu.max="100000 100000"
requests=4200  p50=5.10ms  p90=5.37ms  p99=18.22ms  p99.9=34.91ms  max=49.92ms
cgroup cpu.stat delta: nr_periods=296 nr_throttled=23 throttled=381.9ms

### 2C. limits.cpu=1，1 个工作线程（线程数和配额对齐）
requests=4200  p50=9.09ms  p90=21.20ms  p99=40.82ms  p99.9=55.86ms  max=63.13ms
cgroup cpu.stat delta: nr_periods=297 nr_throttled=0 throttled=0.0ms

### 2D. limits.cpu=1，4 个工作线程，负载降到 0.5 CPU
requests=3000  p50=5.11ms  p90=5.32ms  p99=6.14ms  p99.9=7.60ms  max=12.64ms
cgroup cpu.stat delta: nr_periods=298 nr_throttled=3 throttled=17.6ms

### 2E. limits.cpu=2，4 个工作线程，负载 0.7 CPU
requests=4200  p50=5.09ms  p90=5.31ms  p99=6.62ms  p99.9=7.62ms  max=8.24ms
cgroup cpu.stat delta: nr_periods=297 nr_throttled=0 throttled=0.0ms
```

| 配置 | 负载 / limit | p50 | p99 | p99.9 | max | 被限流的周期 |
|---|---|---|---|---|---|---|
| A 不设 limit | 0.7 / 无 | 5.10 | **6.81** | 8.26 | 9.50 | 0 |
| **B limit 1，4 线程** | 0.7 / 1 | 5.10 | **18.22** | 34.91 | 49.92 | **23 / 296** |
| C limit 1，1 线程 | 0.7 / 1 | 9.09 | 40.82 | 55.86 | 63.13 | 0 |
| D limit 1，4 线程 | 0.5 / 1 | 5.11 | 6.14 | 7.60 | 12.64 | 3 / 298 |
| E limit 2，4 线程 | 0.7 / 2 | 5.09 | 6.62 | 7.62 | 8.24 | 0 |

（单位：毫秒。脚本修改前还跑过一次，那次的输出被覆盖没有保存下来，但结果几乎一样：B 的 p99 是 18.60ms，C 是 40.54ms。）

**B 是生产上最常见的情况**：平均 CPU 只用了 limit 的 70%，监控上的 CPU 使用率看起来很健康，p50 也完全正常，但 p99 从 6.8ms 涨到 18ms，最慢的请求要 50ms。

为什么会这样：

1. 请求是一阵一阵来的。某一阵请求多了，4 个线程同时在 4 个 CPU 上跑，**每 1ms 墙上时间就消耗 4ms 的配额**。
2. 100ms 周期的配额（100ms CPU 时间）在 25ms 左右就用光了，整个容器被停住，**剩下的 75ms 什么也不做**，这期间到达的请求全部在排队。
3. 30 秒里有 23 个周期被限流，加起来停了 382ms。这些时间集中落在少数请求上，就成了尾延迟。

几个对比说明了什么：

- **C：只把线程数和配额对齐，问题更严重了**。限流确实消失了（0 次），但只有 1 个线程时，请求只能一个接一个地处理，0.7 的负载已经让队列经常排起来，p50 都变成了 9ms。所以"把 GOMAXPROCS 设成 limit"是必要的，但不是充分的：它解决的是限流，解决不了配额本身太紧。
- **D 和 E：真正有效的是余量**。负载降到 limit 的 50%（D），或者 limit 放大到 2（E），p99 都回到了 6~7ms。
- **A：不设 limit 最好**。只设 request，CPU 空闲时可以随意突发，CPU 紧张时按 request 分配，不会出现"明明有空闲 CPU 却被强制暂停"。

| 做法 | Pros | Cons |
|---|---|---|
| 不设 CPU limit，只设 request | 没有限流，突发流量能用上空闲 CPU；延迟最好 | 一个失控的 Pod 能吃掉节点上的空闲 CPU（但 CPU 紧张时其他 Pod 仍按 request 拿到自己的份额） |
| limit 设成 request 的 2~4 倍 | 保留上限，限流少 | 要估好突发峰值 |
| limit = request（Guaranteed） | 资源可预测；配合 CPU Manager 可以独占核（9.8） | 突发时最容易被限流，limit 必须留足余量 |
| 程序线程数按配额设置 | 减少多线程一起把配额烧光 | 不能代替余量（见 C） |

**怎么发现**：看容器的 `cpu.stat`（`/sys/fs/cgroup/kubepods.slice/.../cpu.stat`，或者容器里的 `/sys/fs/cgroup/cpu.stat`）里 `nr_throttled` 是否在增长。Prometheus 里对应的指标是 cAdvisor 的 `container_cpu_cfs_throttled_periods_total`，用它除以 `container_cpu_cfs_periods_total` 就是被限流的周期比例。

> **放到广告系统里**
> - **什么时候遇到**：竞价服务在 K8s 上设置了 `limits.cpu`，监控显示 CPU 使用率只有 limit 的六七成，p50 正常，p99 却经常超过 ADX 的 `tmax`，超时的请求白白丢掉。这就是 B 那一行。
> - **会看到什么**：`container_cpu_cfs_throttled_periods_total` 在涨；p99 的毛刺和流量的小高峰同时出现。
> - **怎么用这个结论**：
>   - 对延迟敏感的竞价服务，优先考虑只设 request 不设 limit（A）。
>   - 必须设 limit 的话，按峰值而不是平均值留余量（D、E），并把限流比例接进告警。
>   - 同时让运行时的线程数和配额匹配。Go 1.25 起 `GOMAXPROCS` 默认会参考 cgroup 的 CPU 限额，老版本用 `automaxprocs`；JDK 也会读容器配额。但 C 说明，只做这一步不够。

---

## 9.4 QoS 等级：决定 OOM 时先杀谁

QoS 等级由 Pod 里每个容器的 requests/limits 自动算出来，不能直接指定：

| QoS | 条件 |
|---|---|
| Guaranteed | 每个容器的 CPU 和内存都设了 request 和 limit，且两者相等 |
| Burstable | 至少有一个容器设了 CPU 或内存的 request/limit，但不满足 Guaranteed |
| BestEffort | 所有容器都没设任何 request/limit |

```text
gu: qos=Guaranteed  oom_score_adj=-997       # cpu 500m / 内存 1Gi，request = limit
bu: qos=Burstable   oom_score_adj=869        # cpu 250m / 内存 request 1Gi，不设 limit
be: qos=BestEffort  oom_score_adj=1000       # 什么都不设
```

kubelet 通过 `oom_score_adj`（第 3 章 3.6）告诉内核 OOM 时先杀谁：

- **Guaranteed = -997**：几乎不会被杀（只比 -1000 的"永不杀"高一点，留给 kubelet 和容器运行时自己更低的值）。
- **BestEffort = 1000**：第一个被杀。
- **Burstable = 1000 − 1000 × 内存 request ÷ 节点内存**，限制在 2~999 之间。这里 1Gi ÷ 7.6GiB ≈ 13%，所以是 1000 − 131 = 869。**内存 request 越大，越不容易被杀**。

QoS 也决定了 cgroup 的层级：

```text
kubepods.slice                       ← Guaranteed 的 Pod 直接放在这里（kubepods-pod<uid>.slice）
├── kubepods-burstable.slice         ← Burstable
└── kubepods-besteffort.slice        ← BestEffort
```

## 9.5 超过内存 limit：OOMKilled

```text
$ （Pod 只设 limits.memory=256Mi，程序申请 512MB）
phase=Failed reason=OOMKilled exitCode=137
allocated 100 MB
allocated 200 MB

$ sudo dmesg | grep -E 'Killed process' | tail -n 1
Memory cgroup out of memory: Killed process 13768 (hog) total-vm:263252kB, anon-rss:261120kB, ... oom_score_adj:968
```

- 退出码 **137 = 128 + 9**，被 SIGKILL 杀掉。程序没有任何机会打印错误，日志停在"allocated 200 MB"，后面什么都没有。
- 这是 cgroup 的 `memory.max` 触发的 OOM（第 1 章 1.7），**和节点内存是否充足无关**。
- `oom_score_adj:968`：只设了内存 limit 时，request 默认等于 limit（256Mi），按 Burstable 的公式算出 968。

**内存 limit 和 CPU limit 不一样**：CPU 超了只是变慢，内存超了直接被杀。所以内存 limit 一定要按峰值设，并且通常建议**内存 request = limit**，避免节点内存超卖。

## 9.6 节点资源预留：Capacity 和 Allocatable

默认不预留任何资源：

```text
Capacity:      cpu: 4      memory: 7966760Ki
Allocatable:   cpu: 4      memory: 7864360Ki        ← 只扣了 100Mi 的驱逐阈值

$ cat /sys/fs/cgroup/kubepods.slice/memory.max /sys/fs/cgroup/kubepods.slice/cpu.weight
8157962240        ← 等于节点全部内存
157
```

加上预留：`systemReserved`（给 sshd、systemd、journald 等系统进程）cpu 200m、内存 500Mi；`kubeReserved`（给 kubelet、containerd）cpu 300m、内存 500Mi；驱逐阈值 `memory.available<500Mi`：

```text
Capacity:      cpu: 4      memory: 7966760Ki
Allocatable:   cpu: 3500m  memory: 6430760Ki

$ cat /sys/fs/cgroup/kubepods.slice/memory.max /sys/fs/cgroup/kubepods.slice/cpu.weight
7109386240
137
```

- **Allocatable = Capacity − kubeReserved − systemReserved − 驱逐阈值**：7966760 − 512000 − 512000 − 512000 = 6430760 Ki，完全吻合。调度器按 Allocatable 放 Pod。
- **kubepods 这一层 cgroup 的 memory.max = Capacity − kubeReserved − systemReserved**：8157962240 − 1000Mi = 7109386240，正好少了 1000Mi。驱逐阈值不算在这里面，它由 kubelet 自己监控、主动驱逐。
- 结果是：**所有 Pod 加起来最多用到 7109386240 字节**，再多就会在 kubepods 这一层触发 OOM，而不会挤占系统进程和 kubelet 自己的内存。

**不预留的后果**：Pod 可以把节点内存全部用光，kubelet 和 containerd 自己也会因为内存不足而卡住或被杀，节点变成 NotReady，上面所有 Pod 被迁走，压力转移到其他节点，可能引起连锁反应。

## 9.7 驱逐：节点内存不够时，kubelet 先赶走谁

OOM 是内核在内存已经耗尽时杀进程；**驱逐是 kubelet 在内存快不够时提前、有序地删 Pod**。为了方便触发，把驱逐阈值临时设成 `memory.available<3Gi`，然后启动三个 Pod：

| Pod | QoS | 内存 request | 实际使用 |
|---|---|---|---|
| gu | Guaranteed | 1Gi（= limit） | 800MB |
| bu | Burstable | 1Gi | 1800MB（超过 request） |
| be | BestEffort | 无 | 1500MB |

```text
$ free -m      # 之前
Mem:            7780         729        4684           4        2365        6760
$ free -m      # 60 秒后
Mem:            7780        3382        2029           4        2367        4107

$ kubectl get pods gu bu be -o custom-columns=NAME:.metadata.name,QOS:.status.qosClass,PHASE:.status.phase,REASON:.status.reason
NAME   QOS          PHASE     REASON
gu     Guaranteed   Running   <none>
bu     Burstable    Running   <none>
be     BestEffort   Failed    Evicted

$ kubectl get pod be -o jsonpath='{.status.message}'
The node was low on resource: memory. Threshold quantity: 3Gi, available: 2883812Ki. Container app was using 1545272Ki, request is 0, has larger consumption of memory.
```

kubelet 只驱逐了 BestEffort 的 `be`，可用内存回到阈值以上就停手了。排序规则：

1. **先看实际使用是否超过 request**：超过的先被驱逐。`be` 的 request 是 0，用了 1.5GB，超出最多。`bu` 也超了 request，但超得少。`gu` 没超。
2. 再看 Pod 的优先级（PriorityClass）。
3. 最后看超出 request 的量，超得多的先走。

驱逐消息里写得很清楚：`request is 0, has larger consumption of memory`。

| 设置 | 默认 | 建议 |
|---|---|---|
| `evictionHard: memory.available` | 100Mi | 调到节点内存的 5% 左右，或至少 500Mi~1Gi。100Mi 太小，常常来不及驱逐就先触发内核 OOM |
| `evictionSoft` + `evictionSoftGracePeriod` | 不设 | 设一个比 hard 高一点的软阈值，持续超过一段时间才驱逐，Pod 有机会优雅退出 |
| `kubeReserved` / `systemReserved` | 不设 | 必设。小节点各 0.1~0.5 核、0.5~1Gi，大节点按 kubelet 文档的阶梯算 |

> **放到广告系统里**
> - **什么时候遇到**：在线服务和离线特征任务混部在同一批节点上。某天离线任务的数据量翻倍，节点内存吃紧，被驱逐、被 OOM 的却是竞价服务的 Pod。
> - **会看到什么**：竞价服务只设了很小的内存 request（甚至没设），QoS 是 Burstable 或 BestEffort，`oom_score_adj` 比离线任务还高，内存超出 request 的量也更大。
> - **怎么用这个结论**：
>   - 在线服务的内存 request 按实际用量设，最好 request = limit，做成 Guaranteed。
>   - 离线任务设成 Burstable 且 request 小一些，让它在驱逐和 OOM 排序里都排在前面。
>   - 用 PriorityClass 给在线服务更高的优先级。
>   - 节点上一定要设 `kubeReserved`、`systemReserved` 和合理的驱逐阈值，不要让节点自己先倒下。

## 9.8 CPU Manager：给延迟敏感的 Pod 独占 CPU

默认的 `cpuManagerPolicy: none` 下，requests 和 limits 只换算成 `cpu.weight` 和 `cpu.max`，**Pod 的线程可以跑在节点任意一个 CPU 上**。即使是 Guaranteed 的 Pod，也一样和别人混在一起：

```text
$ kubectl exec g2 -- sh -c 'echo cpuset=$(cat /sys/fs/cgroup/cpuset.cpus.effective) nproc=$(nproc)'
cpuset=0-3 nproc=4                       # g2：Guaranteed，requests=limits=2 CPU
```

改成 `cpuManagerPolicy: static` 以后，**满足两个条件的容器**会拿到独占的 CPU：Pod 是 Guaranteed，并且容器的 CPU 是整数。其余所有容器挤在剩下的“共享池”里。

先看这台机器的拓扑。4 个 vCPU 是 2 个物理核，每个核 2 个超线程：

```text
cpu0 siblings=0,2
cpu1 siblings=1,3
cpu2 siblings=0,2
cpu3 siblings=1,3
```

### 坑：reservedSystemCPUs 会按整个 CPU 扣可分配量

static 策略要求留出给系统用的 CPU。常见写法是 `reservedSystemCPUs`，直接点名哪几个 CPU。为了“留一个完整的物理核”，写成 `0,2`：

```text
# kubelet 配置：cpuManagerPolicy=static, reservedSystemCPUs="0,2"
capacity.cpu=4 allocatable.cpu=2

$ kubectl describe node ... | grep -A2 'Resource  *Requests' | tail -n 1
  cpu                950m (47%)  0 (0%)          # 系统组件（CoreDNS、flannel 等）已经占了 950m

NAME   PHASE
g2     Pending
0/1 nodes are available: 1 Insufficient cpu. ...
```

`reservedSystemCPUs` 会**覆盖** `kubeReserved` 和 `systemReserved` 里的 CPU，可分配量直接变成 4 − 2 = 2。系统 Pod 已经 request 了 950m，一个要 2 个 CPU 的 Pod 就再也放不下了。小节点上留 1 个 CPU 足够：

```text
# kubelet 配置：cpuManagerPolicy=static, reservedSystemCPUs="0"
capacity.cpu=4 allocatable.cpu=3

g2: cpuset=1,3 nproc=2        # Guaranteed，2 个整数 CPU：独占物理核 1 的两个超线程
b1: cpuset=0,2 nproc=2        # Burstable：只能用剩下的共享池

$ sudo cat /var/lib/kubelet/cpu_manager_state
{"policyName":"static","defaultCpuSet":"0,2","entries":{"1278219d-...":{"app":"1,3"}}, ...}

gfrac (Guaranteed，但 CPU 不是整数，1500m): cpuset=0-3 nproc=4
```

三点值得注意：

- **独占是用 cpuset 实现的**。`cpu_manager_state` 里 `entries` 记录哪个容器独占哪几个 CPU，`defaultCpuSet` 是共享池。
- **保留的 CPU 也在共享池里**。`reservedSystemCPUs` 只是保证它不会被独占出去，普通 Pod 照样跑在 CPU 0 上。
- **CPU 不是整数的 Guaranteed Pod 不会独占**。`gfrac` 要了 1500m，还是在 0-3 上跑。想独占就写整数。

g2 拿走 1、3 以后，节点上**所有其他 Pod 只剩 2 个 CPU**（0 和 2），包括 CoreDNS、kube-proxy 和日志采集。独占的 CPU 越多，共享池越挤。

另外，这台 1.37 的 kubelet 不会给独占 CPU 的容器设 CFS 配额。在后面的 6C 里，`cpu.max` 显示的是 `max`。CPU 已经被 cpuset 限定，再加配额只会多一个被限流的机会。较老的版本仍然会设配额。

### 只独占 1 个超线程：兄弟线程上的邻居照样拖慢你

一个 requests=limits=1 CPU 的 Guaranteed Pod `s1`，被分到了 CPU 2。CPU 2 和 CPU 0 是同一个物理核，而 CPU 0 在共享池里：

```text
s1: cpuset=2 nproc=1
共享池 defaultCpuSet = 0-1,3  独占: [{'app': '2'}]

$ kubectl exec s1 -- /lt/spin 10
cpu=2  1799 Mops/s

共享池里跑着 3 个死循环：
$ kubectl exec s1 -- /lt/spin 10
cpu=2  1580 Mops/s
```

CPU 2 确实没有别人跑，但**同一物理核上的 CPU 0 被邻居占满后，s1 的计算速度掉了 12%**。两个超线程共享执行单元和 L1/L2 缓存。只独占一个超线程，隔离是不完整的。

`full-pcpus-only` 选项只允许按整个物理核分配：

```text
# kubelet 配置：再加上 cpuManagerPolicyOptions: {full-pcpus-only: "true"}
NAME   PHASE    REASON
s1     Failed   SMTAlignmentError
Pod was rejected: SMT Alignment Error: requested 1 cpus not multiple cpus per core = 2

g2: cpuset=1,3 nproc=2
```

要 1 个 CPU 的 Pod 直接被拒绝（不会等待调度，状态就是 Failed），要 2 个 CPU 的 Pod 拿到物理核 1 的两个超线程。打开这个选项后，延迟敏感服务的 CPU 数要写成每核线程数（这里是 2）的倍数。

### 独占核到底换来了什么

用 9.3 里的请求模拟器：2 个工作线程，每个请求花 5ms CPU，每秒 140 个请求，平均负载 0.7 CPU。对比三种情况：

| 情况 | Pod 配置 | 邻居 | p50 | p99 | p99.9 | max |
|---|---|---|---|---|---|---|
| 6A | 共享池，request 500m | 无 | 5.17ms | 9.76ms | 11.75ms | 13.80ms |
| 6B | 共享池，request 500m | 同样 request 500m 的 Pod 开 8 个死循环 | 7.06ms | **20.03ms** | **31.42ms** | 36.32ms |
| 6C | Guaranteed 2 CPU，独占物理核 1 | 同上，邻居跑满共享池 | 5.15ms | 10.55ms | 12.13ms | 14.08ms |

原始输出：

```text
### 6B. 共享池，邻居 Pod（同样 request 500m）开 8 个死循环
nproc(online)=4  affinity_cpus=4  cgroup cpu.max="max 100000"
requests=4200  p50=7.06ms  p90=11.14ms  p99=20.03ms  p99.9=31.42ms  max=36.32ms

### 6C. 独占物理核 1（CPU 1、3），邻居照样跑满共享池
nproc(online)=4  affinity_cpus=2  cgroup cpu.max="max 100000"
requests=4200  p50=5.15ms  p90=7.30ms  p99=10.55ms  p99.9=12.13ms  max=14.08ms
```

- **6B**：两个 Pod 的 request 一样，`cpu.weight` 也一样，CFS 会公平地分 CPU。但邻居有 8 个可运行线程，我们的工作线程经常要排队等调度，p99 翻了一倍。
- **6C**：邻居的 8 个死循环全挤在 CPU 0、2 上，碰不到 1、3。p99 和没有邻居时基本一样。
- 注意 6C 里 `nproc(online)=4` 而 `affinity_cpus=2`。程序如果按 `/proc/cpuinfo` 或在线 CPU 数开线程池，会开出 4 个线程挤 2 个 CPU。要按亲和性（`nproc`、`sched_getaffinity`）来算。

| 设置 | 作用 | 什么时候用 |
|---|---|---|
| `cpuManagerPolicy: static` | Guaranteed 且 CPU 为整数的容器独占 CPU | 有延迟敏感、CPU 密集的服务 |
| `reservedSystemCPUs` | 点名留给系统的 CPU，覆盖 kube/systemReserved 的 CPU 部分 | 小节点留 1 个，大节点留 1 个物理核；不要留太多，它按整数扣 Allocatable |
| `cpuManagerPolicyOptions: full-pcpus-only` | 只按整个物理核分配，避免和邻居共用超线程 | 开了超线程的节点上跑最敏感的服务 |
| 改策略前删掉 `/var/lib/kubelet/cpu_manager_state` | 状态文件和新策略不符时 kubelet 起不来 | 每次改 `cpuManagerPolicy` 都要做，还要先把节点上的 Pod 腾空 |

> **放到广告系统里**
> - **什么时候遇到**：竞价服务和离线特征任务、日志采集混部在同一个节点上。竞价服务已经是 Guaranteed，平均 CPU 使用率也不高，但离线任务一跑起来，竞价的 p99 就跟着上涨，超时率上升。
> - **会看到什么**：竞价容器的 `cpuset.cpus.effective` 是整个节点（`cpuManagerPolicy` 还是 none）；`nr_throttled` 不高，但调度延迟（`/proc/<pid>/schedstat` 第二列、`perf sched`）明显变大。
> - **怎么用这个结论**：
>   - 竞价服务的节点池打开 `static` 策略，Pod 写成 Guaranteed，CPU 写整数。开了超线程的机器再加 `full-pcpus-only`，CPU 数写成 2 的倍数。
>   - 服务里的线程池按 `sched_getaffinity` 返回的 CPU 数来开，不要按机器核数。
>   - 独占的 CPU 会挤占共享池。日志采集、sidecar 这些放在共享池里的东西要留够余量，`reservedSystemCPUs` 留 1 个物理核就够了。
>   - 这部分的效果和第 2 章的 `taskset`、`isolcpus` 是一回事，只是由 kubelet 自动分配。

## 9.9 Pod 里的 sysctl：宿主机上调了，Pod 里不生效

第 5 章把 `net.core.somaxconn` 调大来扩大 accept 队列。放到 K8s 里，同样的调整在宿主机上做了却没用：

```text
$ sudo sysctl -w net.core.somaxconn=65535
net.core.somaxconn = 65535

$ kubectl exec p1 -- cat /proc/sys/net/core/somaxconn
4096
$ kubectl exec p1 -- cat /proc/sys/net/ipv4/tcp_max_syn_backlog /proc/sys/net/ipv4/ip_local_port_range
512
32768	60999
```

原因是 `somaxconn`、`tcp_max_syn_backlog`、`ip_local_port_range` 这些参数是**按网络命名空间**分开的。每个 Pod 有自己的网络命名空间，创建时用的是内核默认值，不会继承宿主机的值。

要在 Pod 里设，得写在 Pod 的 `securityContext.sysctls` 里。但 `somaxconn` 默认会被拒绝：

```text
NAME   PHASE    REASON
p2     Failed   SysctlForbidden
Pod was rejected: forbidden sysctl: "net.core.somaxconn" not allowlisted
```

K8s 把 sysctl 分成两类：

- **安全的**：只影响本 Pod，kubelet 默认放行。例如 `net.ipv4.ip_local_port_range`、`net.ipv4.tcp_syncookies`、`net.ipv4.ping_group_range`、`net.ipv4.ip_unprivileged_port_start`，以及较新版本里加进来的 `net.ipv4.tcp_keepalive_*`、`tcp_fin_timeout`、`tcp_rmem`/`tcp_wmem` 等。
- **不安全的**：需要在 kubelet 的 `allowedUnsafeSysctls` 里显式放行，`somaxconn` 属于这一类。

放行以后就可以了。安全的 sysctl 不用放行，直接生效：

```text
# kubelet 配置：allowedUnsafeSysctls: ["net.core.somaxconn"]
NAME   PHASE
p2     Running
$ kubectl exec p2 -- cat /proc/sys/net/core/somaxconn
16384

# p3：securityContext.sysctls 里设 ip_local_port_range="10000 65000"，不需要放行
$ kubectl exec p3 -- cat /proc/sys/net/ipv4/ip_local_port_range
10000	65000
```

哪些参数跟着 Pod 走、哪些只能在宿主机上调：

| 在 Pod 里设（按网络命名空间） | 只能在宿主机上调（全局） |
|---|---|
| `net.core.somaxconn`（需放行） | `net.core.netdev_max_backlog`、`net.core.rmem_max`/`wmem_max` |
| `net.ipv4.tcp_max_syn_backlog`（需放行） | `net.netfilter.nf_conntrack_max`（见 9.11） |
| `net.ipv4.ip_local_port_range`（安全） | `vm.*`、`kernel.sched_*` 等非网络参数 |
| `net.ipv4.tcp_tw_reuse`（需放行） | 网卡队列、中断亲和、RPS（第 5 章） |

另外要记住：**`listen()` 的 backlog 参数会被 somaxconn 截断**。Pod 里 somaxconn 是 4096，程序里写 `listen(fd, 65535)` 也只有 4096。

> **放到广告系统里**
> - **什么时候遇到**：竞价服务迁到 K8s 后，大促流量一上来，监控里出现 `ListenOverflows`，客户端偶尔连接超时。运维说“somaxconn 早就在节点上调到 65535 了”。
> - **会看到什么**：在 Pod 里 `cat /proc/sys/net/core/somaxconn` 还是 4096；`kubectl exec` 进去 `ss -lnt` 看到 `Send-Q`（队列上限）是 4096；`nstat -az TcpExtListenOverflows` 在涨。
> - **怎么用这个结论**：
>   - 在竞价服务节点池的 kubelet 配置里放行 `net.core.somaxconn` 和 `net.ipv4.tcp_max_syn_backlog`，在 Pod 的 `securityContext.sysctls` 里设。
>   - `ip_local_port_range` 这类安全参数直接在 Pod 里设，给需要大量对外短连接的服务（例如调下游特征服务）用。
>   - 节点级参数（网卡队列、`netdev_max_backlog`、conntrack）仍然用 tuned 或 DaemonSet 在节点上统一调，见第 8 章。

## 9.10 DNS：ndots:5 让一次外部域名解析变成 5 次查询

Pod 的 `/etc/resolv.conf` 是 kubelet 生成的：

```text
$ kubectl exec d1 -- cat /etc/resolv.conf
search default.svc.cluster.local svc.cluster.local cluster.local ap-northeast-1.compute.internal
nameserver 10.96.0.10
options ndots:5
```

`ndots:5` 的意思是：**域名里的点少于 5 个，就先依次拼上 search 列表里的每个后缀去查，都查不到才查原名**。`www.amazon.com` 只有 2 个点，所以会先查 4 个不存在的名字。

打开 CoreDNS 的 `log` 插件，看一次解析实际产生了哪些查询（两个 CoreDNS 副本的日志合在一起，顺序不完全按时间）：

```text
$ kubectl exec d1 -- getent ahostsv4 www.amazon.com   # CoreDNS 收到的查询：
A IN www.amazon.com.ap-northeast-1.compute.internal.  -> NXDOMAIN
A IN www.amazon.com.default.svc.cluster.local.        -> NXDOMAIN
A IN www.amazon.com.svc.cluster.local.                -> NXDOMAIN
A IN www.amazon.com.cluster.local.                    -> NXDOMAIN
A IN www.amazon.com.                                  -> NOERROR

$ kubectl exec d1 -- getent ahostsv4 www.amazon.co.jp.   # 结尾加一个点：完整域名，不走 search
A IN www.amazon.co.jp.  -> NOERROR

# d2：dnsConfig 里设 ndots:1
$ kubectl exec d2 -- getent ahostsv4 www.apple.com
A IN www.apple.com.  -> NOERROR

$ kubectl exec d1 -- getent ahostsv4 kubernetes.default   # 集群内的短名字
A IN kubernetes.default.default.svc.cluster.local.  -> NXDOMAIN
A IN kubernetes.default.svc.cluster.local.          -> NOERROR
```

这里只查了 A 记录。程序如果同时查 A 和 AAAA（大多数语言的默认解析器都这样），次数还要再翻一倍。一次外部域名解析就是 10 次查询。

**耗时**：200 个不同的外部域名（都不命中缓存），在空闲集群上的差别并不大：

```text
ndots:5，不加点：  real 0m1.518s     # 每次约 7.6ms
加结尾的点：      real 0m1.306s     # 每次约 6.5ms
```

`cluster.local` 的几次 NXDOMAIN 由 CoreDNS 自己回答，很快。真正的代价在别处：

- **CoreDNS 的 QPS 变成 5 倍**（算上 AAAA 是 10 倍）。CoreDNS 忙的时候，排队延迟会叠加到每一次解析上。
- **最后一个 search 后缀 `ap-northeast-1.compute.internal` 不是集群域名**，CoreDNS 要转发给上游（VPC 的 DNS）。在 AWS 上，每个网卡的 VPC DNS 有每秒 1024 个包的上限，超过就丢包，5 秒后重试。
- conntrack 里多出很多 UDP 记录。早年 conntrack 的 UDP 竞争问题导致的“DNS 偶尔 5 秒超时”，就是放大以后更容易碰到。

| 做法 | 效果 | 注意 |
|---|---|---|
| 访问外部域名时写完整域名，结尾加点（`api.partner.com.`） | 只查 1 次 | 要改代码或配置；HTTPS 的证书校验一般不受影响，但有些客户端会把点带进 Host 头 |
| Pod 的 `dnsConfig.options` 里设 `ndots: 2` 或 `1` | 外部域名只查 1 次 | 集群内要写 `svc.ns` 或完整的 `svc.ns.svc.cluster.local`，不能只写短名字跨命名空间访问 |
| 部署 NodeLocal DNSCache | 每个节点上一个 DNS 缓存，查询不出节点，也绕过 conntrack | 多一个 DaemonSet 要维护 |
| 程序里缓存 DNS 结果、用长连接 | 解析次数本身变少 | 要处理后端 IP 变化 |

> **放到广告系统里**
> - **什么时候遇到**：竞价服务每个请求要调几个外部 DSP 或第三方数据接口，HTTP 客户端没有复用连接，每次都重新解析域名。流量上来后 CoreDNS 的 CPU 打满，偶尔出现 5 秒的解析超时，对应的竞价请求整体超时。
> - **会看到什么**：CoreDNS 的 `coredns_dns_requests_total` 里 NXDOMAIN 占了大半；日志里大量 `xxx.svc.cluster.local` 的 NXDOMAIN；Pod 里 `strace -e trace=network` 能看到一次请求发了好几个 UDP 包到 10.96.0.10。
> - **怎么用这个结论**：
>   - 竞价服务的 Pod 设 `ndots: 2`，外部域名在配置里写完整域名加点。
>   - HTTP 客户端开连接池、长连接，DNS 结果在进程里缓存几十秒。
>   - 节点上部署 NodeLocal DNSCache，CoreDNS 按 QPS 扩副本。

## 9.11 conntrack 表：Service 流量都要经过它，满了就丢包

访问 ClusterIP 时，kube-proxy 用 iptables 或 nftables 做 DNAT，把 Service 的 IP 换成某个 Pod 的 IP。DNAT 依赖 conntrack 记住每条连接的地址转换。所以**节点上每一条经过 Service 的连接（包括 UDP 的 DNS 查询）都占一条 conntrack 记录**，TCP 连接关闭后还要在 TIME_WAIT 里留 120 秒。

先看上限是谁设的：

```text
$ sysctl net.netfilter.nf_conntrack_max net.netfilter.nf_conntrack_count net.netfilter.nf_conntrack_tcp_timeout_time_wait
net.netfilter.nf_conntrack_max = 1048576          # 来自 Ubuntu 云镜像的 /etc/sysctl.d/50-cloudimg-settings.conf
net.netfilter.nf_conntrack_count = 1586
net.netfilter.nf_conntrack_tcp_timeout_time_wait = 120
```

kube-proxy 启动时会按 `conntrack.maxPerCore`（默认 32768）× CPU 数算一个值，这里是 131072。当前值已经比它大，kube-proxy 就不动。手动把上限调到 2000 再重启 kube-proxy：

```text
$ sysctl net.netfilter.nf_conntrack_max
net.netfilter.nf_conntrack_max = 131072
$ kubectl -n kube-system logs -l k8s-app=kube-proxy | grep -i conntrack
"Set sysctl" entry="net/netfilter/nf_conntrack_max" value=131072
```

**kube-proxy 只会往上调，不会往下调**。它调上去的值也不是镜像原来的 1048576。要改上限，应该改 kube-proxy 的 `conntrack.maxPerCore` 或 `conntrack.min`，直接改 sysctl 会在 kube-proxy 重启时被覆盖。

### 表满了会怎样

一个 busybox 客户端 Pod，8 个并发，每个连续发 400 个短连接，访问 nginx 的 Service `web`：

```text
### 默认上限 131072
   3200 ok
耗时 1896 ms
net.netfilter.nf_conntrack_count = 6603         # 3200 个 TCP 连接，加上每次解析 web 的 DNS 查询

### 上限调到 2000
   3121 ok
     79 FAIL
耗时 209284 ms
net.netfilter.nf_conntrack_count = 1782

$ sudo dmesg | grep -c 'table full'; sudo dmesg | grep -m2 conntrack
326
[11354.071712] nf_conntrack: nf_conntrack: table full, dropping packet
$ conntrack -S 的 drop 累计：58 → 1552
```

同样 3200 个请求，**从 1.9 秒变成 209 秒，慢了 110 倍**，79 个失败。看失败原因：

```text
wget: bad address 'web'          # 大多数：DNS 查询的 UDP 包被丢了，名字解析失败
wget: download timed out         # 少数：TCP 的 SYN 被丢，重传后还是超时
```

- 表满时丢的是**新连接的第一个包**。TCP 的 SYN 被丢后，客户端等 1 秒、2 秒、4 秒重传，所以没失败的请求也被拖慢了。
- **DNS 先倒**。每次解析都是一条新的 UDP 记录，而且有 ndots 放大（9.10），所以最先表现出来的是“域名解析失败”，很容易被误判成 DNS 的问题。
- 宿主机自己也受影响。调小上限那一刻，`sudo` 打出了 `unable to resolve host ip-172-31-12-156`：节点本机的 DNS 查询也要经过 conntrack。
- `dmesg` 的 `table full, dropping packet` 有限速，只记了 326 条，实际丢包数要看 `conntrack -S` 里的 `drop`。

| 设置 | 默认 | 建议 |
|---|---|---|
| kube-proxy `conntrack.maxPerCore` | 32768 | 短连接多的节点调到 65536~131072。每条记录约 300 字节，100 万条约 300MB |
| kube-proxy `conntrack.min` | 131072 | 小节点按需调大 |
| `nf_conntrack_tcp_timeout_time_wait` | 120 秒 | kube-proxy 不管它，可以在节点上调成 30~60 秒，减少记录堆积 |
| 监控 | — | `nf_conntrack_count / nf_conntrack_max` 超过 80% 告警，`conntrack -S` 的 `drop` 有增长就告警 |
| 根本办法 | — | 长连接、连接池，不要每个请求都新建连接；DNS 用 NodeLocal DNSCache（它不走 conntrack） |

> **放到广告系统里**
> - **什么时候遇到**：曝光、点击监测服务前面是 Service，SDK 每次上报都是一个短连接；或者竞价服务调下游时没有用连接池。大促流量翻几倍后，节点上的 conntrack 表被 TIME_WAIT 记录占满。
> - **会看到什么**：同一个节点上很多服务同时出现超时和 DNS 解析失败，节点 CPU、内存都不高。`dmesg` 里有 `nf_conntrack: table full, dropping packet`，`nf_conntrack_count` 贴着 `nf_conntrack_max`。
> - **怎么用这个结论**：
>   - 监测服务的节点池调大 kube-proxy 的 `conntrack.maxPerCore`，并把 `nf_conntrack_tcp_timeout_time_wait` 调短。
>   - 把 conntrack 使用率和 drop 计数接进节点监控。
>   - 服务间调用一律用长连接和连接池。看到“DNS 偶尔失败”时，先查 conntrack 是不是满了。

## 9.12 kube-proxy：Service 多了以后，iptables 和 nftables 模式的差别

kube-proxy 把每个 Service 和它的 Endpoints 翻译成规则。nftables 模式在 K8s 1.31 进入 beta、1.33 正式发布，但默认仍是 iptables。对比两种模式下，1000 个 Service 时的规则数和同步耗时：

```text
### mode=iptables
iptables 规则行数=123  nft 规则行数=290                      # 只有几个 Service
iptables 规则行数=7123  nft 规则行数=11290                   # 1002 个 Service
# 加 1000 个 Service 的 60 秒里：同步 47 次，平均每次 59.2 ms
# 之后 web 扩到 2 个副本（1001 个 Service 的 Endpoints 都变了）的 30 秒里：同步 28 次，平均每次 52.8 ms
# 有 1000 个 Service 时，重启 kube-proxy 后的全量同步：同步 1 次，平均每次 288.7 ms

### mode=nftables
iptables 规则行数=44  nft 规则行数=369
iptables 规则行数=44  nft 规则行数=5869
# 加 1000 个 Service 的 60 秒里：同步 49 次，平均每次 18.3 ms
# 之后 web 扩到 2 个副本的 30 秒里：同步 29 次，平均每次 22.8 ms
# 有 1000 个 Service 时，重启 kube-proxy 后的全量同步：同步 1 次，平均每次 99.8 ms
```

（iptables 模式下 nft 的行数也涨了，是因为 Ubuntu 22.04 的 `iptables` 命令底层用的是 nftables。）

| 1000 个 Service | iptables 模式 | nftables 模式 |
|---|---|---|
| 规则行数 | 约 7000 行 iptables 规则 | 约 5500 行 nft 规则 |
| 平时每次同步 | 53~59 ms | 18~23 ms（约 1/3） |
| 全量同步 | 289 ms | 100 ms |

两点说明：

- **同步耗时决定新 Pod 多久能接到流量**。扩容出来的 Pod 要等 kube-proxy 同步完规则，才会出现在 Service 的后端里。滚动发布时，Endpoints 不停变化，同步一直在跑。
- **iptables 模式下，数据包要按顺序匹配 Service 的规则链**，Service 越多，每个新连接查找越慢；nftables 用 map 查找，基本不随 Service 数增长。这次只有 1000 个 Service，同步耗时的差距已经是 3 倍。Service 到几万个时，iptables 模式一次同步常常要几秒以上。

| 选择 | 适合 | 注意 |
|---|---|---|
| iptables（默认） | Service 不多（几百个以内）的集群 | 规则数随 Service × Endpoints 增长 |
| nftables | Service 多、Endpoints 变化频繁的集群 | 内核 5.13 以上；部分网络插件、NetworkPolicy 实现和依赖 iptables 规则的工具（例如手写的 iptables 规则）要验证兼容性 |
| ipvs | 老集群常用 | 上游已不推荐新集群使用，逐步被 nftables 取代 |
| eBPF 替代 kube-proxy（Cilium 等） | 大规模、要更多可观测性 | 换掉的是整个网络方案，不只是一个参数 |

> **放到广告系统里**
> - **什么时候遇到**：广告平台的集群里跑着几百个微服务，每个都有 Service，还有很多 headless Service 给有状态组件用。大促前批量扩容时，新 Pod 已经 Ready，却过了好一会儿才接到流量。
> - **会看到什么**：kube-proxy 的 `kubeproxy_sync_proxy_rules_duration_seconds` 变大，节点上 `iptables-save | wc -l` 有几万行，kube-proxy 的 CPU 使用率在发布时冲高。
> - **怎么用这个结论**：
>   - 新集群直接用 nftables 模式，老集群在测试环境验证网络插件兼容后迁移。
>   - 把 kube-proxy 的同步耗时接进监控，发布和扩容时重点看。
>   - 清理不用的 Service，不要让规则数无限增长。

## 推荐配置

下面是本章实验得出的、延迟敏感型节点（例如竞价服务的节点池）的 kubelet 配置片段。数值按 4 vCPU、8GB 的节点给，大节点按比例放大：

```yaml
# /var/lib/kubelet/config.yaml（KubeletConfiguration）
cgroupDriver: systemd              # 和 containerd 的 SystemdCgroup = true 一致（9.1）
systemReserved: {cpu: 200m, memory: 500Mi}
kubeReserved:   {cpu: 300m, memory: 500Mi}           # 9.6
evictionHard:
  memory.available: 500Mi          # 默认 100Mi 太小（9.7）
  nodefs.available: 10%
  imagefs.available: 15%
evictionSoft: {memory.available: 1Gi}
evictionSoftGracePeriod: {memory.available: 1m}
cpuManagerPolicy: static           # 改之前先腾空节点、删 cpu_manager_state（9.8）
reservedSystemCPUs: "0"            # 大节点留 1 个完整物理核，例如 "0,N"（N 是 0 的超线程兄弟）
cpuManagerPolicyOptions:
  full-pcpus-only: "true"
allowedUnsafeSysctls: ["net.core.somaxconn", "net.ipv4.tcp_max_syn_backlog"]   # 9.9
```

```yaml
# kube-proxy 配置（kube-system/kube-proxy ConfigMap）
mode: nftables                     # 9.12
conntrack:
  maxPerCore: 65536                # 9.11
```

```yaml
# 竞价服务的 Pod
spec:
  securityContext:
    sysctls:
    - {name: net.core.somaxconn, value: "16384"}
    - {name: net.ipv4.ip_local_port_range, value: "10000 65000"}
  dnsConfig:
    options: [{name: ndots, value: "2"}]        # 9.10
  containers:
  - name: bidder
    resources:                                   # Guaranteed + 整数 CPU（2 的倍数）→ 独占物理核
      requests: {cpu: "4", memory: 4Gi}
      limits:   {cpu: "4", memory: 4Gi}
```

如果节点池不打开 static 策略，延迟敏感服务就只设 `requests.cpu`，或者把 `limits.cpu` 设成平均用量的 2 倍以上（9.3）。

## 本章小结

| 现象 | 根因（内核层面） | 怎么查 | 怎么调 |
|---|---|---|---|
| CPU 使用率不高，p99 很高 | `cpu.max` 配额用完，CFS 限流 | 容器 `cpu.stat` 的 `nr_throttled` | 留余量或不设 limit；线程数对齐只是辅助（9.3） |
| 邻居一忙，自己就慢 | 共享 CPU，调度排队；超线程兄弟争执行单元 | `cpuset.cpus.effective`、调度延迟 | CPU Manager static + full-pcpus-only（9.8） |
| 节点内存紧张时，重要服务先被杀 | `oom_score_adj` 由 QoS 决定；驱逐按超出 request 的量排序 | `oom_score_adj`、Pod 的 `status.reason` | 重要服务做成 Guaranteed，设 PriorityClass（9.4、9.7） |
| 节点自己卡死、kubelet 失联 | kubepods 能用满整个节点 | `kubectl describe node` 的 Allocatable | `kubeReserved`、`systemReserved`、驱逐阈值（9.6） |
| 节点上调了 somaxconn 不生效 | 网络 sysctl 按网络命名空间隔离 | Pod 里 `cat /proc/sys/...` | Pod `securityContext.sysctls`（9.9） |
| DNS 慢、CoreDNS 忙 | ndots:5 的 search 展开 | CoreDNS `log`、NXDOMAIN 占比 | ndots:2、结尾加点、NodeLocal DNSCache（9.10） |
| 偶发超时和 DNS 失败，节点资源都不高 | conntrack 表满 | `dmesg`、`conntrack -S` | kube-proxy `conntrack.maxPerCore`，长连接（9.11） |
| 扩容后新 Pod 很久才接到流量 | kube-proxy 规则同步慢 | `kubeproxy_sync_proxy_rules_duration_seconds` | nftables 模式（9.12） |

**一句话**：K8s 的每个资源字段最后都落到 cgroup、cpuset、oom_score_adj、命名空间里的 sysctl 和 netfilter 上。出问题时，进到节点上直接看这些内核设置的实际值，比读 YAML 更快找到原因。
