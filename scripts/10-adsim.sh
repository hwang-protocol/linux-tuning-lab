#!/bin/bash
# 第 10 章：模拟广告竞价的端到端流程和单机容量。在本地 Git Bash 运行，分别 ssh 到两台机器：
#   tr2（c7i.xlarge，4 vCPU）跑竞价服务  adsim bidder
#   ex1（c7i.xlarge，4 vCPU）跑 ADX 模拟器和压测  adsim adx
# 前提：两台机器上都有编译好的 adsim（见 scripts/adsim/main.go），tr2 上有 ~/startb.sh（即 scripts/10-startb.sh）
TR=172.31.12.156
R()  { local h=$1; shift; printf '\n[%s]$ %s\n' "$h" "$*"; ssh flle-$h "$*" 2>&1 | grep -v '^Warning: Permanently'; }
note() { printf '\n### %s\n' "$*"; }
B="-bidder http://$TR:8080"
LOAD="~/adsim adx load $B -dur 20 -warm 3"

note "0. 环境"
R tr2 "lscpu | grep -E '^Model name|^CPU\(s\)|^Thread'; free -g | head -n 2; uname -r; /usr/local/go/bin/go version"
R ex1 "nproc; ping -c 3 -q $TR | tail -n 1; chronyc tracking | grep 'System time'"
R tr2 "chronyc tracking | grep 'System time'"
R tr2 "cat ~/startb.sh"
R tr2 "./startb.sh"

note "1. 一个出价请求的完整流程（第一次请求是冷的，先发一次预热）"
ssh flle-ex1 "~/adsim adx once $B -want bid" >/dev/null 2>&1
R ex1 "~/adsim adx once $B -want win -from 2"
R tr2 "sleep 1.5; tail -n 4 /tmp/adsim-events.log"

note "1b. 三个不出价的例子"
for w in blocked_publisher unsupported_size below_floor; do
  R ex1 "~/adsim adx once $B -want $w | sed -n '/^== 3/,\$p'"
done

note "2. naive 模式：所有候选都过精排，过滤放在最后"
R tr2 "./startb.sh -mode naive"
R ex1 "$LOAD -qps 250,500,750,1000,1250,1500"

note "3. optimized 模式：先做便宜的过滤，粗排取前 20 再精排"
R tr2 "./startb.sh -mode optimized"
R ex1 "$LOAD -qps 1000,2000,4000,6000,8000,10000,12000"

note "4a. 过载保护（一）：同时处理的请求超过 CPU 数就立刻不出价"
R tr2 "./startb.sh -mode naive -maxinflight 4"
R ex1 "$LOAD -qps 1500"

note "4b. 过载保护（二）：请求从 ADX 发出到开始处理超过 20ms 就不出价，ADX 断开后放弃计算"
R tr2 "./startb.sh -mode naive -maxage 20ms"
R ex1 "$LOAD -qps 1000,1500,2000,3000"
R tr2 "./startb.sh -mode optimized -maxage 20ms"
R ex1 "$LOAD -qps 10000,12000,14000,16000"

note "5. 把赢标通知、曝光、点击从竞价服务里拆出去（压测程序不再回调）"
R tr2 "./startb.sh -mode optimized"
R ex1 "$LOAD -follow=false -qps 8000,10000,12000"
