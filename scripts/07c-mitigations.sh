#!/bin/bash
# 第 7 章（三）：mitigations=off 后对比
source ~/lt/lib.sh
run "cat /proc/cmdline | sed 's/root=[^ ]*/root=.../'"
run "grep -r . /sys/devices/system/cpu/vulnerabilities/ | sed 's#.*/##' | grep -v 'Not affected'"
run "perf bench syscall basic 2>&1 | tail -n 2"
run "taskset -c 0 perf bench sched pipe -l 300000 2>&1 | tail -n 2"
run "dd if=/dev/zero of=/dev/null bs=64 count=3000000 2>&1 | tail -n 1"
