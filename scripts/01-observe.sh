#!/bin/bash
# 第 1 章：观测。先在空闲时看一遍，再制造负载，看每个工具怎么反映出来
source ~/lt/lib.sh
note "1. 机器概况"
run "uptime"
run "nproc; lscpu | egrep 'Model name|Socket|Core|Thread|NUMA|L1d|L2|L3'"
run "free -h"
run "cat /proc/loadavg"

note "2. 空闲基线：vmstat / mpstat"
run "vmstat 1 3"
run "mpstat -P ALL 1 1 | tail -n 6"

note "3. CPU 负载：6 个计算进程抢 4 个 vCPU"
stress-ng --cpu 6 --timeout 25 -q & sleep 3
run "uptime"
run "vmstat 1 3"
run "mpstat -P ALL 1 1 | tail -n 6"
run "pidstat -u 1 1 | head -n 12"
run "cat /proc/pressure/cpu"
run "sudo runqlat-bpfcc -m 5 1"
run "top -b -n 1 -o %CPU | head -n 15"
wait

note "4. 上下文切换风暴：管道来回传消息"
stress-ng --pipe 4 --timeout 12 -q & sleep 2
run "vmstat 1 3"
run "pidstat -w 1 1 | sort -k5 -n -r | head -n 8"
wait

note "5. 磁盘负载：fio 随机写"
fio --name=w --filename=/tmp/fio.obs --size=1G --rw=randwrite --bs=4k --iodepth=32 --ioengine=libaio --direct=1 --time_based --runtime=15 >/dev/null 2>&1 & sleep 3
run "iostat -xz 1 2 | tail -n 5"
run "vmstat 1 3"
run "cat /proc/pressure/io"
run "sudo biolatency-bpfcc -m 3 1"
wait; rm -f /tmp/fio.obs

note "6. 内存压力：在 1.5G 限额的 cgroup 里申请 2G"
run "sudo systemd-run --quiet --wait --collect -p MemoryMax=1500M -p MemorySwapMax=0 stress-ng --vm 1 --vm-bytes 2G --timeout 8 -q; echo done"
run "cat /proc/pressure/memory"
run "sudo dmesg | grep -i -m3 'killed process\|oom-kill'"

note "7. perf：计数器 + 采样热点"
run "sudo perf stat -e task-clock,context-switches,cpu-migrations,page-faults,cycles,instructions,branch-misses -- stress-ng --cpu 1 --cpu-method matrixprod --timeout 3 -q"
run "sudo perf stat -e cycles,instructions,LLC-load-misses,dTLB-load-misses -- stress-ng --vm 1 --vm-bytes 2G --vm-method rand-set --timeout 3 -q"
run "sudo perf record -F 999 -g -o /tmp/perf.data -- stress-ng --cpu 1 --cpu-method fft --timeout 3 -q 2>&1 | tail -n 2"
run "sudo perf report -i /tmp/perf.data --stdio --no-children --sort comm,dso,symbol 2>/dev/null | grep -v '^#' | grep '%' | head -n 8"

note "8. 网络计数：ss / nstat"
run "ss -s"
run "nstat -az | egrep 'TcpRetransSegs|TcpExtListenOverflows|TcpExtTCPTimeouts|UdpRcvbufErrors|UdpInErrors'"
run "sar -n DEV 1 1 | egrep 'IFACE|enp39s0' | head -n 2"
