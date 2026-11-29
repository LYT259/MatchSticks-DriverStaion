import SwiftUI

/// FIRST Driver Station 界面的配色、字体与几何常量。
///
/// 配色取自官方主界面截图（WPILib 博客《The 2027 FIRST Driver Station》，@2x）逐点取样；
/// 几何取自同一张图的逐行 / 逐列扫描，以 pt 计，原点在窗口内容区左上角（官方窗口 1250pt 宽，
/// 内容区 194.5pt 高）。我们的窗口整幅宽、内容区 200pt 高：固定尺寸的区块按官方坐标靠左上排，
/// 右侧的图表卡片吃掉多出来的宽度。
enum FIRSTDS {
    // MARK: 配色

    static let background = Color(sRGBHex: 0x181818)
    /// 卡片、状态灯组、图表底。
    static let card = Color(sRGBHex: 0x2B2B2B)
    /// E-Stop、刷新这类小方块按钮。
    static let control = Color(sRGBHex: 0x464646)
    /// 模式格、未使能的 Enable、侧栏未选中的图标块。
    static let button = Color(sRGBHex: 0x555555)
    /// 选中的侧栏图标块、Match 格。
    static let accent = Color(sRGBHex: 0xAA1111)
    static let barOff = Color(sRGBHex: 0xFF0000)
    static let barOn = Color(sRGBHex: 0x008000)
    /// Enable 键：未使能时灰、已使能时深绿。
    static let enableIdle = Color(sRGBHex: 0x555555)
    static let enableOn = Color(sRGBHex: 0x006400)
    /// Disable 键：未使能时暗红、已使能时亮红（文字变 Tap To Disable）。
    static let disableIdle = Color(sRGBHex: 0x8B0000)
    static let disableOn = Color(sRGBHex: 0xFF0000)
    static let aStop = Color(sRGBHex: 0xFFA500)
    /// 下拉框底色与描边。
    static let field = Color(sRGBHex: 0x0E0E0E)
    static let fieldInner = Color(sRGBHex: 0x1A1A1A)
    static let fieldBorder = Color(sRGBHex: 0xC0C0C0)
    static let text = Color.white
    static let muted = Color(sRGBHex: 0xA0A0A0)
    static let axisLabel = Color(sRGBHex: 0x8C8C8C)
    static let tick = Color(sRGBHex: 0x9E9E9E)
    // 图表图例：Battery 黄、Lost Packets 橙、Ping 绿、CPU 红，曲线同色。
    static let seriesBattery = Color(sRGBHex: 0xFFFF00)
    static let seriesLostPackets = Color(sRGBHex: 0xFFA500)
    static let seriesPing = Color(sRGBHex: 0x008000)
    static let seriesCPU = Color(sRGBHex: 0xFF0000)

    // MARK: 字体（官方内嵌 Roboto 与 Roboto Mono；字号按截图里的字高反推）

    /// 界面文字与下拉框、站位、图表以外的等宽读数：和官方截图逐项量字高得来（墨迹高 10.5–11pt）。
    static let uiSize: CGFloat = 14
    static let monoSize: CGFloat = 14
    /// 队伍 / 地址两行（官方墨迹高 11pt，和 15pt 的 Roboto Mono 一致）。
    static let teamSize: CGFloat = 15
    /// 电压（官方墨迹高 16pt）与计时器三位数（官方墨迹高 9pt、字距 7.25pt）。
    static let voltageSize: CGFloat = 20
    static let timerDigitsSize: CGFloat = 12
    static let smallMonoSize: CGFloat = 13

    static func label(_ size: CGFloat = uiSize, weight: Font.Weight = .regular) -> Font {
        .custom("Roboto", size: size).weight(weight)
    }

    static func mono(_ size: CGFloat = monoSize) -> Font {
        .custom("Roboto Mono", size: size)
    }

    // MARK: 几何

    enum Layout {
        /// 两侧图标栏：宽 37、离窗口边 2，图标块高 45、块间距 4。
        static let railWidth: CGFloat = 37
        static let railInset: CGFloat = 2
        static let railTileHeight: CGFloat = 45
        static let railGap: CGFloat = 4
        static let railTileRadius: CGFloat = 3
        static let railIconSize: CGFloat = 24

