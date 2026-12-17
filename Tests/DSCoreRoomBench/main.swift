// DSCoreRoomBench — 联机练习房间第 5 步 5A 的本机多实例联测驱动（测试专用）。
//
//   run        编排：规划端口、拉起 4 个 DS 实例与各自的模拟器、按 docs/bench-checklist.md 2P-1 逐项落检查、收尾并出结论
//   reanalyze  对一份已有的证据目录离线重算同步统计与停机时延（只读那份证据，不起任何进程）
//   instance   一个 DS 实例（由 run 拉起；也可以单独跑来手工探查）
//   clockrecv  时钟标定用的回环 UDP 接收端（由 run 拉起）
//
// 入口脚本是 scripts/room-bench.sh。本目标不进 scripts/test-*.sh 的全量清单，不随应用打包，
// 也不向前端或 C ABI 暴露任何入口。
import Foundation

var arguments = Array(CommandLine.arguments.dropFirst())
let command = arguments.first ?? ""
if !arguments.isEmpty { arguments.removeFirst() }

switch command {
case "instance":
    benchInstanceMain(arguments)
case "clockrecv":
    benchClockReceiverMain(arguments)
case "run":
    benchRunMain(arguments)
case "reanalyze":
    benchReanalyzeMain(arguments)
case "", "help", "-h", "--help":
    print("""
    DSCoreRoomBench — 联机练习房间 5A 本机多实例模拟器联测驱动（测试专用）

    用法：
      DSCoreRoomBench run --out <证据目录> --sim <MatchSticksDriverStaionSim> [--sha <待验 SHA>] [--port-base <端口>] [--clean-rounds <局数>]
      DSCoreRoomBench reanalyze --evidence <已有证据目录> --out <结果目录>
      DSCoreRoomBench instance --config <实例配置 JSON>
      DSCoreRoomBench clockrecv --port <UDP 端口>

    reanalyze 不起任何进程，只读已有证据目录里的控制包记录重算同步统计与停机时延，结果写进另一个目录。

    通常经 scripts/room-bench.sh 调用。
    """)
    exit(0)
default:
    FileHandle.standardError.write(Data("DSCoreRoomBench: 不认识的子命令 \(command)\n".utf8))
    exit(2)
}
