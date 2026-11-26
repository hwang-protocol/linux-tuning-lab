#!/bin/bash
# 第 6 章：进程资源限制、systemd 服务调优、追踪工具
source ~/lt/lib.sh
note "1. 文件描述符：三层限制"
run "ulimit -Sn; ulimit -Hn; sysctl fs.nr_open fs.file-max fs.file-nr"
OPEN="python3 -c \"
import os
fds=[]
try:
    while True: fds.append(os.open('/dev/null',os.O_RDONLY))
except OSError as e: print('opened',len(fds),'then:',e)\""
run "$OPEN"
run "ulimit -n 65536 2>&1 || echo 'soft limit cannot exceed hard limit without root'; ulimit -Hn"
run "sudo bash -c 'ulimit -n 200000; $OPEN'"
run "grep 'open files' /proc/\$(pgrep -xo sshd)/limits /proc/1/limits"
run "sudo systemd-run -P --quiet -p LimitNOFILE=200000 bash -c 'ulimit -n'"
run "grep -v '^#' /etc/security/limits.conf | grep . || echo '(limits.conf empty)'; ls /etc/security/limits.d/"

note "2. 其他内核表上限"
run "sysctl kernel.pid_max kernel.threads-max vm.max_map_count fs.inotify.max_user_watches fs.inotify.max_user_instances net.core.somaxconn"
run "ulimit -u; ulimit -l; ulimit -s"

note "3. 用 systemd 一次性把一个延迟敏感服务配好"
sudo tee /etc/systemd/system/lt-demo.service >/dev/null <<'UNIT'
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
UNIT
run "cat /etc/systemd/system/lt-demo.service"
run "sudo systemctl daemon-reload && sudo systemctl start lt-demo && sleep 2 && systemctl is-active lt-demo"
run "P=\$(systemctl show -p MainPID --value lt-demo); ps -o pid,cls,rtprio,ni,psr,comm -p \$P; taskset -cp \$P; chrt -p \$P; grep -E 'open files|locked memory' /proc/\$P/limits; cat /proc/\$P/oom_score_adj"
run "cat /sys/fs/cgroup/system.slice/lt-demo.service/memory.max"
run "sudo systemctl stop lt-demo; sudo rm /etc/systemd/system/lt-demo.service; sudo systemctl daemon-reload; echo removed"

note "4. strace 的代价：ptrace 会让每个系统调用变慢"
run "dd if=/dev/zero of=/dev/null bs=512 count=500000 2>&1 | tail -n 1"
run "strace -c -o /tmp/st.txt dd if=/dev/zero of=/dev/null bs=512 count=500000 2>&1 | tail -n 1; head -n 8 /tmp/st.txt"
run "sudo perf trace -s -o /tmp/pt.txt dd if=/dev/zero of=/dev/null bs=512 count=500000 2>&1 | tail -n 1; grep -A6 'syscall ' /tmp/pt.txt | head -n 7"
run "sudo perf stat -e 'syscalls:sys_enter_*' -- dd if=/dev/zero of=/dev/null bs=512 count=500000 2>&1 | sort -k1 -n -r | head -n 6"

note "5. ftrace（trace-cmd）：看内核里到底走了哪些函数"
run "sudo trace-cmd record -q -p function_graph -g do_sys_openat2 --max-graph-depth 3 -F cat /etc/hostname >/dev/null 2>&1; sudo trace-cmd report 2>/dev/null | grep -v '^CPU\|^cpus=' | head -n 25"
note "5b. 事件追踪：调度切换"
taskset -c 3 stress-ng --cpu 2 -t 5 -q & sleep 1
run "sudo trace-cmd record -q -e sched:sched_switch -M 8 sleep 1 >/dev/null 2>&1; sudo trace-cmd report 2>/dev/null | grep sched_switch | head -n 6"
wait
run "sudo rm -f trace.dat*; ls /sys/kernel/tracing/available_tracers >/dev/null && cat /sys/kernel/tracing/available_tracers"

note "6. perf 进阶：缓存未命中最多的函数、off-CPU 的原因"
run "sudo perf record -e dTLB-load-misses -c 10000 -o /tmp/tlb.data ~/lt/tlb 1024 0 2>&1 | grep mode=; sudo perf report -i /tmp/tlb.data --stdio --sort symbol 2>/dev/null | grep '%' | head -n 4"
run "sudo perf record -e sched:sched_switch -g -o /tmp/off.data -- dd if=/dev/urandom of=/home/ubuntu/o.bin bs=1M count=200 oflag=direct 2>&1 | tail -n 1; sudo perf report -i /tmp/off.data --stdio --no-children --sort comm,symbol 2>/dev/null | grep -v '^#' | grep . | head -n 14; rm -f /home/ubuntu/o.bin"