        /// 内容区离左图标栏 5pt。下面的横向坐标都以「OpMode 下拉框左缘」为 0，
        /// 纵向都以「第一行区块的顶边」为 0（两者都是扣掉这 5pt 内边距之后的值）。
        static let contentInset: CGFloat = 5

        static let cardRadius: CGFloat = 9
        static let controlRadius: CGFloat = 9
        static let bigButtonRadius: CGFloat = 12
        static let fieldRadius: CGFloat = 5
        static let fieldBorderWidth: CGFloat = 1

        /// 第一行各区块的宽度与间距（官方：下拉 243 | 9.5 | 状态灯 79.5 | 11 | 刷新 35 | 11 | 链路 101.5 | 0.5 | 电压 145.5 | 5.5 | 模式格 125.5 | 10.5 | 图表 …）。
        static let opModeWidth: CGFloat = 243
        static let statusCardGap: CGFloat = 9.5
        static let statusCardWidth: CGFloat = 79.5
        static let statusCardHeight: CGFloat = 82
        static let refreshGap: CGFloat = 11
        static let refreshWidth: CGFloat = 35
        static let refreshHeight: CGFloat = 30.5
        static let linkCardWidth: CGFloat = 101.5
        static let batteryColumnWidth: CGFloat = 145.5
        static let sparklineHeight: CGFloat = 38.5
        static let stateBoxHeight: CGFloat = 38.5
        static let modeGridGap: CGFloat = 5.5
        static let modeGridWidth: CGFloat = 125.5
        static let modeGridHeight: CGFloat = 82
        /// 模式格卡片四周留的边：卡片里先留 5pt，内部才是灰格。
        static let modeGridInset: CGFloat = 5
        /// 第一行到图表卡片之间固定的总宽（图表卡片从这里开始，向右吃掉余下的宽度）。
        static let fixedPartWidth: CGFloat = 767.5
        static let chartGapLeading: CGFloat = 10.5
        static let chartGapTrailing: CGFloat = 6

        /// 状态灯条：三条，每行高 24.25，条高 8.5，第一行顶边在 9.6。
        static let barHeight: CGFloat = 8.5
        static let barRowPitch: CGFloat = 24.25
        static let barTopInset: CGFloat = 9.6

        /// E-Stop 小方块（在状态灯卡片下方 6pt）。
        static let estopSize = CGSize(width: 36, height: 30.5)
        static let estopTop: CGFloat = 88

        /// OpMode 三组：标签行顶边在 1.3，下拉框顶边在 21.5、高 31.5，每组相距 53。
        static let fieldHeight: CGFloat = 31.5
        static let opModeGroupPitch: CGFloat = 53
        static let opModeFirstFieldTop: CGFloat = 21.5
        static let opModeLabelTop: CGFloat = 1.3

        /// 第二行：计时卡、队伍卡、Enable / Disable。纵向相对第一行顶边。
        static let bottomRowTop: CGFloat = 102.5
        static let timerCardLeading: CGFloat = 388.5
        static let timerCardWidth: CGFloat = 142.5
        static let timerCardHeight: CGFloat = 37.5
        static let teamCardTop: CGFloat = 146.5
        static let teamCardHeight: CGFloat = 37
        static let enableCardLeading: CGFloat = 539
        static let enableCardWidth: CGFloat = 98
        static let disableCardWidth: CGFloat = 131
        static let bigCardHeight: CGFloat = 82
        static let bigButtonInset: CGFloat = 6

        /// 「Auto Mode 3⟶Tele Op Mode 2」一行：电压 / 状态卡片正下方，左缘与电压卡片对齐，顶边在 84；
        /// 宽度到模式格右缘为止。
        static let transitionLineLeading: CGFloat = 490
        static let transitionLineWidth: CGFloat = 276.5
        static let transitionLineTop: CGFloat = 84
    }
}

extension Color {
    /// 截图取样得到的 sRGB 颜色。
    init(sRGBHex hex: UInt32) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: 1)
    }
}
