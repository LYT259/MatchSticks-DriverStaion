// MARK: 诊断记录上传队列（DiagnosticsQueue / DiagnosticsUpload；ADR-0011）
//
// 纯状态机与封帧格式：入队 / 去重 / 超限 / 过期 / 退避 / 唤醒 / 拒绝不重试 / 落盘恢复，
// 以及请求体的分段布局、gzip 外壳、CRC-32 校验向量、清单拼装。

import Foundation
import DSCore

private func diagnosticsTempFile(_ label: String) -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("matchsticks-driver-staion-diagqueue-\(label)-\(UUID().uuidString)")
}

private func diagnosticsItem(_ id: String, at created: Date) -> DiagnosticsQueueState.Item {
    DiagnosticsQueueState.Item(id: id, fileName: "\(id).msdiag", createdAt: created)
}

func diagnosticsQueueBackoffTests() {
    let table: [TimeInterval] = [60, 300, 900, 3600]
    for (index, expected) in table.enumerated() {
        check(DiagnosticsQueue.backoff(afterFailedAttempts: index + 1) == expected, "第 \(index + 1) 次失败后等 \(expected) 秒")
    }
    check(DiagnosticsQueue.backoff(afterFailedAttempts: 9) == 3600, "退避封顶 60 分钟")
    check(DiagnosticsQueue.backoff(afterFailedAttempts: 0) == 60, "0 次按 1 次处理")
}

func diagnosticsQueueStateTests() {
    let t0 = Date(timeIntervalSince1970: 1_764_000_000)
    var state = DiagnosticsQueueState()

    // 入队与去重
    DiagnosticsQueue.add(diagnosticsItem("a", at: t0), to: &state, now: t0)
    DiagnosticsQueue.add(diagnosticsItem("b", at: t0), to: &state, now: t0)
    check(state.items.map(\.id) == ["a", "b"], "按入队顺序排列")
    let dropped = DiagnosticsQueue.add(diagnosticsItem("a", at: t0), to: &state, now: t0)
    check(dropped.isEmpty && state.items.count == 2, "同一 id 不重复入队")

    // 到期才轮到；先到先试
    check(DiagnosticsQueue.nextDue(in: state, now: t0)?.id == "a", "没设等待的立即可试")
    DiagnosticsQueue.recordFailure(id: "a", error: "HTTP 503", retry: true, in: &state, now: t0)
    check(state.items[0].attempts == 1 && state.items[0].nextAttemptAt == t0.addingTimeInterval(60), "失败一次等 60 秒")
    check(state.items[0].lastError == "HTTP 503", "记下最后一次错误")
    check(DiagnosticsQueue.nextDue(in: state, now: t0)?.id == "b", "a 在等，轮到 b")
    check(DiagnosticsQueue.nextDue(in: state, now: t0.addingTimeInterval(60))?.id == "a", "60 秒后 a 又到期")
    check(DiagnosticsQueue.nextWake(in: state, now: t0) == t0.addingTimeInterval(60), "下一次唤醒时刻 = 最早的到期")
    check(DiagnosticsQueue.nextWake(in: DiagnosticsQueueState(), now: t0) == nil, "空队列没有唤醒时刻")

    // 再失败：退避加长
    DiagnosticsQueue.recordFailure(id: "a", error: "x", retry: true, in: &state, now: t0.addingTimeInterval(60))
    check(state.items[0].attempts == 2 && state.items[0].nextAttemptAt == t0.addingTimeInterval(360), "第二次失败等 300 秒")

    // 网络变化：全部立即可试
    DiagnosticsQueue.wake(&state)
    check(state.items.allSatisfy { $0.nextAttemptAt == nil }, "唤醒后清空等待")

    // 服务端明确拒绝：出队，不重试
    DiagnosticsQueue.recordFailure(id: "b", error: "HTTP 400", retry: false, in: &state, now: t0)
    check(state.items.map(\.id) == ["a"], "被拒的出队")

    // 成功：出队并累计
    DiagnosticsQueue.recordSuccess(id: "a", in: &state)
    check(state.items.isEmpty && state.uploadedCount == 1, "成功出队、累计 1")

    // 过期：超过 14 天的丢掉
    var aged = DiagnosticsQueueState()
    DiagnosticsQueue.add(diagnosticsItem("old", at: t0), to: &aged, now: t0)
    DiagnosticsQueue.add(diagnosticsItem("new", at: t0.addingTimeInterval(15 * 86_400)), to: &aged, now: t0.addingTimeInterval(15 * 86_400))
    check(aged.items.map(\.id) == ["new"], "入队时把 15 天前的挤掉")

    // 超限：超过 50 份时从最旧的丢起
    var many = DiagnosticsQueueState()
    for index in 0..<53 {
        DiagnosticsQueue.add(diagnosticsItem(String(format: "s%02d", index), at: t0), to: &many, now: t0)
    }
    check(many.items.count == DiagnosticsQueue.maxItems, "上限 50 份（\(many.items.count)）")
    check(many.items.first?.id == "s03" && many.items.last?.id == "s52", "丢的是最旧的三份")

    // 关掉共享：清空
    let removed = DiagnosticsQueue.removeAll(&many)
    check(removed.count == 50 && many.items.isEmpty && many.uploadedCount == 0, "清空返回全部条目")
}

