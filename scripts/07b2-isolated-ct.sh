#!/bin/bash
source ~/lt/lib.sh
note "2'. 坑：普通启动的进程亲和只有 0,2"
run "taskset -cp \$\$; grep Cpus_allowed_list /proc/1/status"
stress-ng --cpu 8 --timeout 80 -q & sleep 2
note "2a. 满载（8 个计算进程，自动只在 0/2 上），隔离核 3 上的普通线程"
run "sudo taskset -c 3 cyclictest -m -q -i 200 -D 15 -t1 -a3 --policy=other 2>&1 | grep T:"
note "2b. 同上，FIFO 90"
run "sudo taskset -c 3 cyclictest -m -q -i 200 -D 15 -t1 -a3 -p90 2>&1 | grep T:"
note "2c. 对照：非隔离核 2 上的 FIFO 90（和计算进程挤在一起）"
run "sudo cyclictest -m -q -i 200 -D 15 -t1 -a2 -p90 2>&1 | grep T:"
wait
