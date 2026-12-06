import SwiftUI
import SceneKit
import DSCore

struct FlightStickScene: NSViewRepresentable {
    let spec: GamepadArtworkSpec
    let state: GamepadElementState
    let container: CGSize
    var help: GamepadArtworkHelp? = nil
    var layout: GamepadLayout? = nil

    func makeNSView(context: Context) -> FlightStickSceneView {
        let view = FlightStickSceneView(frame: CGRect(origin: .zero, size: container))
        _ = view.update(spec: spec, state: state, container: container, help: help, layout: layout)
        return view
    }

    func updateNSView(_ view: FlightStickSceneView, context: Context) {
        _ = view.update(spec: spec, state: state, container: container, help: help, layout: layout)
    }
}

final class FlightStickSceneView: SCNView {
    private var configuration = ""
    private var containerSize = CGSize.zero
    private var gripSurface: FlightGripSurface?
    private(set) var accessibilityControls: [GamepadArtworkRegion: NSView] = [:]
    private var tiltJoint: SCNNode?
    private var twistJoint: SCNNode?
    private var shadowReceivers: [SCNMaterialProperty] = []
    private static let framing: CGFloat = 0.88
    private struct Assets {
        let key: String
        let surface: FlightGripSurface
        let rim: CGImage
        let body: CGImage
        let pieces: [FlightGripSurface.Part: SCNGeometry]
    }
    private static var cachedAssets: Assets?
    private(set) var errorDescription: String?

    override init(frame frameRect: NSRect, options: [String: Any]? = nil) {
        super.init(frame: frameRect, options: options)
        configureView()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureView()
    }

    private func configureView() {
        wantsLayer = true
        layer?.isOpaque = false
        backgroundColor = .clear
        allowsCameraControl = false
        antialiasingMode = .multisampling4X
        autoenablesDefaultLighting = false
        rendersContinuously = false
        isPlaying = false
    }

    @discardableResult
    func update(spec: GamepadArtworkSpec, state: GamepadElementState, container: CGSize,
                help: GamepadArtworkHelp? = nil, layout: GamepadLayout? = nil) -> Bool {
        guard container.width > 0, container.height > 0, spec.flightPivot != nil else {
            report("飞行摇杆缺少标定枢轴")
            return false
        }
        containerSize = container
        let key = "\(spec.imageName):\(container.width)x\(container.height)"
        if configuration != key {
            guard buildScene(spec: spec, container: container) else {
                report("无法创建飞行摇杆三维装配")
                return false
            }
            configuration = key
        }
        let pose = spec.flightPose(left: state.leftStick, twist: state.rightStick, in: container)
        SCNTransaction.begin()
        SCNTransaction.disableActions = true
        tiltJoint?.rotation = Self.axisAngle(FlightGripSurface.tiltRotation(pitch: pose.pitch, roll: pose.roll))
        twistJoint?.rotation = Self.axisAngle(FlightGripSurface.twistRotation(degrees: pose.twist))
        updatePalmShadow(in: spec.referenceSize)
        SCNTransaction.commit()
        updateHighlights(spec: spec, state: state)
        updateAccessibility(spec: spec, state: state, help: help, layout: layout)
        errorDescription = nil
        setNeedsDisplay(bounds)
        return true
    }