func diagnosticsQueuePersistenceTests() {
    let url = diagnosticsTempFile("state")
    defer { try? FileManager.default.removeItem(at: url) }
    check(DiagnosticsQueue.load(from: url) == nil, "文件不存在 → nil")

    var state = DiagnosticsQueueState()
    let t0 = Date(timeIntervalSince1970: 1_764_000_000)
    DiagnosticsQueue.add(diagnosticsItem("a", at: t0), to: &state, now: t0)
    DiagnosticsQueue.recordFailure(id: "a", error: "offline", retry: true, in: &state, now: t0)
    state.uploadedCount = 7
    check(DiagnosticsQueue.save(state, to: url), "落盘成功")
    let restored = DiagnosticsQueue.load(from: url)
    check(restored == state, "读回的状态逐字段一致（\(String(describing: restored))）")

    try? "not json".write(to: url, atomically: true, encoding: .utf8)
    check(DiagnosticsQueue.load(from: url) == nil, "坏文件 → nil，不崩")
}

func diagnosticsUploadFormatTests() {
    // CRC-32 校验向量（IEEE 802.3）
    check(DiagnosticsUpload.crc32(Data("123456789".utf8)) == 0xCBF4_3926, "CRC-32(\"123456789\") = CBF43926")
    check(DiagnosticsUpload.crc32(Data()) == 0, "CRC-32(空) = 0")
    let swift = Data("The quick brown fox jumps over the lazy dog".utf8)
    check(DiagnosticsUpload.crc32(swift) == 0x414F_A339, "CRC-32(quick brown fox) = 414FA339")

    // gzip 外壳：10 字节头 + DEFLATE + CRC（小端）+ 原长度（小端）
    let payload = Data("hello diagnostics".utf8)
    // DEFLATE 字节本身由平台压缩接口产生，这里用任意字节只验外壳布局
    let deflate = Data([0xCB, 0x48, 0xCD, 0xC9, 0xC9, 0x57, 0x00, 0x00])
    let gzip = DiagnosticsUpload.gzipContainer(deflate: deflate, crc32: DiagnosticsUpload.crc32(payload), originalSize: UInt32(payload.count))
    check(Array(gzip.prefix(10)) == [0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xff], "gzip 头：magic + DEFLATE + 无附加字段")
    check(gzip.count == 10 + deflate.count + 8, "总长 = 头 + DEFLATE + 8")
    let trailer = gzip.suffix(8)
    check(trailer.prefix(4) == withUnsafeBytes(of: DiagnosticsUpload.crc32(payload).littleEndian) { Data($0) }, "CRC-32 小端")
    check(trailer.suffix(4) == withUnsafeBytes(of: UInt32(payload.count).littleEndian) { Data($0) }, "原长度小端")

    // 请求体：4 字节大端清单长度 + 清单 + gzip
    let manifest = Data(#"{"format":1,"id":"x"}"#.utf8)
    let body = DiagnosticsUpload.frame(manifest: manifest, gzip: gzip)
    let length = body.prefix(4).reduce(0) { ($0 << 8) | UInt32($1) }
    check(length == UInt32(manifest.count), "前 4 字节是清单长度（大端）")
    check(body.dropFirst(4).prefix(manifest.count) == manifest, "随后是清单原文")
    check(body.suffix(gzip.count) == gzip, "最后是 gzip 原样")
}

func diagnosticsManifestTests() {
    let directory = diagnosticsTempFile("manifest")
    defer { try? FileManager.default.removeItem(at: directory) }
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let ext = SessionLogFormat.fileExtension

    let good = directory.appendingPathComponent("good.\(ext)")
    let begin = #"{"type":"begin","format":1,"id":"abc12345-0000-0000-0000-000000000000","team":254,"protocol":"ni","simulator":true,"startedAt":1764000003020,"appVersion":"0.1.0-test"}"#
    let end = #"{"type":"end","reason":"operatorDisable","summary":{"enabledMs":3000}}"#
    try? "\(begin)\n{\"type\":\"ticks\",\"runs\":[[3,7,0.020]]}\n\(end)\n".write(to: good, atomically: true, encoding: .utf8)
    let manifest = DiagnosticsUpload.manifest(forSessionFile: good)
    check(manifest?.id == "abc12345-0000-0000-0000-000000000000", "清单取 begin 行的 id")
    let json = (try? JSONSerialization.jsonObject(with: manifest?.json ?? Data())) as? [String: Any]
    check((json?["format"] as? Int) == 1 && (json?["id"] as? String) == "abc12345-0000-0000-0000-000000000000", "清单含 format 与 id")
    check(((json?["begin"] as? [String: Any])?["team"] as? Int) == 254
            && ((json?["end"] as? [String: Any])?["reason"] as? String) == "operatorDisable", "清单含 begin 与 end 两行原文")

    let unfinished = directory.appendingPathComponent("unfinished.\(ext)")
    try? "\(begin)\n".write(to: unfinished, atomically: true, encoding: .utf8)
    check(DiagnosticsUpload.manifest(forSessionFile: unfinished) == nil, "没收尾的文件拼不出清单")

    let wrongFirst = directory.appendingPathComponent("wrong.\(ext)")
    try? "{\"type\":\"ticks\"}\n\(end)\n".write(to: wrongFirst, atomically: true, encoding: .utf8)
    check(DiagnosticsUpload.manifest(forSessionFile: wrongFirst) == nil, "首行不是 begin → nil")

    let unclean = directory.appendingPathComponent("unclean.\(ext)")
    let marked = #"{"type":"end","reason":"uncleanExit","detectedAt":1764000000000,"summary":{"uncleanExit":true}}"#
    try? "\(begin)\n\(marked)\n".write(to: unclean, atomically: true, encoding: .utf8)
    check(DiagnosticsUpload.manifest(forSessionFile: unclean) != nil, "异常退出的补标记文件也能上传")
}

func runAllDiagnosticsQueueTests() {
    runTest("diagnosticsQueueBackoff", diagnosticsQueueBackoffTests)
    runTest("diagnosticsQueueState", diagnosticsQueueStateTests)
    runTest("diagnosticsQueuePersistence", diagnosticsQueuePersistenceTests)
    runTest("diagnosticsUploadFormat", diagnosticsUploadFormatTests)
    runTest("diagnosticsManifest", diagnosticsManifestTests)
}
