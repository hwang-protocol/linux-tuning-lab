#!/bin/bash
# 第 7 章（一）：写入内核启动参数，隔离物理核 1（逻辑核 1、3），然后重启
source ~/lt/lib.sh
run "cat /proc/cmdline"
run "ls /etc/default/grub.d/; cat /etc/default/grub.d/50-cloudimg-settings.cfg | grep CMDLINE"
echo 'GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT isolcpus=managed_irq,domain,1,3 nohz_full=1,3 rcu_nocbs=1,3 irqaffinity=0,2"' | sudo tee /etc/default/grub.d/99-lt-tuning.cfg >/dev/null
run "cat /etc/default/grub.d/99-lt-tuning.cfg"
run "sudo update-grub 2>&1 | tail -n 3"
run "grep -m1 'linux.*vmlinuz' /boot/grub/grub.cfg | sed 's/root=[^ ]*/root=.../'"
