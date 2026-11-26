#!/bin/bash
# 第 2 章补测：C-state 用长间隔；调度抖动用真正的 SCHED_OTHER
source ~/lt/lib.sh
note "2a'. 间隔 5ms（CPU 有时间进入 C6），允许深睡"
run "c0=\$(cat /sys/devices/system/cpu/cpu3/cpuidle/state3/usage); sudo cyclictest -m -q -i 5000 -D 20 -t1 -a3 -p90 --laptop 2>&1 | grep T:; echo C6_entries=\$(( \$(cat /sys/devices/system/cpu/cpu3/cpuidle/state3/usage) - c0 ))"
note "2b'. 间隔 5ms，禁止深睡（/dev/cpu_dma_latency=0）"
run "c0=\$(cat /sys/devices/system/cpu/cpu3/cpuidle/state3/usage); sudo cyclictest -m -q -i 5000 -D 20 -t1 -a3 -p90 2>&1 | grep T:; echo C6_entries=\$(( \$(cat /sys/devices/system/cpu/cpu3/cpuidle/state3/usage) - c0 ))"
note "2c'. 间隔 5ms，只关 C6"
run "echo 1 | sudo tee /sys/devices/system/cpu/cpu3/cpuidle/state3/disable >/dev/null; sudo cyclictest -m -q -i 5000 -D 20 -t1 -a3 -p90 --laptop 2>&1 | grep T:; echo 0 | sudo tee /sys/devices/system/cpu/cpu3/cpuidle/state3/disable >/dev/null"

CT="sudo cyclictest -m -q -i 200 -D 15 -t1 -a3"
note "3'. 空闲 + SCHED_OTHER"
run "$CT --policy=other -p0 2>&1 | grep T:"
stress-ng --cpu 8 --timeout 50 -q & sleep 1
note "3a'. 满载 + SCHED_OTHER"
run "$CT --policy=other -p0 2>&1 | grep T:"
note "3b'. 满载 + SCHED_FIFO 90"
run "$CT -p90 2>&1 | grep T:"
wait
taskset -c 0,2 stress-ng --cpu 8 --timeout 20 -q & sleep 1
note "3c'. 噪声绑在 0/2，SCHED_OTHER 独占核 3"
run "$CT --policy=other -p0 2>&1 | grep T:"
wait
taskset -c 0,1,2 stress-ng --cpu 8 --timeout 20 -q & sleep 1
note "3d'. 噪声在 0/1/2（cpu1 是 cpu3 的超线程兄弟），SCHED_OTHER 在核 3"
run "$CT --policy=other -p0 2>&1 | grep T:"
wait
