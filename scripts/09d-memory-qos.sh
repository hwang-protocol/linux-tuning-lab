#!/bin/bash
# 第 9 章：QoS 等级、OOMKilled、节点资源预留、驱逐顺序。在实验机上运行
. ~/lt/lib.sh; . ~/lt/09lib.sh

note "1. 三种 QoS 等级：OOM 分数和 cgroup 位置"
pod gu '{"requests": {"cpu": "500m", "memory": "1Gi"}, "limits": {"cpu": "500m", "memory": "1Gi"}}' "sleep 600"
pod bu '{"requests": {"cpu": "250m", "memory": "1Gi"}}' "sleep 600"
pod be '{}' "sleep 600"
kubectl wait --for=condition=Ready pod/gu pod/bu pod/be --timeout=120s >/dev/null
for p in gu bu be; do
  run "kubectl get pod $p -o jsonpath='{.metadata.name}: qos={.status.qosClass}'; echo -n '  oom_score_adj='; kubectl exec $p -- cat /proc/1/oom_score_adj"
done
run "systemctl list-units --type=slice --no-legend | awk '{print \$1}' | grep -E '^kubepods' | sed -E 's/pod[0-9a-f_]{36}/pod<uid>/' | sort -u"
kubectl delete pod gu bu be --wait=false >/dev/null

note "2. 超过内存 limit：OOMKilled"
pod oom '{"limits": {"memory": "256Mi"}}' "/lt/hog 512"
sleep 15
run "kubectl get pod oom -o jsonpath='phase={.status.phase} reason={.status.containerStatuses[0].state.terminated.reason} exitCode={.status.containerStatuses[0].state.terminated.exitCode}{\"\n\"}'; kubectl logs oom"
run "sudo dmesg | grep -E 'oom-kill:|Killed process' | tail -n 2 | sed -E 's/(oom_memcg=)[^,]*/\1.../; s/(task_memcg=)[^,]*/\1.../'"
kubectl delete pod oom --wait=false >/dev/null

note "3. 节点资源预留：Capacity 和 Allocatable"
run "kubectl describe node \$(hostname) | sed -n '/^Capacity:/,/^System Info:/p' | grep -E 'Capacity|Allocatable|cpu:|memory:'"
run "cat /sys/fs/cgroup/kubepods.slice/memory.max /sys/fs/cgroup/kubepods.slice/cpu.weight"
kubelet_set '{"systemReserved": {"cpu": "200m", "memory": "500Mi"}, "kubeReserved": {"cpu": "300m", "memory": "500Mi"}, "evictionHard": {"memory.available": "500Mi", "nodefs.available": "10%", "imagefs.available": "15%"}}'
run "kubectl describe node \$(hostname) | sed -n '/^Capacity:/,/^System Info:/p' | grep -E 'Capacity|Allocatable|cpu:|memory:'"
run "cat /sys/fs/cgroup/kubepods.slice/memory.max /sys/fs/cgroup/kubepods.slice/cpu.weight"

note "4. 节点内存不足时先驱逐谁（驱逐阈值临时设成 memory.available<3Gi，方便触发）"
kubelet_set '{"evictionHard": {"memory.available": "3Gi", "nodefs.available": "10%", "imagefs.available": "15%"}, "evictionPressureTransitionPeriod": "10s"}'
run "free -m | head -n 2"
pod gu '{"requests": {"cpu": "100m", "memory": "1Gi"}, "limits": {"cpu": "100m", "memory": "1Gi"}}' "/lt/hog 800"
pod bu '{"requests": {"cpu": "100m", "memory": "1Gi"}}' "/lt/hog 1800 300"
pod be '{}' "/lt/hog 1500 300"
sleep 60
run "free -m | head -n 2"
run "kubectl get pods gu bu be -o custom-columns=NAME:.metadata.name,QOS:.status.qosClass,PHASE:.status.phase,REASON:.status.reason"
run "kubectl get pod be -o jsonpath='{.status.message}{\"\n\"}' 2>/dev/null"
run "kubectl get events --field-selector reason=Evicted -o custom-columns=OBJ:.involvedObject.name,MSG:.message --no-headers | cut -c1-200"
run "kubectl describe node \$(hostname) | grep -E 'MemoryPressure'"
kubectl delete pod gu bu be --wait=false >/dev/null 2>&1
sleep 5
kubelet_set '{"systemReserved": {"cpu": "200m", "memory": "500Mi"}, "kubeReserved": {"cpu": "300m", "memory": "500Mi"}, "evictionHard": {"memory.available": "500Mi", "nodefs.available": "10%", "imagefs.available": "15%"}}'
