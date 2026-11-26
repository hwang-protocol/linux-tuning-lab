# 第 6 章：资源限制、systemd 服务调优与追踪工具

> 前几章调的是"内核怎么分资源"，这一章调的是"一个进程被允许用多少资源"，以及**怎样把前面所有调优固化到一个服务上**。最后介绍几种追踪工具，以及它们各自的代价。

环境：c7i.xlarge，Ubuntu 22.04。
原始记录：[raw/06-limits-trace.txt](raw/06-limits-trace.txt)、[raw/06b-fd-root+07a.txt](raw/06b-fd-root+07a.txt)；脚本：[scripts/06-limits-trace.sh](scripts/06-limits-trace.sh)、[scripts/06b-fd-root.sh](scripts/06b-fd-root.sh)。

---

## 6.1 文件描述符：三层限制

"Too many open files" 是服务器上最常见的错误之一。一个 fd 能不能打开，要过三道关：

```text
$ ulimit -Sn; ulimit -Hn; sysctl fs.nr_open fs.file-max fs.file-nr
1024                                   ← 软限制（进程当前生效的值）
1048576                                ← 硬限制（普通用户能把软限制调到的最大值）
fs.nr_open = 1048576                   ← 单个进程的绝对上限（root 也不能超过）
fs.file-max = 9223372036854775807      ← 全系统 fd 总数上限（新内核几乎无限）
fs.file-nr = 960	0	9223372036854775807   ← 已分配 / 空闲 / 上限
```

### 实验：一直打开 /dev/null 直到失败

```text
$ python3 /tmp/openmax.py                    # 默认软限制 1024
opened 1021 then: [Errno 24] Too many open files: '/dev/null'

$ ulimit -n 65536; ulimit -n; python3 /tmp/openmax.py    # 普通用户提高软限制（不超过硬限制）
65536
opened 65533 then: [Errno 24] Too many open files: '/dev/null'

$ ulimit -n 2000000                          # 超过硬限制
bash: line 1: ulimit: open files: cannot modify limit: Operation not permitted

$ sudo bash -c 'ulimit -n 200000; ulimit -n; python3 /tmp/openmax.py'   # root 可以提高硬限制
200000
opened 199997 then: [Errno 24] Too many open files: '/dev/null'

$ sudo bash -c 'ulimit -n 2000000'           # root 也不能超过 fs.nr_open
bash: line 1: ulimit: open files: cannot modify limit: Operation not permitted
```

（打开数比限制少 3，是因为 stdin/stdout/stderr 已经占了 0、1、2。）

### 不同进程的限制不一样

```text
$ grep 'open files' /proc/$(pgrep -xo sshd)/limits /proc/1/limits
/proc/664/limits:Max open files            1024                 524288               files
/proc/1/limits:Max open files            1048576              1048576              files

$ sudo systemd-run -P --quiet -p LimitNOFILE=200000 bash -c 'ulimit -n'
200000

$ grep -v '^#' /etc/security/limits.conf | grep . || echo '(limits.conf empty)'
(limits.conf empty)
```

**最常见的坑**：在 `/etc/security/limits.conf` 里改了 `nofile`，重新登录 `ulimit -n` 也变了，但服务还是报 Too many open files。原因是 `limits.conf` 由 PAM 在**登录会话**时生效，**systemd 启动的服务不经过 PAM**，用的是 unit 文件里的 `LimitNOFILE=`（默认软 1024 / 硬 524288）。

| 改哪里 | 对谁生效 |
|---|---|
| `ulimit -n`（shell 里） | 当前 shell 及其子进程 |
| `/etc/security/limits.conf` | PAM 登录会话（ssh、su、login） |
| systemd unit `LimitNOFILE=` | 这个服务 |
| `/etc/systemd/system.conf` 的 `DefaultLimitNOFILE=` | 所有 systemd 服务的默认值 |
| `fs.nr_open` | 单进程上限的天花板 |
| `fs.file-max` | 全系统 |
| 程序里 `setrlimit()` | 程序自己（不能超过硬限制） |

