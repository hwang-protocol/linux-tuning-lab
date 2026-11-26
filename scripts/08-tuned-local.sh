#!/bin/bash
# 第 8 章：tuned 预设配置。在本地 Git Bash 运行
EX=172.31.10.43
R()  { local h=$1; shift; printf '\n[%s]$ %s\n' "$h" "$*"; ssh flle-$h "$*" 2>&1 | grep -v '^Warning: Permanently'; }
Rq() { local h=$1; shift; ssh flle-$h "$*" 2>&1 | grep -v '^Warning: Permanently' >/dev/null; }
note() { printf '\n### %s\n' "$*"; }
SP="egrep 'avg-latency|percentile 50.000|percentile 99.000|percentile 99.900|<MAX>'"
SNAP="{ sysctl -a 2>/dev/null; echo thp=\$(cat /sys/kernel/mm/transparent_hugepage/enabled); echo thp_defrag=\$(cat /sys/kernel/mm/transparent_hugepage/defrag); echo sched_min_gran=\$(cat /sys/kernel/debug/sched/min_granularity_ns 2>/dev/null); } | grep -vE 'random|inode-state|dentry-state|file-nr|ns_last_pid|stat_interval|perf_event_max|nf_conntrack_count|sched_domain|fs.quota|kernel.random|vm.stat|sleep|tainted|hung_task' | sort"

note "1. tuned 是什么、有哪些预设"
R tr2 "sudo systemctl enable --now tuned >/dev/null 2>&1; tuned-adm list | head -n 30"
R tr2 "tuned-adm recommend; tuned-adm active"
R tr2 "cat /usr/lib/tuned/latency-performance/tuned.conf | grep -v '^#' | grep ."
R tr2 "cat /usr/lib/tuned/network-latency/tuned.conf | grep -v '^#' | grep ."
R tr2 "cat /usr/lib/tuned/throughput-performance/tuned.conf | grep -v '^#' | grep . | head -n 40"

note "2. 每个预设实际改了什么（和关掉 tuned 时对比）"
Rq tr2 "sudo tuned-adm off; sleep 2; sudo bash -c '$SNAP' > /tmp/base.txt"
for p in throughput-performance latency-performance network-latency; do
  R tr2 "sudo tuned-adm profile $p && sleep 3 && tuned-adm active && sudo tuned-adm verify 2>&1 | tail -n 1"
  R tr2 "sudo bash -c '$SNAP' > /tmp/$p.txt; diff /tmp/base.txt /tmp/$p.txt | grep '^>' | sed 's/^> //'"
  R tr2 "a=\$(cat /sys/devices/system/cpu/cpu3/cpuidle/state3/usage); sleep 5; echo C6_entries_in_5s=\$(( \$(cat /sys/devices/system/cpu/cpu3/cpuidle/state3/usage) - a ))"
done

note "3. network-latency 预设对网络延迟的影响（两端都开 vs 都关）"
Rq ex1 "pkill sockperf; sockperf server -i $EX -p 11111 --daemonize >/dev/null 2>&1 </dev/null; sudo systemctl enable --now tuned >/dev/null 2>&1; sudo tuned-adm off"
Rq tr2 "sudo tuned-adm off"; sleep 2
R tr2 "tuned-adm active; sockperf ping-pong -i $EX -p 11111 -t 15 -m 64 2>&1 | $SP"
Rq ex1 "sudo tuned-adm profile network-latency"; Rq tr2 "sudo tuned-adm profile network-latency"; sleep 3
Rq ex1 "pkill sockperf; sockperf server -i $EX -p 11111 --daemonize >/dev/null 2>&1 </dev/null"
R ex1 "tuned-adm active"
R tr2 "tuned-adm active; sockperf ping-pong -i $EX -p 11111 -t 15 -m 64 2>&1 | $SP"

note "4. 还原：关掉 tuned"
for h in tr2 ex1; do R $h "sudo tuned-adm off; sudo systemctl disable --now tuned 2>/dev/null; systemctl is-active tuned; cat /sys/kernel/mm/transparent_hugepage/enabled; sysctl net.core.busy_read"; done
Rq ex1 "pkill sockperf"
