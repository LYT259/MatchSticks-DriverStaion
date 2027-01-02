import SwiftUI

/// FIRST Driver Station 界面的配色、字体与几何常量。
///
/// 取自官方 FIRST Driver Station 2027.0.0-alpha-8 的真实窗口：9 个页面组合的截图和控件坐标表。
/// 窗口内容区 1280×200，所有坐标以 pt 计、原点在内容区左上角；几何直接取自控件坐标表，
/// 颜色在截图的纯色区逐点取样。
enum FIRSTDS {
    // MARK: 配色

    static let background = Color(sRGBHex: 0x181818)
    /// 电压 / 状态 / 计时 / 队伍 / 站位各卡片、图表底、手柄与显示区。
    static let card = Color(sRGBHex: 0x2B2B2B)
    /// OpModes 页的折叠小方块。
    static let control = Color(sRGBHex: 0x464646)
    /// Not Ready、未选中的模式格、Refresh 与 View Camera。
    static let button = Color(sRGBHex: 0x555555)
    /// 图标栏的选中条、Display / Alerts 的下划线、选中的图标。
    static let accent = Color(sRGBHex: 0x1572DC)
    /// 选中的模式格（Tele / Auto / Util / Match）。
    static let tileSelected = Color(sRGBHex: 0x1658B0)
    static let barOff = Color(sRGBHex: 0xFF0000)
    static let barOn = Color(sRGBHex: 0x008000)
    /// 大红键：失能时暗红。
    static let disableIdle = Color(sRGBHex: 0x8B0000)
    /// 已使能时的大键。官方没有已使能状态的截图，这里按深绿处理。
    static let enableOn = Color(sRGBHex: 0x006400)
    /// 下拉框与文本框的底色和描边；不可用的下拉框是中灰、无描边。
    static let field = Color(sRGBHex: 0x0E0E0E)
    static let fieldBorder = Color(sRGBHex: 0xC8C8C8)
    static let fieldDisabled = Color(sRGBHex: 0x696969)
    static let text = Color.white
    static let muted = Color(sRGBHex: 0xA0A0A0)
    /// Not Ready 的文字与坐标轴刻度。
    static let dim = Color(sRGBHex: 0x8C8C8C)
    /// 「Connect to a robot before loading cameras.」这类提示。
    static let error = Color(sRGBHex: 0xE8112D)
    /// 设置页开关：打开时轨道浅蓝、滑块白；关闭时轨道深灰带灰边。
    static let toggleOn = Color(sRGBHex: 0x56A1F4)
    static let toggleOffBorder = Color(sRGBHex: 0x767676)
    // 图表图例与曲线：Battery 黄、Lost Packets 橙、Ping 绿、CPU 红。
    static let seriesBattery = Color(sRGBHex: 0xFFFF00)
    static let seriesLostPackets = Color(sRGBHex: 0xFFA500)
    static let seriesPing = Color(sRGBHex: 0x008000)
    static let seriesCPU = Color(sRGBHex: 0xFF0000)
    static let axisLabel = Color(sRGBHex: 0x8C8C8C)
    static let tick = Color(sRGBHex: 0x9E9E9E)

    // MARK: 字体（官方内嵌 Roboto 与 Roboto Mono；字号按控件坐标表里的文字宽度反推）

    /// 界面文字：Roboto 14。
    static let uiSize: CGFloat = 14
    /// 页面标题（OpModes、Available Cameras、手柄名）：Roboto 16 加粗。
    static let titleSize: CGFloat = 16
    /// 等宽读数：电压、Reporting、Versions 是 12（「 0.00V」六个字符宽 43）。
    static let smallMonoSize: CGFloat = 12
    /// 队伍号与下拉框内容：Roboto Mono 14（「12363」五个字符宽 42）。
    static let monoSize: CGFloat = 14
    /// 计时器：Roboto Mono 28（「0:00」四个字符宽 67）。
    static let timerSize: CGFloat = 28