**为什么默认软限制还是 1024**：老程序用 `select()`，它只能处理编号小于 1024 的 fd（`FD_SETSIZE`），fd 编号超过 1024 会内存越界。所以 systemd 把软限制保持 1024、硬限制放高，让用 `epoll` 的新程序自己调高。

> **放到广告系统里**
> - **什么时候遇到**：竞价服务和几十个 ADX 都保持着长连接，再加上访问 Redis、特征服务的连接池，平时连接数一千出头。大促流量一涨，日志里开始刷 `Too many open files`，新请求全部失败。运维在 `/etc/security/limits.conf` 里把 nofile 调到了 100 万，重新登录 `ulimit -n` 也显示 100 万，服务重启后照样报错。
> - **会看到什么**：`/proc/<pid>/limits` 里服务进程的 `Max open files` 还是 1024。服务是 systemd 启动的，不经过 PAM，`limits.conf` 对它无效。
> - **怎么用这个结论**：服务的 fd 上限写在 unit 文件的 `LimitNOFILE=` 里。验证时看运行中进程的 `/proc/<pid>/limits`，不要看自己 shell 里的 `ulimit -n`。

---

## 6.2 其他内核表上限

```text
$ sysctl kernel.pid_max kernel.threads-max vm.max_map_count fs.inotify.max_user_watches fs.inotify.max_user_instances net.core.somaxconn
kernel.pid_max = 4194304
kernel.threads-max = 61899
vm.max_map_count = 65530
fs.inotify.max_user_watches = 60531
fs.inotify.max_user_instances = 128
net.core.somaxconn = 4096

$ ulimit -u; ulimit -l; ulimit -s
30949        ← 每用户最大进程/线程数
995844       ← 可锁定内存（KB）
8192         ← 栈大小（KB）
```

| 参数 | 撞到上限时的症状 | 典型需求 |
|---|---|---|
| `ulimit -u` / `kernel.threads-max` | `fork: Resource temporarily unavailable`、Java `unable to create native thread` | 线程多的 Java 应用 |
| `vm.max_map_count` | mmap 失败，Elasticsearch 启动检查报错 | ES 要求 262144 |
| `fs.inotify.max_user_watches` | IDE、文件同步工具、`tail -f` 报 "no space left on device"（其实是 watch 用完） | 开发机常设 524288 |
| `fs.inotify.max_user_instances` | Kubernetes 节点上大量 Pod 时报错 | 8192 |
| `ulimit -l`（memlock） | `mlock` 失败，DPDK/RDMA/低延迟程序启动失败 | `unlimited` |
| `ulimit -s` | 深递归栈溢出 | 一般不改 |

> **放到广告系统里**
> - **什么时候遇到**：
>   - 一个老的 Java 竞价服务，每个下游调用都新开线程。流量高峰时报 `unable to create native thread`。
>   - 投放日志检索、报表用的 Elasticsearch，新机器上启动检查不通过。
>   - 跑满 Pod 的 K8s 节点上，新的 Pod 报 inotify 相关的错误。
> - **会看到什么**：错误信息看起来像是"内存不够"或"磁盘满了"，其实是撞到了表格里某一项内核表上限。
> - **怎么用这个结论**：看到 `Resource temporarily unavailable`、`no space left on device` 但内存、磁盘都还有空间时，对照这张表查是哪个上限。新机器的初始化脚本里把业务需要的上限一次配好。

---

## 6.3 用一个 systemd unit 把所有调优固化下来

前几章用到的调优（绑核、实时调度、内存锁定、fd 上限、内存上限、OOM 保护），都可以写进一个 unit 文件：

