#!/bin/bash
# 第 9 章：Pod 里的 sysctl、DNS ndots、conntrack 表。在实验机上运行
. ~/lt/lib.sh; . ~/lt/09lib.sh
BASE='"systemReserved": {"cpu": "200m", "memory": "500Mi"}, "kubeReserved": {"cpu": "300m", "memory": "500Mi"}, "evictionHard": {"memory.available": "500Mi", "nodefs.available": "10%", "imagefs.available": "15%"}'
ready() { kubectl wait --for=condition=Ready "$@" --timeout=90s >/dev/null 2>&1; }
kubectl delete pod --all --wait >/dev/null 2>&1
kubelet_set "{$BASE}"

note "1. somaxconn：宿主机上调大，Pod 里看不到"
run "sudo sysctl -w net.core.somaxconn=65535"
pod p1 '{}' "sleep 300"; ready pod/p1
run "kubectl exec p1 -- cat /proc/sys/net/core/somaxconn"
run "kubectl exec p1 -- cat /proc/sys/net/ipv4/tcp_max_syn_backlog /proc/sys/net/ipv4/ip_local_port_range"
run "sudo sysctl -w net.core.somaxconn=4096"
kubectl delete pod p1 --wait >/dev/null

note "1b. 在 Pod 的 securityContext 里设 somaxconn"
pod p2 '{}' "sleep 300" 'securityContext: {sysctls: [{name: net.core.somaxconn, value: "16384"}]}'
sleep 8
run "kubectl get pod p2 -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,REASON:.status.reason; kubectl get pod p2 -o jsonpath='{.status.message}{\"\n\"}'"
kubectl delete pod p2 --wait >/dev/null

note "1c. kubelet 放行 allowedUnsafeSysctls 之后"
kubelet_set "{$BASE, \"allowedUnsafeSysctls\": [\"net.core.somaxconn\"]}"
pod p2 '{}' "sleep 300" 'securityContext: {sysctls: [{name: net.core.somaxconn, value: "16384"}]}'; ready pod/p2
run "kubectl get pod p2 -o custom-columns=NAME:.metadata.name,PHASE:.status.phase; kubectl exec p2 -- cat /proc/sys/net/core/somaxconn"
kubectl delete pod p2 --wait >/dev/null

note "1d. 安全的 sysctl（如 ip_local_port_range）不需要放行"
pod p3 '{}' "sleep 300" 'securityContext: {sysctls: [{name: net.ipv4.ip_local_port_range, value: "10000 65000"}]}'; ready pod/p3
run "kubectl exec p3 -- cat /proc/sys/net/ipv4/ip_local_port_range"
kubectl delete pod p3 --wait >/dev/null

note "2. DNS：ndots:5 让一次外部域名解析变成几次查询"
run "kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}' | head -n 4"
kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}' | sed 's/^    errors$/    errors\n    log/' > /tmp/Corefile
kubectl -n kube-system create cm coredns --from-file=Corefile=/tmp/Corefile --dry-run=client -o yaml | kubectl apply -f - >/dev/null 2>&1
kubectl -n kube-system rollout restart deploy coredns >/dev/null; kubectl -n kube-system rollout status deploy coredns --timeout=120s >/dev/null
run "kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}' | head -n 4"
pod d1 '{}' "sleep 600"
pod d2 '{}' "sleep 600" 'dnsConfig: {options: [{name: ndots, value: "1"}]}'
ready pod/d1 pod/d2
run "kubectl exec d1 -- cat /etc/resolv.conf"
cnt() { sleep 3; kubectl -n kube-system logs -l k8s-app=kube-dns --since=30s --tail=-1 2>/dev/null | grep -c "$1"; }
q() { printf '\n$ kubectl exec %s -- getent ahostsv4 %s   # CoreDNS 收到的查询：\n' "$1" "$2"; kubectl exec "$1" -- getent ahostsv4 "$2" | head -n 1; kubectl -n kube-system logs -l k8s-app=kube-dns --since=20s --tail=-1 2>/dev/null | grep "$3" | sed -E 's/.*\] [0-9.:]+ - [0-9]+ "//; s/" ([A-Z]+) .*/  -> \1/'; }
q d1 www.amazon.com amazon.com
sleep 2
q d1 www.amazon.co.jp. amazon.co.jp
sleep 2
run "kubectl exec d2 -- grep options /etc/resolv.conf"
q d2 www.apple.com apple.com
sleep 2
q d1 kubernetes.default kubernetes.default
note "2b. 每次查询都不命中缓存时的耗时：200 个不同的外部域名"
run "kubectl exec d1 -- bash -c 'time (for i in \$(seq 1 200); do getent ahostsv4 n\$i.example.com >/dev/null; done)' 2>&1 | grep real"
run "kubectl exec d1 -- bash -c 'time (for i in \$(seq 201 400); do getent ahostsv4 n\$i.example.com. >/dev/null; done)' 2>&1 | grep real"
kubectl delete pod d1 d2 --wait=false >/dev/null

note "3. conntrack 表：谁设的上限、满了会怎样"
run "sysctl net.netfilter.nf_conntrack_max net.netfilter.nf_conntrack_count net.netfilter.nf_conntrack_tcp_timeout_time_wait"
run "kubectl -n kube-system logs -l k8s-app=kube-proxy --tail=-1 | grep -i conntrack | head -n 3"
kubectl create deployment web --image=nginx:1.27-alpine --replicas=1 >/dev/null 2>&1
kubectl expose deployment web --port=80 >/dev/null 2>&1
kubectl rollout status deploy web --timeout=120s >/dev/null
cat <<'EOF' | kubectl apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: client}
spec:
  terminationGracePeriodSeconds: 1
  containers: [{name: c, image: busybox:1.36, command: ["sleep", "3600"]}]
EOF
ready pod/client
LOAD='for p in 1 2 3 4 5 6 7 8; do (for i in $(seq 1 400); do wget -q -T 2 -O /dev/null http://web/ && echo ok || echo FAIL; done) & done; wait'
note "3a. 默认上限下，8 个并发 × 400 个短连接"
run "kubectl exec client -- sh -c '$LOAD' | sort | uniq -c; sysctl net.netfilter.nf_conntrack_count"
note "3b. 把上限调到 2000（等 TIME_WAIT 的记录过期后再测）"
sleep 125
CTDROP="sudo conntrack -S | awk '{for(i=1;i<=NF;i++){split(\$i,a,\"=\"); if(a[1]==\"drop\")D+=a[2]; if(a[1]==\"early_drop\")E+=a[2]}} END{print \"conntrack 累计 drop=\" D, \"early_drop=\" E}'"
run "sudo sysctl -w net.netfilter.nf_conntrack_max=2000; sudo dmesg -C; $CTDROP"
run "kubectl exec client -- sh -c 'time ($LOAD)' 2>&1 | grep -E 'ok|FAIL|real' | sort | uniq -c; sysctl net.netfilter.nf_conntrack_count"
run "sudo dmesg | grep -m3 conntrack"
run "$CTDROP"
note "3c. 重启 kube-proxy：它会把上限改回自己算出来的值"
run "kubectl -n kube-system delete pod -l k8s-app=kube-proxy --wait >/dev/null; kubectl -n kube-system rollout status ds kube-proxy --timeout=60s >/dev/null; sleep 3; sysctl net.netfilter.nf_conntrack_max"
run "kubectl -n kube-system logs -l k8s-app=kube-proxy --tail=-1 | grep -i conntrack | head -n 3"
kubectl delete pod client --wait=false >/dev/null
