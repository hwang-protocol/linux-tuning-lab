#!/bin/bash
# 第 5 章：网络调优。在本地 Git Bash 运行，分别 ssh 到两台机器
# tr2 = 客户端 172.31.12.156，ex1 = 服务端 172.31.10.43
EX=172.31.10.43; TR=172.31.12.156; IF=enp39s0
R()  { local h=$1; shift; printf '\n[%s]$ %s\n' "$h" "$*"; ssh flle-$h "$*" 2>&1 | grep -v '^Warning: Permanently'; }
Rq() { local h=$1; shift; ssh flle-$h "$*" 2>&1 | grep -v '^Warning: Permanently' >/dev/null; }   # 不记录的准备步骤
note() { printf '\n### %s\n' "$*"; }
SP="egrep 'avg-latency|<MIN>|percentile 50.000|percentile 99.000|percentile 99.900|<MAX>'"

note "0. 两端准备：服务端起 iperf3 / sockperf"
Rq ex1 "pkill iperf3; pkill sockperf; iperf3 -s -D >/dev/null 2>&1 </dev/null; sockperf server -i $EX -p 11111 --daemonize >/dev/null 2>&1 </dev/null; sockperf server --tcp -i $EX -p 11112 --daemonize >/dev/null 2>&1 </dev/null"
R ex1 "ss -lntup | egrep 'iperf3|sockperf'"

note "1. 网卡现状"
R tr2 "ethtool -i $IF | head -n 3; ip -br link show $IF; ip -br addr show $IF"
R tr2 "ethtool -l $IF; ethtool -g $IF"
R tr2 "ethtool -c $IF | egrep -v ': n/a|^$'"
R tr2 "ethtool -k $IF | egrep '^(rx-checksumming|tx-checksumming|scatter-gather|tcp-segmentation-offload|generic-segmentation-offload|generic-receive-offload|large-receive-offload|receive-hashing):'"
R tr2 "grep -E 'ena|$IF' /proc/interrupts | awk '{printf \"%s \", \$1; for(i=2;i<=5;i++) printf \"%s \", \$i; print \$NF}'"
R tr2 "for q in /sys/class/net/$IF/queues/rx-*; do echo \$q rps_cpus=\$(cat \$q/rps_cpus); done"
R tr2 "sysctl net.core.rmem_max net.core.wmem_max net.core.rmem_default net.ipv4.tcp_rmem net.ipv4.tcp_wmem net.core.netdev_max_backlog net.core.somaxconn net.ipv4.tcp_max_syn_backlog net.ipv4.tcp_congestion_control net.ipv4.tcp_available_congestion_control net.core.default_qdisc net.core.busy_read net.core.busy_poll"
R tr2 "tc qdisc show dev $IF"

note "2. 吞吐基线：单流 vs 多流"
R tr2 "ping -c 5 -q $EX | tail -n 2"
R tr2 "iperf3 -c $EX -t 10 | tail -n 4"
R tr2 "iperf3 -c $EX -t 10 -P 4 | tail -n 4"
R tr2 "iperf3 -c $EX -t 10 -P 8 | tail -n 4"

