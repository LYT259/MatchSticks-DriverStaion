import Foundation
import DSCore

// MARK: 测试宿主的数据目录门禁（#338）
//
// 用例里 startSessionRecording() 不指定 Outbox 时，DSModel 把诊断上传队列写到 Application Support 根下的
// MatchSticksDriverStaion/Outbox/queue.json；根没有被覆盖时那就是正式数据目录。一趟全量会把它改写七八次，
// 用户待上传的队列被写成空的（SessionRecordingTests、#306 的用例都是这样写的）。
//
// 宿主不论带什么参数启动，都要在构造任何应用状态之前确认根已经指到别处：缺失、指回正式位置，一律拒绝启动。
// 这里只做判定，不替调用方挑目录——谁建的目录谁来删，建目录与清理都归 scripts/test-ui.sh
// （scripts/ui-test-data-isolation.sh）。

enum UITestDataIsolation {
    /// 拒绝启动时写在说明里的话；scripts/test-ui.sh 的门禁自检按它认「是门禁拦下的」。
    static let refusal = "测试必须隔离数据目录"

    /// 覆盖值可以用的条件：非空，不等于家目录下的 Application Support 本身，也不与四个品牌目录相同或落在它们里面。
    /// 不可用时返回原因。
    /// - parameters:
    ///   - environment: 待检查的环境；默认取本进程的。
    ///   - defaultBase: 没有覆盖值时 Application Support 根的落点；调用方传 `environment: [:]` 取默认解析。
    static func defect(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaultBase: URL = AppSupportDirectory.applicationSupportBaseURL(environment: [:])
    ) -> String? {
        guard let raw = environment[AppSupportDirectory.overrideEnvironmentKey], !raw.isEmpty else {
            return "没有设置 \(AppSupportDirectory.overrideEnvironmentKey)"
        }
        let override = canonical(URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)).path
        let base = canonical(defaultBase)
        if override == base.path {
            return "覆盖值就是正式的 Application Support（\(base.path)）"
        }
        for name in [AppSupportDirectory.name, AppSupportDirectory.interimName,
                     AppSupportDirectory.dsName, AppSupportDirectory.legacyName] {
            // 比 path 而不比 URL：同一个目录带不带尾斜杠，URL 判不相等
            let production = canonical(base.appendingPathComponent(name, isDirectory: true)).path
            if override == production || override.hasPrefix(production + "/") {
                return "覆盖值落在正式数据目录里（\(production)）"
            }
        }
        return nil
    }

    /// 去掉写法上的差别（尾斜杠、`..`、符号链接），两条路径才能比。
    private static func canonical(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    /// 全量运行开头的自检：判定规则本身，以及本进程确实带着可用的覆盖值启动、生产侧的解析也认它。
    @MainActor
    static func checks(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
        let key = AppSupportDirectory.overrideEnvironmentKey
        let base = URL(fileURLWithPath: "/Users/someone/Library/Application Support", isDirectory: true)
        check(defect(environment: [:], defaultBase: base) == "没有设置 \(key)", "数据目录门禁：没有覆盖值就报出缺失")
        check(defect(environment: [key: ""], defaultBase: base) != nil, "数据目录门禁：空的覆盖值等同没设")
        check(defect(environment: [key: "/Users/someone/Library/Application Support/"], defaultBase: base) != nil,
              "数据目录门禁：覆盖值就是正式 Application Support 时拒绝")
        check(defect(environment: [key: base.path + "/MatchSticksDriverStaion"], defaultBase: base) != nil,
              "数据目录门禁：覆盖值是正式数据目录本身时拒绝")
        check(defect(environment: [key: base.path + "/MatchSticksDriverStaion/Outbox/"], defaultBase: base) != nil,
              "数据目录门禁：覆盖值落在正式数据目录里面时拒绝")
        check(defect(environment: [key: base.path + "/MatchSticksDriverStaion/Outbox/../"], defaultBase: base) != nil,
              "数据目录门禁：带 .. 的写法绕不过去")
        check(defect(environment: [key: base.path + "/GHDriverStation"], defaultBase: base) != nil,
              "数据目录门禁：旧品牌目录同样算正式数据目录")
        check(defect(environment: [key: "/private/tmp/msds-ui-tests/run-1-AbC123/support"], defaultBase: base) == nil,
              "数据目录门禁：别处的目录放行")
        check(defect(environment: [key: base.path + "/msds-ui-tests"], defaultBase: base) == nil,
              "数据目录门禁：Application Support 下的另一个目录放行")
        // 能走到这里说明启动门禁已经放行；再确认生产侧的解析与门禁看的是同一个根。
        if let raw = ProcessInfo.processInfo.environment[key], !raw.isEmpty {
            let resolved = canonical(AppSupportDirectory.applicationSupportBaseURL()).path
            check(resolved == canonical(URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)).path,
                  "数据目录门禁：运行期的 Application Support 根就是覆盖值（\(resolved)）")
        }
    }
}
