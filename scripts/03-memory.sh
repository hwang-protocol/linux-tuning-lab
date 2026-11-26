#!/bin/bash
# 第 3 章：内存调优
source ~/lt/lib.sh
cd ~/lt && gcc -O2 -o tlb tlb.c && gcc -O2 -o overcommit overcommit.c
THP=/sys/kernel/mm/transparent_hugepage

note "1. 现状"
run "free -m"
run "grep -E 'MemTotal|MemAvailable|^Cached|Dirty|Writeback:|AnonHugePages|HugePages_Total|Hugepagesize|CommitLimit|Committed_AS' /proc/meminfo"
run "sysctl vm.swappiness vm.dirty_ratio vm.dirty_background_ratio vm.dirty_expire_centisecs vm.overcommit_memory vm.overcommit_ratio vm.min_free_kbytes vm.vfs_cache_pressure vm.zone_reclaim_mode vm.nr_hugepages"
run "numactl -H"

note "2. 透明大页 THP：4GB 随机访问"
run "cat $THP/enabled $THP/defrag"
run "echo never | sudo tee $THP/enabled >/dev/null; sudo perf stat -e page-faults,dTLB-load-misses,dTLB-store-misses ./tlb 4096 0 2>&1 | grep -E 'mode=|Rss|AnonHuge|page-faults|dTLB|elapsed'"
run "echo always | sudo tee $THP/enabled >/dev/null; sudo perf stat -e page-faults,dTLB-load-misses,dTLB-store-misses ./tlb 4096 0 2>&1 | grep -E 'mode=|Rss|AnonHuge|page-faults|dTLB|elapsed'"
run "echo madvise | sudo tee $THP/enabled >/dev/null; sudo perf stat -e page-faults,dTLB-load-misses ./tlb 4096 0 2>&1 | grep -E 'mode=|AnonHuge|page-faults|dTLB'"
run "sudo perf stat -e page-faults,dTLB-load-misses ./tlb 4096 1 2>&1 | grep -E 'mode=|AnonHuge|page-faults|dTLB'"
run "grep -E 'thp_fault_alloc|thp_collapse_alloc|thp_fault_fallback ' /proc/vmstat"

note "3. 显式大页 hugetlbfs（开机预留）"
run "sudo sysctl -w vm.nr_hugepages=2100; grep -E 'HugePages_(Total|Free)' /proc/meminfo; free -m | head -n 2"
run "sudo perf stat -e page-faults,dTLB-load-misses ./tlb 4096 2 2>&1 | grep -E 'mode=|page-faults|dTLB'"
run "sudo sysctl -w vm.nr_hugepages=0; grep HugePages_Total /proc/meminfo"

note "4. 页缓存：同一个文件冷读 vs 热读"
run "dd if=/dev/urandom of=/home/ubuntu/big.bin bs=1M count=2048 status=none; sync; ls -lh /home/ubuntu/big.bin"
run "sync; echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null; fincore /home/ubuntu/big.bin"
run "dd if=/home/ubuntu/big.bin of=/dev/null bs=1M 2>&1 | tail -n 1"
run "fincore /home/ubuntu/big.bin"
run "dd if=/home/ubuntu/big.bin of=/dev/null bs=1M 2>&1 | tail -n 1"

note "5. 脏页回写：dirty_ratio 默认值 vs 限制成 64MB"
run "sudo sysctl -w vm.dirty_ratio=20 vm.dirty_background_ratio=10 >/dev/null; rm -f /home/ubuntu/w.bin; sync; (dd if=/dev/zero of=/home/ubuntu/w.bin bs=1M count=1500 2>&1 | tail -n 1); grep -E '^Dirty|Writeback:' /proc/meminfo; /usr/bin/time -f 'sync took %es' sync"
run "sudo sysctl -w vm.dirty_bytes=67108864 vm.dirty_background_bytes=16777216; rm -f /home/ubuntu/w.bin; sync; (dd if=/dev/zero of=/home/ubuntu/w.bin bs=1M count=1500 2>&1 | tail -n 1); grep -E '^Dirty|Writeback:' /proc/meminfo; /usr/bin/time -f 'sync took %es' sync"
run "sudo sysctl -w vm.dirty_ratio=20 vm.dirty_background_ratio=10; rm -f /home/ubuntu/w.bin"

note "6. swap 与 swappiness：页缓存 4GB + 申请 5.5GB 匿名内存"
run "sudo fallocate -l 2G /swapfile && sudo chmod 600 /swapfile && sudo mkswap /swapfile >/dev/null && sudo swapon /swapfile && swapon --show"
dd if=/dev/zero of=/home/ubuntu/cache.bin bs=1M count=4096 status=none; sync
for sw in 100 1; do
  run "sudo swapoff -a && sudo swapon /swapfile; sudo sysctl -w vm.swappiness=$sw; cat /home/ubuntu/cache.bin /home/ubuntu/big.bin > /dev/null; free -m | head -n 3"
  stress-ng --vm 1 --vm-bytes 5500M --vm-keep --timeout 25 -q & sleep 20
  run "free -m | head -n 3; grep -E 'pswpout' /proc/vmstat"
  wait
done
note "6b. MemoryHigh：超过软上限时被节流（不是被杀）"
run "sudo sysctl -w vm.swappiness=60; sudo systemd-run --unit=lt-high -p MemoryHigh=300M stress-ng --vm 1 --vm-bytes 600M --vm-keep --timeout 15 -q; sleep 10; cd /sys/fs/cgroup/system.slice/lt-high.service && echo memory.current=\$(cat memory.current) swap.current=\$(cat memory.swap.current); grep high memory.events; cat memory.pressure"
sleep 6
run "sudo swapoff /swapfile && sudo rm -f /swapfile /home/ubuntu/cache.bin; swapon --show; echo swap removed"

note "7. overcommit：只申请不使用"
run "grep -E 'CommitLimit|Committed_AS' /proc/meminfo"
run "sudo sysctl -w vm.overcommit_memory=0 >/dev/null; ./overcommit 5; ./overcommit 20"
run "sudo sysctl -w vm.overcommit_memory=1 >/dev/null; ./overcommit 5; ./overcommit 20"
run "sudo sysctl -w vm.overcommit_memory=2 vm.overcommit_ratio=50 >/dev/null; grep CommitLimit /proc/meminfo; ./overcommit 3; ./overcommit 5"
run "sudo sysctl -w vm.overcommit_memory=0 vm.overcommit_ratio=50"

note "8. OOM 优先级"
run "for p in \$(pgrep -x sshd | head -n 1) \$(pgrep -x systemd | head -n 1) \$\$; do printf '%-10s score=%s adj=%s\n' \$(cat /proc/\$p/comm) \$(cat /proc/\$p/oom_score) \$(cat /proc/\$p/oom_score_adj); done"
run "systemctl show ssh -p OOMScoreAdjust"
