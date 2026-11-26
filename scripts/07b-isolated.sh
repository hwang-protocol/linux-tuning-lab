#!/bin/bash
# 第 7 章（二）：重启后验证隔离效果
source ~/lt/lib.sh
run "cat /proc/cmdline | sed 's/root=[^ ]*/root=.../'"
run "cat /sys/devices/system/cpu/isolated /sys/devices/system/cpu/nohz_full"
run "for c in 0 1 2 3; do printf 'cpu%s threads=%s\n' \$c \$(ps -eLo psr | awk -v c=\$c '\$1==c' | wc -l); done"
run "ps -eo pid,psr,comm | grep -E 'rcuo|rcu_' | head -n 8"
run "for i in \$(awk -F: '/PCI-MSIX/ {print \$1}' /proc/interrupts); do echo irq\$i affinity=\$(cat /proc/irq/\$i/smp_affinity_list) effective=\$(cat /proc/irq/\$i/effective_affinity_list); done"

note "1. 不绑核的负载不会跑到隔离核上"
stress-ng --cpu 8 --timeout 30 -q & sleep 2
run "mpstat -P ALL 1 2 | grep Average"
note "2. 满载时，隔离核 3 上的普通线程"
run "sudo cyclictest -m -q -i 200 -D 15 -t1 -a3 --policy=other 2>&1 | grep T:"
run "sudo cyclictest -m -q -i 200 -D 15 -t1 -a3 -p90 2>&1 | grep T:"
wait

note "3. nohz_full：核上只有一个任务时，时钟中断几乎停掉"
taskset -c 3 stress-ng --cpu 1 -t 10 -q & sleep 2
run "a=\$(grep LOC /proc/interrupts); sleep 5; b=\$(grep LOC /proc/interrupts); echo \$a; echo \$b"
wait
taskset -c 3 stress-ng --cpu 2 -t 10 -q & sleep 2
note "3b. 核上有两个任务时，时钟中断又回来了"
run "a=\$(grep LOC /proc/interrupts); sleep 5; b=\$(grep LOC /proc/interrupts); echo \$a; echo \$b"
wait

note "4. 坑：隔离核之间没有负载均衡"
taskset -c 1,3 stress-ng --cpu 2 -t 10 -q & sleep 3
run "ps -o pid,psr,pcpu,comm -C stress-ng"
run "mpstat -P 1,3 1 2 | grep Average"
wait
note "4b. 对照：普通核 0,2 之间会自动均衡"
taskset -c 0,2 stress-ng --cpu 2 -t 10 -q & sleep 3
run "ps -o pid,psr,pcpu,comm -C stress-ng"
wait

note "5. 漏洞缓解开着时的系统调用开销（基线）"
run "perf bench syscall basic 2>&1 | tail -n 2"
run "taskset -c 0 perf bench sched pipe -l 300000 2>&1 | tail -n 2"
run "dd if=/dev/zero of=/dev/null bs=64 count=3000000 2>&1 | tail -n 1"
