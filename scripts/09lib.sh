# 第 9 章公用函数（在 lib.sh 之后 source）

# pod <名字> <resources 的单行 JSON> <命令> [额外的 spec 字段，单行 JSON 片段，如 "securityContext: {...}"]
pod() {
  kubectl delete pod "$1" --ignore-not-found --wait >/dev/null 2>&1
  cat <<EOF | kubectl apply -f - 2>&1 | grep -v created
apiVersion: v1
kind: Pod
metadata: {name: $1}
spec:
  restartPolicy: Never
  terminationGracePeriodSeconds: 1
  ${4:-}
  containers:
  - name: app
    image: ubuntu:22.04
    command: ["bash", "-c", "$3"]
    resources: $2
    volumeMounts: [{name: bin, mountPath: /lt}]
  volumes: [{name: bin, hostPath: {path: /opt/lt-bin}}]
EOF
}

# waitlog <名字>：等 Pod 结束，打印日志
waitlog() {
  printf '\n$ kubectl logs %s\n' "$1"
  kubectl wait --for=jsonpath='{.status.phase}'=Succeeded pod/"$1" --timeout=180s >/dev/null 2>&1
  kubectl logs "$1"
}

# kubelet_set '<JSON>'：在 kubeadm 生成的原始配置上合并这些字段，重启 kubelet，等节点 Ready
kubelet_set() {
  sudo test -f /var/lib/kubelet/config.yaml.orig || sudo cp /var/lib/kubelet/config.yaml /var/lib/kubelet/config.yaml.orig
  sudo python3 - "$1" <<'PY'
import json, sys, yaml
c = yaml.safe_load(open('/var/lib/kubelet/config.yaml.orig'))
c.update(json.loads(sys.argv[1]))
yaml.safe_dump(c, open('/var/lib/kubelet/config.yaml', 'w'), default_flow_style=False)
PY
  sudo systemctl stop kubelet
  sudo rm -f /var/lib/kubelet/cpu_manager_state /var/lib/kubelet/memory_manager_state
  sudo systemctl start kubelet
  sleep 5
  kubectl wait --for=condition=Ready node --all --timeout=120s >/dev/null
  printf '\n# kubelet 配置已改为：%s\n' "$1"
}
