#!/bin/bash
# 用法：push.sh 主机 脚本...   把 lib.sh 和脚本传上去
h=$1; shift
cd "$(dirname "$0")"
tar cf - lib.sh "$@" | ssh "$h" 'mkdir -p ~/lt/out && tar xf - -C ~/lt && sed -i "s/\r$//" ~/lt/*.sh && chmod +x ~/lt/*.sh' 2>&1 | grep -v Warning || true
