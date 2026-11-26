#!/bin/bash
source ~/lt/lib.sh
cat > /tmp/openmax.py <<'PY'
import os
fds=[]
try:
    while True: fds.append(os.open('/dev/null', os.O_RDONLY))
except OSError as e: print('opened', len(fds), 'then:', e)
PY
note "1b. 提高软限制 / 用 root 提高硬限制"
run "ulimit -n 65536; ulimit -n; python3 /tmp/openmax.py"
run "ulimit -n 2000000 2>&1; ulimit -n"
run "sudo bash -c 'ulimit -n 200000; ulimit -n; python3 /tmp/openmax.py'"
run "sudo bash -c 'ulimit -n 2000000' 2>&1; echo '(fs.nr_open=1048576 is the ceiling)'"
