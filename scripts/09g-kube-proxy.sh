#!/bin/bash
# 第 9 章：kube-proxy 的 iptables 与 nftables 模式，Service 多了以后的规则数和同步耗时。在实验机上运行
. ~/lt/lib.sh

# 同步耗时：取 kube-proxy 指标里直方图（只看 IPv4）的 sum/count，算一段时间内的平均值
# $1 = sync_proxy_rules（每次同步）或 sync_full_proxy_rules（全量同步）
sync_stat() { curl -s localhost:10249/metrics | awk -v m="kubeproxy_$1_duration_seconds" '$1==m"_sum{ip_family=\"IPv4\"}"{s=$2} $1==m"_count{ip_family=\"IPv4\"}"{c=$2} END{print s, c}'; }
avg_since() {  # $1 = 指标名，$2 = 之前保存的 sync_stat 输出
  local s0 c0 s1 c1
  read -r s0 c0 <<< "$2"; read -r s1 c1 < <(sync_stat "$1")
  awk -v s0="$s0" -v c0="$c0" -v s1="$s1" -v c1="$c1" 'BEGIN{ if (c1>c0) printf "同步 %d 次，平均每次 %.1f ms\n", c1-c0, (s1-s0)/(c1-c0)*1000; else print "没有同步" }'
}
svcs() {  # 生成 N 个指向 web 的 Service
  for i in $(seq 1 "$1"); do printf -- '---\napiVersion: v1\nkind: Service\nmetadata: {name: s%d, labels: {bulk: "1"}}\nspec: {selector: {app: web}, ports: [{port: 80}]}\n' "$i"; done
}
setmode() {
  kubectl -n kube-system get cm kube-proxy -o yaml | sed -E "s/^(    mode: ).*/\1\"$1\"/" | kubectl apply -f - >/dev/null 2>&1
  kubectl -n kube-system delete pod -l k8s-app=kube-proxy --wait >/dev/null
  kubectl -n kube-system rollout status ds kube-proxy --timeout=60s >/dev/null; sleep 15
}
RULES='echo "iptables 规则行数=$(sudo iptables-save 2>/dev/null | wc -l)  nft 规则行数=$(sudo nft list ruleset 2>/dev/null | wc -l)"'

note "1. 当前模式和规则数（只有 web 等少数 Service）"
run "kubectl -n kube-system get cm kube-proxy -o jsonpath='{.data.config\.conf}' | grep -E '^mode'"
run "curl -s localhost:10249/proxyMode; echo"
run "$RULES; kubectl get svc -A --no-headers | wc -l"

for MODE in iptables nftables; do
  note "2. mode=$MODE"
  setmode "$MODE"
  run "curl -s localhost:10249/proxyMode; echo; $RULES"
  printf '\n# 只有几个 Service 时，启动后的全量同步：'; avg_since sync_full_proxy_rules "0 0"
  B=$(sync_stat sync_proxy_rules)
  svcs 1000 | kubectl apply -f - >/dev/null
  sleep 60
  run "$RULES; kubectl get svc --no-headers | wc -l"
  printf '\n# 加 1000 个 Service 的 60 秒里：'; avg_since sync_proxy_rules "$B"
  B=$(sync_stat sync_proxy_rules)
  kubectl scale deploy web --replicas=2 >/dev/null; sleep 30
  printf '# 之后 web 扩到 2 个副本（1001 个 Service 的 Endpoints 都变了）的 30 秒里：'; avg_since sync_proxy_rules "$B"
  kubectl scale deploy web --replicas=1 >/dev/null; sleep 20
  kubectl -n kube-system delete pod -l k8s-app=kube-proxy --wait >/dev/null
  kubectl -n kube-system rollout status ds kube-proxy --timeout=60s >/dev/null; sleep 20
  printf '# 有 1000 个 Service 时，重启 kube-proxy 后的全量同步：'; avg_since sync_full_proxy_rules "0 0"
  kubectl delete svc -l bulk=1 --wait >/dev/null; sleep 20
done

note "3. 恢复 iptables 模式"
setmode ""
run "curl -s localhost:10249/proxyMode; echo; $RULES"