    static func label(_ size: CGFloat = uiSize, weight: Font.Weight = .regular) -> Font {
        AppFonts.roboto(size: size, weight: weight)
    }

    static func mono(_ size: CGFloat = monoSize, weight: Font.Weight = .regular) -> Font {
        AppFonts.robotoMono(size: size, weight: weight)
    }

    // MARK: 几何（内容区 1280×200）

    enum Layout {
        static let width: CGFloat = 1280
        static let height: CGFloat = 200

        static let cardRadius: CGFloat = 6
        static let controlRadius: CGFloat = 4
        static let fieldRadius: CGFloat = 6

        /// 两侧图标栏：宽 40，第一块顶边在 2，图标块 40×47、间距 3。
        /// 左栏的选中条在块的右缘（x 37–40），右栏的在左缘（x 0–3），都是 3×23。
        static let railWidth: CGFloat = 40
        static let railTop: CGFloat = 2
        static let railTileHeight: CGFloat = 47
        static let railGap: CGFloat = 3
        static let railIconSize: CGFloat = 23
        static let railIndicatorWidth: CGFloat = 3
        static let railIndicatorHeight: CGFloat = 23

        /// 三栏：左面板 440 | 中间状态列 400 | 右面板 440。窗口比 1280 宽时多出来的宽度全给右面板的页面。
        static let primaryWidth: CGFloat = 440
        static let centerWidth: CGFloat = 400
        static let secondaryWidth: CGFloat = 440
        /// 左右两块页面区：离所在面板 5pt，宽 390、高 190。
        static let pagesX: CGFloat = 45
        static let pagesY: CGFloat = 5
        static let pagesWidth: CGFloat = 390
        static let pagesHeight: CGFloat = 190
        static let pagesRight: CGFloat = pagesX + pagesWidth

        // MARK: OpModes 页

        /// 左半是标题和三组 OpMode：宽 190；折叠方块在 (207, 5)、28×28；右缘 239 是 1pt 的分栏线。
        static let opModesPaneWidth: CGFloat = 190
        static let opModesHeaderHeight: CGFloat = 28
        static let collapseSize = CGSize(width: 28, height: 28)
        static let collapseOrigin = CGPoint(x: 207, y: 5)
        static let paneBorderX: CGFloat = 239
        static let labelHeight: CGFloat = 22
        static let fieldHeight: CGFloat = 32
        static let opModeLabelTops: [CGFloat] = [33, 87, 142]
        static let opModeFieldTops: [CGFloat] = [55, 110, 164]
        /// 折叠后左面板只剩图标栏和一块展开方块。
        static let collapsedPrimaryWidth: CGFloat = 80
        static let opModeFieldSize = CGSize(width: opModesPaneWidth, height: fieldHeight)
        /// OpModes 页右半（Display | Alerts）里的弹出键，内容区 (395, 38)。
        static let opModesPopOut = CGRect(x: 395, y: 38, width: 32, height: 32)
        /// 左面板的页面区 (45, 5)、390×190。
        static let primaryPageRect = CGRect(x: pagesX, y: pagesY, width: pagesWidth, height: pagesHeight)

        // MARK: 中间状态列

        /// 状态灯列 (440, 5)、53×190：七行，每行 43×25，首行（No FMS）顶边 10，行距 25.5。
        static let statusColumnX: CGFloat = 440
        static let statusColumnWidth: CGFloat = 53
        static let statusRowX: CGFloat = 445
        static let statusRowWidth: CGFloat = 43
        static let statusRowHeight: CGFloat = 25
        static let statusFirstTop: CGFloat = 10
        static let statusRowPitch: CGFloat = 25.5
        static let indicatorSize = CGSize(width: 16, height: 16)
        static let indicatorX: CGFloat = 471

