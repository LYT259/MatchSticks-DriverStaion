// DSCoreRoomBench — 联机练习房间第 5 步 5A 的本机多实例联测驱动（测试专用）。
//
//   run        编排：规划端口、拉起 4 个 DS 实例与各自的模拟器、按 docs/bench-checklist.md 2P-1 逐项落检查、收尾并出结论
//   reanalyze  对一份已有的证据目录离线重算同步统计与停机时延（只读那份证据，不起任何进程）
//   instance   一个 DS 实例（由 run 拉起；也可以单独跑来手工探查）
//   clockrecv  时钟标定用的回环 UDP 接收端（由 run 拉起）
//
// 入口脚本是 scripts/room-bench.sh。本目标不进 scripts/test-*.sh 的全量清单，不随应用打包，
// 也不向前端或 C ABI 暴露任何入口。事后读证据、下判定的那段代码在 DSCoreRoomBenchEvidence 里，
// 回归测试 DSCoreTests 用的是同一份。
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
                          [--negative-control <故障名>]
      DSCoreRoomBench reanalyze --evidence <已有证据目录> --out <结果目录>
      DSCoreRoomBench instance --config <实例配置 JSON>
      DSCoreRoomBench clockrecv --port <UDP 端口>

    reanalyze 不起任何进程，只读已有证据目录里的控制包记录重算同步统计、零使能断言与停机时延，结果写进另一个目录。
    「某时刻之后不该有使能包」的断言都在收尾之后统一判，逐条结果在证据目录的 zero-enable-windows.json 里。
    离线重算先把这份文件当登记清单核对（条数对 summary.json、倒数段对局次记录、场景登记对联测计划），少了、多了、重复、错配都判失败，再逐条判。
    这类窗口以这个实例下一次被武装的时刻为终点（两端都算在内）：武装时刻取编排器观察到它已武装的那一刻，记在 rounds.jsonl 的 tArmed 里；
    更早的证据没记，退而取下一局开赛命令的时刻，依据写在 endBoundBasis 里。停机时延那种窗口（latencies.json）没有下一次武装、进程也没结束才往后看 30 秒，
    兜底不抢在下一次武装前面；它的使能包从哪里数起写在 after 里：命令类事件从实例处理完那一刻数起（handled），外部计时的事件从事件之后的首个失能包数起（firstDisabled）。
    latencies.json 里自相矛盾的记失败（发出晚于处理完成、after 对不上、记下的读数与重算的对不上）；命令类事件没记合格上限的，使能包照样判、上限记未验证；
    更早的驱动没记发出时刻与合格上限的不算问题，口径定不下来的从首个失能包之后判，判不了的记未验证。
    武装之后到统一开赛之前的倒数段另有一类断言（after = armed）：每局每个参赛实例一段，从开赛命令到统一开赛时刻，
    按 rounds.jsonl 的 tArmed 与 tStartAt 派生；这两样没记的记未验证。
    退出码：0 全部通过、1 有不通过的检查、2 没法分析（缺 rounds.jsonl 等）、3 没有不通过的检查但有未验证。

    --negative-control 往指定实例的证据记录里故意做手脚（可用：forged-enable、corrupt-line、missing-timestamp、
    undecodable、stop-recording、forged-enable-spectator、undecodable-spectator、stop-recording-after-stop、
    stop-recording-before-teleop、stop-recording-clean-round、forged-enable-after-abort、forged-enable-after-kick、
    forged-enable-before-arming、forged-enable-before-arming-after-abort、forged-enable-after-fallback、
    forged-enable-right-after-arming、forged-enable-mid-countdown），
    用来证明零使能断言读的是这份记录、而且能被弄失败，同步统计与停机时延也认得出被动过的记录。那一轮的结论不能当联测结果用。

    通常经 scripts/room-bench.sh 调用。
    """)
    exit(0)
default:
    FileHandle.standardError.write(Data("DSCoreRoomBench: 不认识的子命令 \(command)\n".utf8))
    exit(2)
}
