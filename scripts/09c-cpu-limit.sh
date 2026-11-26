#!/bin/bash
# 第 9 章：CPU limit 限流对延迟的影响。在实验机上运行（需要 /opt/lt-bin/reqsim）
. ~/lt/lib.sh

# pod <名字> <resources 的 YAML（单行 JSON）> <命令>
pod() {
  kubectl delete pod "$1" --ignore-not-found --wait >/dev/null 2>&1
  cat <<EOF | kubectl apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: $1}
spec:
  restartPolicy: Never
  containers:
  - name: app
    image: ubuntu:22.04
    command: ["bash", "-c", "$3"]
    resources: $2
    volumeMounts: [{name: bin, mountPath: /lt}]
  volumes: [{name: bin, hostPath: {path: /opt/lt-bin}}]
EOF
}
waitlog() {
  printf '\n$ kubectl logs %s\n' "$1"
  kubectl wait --for=jsonpath='{.status.phase}'=Succeeded pod/"$1" --timeout=180s >/dev/null 2>&1
  kubectl logs "$1"
}

note "0. 预先拉镜像"
run "sudo ctr -n k8s.io images pull docker.io/library/ubuntu:22.04 >/dev/null 2>&1; sudo ctr -n k8s.io images ls -q | grep ubuntu"

note "1. requests / limits 在 cgroup 里变成什么"
pod req250 '{"requests": {"cpu": "250m"}}' "sleep 600"
pod req1 '{"requests": {"cpu": "1"}}' "sleep 600"
pod lim1 '{"requests": {"cpu": "1"}, "limits": {"cpu": "1"}}' "sleep 600"
kubectl wait --for=condition=Ready pod/req250 pod/req1 pod/lim1 --timeout=120s >/dev/null
for p in req250 req1 lim1; do
  run "kubectl get pod $p -o jsonpath='{.metadata.name} qos={.status.qosClass}{\"\n\"}'; kubectl exec $p -- sh -c 'echo cpu.weight=\$(cat /sys/fs/cgroup/cpu.weight) cpu.max=\$(cat /sys/fs/cgroup/cpu.max) nproc=\$(nproc)'"
done
kubectl delete pod req250 req1 lim1 --wait=false >/dev/null

L="/lt/reqsim"
note "2. 同样的负载（平均 0.7 CPU：每秒 140 个请求 × 5ms），三种配置"
note "2A. 只设 requests.cpu=1，不设 limit，4 个工作线程"
pod a '{"requests": {"cpu": "1"}}' "$L 4 140 5000 30"
waitlog a

note "2B. limits.cpu=1，4 个工作线程（线程数按整机核数开）"
pod b '{"requests": {"cpu": "1"}, "limits": {"cpu": "1"}}' "$L 4 140 5000 30"
waitlog b

note "2C. limits.cpu=1，1 个工作线程（线程数和配额对齐）"
pod c '{"requests": {"cpu": "1"}, "limits": {"cpu": "1"}}' "$L 1 140 5000 30"
waitlog c

note "2D. limits.cpu=1，4 个工作线程，负载降到 0.5 CPU"
pod d '{"requests": {"cpu": "1"}, "limits": {"cpu": "1"}}' "$L 4 100 5000 30"
waitlog d

note "2E. limits.cpu=2，4 个工作线程，负载 0.7 CPU"
pod e '{"requests": {"cpu": "1"}, "limits": {"cpu": "2"}}' "$L 4 140 5000 30"
waitlog e

kubectl delete pod a b c d e --wait=false >/dev/null 2>&1
