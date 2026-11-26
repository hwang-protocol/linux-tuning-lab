#!/bin/bash
# 第 9 章：CPU Manager static 策略、full-pcpus-only、超线程兄弟。在实验机上运行
. ~/lt/lib.sh; . ~/lt/09lib.sh
BASE='"systemReserved": {"cpu": "200m", "memory": "500Mi"}, "kubeReserved": {"cpu": "300m", "memory": "500Mi"}, "evictionHard": {"memory.available": "500Mi", "nodefs.available": "10%", "imagefs.available": "15%"}'
SHOW="echo cpuset=\$(cat /sys/fs/cgroup/cpuset.cpus.effective) nproc=\$(nproc)"
G1='{"requests": {"cpu": "1", "memory": "128Mi"}, "limits": {"cpu": "1", "memory": "128Mi"}}'
G2='{"requests": {"cpu": "2", "memory": "256Mi"}, "limits": {"cpu": "2", "memory": "256Mi"}}'
ready() { kubectl wait --for=condition=Ready "$@" --timeout=60s >/dev/null 2>&1; }

kubectl delete pod --all --wait >/dev/null 2>&1
kubelet_set "{$BASE}"

note "0. 拓扑：哪些逻辑 CPU 是同一个物理核"
run "for c in 0 1 2 3; do echo cpu\$c siblings=\$(cat /sys/devices/system/cpu/cpu\$c/topology/thread_siblings_list); done"

note "1. 默认 cpuManagerPolicy=none：Guaranteed 的 Pod 也能跑在所有 CPU 上"
pod g2 "$G2" "sleep 600"; ready pod/g2
run "kubectl exec g2 -- sh -c '$SHOW'"
kubectl delete pod g2 --wait >/dev/null

note "2. 坑：reservedSystemCPUs=0,2 会把可分配 CPU 直接扣掉 2 个"
kubelet_set "{$BASE, \"cpuManagerPolicy\": \"static\", \"reservedSystemCPUs\": \"0,2\"}"
run "kubectl get node \$(hostname) -o jsonpath='capacity.cpu={.status.capacity.cpu} allocatable.cpu={.status.allocatable.cpu}{\"\n\"}'"
run "kubectl describe node \$(hostname) | grep -A2 'Resource  *Requests' | tail -n 1"
pod g2 "$G2" "sleep 600"; sleep 10
run "kubectl get pod g2 -o custom-columns=NAME:.metadata.name,PHASE:.status.phase; kubectl get events --field-selector involvedObject.name=g2,reason=FailedScheduling -o jsonpath='{.items[-1:].message}{\"\n\"}'"
kubectl delete pod g2 --wait >/dev/null

note "3. cpuManagerPolicy=static，reservedSystemCPUs=0"
kubelet_set "{$BASE, \"cpuManagerPolicy\": \"static\", \"reservedSystemCPUs\": \"0\"}"
run "kubectl get node \$(hostname) -o jsonpath='capacity.cpu={.status.capacity.cpu} allocatable.cpu={.status.allocatable.cpu}{\"\n\"}'"
pod g2 "$G2" "sleep 600"
pod b1 '{"requests": {"cpu": "50m"}}' "sleep 600"
ready pod/g2 pod/b1
for p in g2 b1; do run "echo -n '$p: '; kubectl exec $p -- sh -c '$SHOW'"; done
run "sudo cat /var/lib/kubelet/cpu_manager_state; echo"
kubectl delete pod g2 b1 --wait >/dev/null
pod gfrac '{"requests": {"cpu": "1500m", "memory": "256Mi"}, "limits": {"cpu": "1500m", "memory": "256Mi"}}' "sleep 600"; ready pod/gfrac
run "echo -n 'gfrac (Guaranteed，但 CPU 不是整数): '; kubectl exec gfrac -- sh -c '$SHOW'"
kubectl delete pod gfrac --wait >/dev/null

note "4. 独占 1 个 CPU 的 Guaranteed Pod：它的超线程兄弟还在共享池里"
pod s1 "$G1" "sleep 600"; ready pod/s1
run "echo -n 's1: '; kubectl exec s1 -- sh -c '$SHOW'"
run "sudo python3 -c 'import json; s=json.load(open(\"/var/lib/kubelet/cpu_manager_state\")); print(\"共享池 defaultCpuSet =\", s[\"defaultCpuSet\"], \" 独占:\", [v for v in s.get(\"entries\",{}).values()])'"
run "kubectl exec s1 -- /lt/spin 10"
pod noise '{"requests": {"cpu": "50m"}}' "for i in 1 2 3; do (while :; do :; done) & done; sleep 40"; ready pod/noise; sleep 2
run "echo '共享池里跑着 3 个死循环：'; kubectl exec s1 -- /lt/spin 10"
kubectl delete pod s1 noise --wait >/dev/null

note "5. 加上 full-pcpus-only：只按整个物理核分配"
kubelet_set "{$BASE, \"cpuManagerPolicy\": \"static\", \"reservedSystemCPUs\": \"0\", \"cpuManagerPolicyOptions\": {\"full-pcpus-only\": \"true\"}}"
pod s1 "$G1" "sleep 600"; sleep 10
run "kubectl get pod s1 -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,REASON:.status.reason; kubectl get pod s1 -o jsonpath='{.status.message}{\"\n\"}'"
kubectl delete pod s1 --wait >/dev/null
pod g2 "$G2" "sleep 600"; ready pod/g2
run "echo -n 'g2: '; kubectl exec g2 -- sh -c '$SHOW'"
kubectl delete pod g2 --wait >/dev/null

note "6. 独占核的效果：同样 2 个工作线程、0.7 CPU 负载，三种情况下的请求延迟"
note "6A. 共享池，没有邻居"
pod quiet '{"requests": {"cpu": "500m", "memory": "256Mi"}}' "/lt/reqsim 2 140 5000 30"
waitlog quiet
kubectl delete pod quiet --wait >/dev/null
note "6B. 共享池，邻居 Pod（同样 request 500m）开 8 个死循环"
pod noise '{"requests": {"cpu": "500m"}}' "for i in 1 2 3 4 5 6 7 8; do (while :; do :; done) & done; sleep 150"; ready pod/noise; sleep 3
pod shared '{"requests": {"cpu": "500m", "memory": "256Mi"}}' "/lt/reqsim 2 140 5000 30"
waitlog shared
kubectl delete pod shared --wait >/dev/null
note "6C. 独占物理核 1（CPU 1、3），邻居照样跑满共享池"
pod excl "$G2" "/lt/reqsim 2 140 5000 30"
waitlog excl
run "kubectl get pods -o custom-columns=NAME:.metadata.name,QOS:.status.qosClass,PHASE:.status.phase"
kubectl delete pod noise excl --wait=false >/dev/null
