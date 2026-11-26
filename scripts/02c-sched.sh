#!/bin/bash
# 第 2 章补测 2：真正的 SCHED_OTHER（不能加 -p，否则 cyclictest 自动改成 FIFO）
source ~/lt/lib.sh
CT="sudo cyclictest -m -q -i 200 -D 15 -t1 -a3"
note "3.0 SCHED_OTHER 线程默认的 timer slack"
run "cat /proc/self/timerslack_ns"
run "sudo chrt -f 10 cat /proc/self/timerslack_ns"
note "3'. 空闲 + SCHED_OTHER"
run "$CT --policy=other 2>&1 | grep T:"
note "3'' 空闲 + SCHED_FIFO 90（对照）"
run "$CT -p90 2>&1 | grep T:"
stress-ng --cpu 8 --timeout 50 -q & sleep 1
note "3a'. 满载 + SCHED_OTHER"
run "$CT --policy=other 2>&1 | grep T:"
note "3b'. 满载 + SCHED_FIFO 90"
run "$CT -p90 2>&1 | grep T:"
wait
taskset -c 0,2 stress-ng --cpu 8 --timeout 20 -q & sleep 1
note "3c'. 噪声绑在 0/2，SCHED_OTHER 独占核 3"
run "$CT --policy=other 2>&1 | grep T:"
wait
