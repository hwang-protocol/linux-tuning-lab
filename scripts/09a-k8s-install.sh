#!/bin/bash
# 第 9 章：在一台 Ubuntu 22.04 上用 kubeadm 装单节点 K8s（containerd + flannel）。在实验机上运行
. ~/lt/lib.sh
K8S=v1.37

note "1. 内核模块和 sysctl（K8s 网络需要）"
run "printf 'overlay\nbr_netfilter\n' | sudo tee /etc/modules-load.d/k8s.conf; sudo modprobe overlay; sudo modprobe br_netfilter"
run "printf 'net.ipv4.ip_forward=1\nnet.bridge.bridge-nf-call-iptables=1\nnet.bridge.bridge-nf-call-ip6tables=1\n' | sudo tee /etc/sysctl.d/90-k8s.conf; sudo sysctl -q --system; sysctl net.ipv4.ip_forward net.bridge.bridge-nf-call-iptables"
run "swapon --show; echo swap_lines=\$(swapon --show | wc -l)"

note "2. containerd（K8s 1.36 起需要 containerd 2.x）"
run "sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q containerd conntrack >/dev/null 2>&1; containerd --version; runc --version | head -n 1"
run "sudo mkdir -p /etc/containerd; containerd config default | sudo tee /etc/containerd/config.toml >/dev/null; grep -n 'SystemdCgroup' /etc/containerd/config.toml || echo 'no SystemdCgroup key (containerd 2.x 默认已用 systemd cgroup 驱动)'"
run "sudo systemctl restart containerd; systemctl is-active containerd"

note "3. kubeadm / kubelet / kubectl"
run "curl -fsSL https://pkgs.k8s.io/core:/stable:/$K8S/deb/Release.key | sudo gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes.gpg; echo 'deb [signed-by=/etc/apt/keyrings/kubernetes.gpg] https://pkgs.k8s.io/core:/stable:/$K8S/deb/ /' | sudo tee /etc/apt/sources.list.d/kubernetes.list"
run "sudo apt-get update -q >/dev/null 2>&1; sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q kubelet kubeadm kubectl >/dev/null 2>&1; sudo apt-mark hold kubelet kubeadm kubectl; kubeadm version -o short; kubelet --version"

note "4. kubeadm init（默认 kubelet 配置，不做任何预留，作为基线）"
cat > /tmp/kubeadm.yaml <<'EOF'
apiVersion: kubeadm.k8s.io/v1beta4
kind: ClusterConfiguration
networking:
  podSubnet: 10.244.0.0/16
---
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
cgroupDriver: systemd
EOF
run "sudo kubeadm init --config /tmp/kubeadm.yaml 2>&1 | grep -E 'Your Kubernetes control-plane|error|ERROR' "
run "mkdir -p ~/.kube; sudo cp /etc/kubernetes/admin.conf ~/.kube/config; sudo chown \$(id -u):\$(id -g) ~/.kube/config"
run "kubectl taint nodes --all node-role.kubernetes.io/control-plane- 2>&1"

note "5. flannel 网络插件"
run "kubectl apply -f https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml 2>&1 | tail -n 3"
run "kubectl wait --for=condition=Ready node --all --timeout=180s; kubectl -n kube-system wait --for=condition=Ready pod --all --timeout=180s >/dev/null; kubectl get nodes -o wide; kubectl get pods -A"
