#!/bin/bash
# 用法：startb.sh [bidder 参数...]  重启竞价服务
pkill -x adsim; sleep 1
nohup ~/adsim/adsim bidder -public http://172.31.12.156:8080 "$@" > /tmp/bidder.log 2>&1 < /dev/null &
for i in $(seq 1 30); do curl -s localhost:8080/stats >/dev/null && break; sleep 0.5; done
cat /tmp/bidder.log