```text
$ cat /etc/systemd/system/lt-demo.service
[Unit]
Description=Latency-sensitive demo service

[Service]
ExecStart=/usr/bin/stress-ng --cpu 1 --cpu-load 10 --timeout 60 -q
CPUAffinity=3
CPUSchedulingPolicy=fifo
CPUSchedulingPriority=50
Nice=-5
IOSchedulingClass=realtime
LimitNOFILE=1048576
LimitMEMLOCK=infinity
MemoryMax=512M
OOMScoreAdjust=-900

$ sudo systemctl daemon-reload && sudo systemctl start lt-demo && sleep 2 && systemctl is-active lt-demo
active

$ P=$(systemctl show -p MainPID --value lt-demo)
$ ps -o pid,cls,rtprio,ni,psr,comm -p $P; taskset -cp $P; chrt -p $P; grep -E 'open files|locked memory' /proc/$P/limits; cat /proc/$P/oom_score_adj
    PID CLS RTPRIO  NI PSR COMMAND
  16346  FF     50   -   3 stress-ng
pid 16346's current affinity list: 3
pid 16346's current scheduling policy: SCHED_FIFO
pid 16346's current scheduling priority: 50
Max open files            1048576              1048576              files
Max locked memory         unlimited            unlimited            bytes
-1000

$ cat /sys/fs/cgroup/system.slice/lt-demo.service/memory.max
536870912
```

每一项都生效了：在 CPU 3 上（PSR 3）、SCHED_FIFO 50、fd 上限 1048576、内存锁定无限制、cgroup 内存上限 512 MB。

> 注意 `oom_score_adj` 显示的是 -1000 而不是我们设的 -900。systemd 启动进程时设的是 -900，之后被改成了 -1000，最可能是 stress-ng 启动后自己调整了 OOM 分数（stress-ng 会主动管理自己和子进程的 oom_score_adj）。**程序启动后可能自己改这些设置**——验证调优要看运行中的进程，不能只看配置文件。

（`ps` 的 NI 列显示 `-`，是因为实时进程不使用 nice 值。）

常用的 systemd 调优属性：

| 类别 | 属性 | 对应前面章节 |
|---|---|---|
| CPU | `CPUAffinity=`、`AllowedCPUs=`（cgroup cpuset）、`CPUSchedulingPolicy=`、`CPUSchedulingPriority=`、`Nice=`、`CPUQuota=`、`CPUWeight=` | 第 2 章 |
| 内存 | `MemoryMax=`、`MemoryHigh=`、`MemorySwapMax=`、`LimitMEMLOCK=`、`OOMScoreAdjust=` | 第 3 章 |
| I/O | `IOWeight=`、`IOReadBandwidthMax=`、`IOWriteIOPSMax=`、`IOSchedulingClass=` | 第 4 章 |
| 限制 | `LimitNOFILE=`、`LimitNPROC=`、`LimitRTPRIO=`、`TasksMax=` | 本章 |
| NUMA | `NUMAPolicy=`、`NUMAMask=` | 第 3 章 |

| 用 systemd 固化调优 | 说明 |
|---|---|
| Pros | 配置和服务放在一起，可以版本管理；重启、崩溃自动拉起后设置不丢；`systemctl show` 可以查询 |
| Cons | 只管这个服务的进程；内核全局参数（sysctl、启动参数）还要另外配 |
| 修改方式 | 不要直接改发行版自带的 unit，用 `systemctl edit 服务名` 生成 drop-in 覆盖文件 |

> **放到广告系统里**
> - **什么时候遇到**：大促前紧急扩容一批竞价机器。新机器上线后，延迟总是比老机器差一截，偶尔还报 `Too many open files`。查下来发现，老机器上的 fd 上限、OOM 保护、CPU 绑定，都是几年前有人登录上去手工调的，没有写进任何配置。
> - **会看到什么**：同样的代码，新老机器上 `/proc/<pid>/limits`、`oom_score_adj`、`taskset -cp` 的结果都不一样。
> - **怎么用这个结论**：一个服务需要的进程级设置都写进它的 unit 文件，内核级的写进 sysctl 配置文件或 tuned 预设，一起放进版本管理和机器初始化流程。验证时像实验里这样，看运行中的进程。

---

