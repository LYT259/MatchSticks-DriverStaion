#!/bin/bash
# 测试用的入口垫片：先把 SIGINT / SIGQUIT 设回默认，再 exec 被测的命令行。
#
# 非交互 shell 用 & 起的后台作业会把 SIGINT / SIGQUIT 设成忽略，而且跨 fork / exec 一路继承。
# 对「进来时就被忽略」的信号，shell 的 trap 既不能重置也不能捕获，被测脚本里的 trap '…' INT 就形同虚设
# （#624：调度器 validate-beta.sh 正是这样起 validate-all.sh 的，test-room-bench.sh 的中断用例于是
# 永远等不到被测脚本退出）。进程总能改自己的信号 disposition，所以在 python 里显式设回默认再 exec。
#
# 用法：int-default-launcher.sh <目录> <命令行…>
cd "$1"
shift
exec python3 -c 'import os, signal, sys
signal.signal(signal.SIGINT, signal.SIG_DFL)
signal.signal(signal.SIGQUIT, signal.SIG_DFL)
os.execvp(sys.argv[1], sys.argv[1:])' "$@"
