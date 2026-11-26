#!/bin/bash
# 第 5 章补测：中断合并（禁止深睡前提下）、GRO（MTU 1500）、accept 队列、IRQ 亲和
EX=172.31.10.43; IF=enp39s0
R()  { local h=$1; shift; printf '\n[%s]$ %s\n' "$h" "$*"; ssh flle-$h "$*" 2>&1 | grep -v '^Warning: Permanently'; }
Rq() { local h=$1; shift; ssh flle-$h "$*" 2>&1 | grep -v '^Warning: Permanently' >/dev/null; }
note() { printf '\n### %s\n' "$*"; }
SP="egrep 'avg-latency|<MIN>|percentile 50.000|percentile 99.000|percentile 99.900|<MAX>'"
HOLD="sudo nohup python3 -c \"import os,time;f=os.open('/dev/cpu_dma_latency',os.O_WRONLY);os.write(f,b'\\0\\0\\0\\0');time.sleep(70)\" >/dev/null 2>&1 &"

Rq ex1 "iperf3 -s -D >/dev/null 2>&1 </dev/null; sockperf server -i $EX -p 11111 --daemonize >/dev/null 2>&1 </dev/null"
note "3d'. 中断合并（两端都禁止深睡，排除 C-state 干扰）"
Rq ex1 "$HOLD"; Rq tr2 "$HOLD"; sleep 1
R ex1 "ethtool -c $IF | egrep 'Adaptive|rx-usecs:'"
R tr2 "taskset -c 3 sockperf ping-pong -i $EX -p 11111 -t 10 -m 64 2>&1 | $SP"
R ex1 "sudo ethtool -C $IF adaptive-rx off rx-usecs 100; ethtool -c $IF | egrep 'Adaptive|rx-usecs:'"
R tr2 "taskset -c 3 sockperf ping-pong -i $EX -p 11111 -t 10 -m 64 2>&1 | $SP"
R ex1 "sudo ethtool -C $IF rx-usecs 0 adaptive-rx on; ethtool -c $IF | egrep 'Adaptive|rx-usecs:'"
sleep 50

note "7'. GRO：MTU 1500 时（包多 6 倍）关掉接收端 GRO"
R tr2 "sudo ip route add $EX/32 dev $IF mtu 1500; ip route get $EX | head -n 2"
for g in on off; do
  R ex1 "sudo ethtool -K $IF gro $g; ethtool -k $IF | grep generic-receive"
  R tr2 "iperf3 -c $EX -t 10 -P 2 | grep -E 'SUM.*receiver'" &
  sleep 4; R ex1 "mpstat 1 4 | tail -n 1"; wait
done
R ex1 "sudo ethtool -K $IF gro on"
R tr2 "sudo ip route del $EX/32; echo route removed"

note "9'. accept 队列溢出"
Rq ex1 "cat > /tmp/slow.py <<'PY'
import socket,sys,time
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
s.bind(('0.0.0.0',9000)); s.listen(int(sys.argv[1])); time.sleep(30)   # 只 listen，不 accept
PY"
R ex1 "cat /tmp/slow.py; sysctl net.core.somaxconn net.ipv4.tcp_max_syn_backlog net.ipv4.tcp_syncookies net.ipv4.tcp_abort_on_overflow"
CLI="python3 -c \"
import socket,time
ok=0; socks=[]
t=time.time()
for i in range(300):
    c=socket.socket(); c.settimeout(1)
    try: c.connect(('$EX',9000)); socks.append(c); ok+=1
    except Exception as e: err=repr(e)
print('connect ok:',ok,'of 300; last error:',err if ok<300 else None,'; took %.1fs'%(time.time()-t))\""
for bl in 16 1024; do
  Rq ex1 "pkill -f 'python3 /tmp/[s]low'"
  Rq ex1 "nohup python3 /tmp/slow.py $bl >/dev/null 2>&1 &"
  sleep 1
  R ex1 "nstat -n; ss -lnt sport = :9000"
  R tr2 "$CLI"
  R ex1 "ss -lnt sport = :9000; ss -tn state syn-recv sport = :9000 | wc -l; nstat TcpExtListenOverflows TcpExtListenDrops TcpExtTCPReqQFullDrop TcpExtSyncookiesSent"
done
Rq ex1 "pkill -f 'python3 /tmp/[s]low'"

note "10'. IRQ 亲和：网卡队列中断全部压到 CPU0"
R ex1 "for i in \$(awk -F: '/enp39s0-Tx-Rx/ {print \$1}' /proc/interrupts); do echo \"irq\$i \$(grep \"^ *\$i:\" /proc/interrupts | awk '{print \$NF}') affinity=\$(cat /proc/irq/\$i/smp_affinity_list)\"; done"
R tr2 "iperf3 -c $EX -t 10 -P 4 | grep -E 'SUM.*receiver'" &
sleep 4; R ex1 "mpstat -P ALL 1 4 | grep Average"; wait
R ex1 "sudo systemctl stop irqbalance; for i in \$(awk -F: '/enp39s0-Tx-Rx/ {print \$1}' /proc/interrupts); do echo 0 | sudo tee /proc/irq/\$i/smp_affinity_list >/dev/null; echo \"irq\$i affinity=\$(cat /proc/irq/\$i/smp_affinity_list)\"; done"
R tr2 "iperf3 -c $EX -t 10 -P 4 | grep -E 'SUM.*receiver'" &
sleep 4; R ex1 "mpstat -P ALL 1 4 | grep Average"; wait
note "10b. RPS：软件把收包处理分到 CPU1（中断仍在 CPU0）"
R ex1 "for q in /sys/class/net/$IF/queues/rx-*; do echo 2 | sudo tee \$q/rps_cpus >/dev/null; echo \$q rps_cpus=\$(cat \$q/rps_cpus); done"
R tr2 "iperf3 -c $EX -t 10 -P 4 | grep -E 'SUM.*receiver'" &
sleep 4; R ex1 "mpstat -P ALL 1 4 | grep Average"; wait
R ex1 "for q in /sys/class/net/$IF/queues/rx-*; do echo 0 | sudo tee \$q/rps_cpus >/dev/null; done; sudo systemctl start irqbalance; systemctl is-active irqbalance"
Rq ex1 "pkill iperf3; pkill sockperf"