## 6.4 strace 的代价

strace 用 `ptrace` 实现：被跟踪的进程每次系统调用都要停下来，切换到 strace 进程，再切回来。

```text
### 不跟踪：dd 用 512 字节小块拷贝 256 MB（100 万次 read/write）
$ dd if=/dev/zero of=/dev/null bs=512 count=500000
256000000 bytes (256 MB, 244 MiB) copied, 0.142497 s, 1.8 GB/s

### strace -c
$ strace -c -o /tmp/st.txt dd if=/dev/zero of=/dev/null bs=512 count=500000
256000000 bytes (256 MB, 244 MiB) copied, 12.6659 s, 20.2 MB/s
% time     seconds  usecs/call     calls    errors syscall
------ ----------- ----------- --------- --------- ----------------
 50.62    0.913411           1    500003           read
 49.36    0.890671           1    500003           write

### perf trace -s（基于内核 tracepoint）
$ sudo perf trace -s -o /tmp/pt.txt dd if=/dev/zero of=/dev/null bs=512 count=500000
256000000 bytes (256 MB, 244 MiB) copied, 2.37355 s, 108 MB/s
   syscall            calls  errors  total       min       avg       max       stddev
   read              496948      0   606.196     0.001     0.001     0.199      0.07%
   write             496094      0   585.925     0.001     0.001     0.049      0.06%

### perf stat 只计数
$ sudo perf stat -e 'syscalls:sys_enter_*' -- dd if=/dev/zero of=/dev/null bs=512 count=500000
256000000 bytes (256 MB, 244 MiB) copied, 0.184469 s, 1.4 GB/s
            500003      syscalls:sys_enter_write
            500003      syscalls:sys_enter_read
```

| 工具 | dd 耗时 | 变慢倍数 | 原理 |
|---|---|---|---|
| 不跟踪 | 0.14 s | 1× | |
| perf stat（只计数） | 0.18 s | 1.3× | 内核里计数器 +1 |
| perf trace -s | 2.37 s | 17× | 每个事件写入环形缓冲区，用户态汇总 |
| **strace -c** | **12.67 s** | **89×** | 每次系统调用两次上下文切换 |

**不要在生产环境对高频系统调用的进程长时间 strace**——它能让服务慢近百倍。只想知道"调用了什么、各多少次"时，用 `perf stat -e 'syscalls:sys_enter_*'` 几乎没有开销。还要注意 perf trace 的计数（496948）比实际（500003）少，说明高频事件下缓冲区溢出丢了事件。

> **放到广告系统里**
> - **什么时候遇到**：线上竞价服务出现异常，值班同学登录一台机器，对服务进程执行 `strace -p` 看它在调什么。
> - **会看到什么**：这台机器的处理速度立刻掉了几十倍，请求大面积超时，健康检查失败后被负载均衡摘掉，剩下的机器分到更多流量。原本的小问题变成了更大的事故。
> - **怎么用这个结论**：在线服务上先用 `perf stat -e 'syscalls:sys_enter_*'` 计数，或者用 `perf record` 采样，开销都很小。确实要用 strace 时，先把这台机器从负载均衡里摘下来，只跟踪几秒，用 `-e` 只看关心的系统调用。

---

## 6.5 ftrace / trace-cmd：看内核里走了哪些函数

ftrace 是内核自带的追踪框架，`trace-cmd` 是它的命令行前端。

### function_graph：一个 openat 系统调用在内核里的调用树

