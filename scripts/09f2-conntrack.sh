#!/bin/bash
# 第 9 章：重测 conntrack 表满（09f 的 3b 里 busybox 不支持 time ( … )，结果丢了）。在实验机上运行
. ~/lt/lib.sh
ready() { kubectl wait --for=condition=Ready "$@" --timeout=90s >/dev/null 2>&1; }
cat <<'Y' | kubectl apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: client}
spec:
  terminationGracePeriodSeconds: 1
  containers: [{name: c, image: busybox:1.36, command: ["sleep", "3600"]}]
Y
kubectl rollout status deploy web --timeout=120s >/dev/null; ready pod/client
LOAD='for p in 1 2 3 4 5 6 7 8; do (for i in $(seq 1 400); do wget -q -T 2 -O /dev/null http://web/ && echo ok || echo FAIL; done) & done; wait'
TIMED="S=\$(date +%s%N); kubectl exec client -- sh -c '$LOAD' | sort | uniq -c; echo \"耗时 \$(( (\$(date +%s%N) - S) / 1000000 )) ms\"; sysctl net.netfilter.nf_conntrack_count"
CTDROP="sudo conntrack -S 2>/dev/null | awk '{for(i=1;i<=NF;i++){split(\$i,a,\"=\"); if(a[1]==\"drop\")D+=a[2]; if(a[1]==\"early_drop\")E+=a[2]}} END{print \"conntrack 累计 drop=\" D, \"early_drop=\" E}'"

note "3a. 默认上限，8 个并发 × 400 个短连接"
run "sysctl net.netfilter.nf_conntrack_max net.netfilter.nf_conntrack_count"
run "$TIMED"
note "3b. 上限调到 2000（先等 TIME_WAIT 的记录过期）"
sleep 125
run "sysctl net.netfilter.nf_conntrack_count; sudo sysctl -w net.netfilter.nf_conntrack_max=2000; sudo dmesg -C; $CTDROP"
run "$TIMED"
run "sudo dmesg | grep -c 'table full'; sudo dmesg | grep -m2 conntrack"
run "$CTDROP"
note "3c. 恢复"
run "sudo sysctl -w net.netfilter.nf_conntrack_max=131072"
kubectl delete pod client --wait=false >/dev/null
