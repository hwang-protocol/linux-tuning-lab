#!/bin/bash
# 第 4 章：磁盘与文件系统
source ~/lt/lib.sh
F=/home/ubuntu/fio.dat
FIO="sudo fio --filename=$F --size=4G --ioengine=libaio --direct=1 --time_based --runtime=15 --group_reporting"
SUM="grep -E 'IOPS=|clat \(usec\)|clat \(msec\)|lat \(usec\): min|99.00th|99.90th' | head -n 6"

note "1. 设备与队列参数"
run "lsblk -o NAME,SIZE,TYPE,MOUNTPOINT,FSTYPE"
run "D=/sys/block/nvme0n1/queue; for f in scheduler nr_requests read_ahead_kb rotational max_sectors_kb nomerges; do printf '%-16s %s\n' \$f \"\$(cat \$D/\$f)\"; done"
run "findmnt -no OPTIONS /"
run "sudo nvme list 2>/dev/null || cat /sys/block/nvme0n1/device/model"

note "2. 先认识这块盘：gp3 默认 3000 IOPS / 125 MB/s"
run "sudo fio --name=prep --filename=$F --size=4G --rw=write --bs=1M --direct=1 --ioengine=libaio --iodepth=16 2>&1 | grep -E 'bw='"
note "2a. 4K 随机读，队列深度 1（看单次延迟）"
run "$FIO --name=rr1 --rw=randread --bs=4k --iodepth=1 2>&1 | $SUM"
note "2b. 4K 随机读，队列深度 32（看 IOPS 上限）"
run "$FIO --name=rr32 --rw=randread --bs=4k --iodepth=32 2>&1 | $SUM"
note "2c. 1M 顺序读（看带宽上限）"
run "$FIO --name=seq --rw=read --bs=1M --iodepth=16 2>&1 | grep -E 'bw=|IOPS='"

note "3. I/O 调度器：none vs mq-deadline（深度 32 随机读）"
for s in none mq-deadline; do
  run "echo $s | sudo tee /sys/block/nvme0n1/queue/scheduler >/dev/null; cat /sys/block/nvme0n1/queue/scheduler; $FIO --name=s --rw=randread --bs=4k --iodepth=32 2>&1 | $SUM"
done
run "echo none | sudo tee /sys/block/nvme0n1/queue/scheduler"
note "3b. 混合负载：后台大块顺序写 + 前台小随机读，看读延迟"
for s in none mq-deadline; do
  echo $s | sudo tee /sys/block/nvme0n1/queue/scheduler >/dev/null
  sudo fio --name=bgw --filename=/home/ubuntu/bg.dat --size=2G --rw=write --bs=1M --iodepth=64 --direct=1 --ioengine=libaio --time_based --runtime=20 >/dev/null 2>&1 &
  sleep 2
  run "cat /sys/block/nvme0n1/queue/scheduler; $FIO --name=fg --rw=randread --bs=4k --iodepth=1 --runtime=12 2>&1 | $SUM"
  wait
done
echo none | sudo tee /sys/block/nvme0n1/queue/scheduler >/dev/null; sudo rm -f /home/ubuntu/bg.dat

note "4. 预读 read_ahead_kb：缓冲顺序读（小块 4K 读）"
for ra in 8 128 4096; do
  run "sudo blockdev --setra \$(( $ra * 2 )) /dev/nvme0n1; cat /sys/block/nvme0n1/queue/read_ahead_kb; sync; echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null; dd if=$F of=/dev/null bs=4k count=262144 2>&1 | tail -n 1"
done
note "4b. 预读对随机读是浪费（缓冲 4K 随机读）"
for ra in 8 4096; do
  run "sudo blockdev --setra \$(( $ra * 2 )) /dev/nvme0n1; sync; echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null; sudo fio --name=br --filename=$F --size=4G --rw=randread --bs=4k --ioengine=psync --direct=0 --time_based --runtime=10 2>&1 | grep -E 'IOPS='; grep -E 'nvme0n1 ' /proc/diskstats | awk '{print \"sectors_read_total=\" \$6}'"
done
run "sudo blockdev --setra 256 /dev/nvme0n1; cat /sys/block/nvme0n1/queue/read_ahead_kb"

note "5. fsync 的代价：每次写都 fsync vs 不 fsync"
run "sudo fio --name=nofsync --filename=/home/ubuntu/fs.dat --size=256M --rw=write --bs=4k --ioengine=psync --time_based --runtime=10 2>&1 | grep -E 'IOPS='"
run "sudo fio --name=fsync1 --filename=/home/ubuntu/fs.dat --size=256M --rw=write --bs=4k --ioengine=psync --fsync=1 --time_based --runtime=10 2>&1 | grep -E 'IOPS=|sync \(usec\)|sync percentiles' -A0 | head -n 3"
run "sudo fio --name=fdatasync1 --filename=/home/ubuntu/fs.dat --size=256M --rw=write --bs=4k --ioengine=psync --fdatasync=1 --time_based --runtime=10 2>&1 | grep -E 'IOPS='"
sudo rm -f /home/ubuntu/fs.dat

note "6. cgroup io.max：给一个服务限速"
run "sudo systemd-run --quiet --wait --collect -p IOReadBandwidthMax='/dev/nvme0n1 20M' dd if=$F of=/dev/null bs=1M count=200 iflag=direct 2>&1 | tail -n 1"
run "sudo systemd-run --quiet --wait --collect -p IOReadIOPSMax='/dev/nvme0n1 500' fio --name=lim --filename=$F --size=4G --rw=randread --bs=4k --iodepth=32 --ioengine=libaio --direct=1 --runtime=8 --time_based 2>&1 | grep -E 'IOPS='"
note "6b. ionice（只有 BFQ/CFQ 调度器认这个）"
run "ionice -p \$\$; cat /sys/block/nvme0n1/queue/scheduler; ls /sys/block/nvme0n1/queue/iosched 2>&1 | head -n 3"

note "7. atime：每次读都写 inode？"
run "findmnt -no OPTIONS /; touch /home/ubuntu/at.txt; stat -c 'atime=%x' /home/ubuntu/at.txt; sleep 1; cat /home/ubuntu/at.txt; stat -c 'atime after read=%x' /home/ubuntu/at.txt; sleep 1; cat /home/ubuntu/at.txt; stat -c 'atime after 2nd read=%x' /home/ubuntu/at.txt"
run "sudo mount -o remount,strictatime /; cat /home/ubuntu/at.txt; stat -c 'strictatime: %x' /home/ubuntu/at.txt; sleep 1; cat /home/ubuntu/at.txt; stat -c 'strictatime 2nd: %x' /home/ubuntu/at.txt"
run "sudo mount -o remount,noatime /; findmnt -no OPTIONS /; sleep 1; cat /home/ubuntu/at.txt; stat -c 'noatime: %x' /home/ubuntu/at.txt"
run "sudo mount -o remount,relatime /; findmnt -no OPTIONS /; rm -f /home/ubuntu/at.txt"

note "8. 文件系统参数一览"
run "sudo tune2fs -l \$(findmnt -no SOURCE /) | egrep 'Filesystem features|Journal|Block size|Reserved block count|Mount options'"
run "cat /proc/fs/ext4/*/options | tr '\n' ' ' | head -c 400; echo"