```text
$ sudo trace-cmd record -q -p function_graph -g do_sys_openat2 --max-graph-depth 3 -F cat /etc/hostname
$ sudo trace-cmd report
     cat-16426 [000]  3097.162055: funcgraph_entry:                   |  do_sys_openat2() {
     cat-16426 [000]  3097.162055: funcgraph_entry:                   |    getname() {
     cat-16426 [000]  3097.162055: funcgraph_entry:        1.043 us   |      getname_flags.part.0();
     cat-16426 [000]  3097.162057: funcgraph_exit:         1.407 us   |    }
     cat-16426 [000]  3097.162057: funcgraph_entry:                   |    get_unused_fd_flags() {
     cat-16426 [000]  3097.162057: funcgraph_entry:        0.350 us   |      alloc_fd();
     cat-16426 [000]  3097.162057: funcgraph_exit:         0.593 us   |    }
     cat-16426 [000]  3097.162058: funcgraph_entry:                   |    do_filp_open() {
     cat-16426 [000]  3097.162058: funcgraph_entry:        6.783 us   |      path_openat();
     cat-16426 [000]  3097.162065: funcgraph_exit:         7.058 us   |    }
     cat-16426 [000]  3097.162065: funcgraph_entry:        0.138 us   |    fd_install();
     cat-16426 [000]  3097.162065: funcgraph_entry:                   |    putname() {
     cat-16426 [000]  3097.162065: funcgraph_entry:        0.152 us   |      kmem_cache_free();
     cat-16426 [000]  3097.162065: funcgraph_exit:         0.485 us   |    }
     cat-16426 [000]  3097.162066: funcgraph_exit:       + 10.578 us  |  }
```

一次 `open()` 用了 10.6µs，其中 7µs 花在 `path_openat`（路径查找）。参数说明：

- `-p function_graph`：记录函数调用树和每个函数的耗时
- `-g do_sys_openat2`：只追踪这个函数及其子函数
- `--max-graph-depth 3`：只展开 3 层
- `-F cat ...`：只追踪这一条命令

### 事件追踪：调度切换

两个计算进程绑在同一个核上：

```text
$ sudo trace-cmd record -q -e sched:sched_switch -M 8 sleep 1     # -M 8 = 只记录 CPU 3（位掩码 1000）
$ sudo trace-cmd report | grep sched_switch | head
 stress-ng-16434 [003]  3100.518736: sched_switch:  stress-ng:16434 [120] R ==> stress-ng:16433 [120]
 stress-ng-16433 [003]  3100.521734: sched_switch:  stress-ng:16433 [120] R ==> stress-ng:16434 [120]
 stress-ng-16434 [003]  3100.524735: sched_switch:  stress-ng:16434 [120] R ==> kworker/3:0:15893 [120]
 kworker/3:0-15893 [003] 3100.524739: sched_switch: kworker/3:0:15893 [120] W ==> stress-ng:16433 [120]
```

- 两个 stress-ng 每 **3ms** 轮换一次（.518736 → .521734 → .524735）——这就是 CFS/EEVDF 在这台机器上的时间片。
- `R`：被切走时仍处于可运行状态（被抢占）；`W`：被切走时在等待（kworker 做完活后主动睡下）。
- `[120]` 是内核优先级（nice 0 = 120）。

> 直接看 `/sys/kernel/tracing` 时用户要有权限（脚本里 `ls` 那步报 Permission denied，因为没用 sudo）。

| 工具 | 适合 | 开销 |
|---|---|---|
| ftrace function | 看内核函数调用链 | 追踪所有函数时很大，要用 `-g` / filter 限制范围 |
| ftrace events | 调度、中断、块设备、网络事件 | 低 |
| perf | 采样 + 计数 + tracepoint | 采样很低 |
| strace | 快速看一个进程的系统调用参数 | 很高 |
| bpftrace / bcc | 在内核里聚合（直方图），自定义逻辑 | 低（需要匹配的版本，见第 1 章） |

> **放到广告系统里**
> - **什么时候遇到**：竞价服务大部分请求很快，但有极少数请求在某个阶段卡了 3ms，而这段代码只是一次普通的计算。应用日志、perf 采样都看不出原因。
> - **会看到什么**：用 `sched:sched_switch` 事件只记录竞价线程所在的 CPU，可以看到它在那 3ms 里被切走了，以及切换到了哪个进程。比如是一个 kworker，或是每分钟跑一次的监控采集脚本。
> - **怎么用这个结论**：偶发的、毫秒级的卡顿，采样工具很难抓到，用调度事件追踪看"这段时间 CPU 上到底是谁"。找到干扰源以后，用第 2 章、第 7 章的办法把它挪走。