        static let batteryCard = CGRect(x: 498, y: 5, width: 169, height: 40)
        static let stateCard = CGRect(x: 671, y: 5, width: 168, height: 40)
        static let sparklineWidth: CGFloat = 120
        static let timerCard = CGRect(x: 498, y: 49, width: 126, height: 42)
        static let teamCard = CGRect(x: 628, y: 49, width: 82, height: 42)
        static let allianceCard = CGRect(x: 714, y: 49, width: 125, height: 42)
        static let stationCombo = CGRect(x: 719, y: 54, width: 115, height: 32)
        static let notReadyButton = CGRect(x: 500, y: 121, width: 74, height: 72)
        static let stateButton = CGRect(x: 575, y: 121, width: 149, height: 72)
        /// 模式格：四块 51×34，间隔 2，Tele 在左上。
        static let modeGrid = CGRect(x: 733, y: 122, width: 104, height: 70)
        static let modeTile = CGSize(width: 51, height: 34)

        // MARK: 右侧页面

        /// 右面板的页面区离面板左缘 5pt（内容区 845），右边也留 5pt 给图标栏。
        static let secondaryPageInset: CGFloat = 5
        /// 右面板的页面区 (845, 5)、390×190；窗口比 1280 宽时它向右延长。
        static let secondaryPageRect = CGRect(x: primaryWidth + centerWidth + secondaryPageInset, y: pagesY,
                                              width: pagesWidth, height: pagesHeight)
        /// 图表：图例在 (895, 5)，绘图区 (896, 26)、288×148。
        static let chartLegend = CGRect(x: 895, y: 5, width: 290, height: 20)
        static let chartPlot = CGRect(x: 896, y: 26, width: 288, height: 148)
        /// 右上角的方形图标键（弹出、清空）32×32，顶边离页面 8、右缘离页面 8、间距 8。
        static let cornerButtonSize = CGSize(width: 32, height: 32)
        static let cornerButtonTop: CGFloat = 13
        static let cornerButtonGap: CGFloat = 8
        /// Display and Alerts：显示半边 (845, 5)、187×190；中间竖线在 x 1040；告警半边从 1050 起。
        static let displayPaneWidth: CGFloat = 187
        static let displayAlertsDividerX: CGFloat = 1040
        static let alertsPaneX: CGFloat = 1050
        /// Camera 页。
        /// Camera 页（内容区坐标）：标题、弹出键、Refresh、提示、View Camera。
        static let cameraTitle = CGRect(x: 857, y: 23, width: 236, height: 19)
        static let cameraPopOut = CGRect(x: 1093, y: 17, width: 32, height: 32)
        static let cameraRefresh = CGRect(x: 1133, y: 17, width: 90, height: 31)
        static let cameraMessage = CGRect(x: 905, y: 57, width: 270, height: 16)
        static let cameraView = CGRect(x: 990, y: 153, width: 100, height: 29)

        // MARK: 其它左页

        /// Gamepads 页：顶部三个方块键 39×40，从 (46, 5) 起、间距 0；下面是清单 (45, 50)、120×145 和详情区。
        static let gamepadButtonSize = CGSize(width: 39, height: 40)
        static let gamepadList = CGRect(x: 45, y: 50, width: 120, height: 145)
        /// Settings 页的滚动视口：宽 374（右侧留 16 给滚动条）、高 190。
        static let settingsViewportWidth: CGFloat = 374
        /// Reporting 页：信息卡 (50, 66)、200×117；Versions 卡 (280, 5)、150×185；刷新键 (397, 162)、38×33。
        /// Reporting 页（内容区坐标）：读数卡 (50, 65)、200×120，六行，行距 20；Versions 卡 (280, 10)、150×150。
        static let reportingInfoCard = CGRect(x: 50, y: 65, width: 200, height: 120)
        static let reportingFirstLineTop: CGFloat = 66
        static let reportingLinePitch: CGFloat = 20
        static let reportingVersionsCard = CGRect(x: 280, y: 10, width: 150, height: 150)
        static let reportingVersionLineTops: [CGFloat] = [25, 42, 58.5]
        static let reportingScrollBar = CGRect(x: 301, y: 156, width: 100, height: 2)
        static let reportingRefresh = CGRect(x: 397, y: 162, width: 38, height: 32)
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
