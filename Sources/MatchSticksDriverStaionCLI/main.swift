import DSCore
import Foundation

// AI 专用 CLI 的进程入口（Phase 1：只读，ADR-0022）。
// 命令逻辑都在 DSCore 的 AICLI 里（测试可以进程内调用）；这里只做标准流的写出与退出码。

let standardOutput = FileHandle.standardOutput
let standardError = FileHandle.standardError

/// 一行一次 write：流式输出的多行不会被拆成半行交错。stdout 的行自带换行，stderr 的诊断文本在这里补上。
func writeLine(_ line: String, to handle: FileHandle) {
    let text = line.hasSuffix("\n") ? line : line + "\n"
    guard let data = text.data(using: .utf8) else { return }
    try? handle.write(contentsOf: data)
}

let exitCode = AICLI.run(AICLI.Context(
    arguments: Array(CommandLine.arguments.dropFirst()),
    environment: { ProcessInfo.processInfo.environment[$0] },
    stdout: { writeLine($0, to: standardOutput) },
    stderr: { writeLine($0, to: standardError) }
))
exit(exitCode)
