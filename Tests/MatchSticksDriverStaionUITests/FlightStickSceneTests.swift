import AppKit
import SceneKit
import DSCore

@MainActor
func flightStickSceneTests(_ check: (@autoclosure () -> Bool, String) -> Void, renderFrames: Bool = true) {
    flightGripSurfaceTests(check)
    let spec = GamepadArtworkCatalog.spec(for: .extreme3DPro)
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let overlay = (try? String(contentsOf: root.appendingPathComponent(
        "Sources/MatchSticksDriverStaion/Views/GamepadArtwork/GamepadArtworkOverlay.swift"), encoding: .utf8)) ?? ""
    let artwork = (try? String(contentsOf: root.appendingPathComponent(
        "Sources/MatchSticksDriverStaion/Views/GamepadArtwork/GamepadArtwork.swift"), encoding: .utf8)) ?? ""
    check(overlay.contains("FlightStickScene("), "Extreme 正式布局使用三维装配")
    check(!overlay.contains("rotation3DEffect") && !overlay.contains("rotationEffect") &&
          !overlay.contains("offset(pose.offset)") && !artwork.contains("flightAnchor") &&
          !artwork.contains("let offset: CGSize"),
          "Extreme 不再使用整图旋转、图片平移或旧锚点")
    check(spec.flightPivot == CGPoint(x: 765.5, y: 601),
          "Extreme 球关节使用原图座圈等宽轮廓标定的固定中心")
    let assets = root.appendingPathComponent("Sources/MatchSticksDriverStaion/Resources/Gamepads")
    func cgImage(_ name: String) -> CGImage? {
        NSImage(contentsOf: assets.appendingPathComponent(name + ".png"))?
            .cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
    if let baseImage = cgImage(spec.imageName), let handleImage = cgImage(spec.movingImageName!),
       let restored = ArtworkContour.cleanedBase(image: baseImage, handle: handleImage, pivot: spec.flightPivot!),
       let data = restored.dataProvider?.data {
        let bytes = [UInt8](data as Data)
        func alpha(_ x: Int, _ y: Int) -> UInt8 { bytes[y * restored.bytesPerRow + x * 4 + 3] }
        check((40..<151).allSatisfy { y in (600..<915).allSatisfy { alpha($0, y) == 0 } },
              "握把移开后，底座后缘上方没有悬空残片")
        check((250...380).allSatisfy { y in
            let i = y * restored.bytesPerRow + 750 * 4
            return bytes[i + 3] == 255 && bytes[i] > 135
        }, "满行程露出的银色底板连续")
        check(bytes[434 * restored.bytesPerRow + 636 * 4] > 150,
              "拇指按键的黑色外圈只随握把出现一次")
        let row = restored.bytesPerRow
        let palmDeckIsContinuous = (799...837).allSatisfy { y in
            (882...972).allSatisfy { x in
                let pixel = y * row + x * 4
                return bytes[pixel + 3] == 255 && (0..<3).allSatisfy { channel in
                    let i = pixel + channel
                    let nearby = (Int(bytes[i - 8 * row]) + Int(bytes[i + 8 * row])) / 2
                    return abs(Int(bytes[i]) - nearby) <= 16
                }
            }
        }
        check(palmDeckIsContinuous, "掌托移开后，Logitech 字样右侧的银色底板没有残留弧线")
    } else {
        check(false, "飞行摇杆静态底座可从原图恢复")
    }
    let view = FlightStickSceneView(frame: CGRect(origin: .zero, size: spec.referenceSize))
    check(view.update(spec: spec, state: .neutral, container: spec.referenceSize),
          "Extreme 三维装配可创建")
    guard let scene = view.scene else {
        check(false, "Extreme 场景存在")
        return
    }
    for name in ["base", "baseSurface", "socket", "ball", "pivot", "shaft", "twist", "handle"] {
        check(scene.rootNode.childNode(withName: name, recursively: true) != nil,
              "Extreme 具有独立 \(name) 部件")
    }
    guard let base = scene.rootNode.childNode(withName: "base", recursively: true),
          let socket = scene.rootNode.childNode(withName: "socket", recursively: true),
          let pivot = scene.rootNode.childNode(withName: "pivot", recursively: true),
          let handle = scene.rootNode.childNode(withName: "handle", recursively: true),
          let twist = scene.rootNode.childNode(withName: "twist", recursively: true) else { return }
    for name in ["gripShell", "palmRest", "gripTrigger"] {
        guard let piece = handle.childNode(withName: name, recursively: false)?.geometry else {
            check(false, "Extreme 缺少握把零件 \(name)")
            return
        }
        check(piece.boundingBox.max.z - piece.boundingBox.min.z > 20 &&
              piece.sources.contains { $0.semantic == .texcoord } &&
              piece.firstMaterial?.lightingModel == .blinn, "Extreme \(name) 具有厚度、独立材质和侧面纹理")
    }
    let shell = handle.childNode(withName: "gripShell", recursively: false)!.geometry!
    let head = scene.rootNode.childNode(withName: "highlight-facenorth", recursively: true)!
    let restingHead = head.worldPosition
    let basePosition = base.worldPosition
    let socketPosition = socket.worldPosition
    let pivotPosition = pivot.worldPosition
    func saveFrame(_ name: String) {
        if renderFrames { saveFlightReview(view.snapshot(), name: name) }
    }
    let neutral = renderFrames ? view.snapshot() : nil
    var state = GamepadElementState.neutral
    state.leftStick = GamepadStickState(x: 1, yUp: 0, pressed: false)
    state.face[.north] = true
    state.dpad.insert(.up)
    state.triggerR = GamepadTriggerState(pressed: true, depth: 0.65)
    check(view.update(spec: spec, state: state, container: spec.referenceSize),
          "Extreme 右倾与按钮状态可更新")
    check(head.worldPosition.x > restingHead.x + 70,
          "Extreme 右倾是真实球关节旋转")
    check(base.worldPosition.x == basePosition.x && base.worldPosition.y == basePosition.y &&
          base.worldPosition.z == basePosition.z && socket.worldPosition.x == socketPosition.x &&
          socket.worldPosition.y == socketPosition.y && socket.worldPosition.z == socketPosition.z,
          "Extreme 底座和座圈不随手柄移动")
    check(pivot.worldPosition.x == pivotPosition.x && pivot.worldPosition.y == pivotPosition.y &&
          pivot.worldPosition.z == pivotPosition.z, "Extreme 球关节位置固定")
    check(scene.rootNode.childNode(withName: "highlight-facenorth", recursively: true)?.isHidden == false &&
          scene.rootNode.childNode(withName: "highlight-faceeast", recursively: true)?.isHidden == true,
          "Extreme 按钮高亮附着于真实手柄节点并只在按下时显示")
    check(scene.rootNode.childNode(withName: "highlight-dpadup", recursively: true)?.isHidden == false,
          "Extreme 方向键高亮附着在真实手柄上")
    if let throttle = scene.rootNode.childNode(withName: "highlight-depth-triggerR", recursively: true) {
        check(!throttle.isHidden && abs(throttle.scale.y - 0.65) < 0.0001,
              "Extreme 油门按真实行程显示深度")
    } else {
        check(false, "Extreme 油门深度节点存在")
    }
    check(scene.rootNode.childNode(withName: "highlight-shoulderL", recursively: true)?.isHidden == true,
          "Extreme 未按下的肩键不会错误高亮")
    let movingAccessibilityFrame = view.accessibilityControls[.faceNorth]?.frame
    let fixedAccessibilityFrame = view.accessibilityControls[.back]?.frame
    check(view.accessibilityControls[.faceNorth]?.toolTip?.isEmpty == false &&
          view.accessibilityControls[.back]?.toolTip?.isEmpty == false &&
          view.accessibilityControls[.faceNorth]?.isAccessibilityElement() == true,
          "Extreme 三维按钮保留可访问性标签和悬停提示")
    saveFrame("right")
    state.leftStick = GamepadStickState(x: 0, yUp: 1, pressed: false)
    check(view.update(spec: spec, state: state, container: spec.referenceSize),
          "Extreme 前倾可更新")
    check(head.worldPosition.y > restingHead.y + 70,
          "Extreme 前推时杆头绕座圈向前运动")
    check(view.accessibilityControls[.faceNorth]?.frame != movingAccessibilityFrame &&
          view.accessibilityControls[.back]?.frame == fixedAccessibilityFrame,
          "Extreme 可访问性区域跟随真实手柄运动而固定底座不移动")
    saveFrame("forward")
    state.leftStick = .init(x: -1, yUp: 0, pressed: false)
    check(view.update(spec: spec, state: state, container: spec.referenceSize) && head.worldPosition.x < restingHead.x - 70,
          "Extreme 左倾方向与右倾相反")
    saveFrame("left")
    state.leftStick = .init(x: 0, yUp: -1, pressed: false)
    check(view.update(spec: spec, state: state, container: spec.referenceSize) && head.worldPosition.y < restingHead.y - 70,
          "Extreme 后倾方向与前倾相反")
    saveFrame("back")
    state.leftStick = .init(x: 0, yUp: 0, pressed: false)
    state.rightStick = .init(x: 1, yUp: 0, pressed: false)
    check(view.update(spec: spec, state: state, container: spec.referenceSize),
          "Extreme 扭转可更新")
    let axis = FlightGripSurface.up
    let shaftTip = SCNVector3(0, CGFloat(axis.y) * 70, CGFloat(axis.z) * 70)
    let rotatedTip = twist.convertPosition(shaftTip, to: pivot)
    check(abs(rotatedTip.x) < 0.001 && abs(rotatedTip.y - shaftTip.y) < 0.001 &&
          abs(rotatedTip.z - shaftTip.z) < 0.001 && head.worldPosition.x > restingHead.x + 60,
          "扭转时底部杆轴留在原位，倾斜的杆头绕轴画弧")
    check(handle.childNode(withName: "gripShell", recursively: false)?.geometry === shell,
          "连续输入复用握把网格")
    if let neutral {
        check(neutral.cgImage(forProposedRect: nil, context: nil, hints: nil)?.dataProvider?.data !=
              view.snapshot().cgImage(forProposedRect: nil, context: nil, hints: nil)?.dataProvider?.data,
              "Extreme 三维扭转产生真实像素变化")
    }
    saveFrame("twist")
    check(view.update(spec: spec, state: .neutral, container: spec.referenceSize),
          "Extreme 回中可更新")
    check(pivot.eulerAngles.x == 0 && pivot.eulerAngles.y == 0 && twist.eulerAngles.z == 0,
          "Extreme 中立姿态真实回中")
    saveFrame("neutral")
}

@MainActor
private func saveFlightReview(_ image: NSImage, name: String) {
    guard let directory = ProcessInfo.processInfo.environment["MATCHSTICKS_DRIVER_STAION_RENDER_REVIEW"],
          let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
          let data = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { return }
    let root = URL(fileURLWithPath: directory, isDirectory: true)
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try? data.write(to: root.appendingPathComponent("flight-\(name).png"))
}