---

## 6.6 perf 进阶：缓存未命中的位置、off-CPU 的原因

### TLB 未命中发生在哪个函数

```text
$ sudo perf record -e dTLB-load-misses -c 10000 -o /tmp/tlb.data ~/lt/tlb 1024 0
mode=0 size=1024MB touch=0.386s random_50M=0.777s (15.5 ns/access)
$ sudo perf report -i /tmp/tlb.data --stdio --sort symbol
    99.44%  [.] main
     0.52%  [.] 0x00000000001a713a
```

`-e dTLB-load-misses -c 10000`：每发生 1 万次 TLB 未命中采样一次。结果 99.44% 在 `main`（随机访问的循环）。对真实程序，这能直接定位"哪个函数的内存访问模式不好"。

### off-CPU 分析：进程不在 CPU 上的时候在等什么

`perf top` 只能看到"在 CPU 上做什么"。程序慢，往往是因为**不在 CPU 上**（等 I/O、等锁）。记录每次调度切出时的调用栈：

```text
$ sudo perf record -e sched:sched_switch -g -o /tmp/off.data -- dd if=/dev/urandom of=/home/ubuntu/o.bin bs=1M count=200 oflag=direct
[ perf record: Captured and wrote 0.062 MB /tmp/off.data (201 samples) ]
$ sudo perf report -i /tmp/off.data --stdio --no-children --sort comm,symbol
   100.00%  dd       [k] __schedule
            ---__schedule
               schedule
               |--99.50%--schedule_timeout
               |          io_schedule_timeout
               |          blk_io_schedule
               |          __iomap_dio_rw
               |          iomap_dio_rw
               |          ext4_dio_write_iter
               |          ext4_file_write_iter
               |          vfs_write
               |          ksys_write
```

200 次写，就有约 200 次切出（201 个样本），99.5% 的切出都是 `ext4_dio_write_iter → blk_io_schedule`：**dd 在等 direct I/O 写盘完成**。如果看到的是 `futex_wait`，就是在等锁；`tcp_recvmsg` 是在等网络数据。

> **放到广告系统里**
> - **什么时候遇到**：竞价服务压测时 QPS 上到某个值就上不去了，CPU 只用了 30%，加线程也没用。`perf top` 里看不到任何明显的热点函数。
> - **会看到什么**：off-CPU 分析告诉你线程不在 CPU 上的时候在等什么：
>   - 大部分切出在 `futex_wait`：线程在抢锁，比如所有线程共用一个频控计数器或一个连接池。
>   - 大部分在 `tcp_recvmsg` 或 `epoll_wait`：在等下游，比如 Redis 或特征服务慢了。
>   - 大部分在磁盘写入相关的函数：在等同步写日志。
> - **怎么用这个结论**："CPU 不高但就是快不起来"的问题，`perf top` 看不出原因，要做 off-CPU 分析。它能直接告诉你下一步该去看锁、看下游还是看磁盘。

---

## 本章小结

| 问题 | 查看 | 解决 |
|---|---|---|
| Too many open files | `/proc/PID/limits` | systemd `LimitNOFILE=`（服务）、limits.conf（登录会话） |
| 无法创建线程 | `ulimit -u`、`kernel.threads-max`、`TasksMax=` | 调大 |
| mlock 失败 | `ulimit -l` | `LimitMEMLOCK=infinity` |
| 调优设置重启后丢了 | — | 写进 systemd unit / drop-in |
| 想看系统调用 | — | 计数用 `perf stat -e 'syscalls:*'`，看参数用 strace（短时间） |
| 想看内核里在干什么 | — | `trace-cmd -p function_graph -g 函数名` |
| 程序慢但 CPU 不高 | — | off-CPU 分析：`perf record -e sched:sched_switch -g` |