note "3. 延迟基线：sockperf ping-pong（结果是单程 = RTT/2，单位 usec）"
R tr2 "sockperf ping-pong -i $EX -p 11111 -t 10 -m 64 2>&1 | $SP"
R tr2 "sockperf ping-pong --tcp -i $EX -p 11112 -t 10 -m 64 2>&1 | $SP"
note "3a. 客户端绑核（taskset -c 3）"
R tr2 "taskset -c 3 sockperf ping-pong -i $EX -p 11111 -t 10 -m 64 2>&1 | $SP"
note "3b. 两端都禁止 CPU 深睡（持有 /dev/cpu_dma_latency=0）"
HOLD="sudo nohup python3 -c \"import os,time;f=os.open('/dev/cpu_dma_latency',os.O_WRONLY);os.write(f,b'\\\\0\\\\0\\\\0\\\\0');time.sleep(40)\" >/dev/null 2>&1 &"
Rq ex1 "$HOLD"; Rq tr2 "$HOLD"; sleep 1
R tr2 "taskset -c 3 sockperf ping-pong -i $EX -p 11111 -t 10 -m 64 2>&1 | $SP"
note "3c. 再加上 busy poll（两端 net.core.busy_read/busy_poll=50）"
Rq ex1 "sudo sysctl -w net.core.busy_read=50 net.core.busy_poll=50; pkill sockperf; sockperf server -i $EX -p 11111 --daemonize >/dev/null 2>&1 </dev/null"
Rq tr2 "sudo sysctl -w net.core.busy_read=50 net.core.busy_poll=50"
R tr2 "sysctl net.core.busy_read net.core.busy_poll; taskset -c 3 sockperf ping-pong -i $EX -p 11111 -t 10 -m 64 2>&1 | $SP"
R tr2 "mpstat -P 3 1 3 | tail -n 1 & taskset -c 3 sockperf ping-pong -i $EX -p 11111 -t 4 -m 64 >/dev/null 2>&1; wait"
Rq ex1 "sudo sysctl -w net.core.busy_read=0 net.core.busy_poll=0; pkill sockperf; sockperf server -i $EX -p 11111 --daemonize >/dev/null 2>&1 </dev/null; sockperf server --tcp -i $EX -p 11112 --daemonize >/dev/null 2>&1 </dev/null"
Rq tr2 "sudo sysctl -w net.core.busy_read=0 net.core.busy_poll=0"
sleep 25
note "3d. 中断合并：把 rx-usecs 调大到 100（看延迟变差）"
R ex1 "ethtool -c $IF | egrep 'Adaptive|rx-usecs:|tx-usecs:'"
R ex1 "sudo ethtool -C $IF adaptive-rx off rx-usecs 100; ethtool -c $IF | egrep 'Adaptive|rx-usecs:'"
R tr2 "taskset -c 3 sockperf ping-pong -i $EX -p 11111 -t 10 -m 64 2>&1 | $SP"
R ex1 "sudo ethtool -C $IF rx-usecs 0; ethtool -c $IF | egrep 'Adaptive|rx-usecs:'"

note "4. 长肥管道：给 tr2 发往 ex1 的包加 25ms 延迟（只影响这一个目的地址）"
R tr2 "sudo systemd-run --quiet --on-active=1200 /usr/sbin/tc qdisc del dev $IF root; echo 'safety: qdisc auto-removed in 20 min'"
R tr2 "sudo tc qdisc add dev $IF root handle 1: prio && sudo tc qdisc add dev $IF parent 1:3 handle 30: netem delay 25ms && sudo tc filter add dev $IF protocol ip parent 1:0 prio 1 u32 match ip dst $EX/32 flowid 1:3 && tc qdisc show dev $IF"
R tr2 "ping -c 4 -q $EX | tail -n 1"
note "4a. 默认缓冲（tcp_rmem/wmem 最大 6MB/4MB）"
R tr2 "iperf3 -c $EX -t 10 | tail -n 3"
note "4b. 缓冲上限压到 256KB"
for h in tr2 ex1; do Rq $h "sudo sysctl -w net.ipv4.tcp_rmem='4096 131072 262144' net.ipv4.tcp_wmem='4096 16384 262144'"; done
R tr2 "sysctl net.ipv4.tcp_rmem net.ipv4.tcp_wmem; iperf3 -c $EX -t 10 | tail -n 3"
note "4c. 缓冲上限放到 64MB"
for h in tr2 ex1; do Rq $h "sudo sysctl -w net.core.rmem_max=67108864 net.core.wmem_max=67108864 net.ipv4.tcp_rmem='4096 131072 67108864' net.ipv4.tcp_wmem='4096 16384 67108864'"; done
R tr2 "sysctl net.ipv4.tcp_rmem net.ipv4.tcp_wmem; iperf3 -c $EX -t 10 | tail -n 3"
R tr2 "iperf3 -c $EX -t 6 >/dev/null & sleep 4; ss -tin dst $EX | grep -A1 ESTAB | tail -n 1 | tr ' ' '\n' | egrep '^(rtt|cwnd|rcv_space|send|delivery_rate|bytes_sent|retrans)' | tr '\n' ' '; echo; wait"

note "5. 丢包 + 延迟：CUBIC vs BBR"
R tr2 "sudo tc qdisc change dev $IF parent 1:3 handle 30: netem delay 25ms loss 1% && tc qdisc show dev $IF | grep netem"
R tr2 "nstat -n; iperf3 -c $EX -t 15 -C cubic | tail -n 3; nstat TcpRetransSegs"
R tr2 "sudo modprobe tcp_bbr; sysctl net.ipv4.tcp_available_congestion_control"
R tr2 "nstat -n; iperf3 -c $EX -t 15 -C bbr | tail -n 3; nstat TcpRetransSegs"
R tr2 "sudo tc qdisc del dev $IF root; tc qdisc show dev $IF; ping -c 3 -q $EX | tail -n 1"
for h in tr2 ex1; do Rq $h "sudo sysctl -w net.core.rmem_max=16777216 net.core.wmem_max=16777216 net.ipv4.tcp_rmem='4096 131072 6291456' net.ipv4.tcp_wmem='4096 16384 4194304'"; done

