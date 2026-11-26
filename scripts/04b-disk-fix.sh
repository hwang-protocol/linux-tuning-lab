#!/bin/bash
source ~/lt/lib.sh
F=/home/ubuntu/fio.dat
note "4b'. 预读对随机读：读了多少数据 vs 实际用了多少"
for ra in 8 4096; do
  run "sudo blockdev --setra \$(( $ra * 2 )) /dev/nvme0n1; sync; echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null; s0=\$(awk '\$3==\"nvme0n1\"{print \$6}' /proc/diskstats); sudo fio --name=br --filename=$F --size=4G --rw=randread --bs=4k --ioengine=psync --direct=0 --time_based --runtime=10 2>&1 | grep -E 'IOPS='; s1=\$(awk '\$3==\"nvme0n1\"{print \$6}' /proc/diskstats); echo read_ahead_kb=$ra disk_read_MB=\$(( (s1-s0)/2048 ))"
done
run "sudo blockdev --setra 256 /dev/nvme0n1; cat /sys/block/nvme0n1/queue/read_ahead_kb"
note "6'. cgroup io.max 限速（systemd-run -P 把输出带回来）"
run "sudo dd if=$F of=/dev/null bs=1M count=200 iflag=direct 2>&1 | tail -n 1"
run "sudo systemd-run -P --quiet -p IOReadBandwidthMax='/dev/nvme0n1 20M' dd if=$F of=/dev/null bs=1M count=200 iflag=direct 2>&1 | tail -n 1"
run "sudo systemd-run -P --quiet -p IOReadIOPSMax='/dev/nvme0n1 500' fio --name=lim --filename=$F --size=4G --rw=randread --bs=4k --iodepth=32 --ioengine=libaio --direct=1 --runtime=8 --time_based 2>&1 | grep -E 'IOPS='"
run "sudo systemd-run --unit=lt-io -p IOReadBandwidthMax='/dev/nvme0n1 20M' sleep 30 >/dev/null 2>&1; cat /sys/fs/cgroup/system.slice/lt-io.service/io.max; sudo systemctl stop lt-io"
sudo rm -f $F
