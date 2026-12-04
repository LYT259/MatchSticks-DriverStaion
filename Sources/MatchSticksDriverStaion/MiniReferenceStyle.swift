/// Mini Driver Station 照哪款官方驾驶台的界面来做。
///
/// rawValue 是持久化值（设置键 matchsticks.miniReferenceStyle），属于「命名即契约」，不随显示名改：
/// 老版本写下的 niClassic / firstModern 原样读回。显示名用官方产品名。
enum MiniReferenceStyle: String, CaseIterable {
    /// NI LabVIEW 的经典 FRC Driver Station。
    case niClassic
    /// WPILib 2027 款 FIRST Driver Station。
    case firstModern

    var displayName: String {
        switch self {
        case .niClassic: return "FRC Driver Station"
        case .firstModern: return "FIRST Driver Station"
        }
    }
}