note "6. MTU：9001（巨帧）vs 1500（只对 ex1 这条路由改）"
R tr2 "ip route get $EX; tracepath -n $EX | tail -n 2"
R tr2 "iperf3 -c $EX -t 8 | tail -n 3"
R tr2 "sudo ip route add $EX/32 dev $IF mtu 1500 && ip route get $EX && iperf3 -c $EX -t 8 | tail -n 3"
R tr2 "mpstat 1 3 | tail -n 1 & iperf3 -c $EX -t 4 >/dev/null; wait"
R tr2 "sudo ip route del $EX/32; ip route get $EX | head -n 1"

note "7. 接收端 GRO 关掉会怎样（ex1 收）"
R ex1 "ethtool -k $IF | grep generic-receive"
R tr2 "iperf3 -c $EX -t 8 -P 2 | tail -n 3" &
sleep 3; R ex1 "mpstat 1 3 | tail -n 1"; wait
R ex1 "sudo ethtool -K $IF gro off; ethtool -k $IF | grep generic-receive"
R tr2 "iperf3 -c $EX -t 8 -P 2 | tail -n 3" &
sleep 3; R ex1 "mpstat 1 3 | tail -n 1"; wait
R ex1 "sudo ethtool -K $IF gro on; ethtool -k $IF | grep generic-receive"

note "8. UDP 接收缓冲：太小就丢包"
R ex1 "sysctl net.core.rmem_default net.core.rmem_max; nstat -n"
R tr2 "iperf3 -c $EX -u -b 3G -l 8000 -t 8 -w 128K | tail -n 4"
R ex1 "nstat UdpRcvbufErrors UdpInErrors"
R ex1 "nstat -n"
R tr2 "iperf3 -c $EX -u -b 3G -l 8000 -t 8 -w 8M | tail -n 4"
R ex1 "nstat UdpRcvbufErrors UdpInErrors"

note "9. 监听队列（accept backlog）溢出"
Rq ex1 "cat > /tmp/slow.py <<'PY'
import socket,sys,time
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
s.bind(('0.0.0.0',9000)); s.listen(int(sys.argv[1])); time.sleep(40)   # 只 listen，不 accept
PY"
CLI="python3 -c \"
import socket
ok=0; socks=[]
for i in range(300):
    c=socket.socket(); c.settimeout(1)
    try: c.connect(('$EX',9000)); socks.append(c); ok+=1
    except Exception: pass
print('connect ok:',ok)\""
for bl in 16 1024; do
  Rq ex1 "pkill -f '[s]low.py'; nohup python3 /tmp/slow.py $bl >/dev/null 2>&1 &"; sleep 1
  R ex1 "nstat -n; ss -lnt sport = :9000"
  R tr2 "$CLI"
  R ex1 "ss -lnt sport = :9000; nstat TcpExtListenOverflows TcpExtListenDrops"
done
Rq ex1 "pkill -f '[s]low.py'"

note "10. 中断亲和：网卡队列中断都压到 cpu0"
R ex1 "grep -E 'ena-|enp39s0' /proc/interrupts | head; for i in \$(grep -E 'Tx-Rx|ena-.*rx|enp39s0' /proc/interrupts | cut -d: -f1); do echo irq\$i -> \$(cat /proc/irq/\$i/smp_affinity_list); done"
R ex1 "grep -c . /proc/interrupts; awk '/PCI-MSIX-0000:27/ {print}' /proc/interrupts | cut -c1-60"
R tr2 "iperf3 -c $EX -t 8 -P 4 | tail -n 3" &
sleep 3; R ex1 "mpstat -P ALL 1 3 | grep Average"; wait
R ex1 "sudo systemctl stop irqbalance; for i in \$(awk -F: '/PCI-MSIX-0000:27/ {print \$1}' /proc/interrupts); do echo 0 | sudo tee /proc/irq/\$i/smp_affinity_list >/dev/null; echo irq\$i -> \$(cat /proc/irq/\$i/smp_affinity_list); done"
R tr2 "iperf3 -c $EX -t 8 -P 4 | tail -n 3" &
sleep 3; R ex1 "mpstat -P ALL 1 3 | grep Average"; wait
R ex1 "sudo systemctl start irqbalance; systemctl is-active irqbalance"

note "11. 收尾"
R ex1 "pkill iperf3; pkill sockperf; tc qdisc show dev $IF; ethtool -c $IF | egrep 'rx-usecs:'"
R tr2 "tc qdisc show dev $IF; sysctl net.ipv4.tcp_rmem net.ipv4.tcp_congestion_control"