    private func buildScene(spec: GamepadArtworkSpec, container: CGSize) -> Bool {
        guard let pivot = spec.flightPivot, let assets = assets(for: spec, pivot: pivot) else { return false }
        gripSurface = assets.surface
        let scene = SCNScene()
        scene.background.contents = NSColor.clear
        let camera = SCNCamera()
        camera.usesOrthographicProjection = true
        camera.orthographicScale = container.height / 2
        camera.zNear = 0.01
        camera.zFar = max(container.width, container.height) * 10
        let cameraNode = SCNNode()
        cameraNode.camera = camera
        cameraNode.position = SCNVector3(0, 0, max(container.width, container.height) * 2)
        scene.rootNode.addChildNode(cameraNode)
        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.intensity = 700
        scene.rootNode.addChildNode(ambient)
        let light = SCNNode()
        light.light = SCNLight()
        light.light?.type = .directional
        light.light?.intensity = 400
        light.light?.castsShadow = false
        light.position = SCNVector3(-container.width / 3, container.height / 3, max(container.width, container.height))
        light.look(at: SCNVector3(0, 0, 0))
        scene.rootNode.addChildNode(light)
        let scale = min(container.width / spec.referenceSize.width, container.height / spec.referenceSize.height)
        let world = SCNNode(), fit = scale * Self.framing
        world.scale = SCNVector3(fit, fit, fit)
        world.position.y = -13 * scale
        scene.rootNode.addChildNode(world)
        let width = spec.referenceSize.width, height = spec.referenceSize.height
        // The base stays at a constant size and position through every input.
        let baseNode = SCNNode()
        baseNode.name = "base"
        world.addChildNode(baseNode)
        let plane = SCNPlane(width: width, height: height)
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents = assets.body
        material.blendMode = .alpha
        shadowReceivers = [material.multiply]
        material.writesToDepthBuffer = false
        plane.materials = [material]
        let base = SCNNode(geometry: plane)
        base.name = "baseSurface"
        base.position.z = -80
        base.renderingOrder = -3
        baseNode.addChildNode(base)

        let centre = SCNVector3(pivot.x - width / 2, height / 2 - pivot.y, 0)
        let pivotNode = SCNNode()
        pivotNode.name = "pivot"
        pivotNode.position = centre
        world.addChildNode(pivotNode)
        let twist = SCNNode()
        twist.name = "twist"
        pivotNode.addChildNode(twist)
        for part in FlightGripSurface.Mount.allCases {
            let mesh = FlightGripSurface.mount(part)
            let receiverUV = part == .neck ? nil : mesh.vertices.map {
                CGPoint(x: (pivot.x + CGFloat($0.position.x)) / width, y: (pivot.y - CGFloat($0.position.y)) / height)
            }
            let geometry = Self.geometry(mesh, receiverUV: receiverUV)
            let mat = SCNMaterial()
            mat.lightingModel = .blinn
            if part == .rim {
                mat.diffuse.contents = assets.rim
                mat.diffuse.mipFilter = .linear
            } else {
                let grey: CGFloat = part == .boot ? 0.135 : 0.16
                mat.diffuse.contents = NSColor(srgbRed: grey, green: grey, blue: grey * 1.04, alpha: 1)
            }
            mat.specular.contents = NSColor(white: part == .neck ? 0.17 : 0.09, alpha: 1)
            mat.shininess = 0.29
            geometry.materials = [mat]
            let node = SCNNode(geometry: geometry)
            switch part {
            case .rim: node.name = "socket"
            case .boot: node.name = "ball"
            case .neck: node.name = "shaft"
            }
            if part == .neck {
                twist.addChildNode(node)
            } else {
                node.position = centre
                mat.multiply.mappingChannel = 1
                shadowReceivers.append(mat.multiply)
                world.addChildNode(node)
            }
        }
        for receiver in shadowReceivers {
            receiver.contents = Self.palmShadowMap
            receiver.intensity = 0.66
            receiver.wrapS = .clamp
            receiver.wrapT = .clamp
        }
        let handle = SCNNode()
        handle.name = "handle"
        twist.addChildNode(handle)
        for part in FlightGripSurface.Part.allCases {
            let node = SCNNode(geometry: assets.pieces[part])
            switch part {
            case .shell: node.name = "gripShell"
            case .rest: node.name = "palmRest"
            case .trigger: node.name = "gripTrigger"
            }
            handle.addChildNode(node)
        }
        addHighlights(spec: spec, width: width, height: height, pivot: pivot,
                      base: baseNode, handle: twist, baseDepth: base.position.z)
        self.tiltJoint = pivotNode
        self.twistJoint = twist
        self.scene = scene
        self.pointOfView = cameraNode
        return true
    }

    private static let palmShadowMap: CGImage? = {
        let size = 96
        var rgba = [UInt8](repeating: 255, count: size * size * 4)
        for y in 0..<size {
            for x in 0..<size {
                let r = hypot((Double(x) + 0.5) * 2 / Double(size) - 1, (Double(y) + 0.5) * 2 / Double(size) - 1)
                let t = min(1, max(0, (r - 0.48) / 0.52))
                let shade = UInt8(((0.46 + 0.54 * t * t * (3 - 2 * t)) * 255).rounded())
                for k in 0..<3 { rgba[(y * size + x) * 4 + k] = shade }
            }
        }
        return FlightStickSceneView.image(FlightGripSurface.Bitmap(width: size, height: size, rgba: rgba))
    }()

