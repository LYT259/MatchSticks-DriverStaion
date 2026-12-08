import DSCore
import Foundation

// AI 专用 CLI 的进程入口（Phase 1 只读；Phase 2 加控制类命令，ADR-0023）。
// 命令逻辑都在 DSCore 的 AICLI 里（测试可以进程内调用）；这里只做信号登记、标准流的写出与退出码。

let standardOutput = FileHandle.standardOutput
let standardError = FileHandle.standardError

/// 一行一次 write：流式输出的多行不会被拆成半行交错。stdout 的行自带换行，stderr 的诊断文本在这里补上。
func writeLine(_ line: String, to handle: FileHandle) {
    let text = line.hasSuffix("\n") ? line : line + "\n"
    guard let data = text.data(using: .utf8) else { return }
    try? handle.write(contentsOf: data)
}

// SIGINT / SIGTERM 只记一个标记：阻塞中的控制命令（enable、practice start、run-step）与 daemon
// 看到它就先失能再退出。被 kill -9 时来不及看，但会话一断宿主那边同样立刻失能。
AIProcessSignals.installStopHandlers()

let exitCode = AICLI.run(AICLI.Context(
    arguments: Array(CommandLine.arguments.dropFirst()),
    environment: { ProcessInfo.processInfo.environment[$0] },
    stdout: { writeLine($0, to: standardOutput) },
    stderr: { writeLine($0, to: standardError) }
))
exit(exitCode)
