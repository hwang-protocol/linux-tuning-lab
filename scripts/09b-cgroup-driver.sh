#!/bin/bash
# 第 9 章：cgroup 驱动不一致的坑，以及修正后重建集群。在实验机上运行
. ~/lt/lib.sh

note "1. 现状：kubelet 配置写的是 systemd，实际用的是什么"
run "sudo grep cgroupDriver /var/lib/kubelet/config.yaml"
run "grep -n 'SystemdCgroup' /etc/containerd/config.toml"
run "sudo journalctl -u kubelet --no-pager | grep -m1 'cgroup driver setting received from the CRI'"
run "ls -d /sys/fs/cgroup/kubepods* ; systemctl list-units --type=slice --no-legend | grep -c kubepods"

note "2. 修正：containerd 改用 systemd cgroup 驱动，重建集群"
run "sudo kubeadm reset -f >/dev/null 2>&1; sudo rm -rf /etc/cni/net.d ~/.kube; sudo ip link del cni0 2>/dev/null; sudo ip link del flannel.1 2>/dev/null; echo reset done"
run "sudo sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml; grep -n 'SystemdCgroup' /etc/containerd/config.toml; sudo systemctl restart containerd"
run "sudo kubeadm init --config /tmp/kubeadm.yaml 2>&1 | grep -E 'Your Kubernetes control-plane|error|ERROR'"
run "mkdir -p ~/.kube; sudo cp /etc/kubernetes/admin.conf ~/.kube/config; sudo chown \$(id -u):\$(id -g) ~/.kube/config; kubectl taint nodes --all node-role.kubernetes.io/control-plane- >/dev/null"
run "kubectl apply -f https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml >/dev/null; kubectl wait --for=condition=Ready node --all --timeout=180s; sleep 10; kubectl -n kube-system wait --for=condition=Ready pod --all --timeout=180s >/dev/null; echo ready"
run "sudo journalctl -u kubelet --since '-3min' --no-pager | grep -m1 'cgroup driver setting received from the CRI'"
run "ls -d /sys/fs/cgroup/kubepods* ; systemctl list-units --type=slice --no-legend | grep kubepods | head -n 4"

note "3. kubelet 默认配置（基线）"
run "kubectl get --raw /api/v1/nodes/\$(hostname)/proxy/configz | python3 -c 'import json,sys; c=json.load(sys.stdin)[\"kubeletconfig\"]; [print(k, \"=\", c.get(k)) for k in [\"cgroupDriver\",\"cpuManagerPolicy\",\"memoryManagerPolicy\",\"topologyManagerPolicy\",\"kubeReserved\",\"systemReserved\",\"reservedSystemCPUs\",\"evictionHard\",\"evictionSoft\",\"podPidsLimit\",\"maxPods\",\"cpuCFSQuota\",\"cpuCFSQuotaPeriod\",\"allowedUnsafeSysctls\",\"failSwapOn\"]]'"
run "kubectl describe node \$(hostname) | sed -n '/^Capacity:/,/^System Info:/p' | grep -E 'Capacity|Allocatable|cpu:|memory:|pods:'"