    private func updatePalmShadow(in size: CGSize) {
        guard let surface = gripSurface, let twistJoint, let mount = tiltJoint?.parent else { return }
        let points = surface.palmShadowAxes.map {
            let local = SCNVector3(CGFloat($0.x), CGFloat($0.y), CGFloat($0.z))
            let p = twistJoint.convertPosition(local, to: mount)
            return CGPoint(x: 0.5 + (p.x + 0.35 * p.z) / size.width,
                           y: 0.5 - (p.y - 0.38 * p.z) / size.height)
        }
        let centre = points[0]
        let a = points[1].x - centre.x, b = points[1].y - centre.y
        let c = points[2].x - centre.x, d = points[2].y - centre.y
        let inverse = CGAffineTransform(a: 2 * a, b: 2 * b, c: 2 * c, d: 2 * d,
                                        tx: centre.x - a - c, ty: centre.y - b - d).inverted()
        var transform = SCNMatrix4Identity
        transform.m11 = inverse.a
        transform.m12 = inverse.b
        transform.m21 = inverse.c
        transform.m22 = inverse.d
        transform.m41 = inverse.tx
        transform.m42 = inverse.ty
        for receiver in shadowReceivers { receiver.contentsTransform = transform }
    }

    private func image(_ name: String) -> CGImage? {
        GamepadArtworkImageSource.image(named: name)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    private func assets(for spec: GamepadArtworkSpec, pivot: CGPoint) -> Assets? {
        let key = "\(spec.imageName):\(spec.movingImageName ?? ""):\(pivot.x),\(pivot.y)"
        if let cached = Self.cachedAssets, cached.key == key { return cached }
        guard let base = image(spec.imageName), let gripName = spec.movingImageName, let grip = image(gripName),
              let side = image("extreme3dpro"), let gripPixels = Self.bitmap(grip), let sidePixels = Self.bitmap(side),
              let body = ArtworkContour.cleanedBase(image: base, handle: grip, pivot: pivot),
              let basePixels = Self.bitmap(base), basePixels.width == gripPixels.width, basePixels.height == gripPixels.height,
              let rim = Self.image(FlightGripSurface.rimTexture(base: basePixels, pivot: pivot)) else { return nil }
        let topPixels = gripPixels.over(basePixels)
        let surface = FlightGripSurface(pivot: pivot)
        var pieces: [FlightGripSurface.Part: SCNGeometry] = [:]
        for part in FlightGripSurface.Part.allCases {
            let geometry = Self.geometry(surface.mesh(part))
            guard let texture = Self.image(surface.texture(part, overhead: topPixels, side: sidePixels)) else { return nil }
            let mat = SCNMaterial()
            mat.lightingModel = .blinn
            mat.diffuse.contents = texture
            mat.diffuse.wrapS = .repeat
            mat.diffuse.wrapT = .clamp
            mat.diffuse.mipFilter = .linear
            mat.specular.contents = NSColor(white: part == .rest ? 0.07 : 0.105, alpha: 1)
            mat.shininess = 0.31
            geometry.materials = [mat]
            pieces[part] = geometry
        }
        let result = Assets(key: key, surface: surface, rim: rim, body: body, pieces: pieces)
        Self.cachedAssets = result
        return result
    }

    private static func bitmap(_ image: CGImage) -> FlightGripSurface.Bitmap? {
        let width = image.width, height = image.height
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return FlightGripSurface.Bitmap(width: width, height: height,
                                        rgba: Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self),
                                                                        count: width * height * 4)))
    }

    private static func image(_ bitmap: FlightGripSurface.Bitmap) -> CGImage? {
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let data = CGDataProvider(data: Data(bitmap.rgba) as CFData) else { return nil }
        return CGImage(width: bitmap.width, height: bitmap.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: bitmap.width * 4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: data, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    private static func geometry(_ mesh: FlightGripSurface.Mesh, receiverUV: [CGPoint]? = nil) -> SCNGeometry {
        func vector(_ v: SIMD3<Float>) -> SCNVector3 { SCNVector3(CGFloat(v.x), CGFloat(v.y), CGFloat(v.z)) }
        var sources = [SCNGeometrySource(vertices: mesh.vertices.map { vector($0.position) }),
                       SCNGeometrySource(normals: mesh.vertices.map { vector($0.normal) }),
                       SCNGeometrySource(textureCoordinates: mesh.vertices.map(\.uv))]
        if let receiverUV { sources.append(SCNGeometrySource(textureCoordinates: receiverUV)) }
        return SCNGeometry(sources: sources, elements: [SCNGeometryElement(indices: mesh.indices, primitiveType: .triangles)])
    }

    private static func axisAngle(_ v: SIMD4<Float>) -> SCNVector4 {
        SCNVector4(CGFloat(v.x), CGFloat(v.y), CGFloat(v.z), CGFloat(v.w))
    }

    private func gripHeight(at rect: CGRect, part: FlightGripSurface.Part = .shell) -> CGFloat {
        (gripSurface?.frontHeight(at: CGPoint(x: rect.midX, y: rect.midY), part: part) ?? 0) + 1.8
    }

    private func addHighlights(spec: GamepadArtworkSpec, width: CGFloat, height: CGFloat,
                               pivot: CGPoint, base: SCNNode, handle: SCNNode, baseDepth: CGFloat) {
        for face in GamepadFace.allCases {
            let region: GamepadArtworkRegion
            switch face {
            case .north: region = .faceNorth
            case .east: region = .faceEast
            case .south: region = .faceSouth
            case .west: region = .faceWest
            }
            if let rect = spec.regions[region] {
                addHighlight(name: "face\(face.rawValue)", rect: rect, parent: handle,
                             point: { CGPoint(x: $0.x - pivot.x, y: pivot.y - $0.y) }, z: gripHeight(at: rect), ellipse: true, part: .shell)
            }
        }
        if let whole = spec.regions[.dpad] {
            for direction in GamepadDirection.allCases {
                let rect: CGRect
                switch direction {
                case .up:
                    rect = CGRect(x: whole.midX - whole.width / 4, y: whole.minY,
                                  width: whole.width / 2, height: whole.height / 2)
                case .right:
                    rect = CGRect(x: whole.midX, y: whole.midY - whole.height / 4,
                                  width: whole.width / 2, height: whole.height / 2)
                case .down:
                    rect = CGRect(x: whole.midX - whole.width / 4, y: whole.midY,
                                  width: whole.width / 2, height: whole.height / 2)
                case .left:
                    rect = CGRect(x: whole.minX, y: whole.midY - whole.height / 4,
                                  width: whole.width / 2, height: whole.height / 2)
                }
                addHighlight(name: "dpad\(direction.rawValue)", rect: rect, parent: handle,
                             point: { CGPoint(x: $0.x - pivot.x, y: pivot.y - $0.y) }, z: gripHeight(at: rect), ellipse: false, part: .shell)
            }
        }
        for (region, name) in [(GamepadArtworkRegion.triggerL, "triggerL"), (.triggerR, "triggerR")] {
            if let rect = spec.regions[region] {
                let moving = region == .triggerL
                addHighlight(name: "depth-\(name)", rect: rect, parent: moving ? handle : base,
                             point: moving ? { CGPoint(x: $0.x - pivot.x, y: pivot.y - $0.y) } :
                                { CGPoint(x: $0.x - width / 2, y: height / 2 - $0.y) },
                             z: moving ? gripHeight(at: rect, part: .trigger) : baseDepth + 0.5, ellipse: false,
                             part: moving ? .trigger : nil)
            }
        }
        for (region, name) in [(GamepadArtworkRegion.shoulderL, "shoulderL"), (.shoulderR, "shoulderR"),
                               (.back, "back"), (.start, "start"), (.guide, "guide"),
                               (.share, "share"), (.backR, "backR")] {
            if let rect = spec.regions[region] {
                addHighlight(name: name, rect: rect, parent: base,
                             point: { CGPoint(x: $0.x - width / 2, y: height / 2 - $0.y) },
                             z: baseDepth + 0.5, ellipse: false)
            }
        }
    }

    private func addHighlight(name: String, rect: CGRect, parent: SCNNode,
                              point: @escaping (CGPoint) -> CGPoint, z: CGFloat, ellipse: Bool,
                              part: FlightGripSurface.Part? = nil) {
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents = highlightImage(ellipse: ellipse)
        material.isDoubleSided = true
        material.readsFromDepthBuffer = true
        material.writesToDepthBuffer = false
        let geometry: SCNGeometry
        if let part, let surface = gripSurface {
            geometry = Self.geometry(surface.decal(rect: rect, part: part))
        } else {
            geometry = SCNPlane(width: rect.width, height: rect.height)
        }
        let node = SCNNode(geometry: geometry)
        node.renderingOrder = 2
        node.name = "highlight-\(name)"
        let center = point(CGPoint(x: rect.midX, y: rect.midY))
        node.position = SCNVector3(center.x, center.y, z)
        node.geometry?.materials = [material]
        parent.addChildNode(node)
    }

    private func updateHighlights(spec: GamepadArtworkSpec, state: GamepadElementState) {
        for face in GamepadFace.allCases {
            node("highlight-face\(face.rawValue)")?.isHidden = !(state.face[face] ?? false)
        }
        for direction in GamepadDirection.allCases {
            node("highlight-dpad\(direction.rawValue)")?.isHidden = !state.dpad.contains(direction)
        }
        for (name, pressed) in ["shoulderL": state.shoulderL, "shoulderR": state.shoulderR,
                                "back": state.back, "start": state.start, "guide": state.guide,
                                "share": state.extras[.share] ?? false, "backR": state.extras[.backR] ?? false] {
            node("highlight-\(name)")?.isHidden = !pressed
        }
        if let rect = spec.regions[.triggerL] {
            updateDepth(node: "highlight-depth-triggerL", rect: rect,
                        depth: state.triggerL.depth ?? (state.triggerL.pressed ? 1 : 0),
                        baseY: rect.maxY, point: { CGPoint(x: $0.x - spec.flightPivot!.x, y: spec.flightPivot!.y - $0.y) })
        }
        if let rect = spec.regions[.triggerR] {
            updateDepth(node: "highlight-depth-triggerR", rect: rect,
                        depth: state.triggerR.depth ?? (state.triggerR.pressed ? 1 : 0),
                        baseY: rect.maxY, point: { CGPoint(x: $0.x - spec.referenceSize.width / 2,
                                                           y: spec.referenceSize.height / 2 - $0.y) })
        }
    }

    private func updateAccessibility(spec: GamepadArtworkSpec, state: GamepadElementState,
                                    help: GamepadArtworkHelp?, layout: GamepadLayout?) {
        let regions: [(GamepadArtworkRegion, String)] = [
            (.faceNorth, "highlight-facenorth"), (.faceEast, "highlight-faceeast"),
            (.faceSouth, "highlight-facesouth"), (.faceWest, "highlight-facewest"),
            (.dpad, "highlight-dpadup"), (.triggerL, "highlight-depth-triggerL"),
            (.triggerR, "highlight-depth-triggerR"), (.shoulderL, "highlight-shoulderL"),
            (.shoulderR, "highlight-shoulderR"), (.back, "highlight-back"),
            (.start, "highlight-start"), (.guide, "highlight-guide"),
            (.share, "highlight-share"), (.backR, "highlight-backR"),
        ]
        func helpText(for region: GamepadArtworkRegion) -> String? {
            guard let help, let layout else { return nil }
            switch region {
            case .faceNorth: return help.button(layout.face[.north])
            case .faceEast: return help.button(layout.face[.east])
            case .faceSouth: return help.button(layout.face[.south])
            case .faceWest: return help.button(layout.face[.west])
            case .dpad: return help.dpad
            case .triggerL: return help.trigger(layout.triggerUsage.lt, layout.triggerButton.l)
            case .triggerR: return help.trigger(layout.triggerUsage.rt, layout.triggerButton.r)
            case .shoulderL: return help.button(layout.shoulder.l)
            case .shoulderR: return help.button(layout.shoulder.r)
            case .back: return help.button(layout.back)
            case .start: return help.button(layout.start)
            case .guide: return help.button(layout.guide)
            case .share: return help.button(layout.extras[.share])
            case .backR: return help.button(layout.extras[.backR])
            default: return nil
            }
        }
        for (region, name) in regions {
            guard let node = node(name) else { continue }
            let box = spec.region(region, in: containerSize)
            let size = CGSize(width: box.width * Self.framing, height: box.height * Self.framing)
            let control: AccessibilityRegionView
            if let existing = accessibilityControls[region] as? AccessibilityRegionView {
                control = existing
            } else {
                control = AccessibilityRegionView()
                accessibilityControls[region] = control
                addSubview(control)
            }
            let center: SCNVector3
            if region == .dpad, let rect = spec.regions[.dpad], let pivot = spec.flightPivot {
                center = self.node("handle")!.convertPosition(
                    SCNVector3(rect.midX - pivot.x, pivot.y - rect.midY, gripHeight(at: rect)), to: scene!.rootNode)
            } else {
                center = node.worldPosition
            }
            let projected = projectPoint(center)
            control.frame = CGRect(x: projected.x - size.width / 2, y: projected.y - size.height / 2,
                                   width: size.width, height: size.height)
            control.toolTip = helpText(for: region) ?? region.rawValue
            control.label = helpText(for: region) ?? region.rawValue
            if [.faceNorth, .faceEast, .faceSouth, .faceWest].contains(region) {
                let face: GamepadFace = region == .faceNorth ? .north : region == .faceEast ? .east :
                    region == .faceSouth ? .south : .west
                control.value = state.face[face] == true ? tr("已按下") : tr("已松开")
            } else if region == .dpad {
                control.value = state.dpad.isEmpty ? tr("已松开") : state.dpad.map(\.rawValue).joined(separator: ",")
            } else if region == .triggerL {
                control.value = state.triggerL.depth.map { String(format: "%.2f", $0) } ??
                    (state.triggerL.pressed ? tr("已按下") : tr("已松开"))
            } else if region == .triggerR {
                control.value = state.triggerR.depth.map { String(format: "%.2f", $0) } ??
                    (state.triggerR.pressed ? tr("已按下") : tr("已松开"))
            } else {
                let flags: [GamepadArtworkRegion: Bool] = [
                    .shoulderL: state.shoulderL, .shoulderR: state.shoulderR,
                    .back: state.back, .start: state.start, .guide: state.guide,
                    .share: state.extras[.share] ?? false, .backR: state.extras[.backR] ?? false,
                ]
                control.value = flags[region] == true ? tr("已按下") : tr("已松开")
            }
        }
    }

    private func updateDepth(node name: String, rect: CGRect, depth: Float,
                             baseY: CGFloat, point: (CGPoint) -> CGPoint) {
        let amount = CGFloat(min(1, max(0, depth.isFinite ? depth : 0)))
        guard let node = node(name) else { return }
        node.isHidden = amount <= 0
        node.scale.y = amount
        node.position.y = point(CGPoint(x: rect.midX, y: baseY)).y + rect.height * amount / 2
        if name == "highlight-depth-triggerL", let gripSurface {
            let photo = CGPoint(x: rect.midX, y: baseY - rect.height * amount / 2)
            node.position.z = gripSurface.frontHeight(at: photo, part: .trigger) + 1.8
        }
    }

    private func highlightImage(ellipse: Bool) -> CGImage? {
        guard let context = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8,
                                      bytesPerRow: 64 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let color = NSColor.controlAccentColor.withAlphaComponent(0.5).cgColor
        context.setFillColor(color)
        if ellipse {
            context.fillEllipse(in: CGRect(x: 3, y: 3, width: 58, height: 58))
        } else {
            let path = NSBezierPath(roundedRect: NSRect(x: 3, y: 3, width: 58, height: 58), xRadius: 8, yRadius: 8)
            context.addPath(path.cgPath)
            context.fillPath()
        }
        context.setStrokeColor(NSColor.controlAccentColor.cgColor)
        context.setLineWidth(3)
        if ellipse {
            context.strokeEllipse(in: CGRect(x: 3, y: 3, width: 58, height: 58))
        } else {
            let path = NSBezierPath(roundedRect: NSRect(x: 3, y: 3, width: 58, height: 58), xRadius: 8, yRadius: 8)
            context.addPath(path.cgPath)
            context.strokePath()
        }
        return context.makeImage()
    }

    private func node(_ name: String) -> SCNNode? {
        scene?.rootNode.childNode(withName: name, recursively: true)
    }

    private func report(_ message: String) {
        errorDescription = message
        NSLog("FlightStickSceneView: %@", message)
    }
}


private final class AccessibilityRegionView: NSView {
    var label = ""
    var value = ""

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { label }
    override func accessibilityValue() -> Any? { value }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
