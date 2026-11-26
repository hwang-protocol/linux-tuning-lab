#!/bin/bash
# 第 2 章（上）：CPU 调优，不需要重启的部分
source ~/lt/lib.sh
CT="sudo cyclictest -m -q -i 200 -D 10"   # 每 200us 醒一次，跑 10 秒，只打印汇总

note "1. 拓扑与频率"
run "lscpu -e"
run "cat /sys/devices/system/cpu/cpu{0,1}/topology/thread_siblings_list"
run "ls /sys/devices/system/cpu/cpu0/cpufreq 2>&1; grep MHz /proc/cpuinfo"

note "2. C-state（CPU 空闲时的省电深度）"
run "cat /sys/devices/system/cpu/cpuidle/current_driver"
run "for s in /sys/devices/system/cpu/cpu3/cpuidle/state*; do printf '%s %-5s latency=%sus usage=%s\n' \$(basename \$s) \$(cat \$s/name) \$(cat \$s/latency) \$(cat \$s/usage); done"
note "2a. 允许深睡（--laptop 不锁 /dev/cpu_dma_latency）"
run "$CT -t1 -a3 -p90 --laptop"
run "for s in /sys/devices/system/cpu/cpu3/cpuidle/state*; do printf '%s %-5s usage=%s\n' \$(basename \$s) \$(cat \$s/name) \$(cat \$s/usage); done"
note "2b. 禁止深睡（cyclictest 默认往 /dev/cpu_dma_latency 写 0）"
run "$CT -t1 -a3 -p90"
note "2c. 也可以手动关掉某个 C-state"
run "echo 1 | sudo tee /sys/devices/system/cpu/cpu3/cpuidle/state3/disable; cat /sys/devices/system/cpu/cpu3/cpuidle/state3/{name,disable}"
run "$CT -t1 -a3 -p90 --laptop"
run "echo 0 | sudo tee /sys/devices/system/cpu/cpu3/cpuidle/state3/disable"

note "3. 调度抖动：后台满载时，一个普通线程要等多久"
run "$CT -t1 -a3 -p0"
stress-ng --cpu 8 --timeout 40 -q &
sleep 1
note "3a. 满载 + 普通调度（SCHED_OTHER）"
run "$CT -t1 -a3 -p0"
note "3b. 满载 + 实时调度（SCHED_FIFO 优先级 90）"
run "$CT -t1 -a3 -p90"
wait
note "3c. 满载但噪声绑在核 0/2，测量线程独占核 3"
taskset -c 0,2 stress-ng --cpu 8 --timeout 15 -q &
sleep 1
run "$CT -t1 -a3 -p0"
wait

note "4. 超线程：同一物理核上的兄弟线程会互相拖慢"
SB="stress-ng --cpu 1 --cpu-method matrixprod --metrics-brief -t 6 --taskset 3 2>&1 | grep -E ' cpu +[0-9]'"
run "$SB"
taskset -c 1 stress-ng --cpu 1 --cpu-method matrixprod -t 8 -q & sleep 1
note "4a. 兄弟线程 cpu1 也在算"
run "$SB"
wait
taskset -c 0 stress-ng --cpu 1 --cpu-method matrixprod -t 8 -q & sleep 1
note "4b. 别的物理核 cpu0 在算"
run "$SB"
wait

note "5. nice：同一个核上，nice 0 和 nice 19 怎么分 CPU"
taskset -c 1 stress-ng --cpu 1 -t 8 -q &
taskset -c 1 nice -n 19 stress-ng --cpu 1 -t 8 -q &
sleep 2
run "ps -o pid,ni,psr,pcpu,comm -C stress-ng --sort=-pcpu | head -n 5"
run "pidstat -u -C stress-ng 2 1 | grep Average"
wait

note "6. 实时调度的保险丝：sched_rt_runtime_us"
run "sysctl kernel.sched_rt_period_us kernel.sched_rt_runtime_us"
sudo taskset -c 1 chrt -f 50 stress-ng --cpu 1 -t 8 -q &
sleep 2
run "ps -eo pid,cls,rtprio,psr,comm | grep -E 'CLS|stress-ng'"
run "pidstat -u -C stress-ng 3 1 | grep Average"
wait

note "7. cgroup v2：CPUQuota（cpu.max）和 AllowedCPUs（cpuset）"
sudo systemd-run --unit=lt-quota -p CPUQuota=50% -p AllowedCPUs=2 stress-ng --cpu 1 -t 10 -q
sleep 4
run "systemctl show lt-quota -p CPUQuotaPerSecUSec -p AllowedCPUs"
run "cat /sys/fs/cgroup/system.slice/lt-quota.service/cpu.max /sys/fs/cgroup/system.slice/lt-quota.service/cpuset.cpus"
run "pidstat -u -C stress-ng 3 1 | grep Average"
run "cat /sys/fs/cgroup/system.slice/lt-quota.service/cpu.stat"
sleep 4

note "8. 上下文切换的代价：两个进程同核 vs 跨核"
run "perf bench sched pipe -l 200000 2>&1 | tail -n 3"
run "taskset -c 1 perf bench sched pipe -l 200000 2>&1 | tail -n 3"
run "perf bench sched pipe -l 200000 -T 2>&1 | tail -n 3"

note "9. 系统调用开销与 CPU 漏洞缓解（重启前基线）"
run "grep -r . /sys/devices/system/cpu/vulnerabilities/ | sed 's#.*/##'"
run "perf bench syscall basic 2>&1 | tail -n 2"
run "perf bench syscall getpgid 2>&1 | tail -n 2"

note "10. 时钟中断：空闲 / 忙时每个核每秒多少次 LOC"
loc() { grep LOC /proc/interrupts; }
run "a=\$(grep LOC /proc/interrupts); sleep 5; b=\$(grep LOC /proc/interrupts); echo \$a; echo \$b"
taskset -c 3 stress-ng --cpu 1 -t 8 -q & sleep 1
run "a=\$(grep LOC /proc/interrupts); sleep 5; b=\$(grep LOC /proc/interrupts); echo \$a; echo \$b"
wait

note "11. perf sched：谁在等 CPU、等了多久"
stress-ng --cpu 6 --timeout 6 -q & sleep 1
run "sudo perf sched record -o /tmp/sched.data -- sleep 3 2>&1 | tail -n 1"
wait
run "sudo perf sched latency -i /tmp/sched.data --sort max 2>/dev/null | head -n 12"
