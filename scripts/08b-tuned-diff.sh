#!/bin/bash
# 第 8 章补测：每个 tuned 预设实际改了哪些内核参数
source ~/lt/lib.sh
snap() {
  { sysctl -a 2>/dev/null
    echo "thp.enabled = $(cat /sys/kernel/mm/transparent_hugepage/enabled)"
    echo "thp.defrag = $(cat /sys/kernel/mm/transparent_hugepage/defrag)"
    echo "nvme0n1.read_ahead_kb = $(cat /sys/block/nvme0n1/queue/read_ahead_kb)"
  } | grep -vE 'random|inode-state|dentry-state|file-nr|ns_last_pid|stat_interval|perf_event_max|nf_conntrack_count|fs.quota|vm.stat|tainted|hung_task|dentry|inode-nr' | sort
}
export -f snap
sudo systemctl start tuned
sudo tuned-adm off; sleep 2; sudo bash -c "$(declare -f snap); snap" > /tmp/base.txt
for p in throughput-performance latency-performance network-latency; do
  note "预设 $p"
  sudo tuned-adm profile $p; sleep 3
  sudo bash -c "$(declare -f snap); snap" > /tmp/$p.txt
  run "tuned-adm active; diff /tmp/base.txt /tmp/$p.txt | grep '^>' | sed 's/^> /  /'"
  run "sudo grep -E 'cpu_dma_latency|force_latency|setting governor|cstate' /var/log/tuned/tuned.log | tail -n 2 | cut -c 21-"
done
note "关掉 tuned 后所有值都恢复"
sudo tuned-adm off; sleep 2; sudo bash -c "$(declare -f snap); snap" > /tmp/after.txt
run "diff /tmp/base.txt /tmp/after.txt && echo 'identical to baseline'"
sudo systemctl disable --now tuned 2>/dev/null
