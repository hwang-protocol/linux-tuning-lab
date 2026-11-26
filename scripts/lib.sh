# 记录工具：打印 "$ 命令"，再打印它的输出；非 0 退出码也记下来
run() {
  printf '\n$ %s\n' "$*"
  bash -c "$*" 2>&1
  local rc=$?
  [ $rc -ne 0 ] && printf '[exit %d]\n' $rc
  return 0
}
note() { printf '\n### %s\n' "$*"; }
