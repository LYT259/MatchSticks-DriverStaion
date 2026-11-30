import Foundation
import DSCore

func flightGripSurfaceTests(_ check: (@autoclosure () -> Bool, String) -> Void) {
    let spec = GamepadArtworkCatalog.spec(for: .extreme3DPro)
    let surface = FlightGripSurface(pivot: spec.flightPivot!)
    for part in FlightGripSurface.Part.allCases {
        let mesh = surface.mesh(part)
        var ids: [SIMD3<Float>: Int32] = [:]
        let welded = mesh.vertices.map { v -> Int32 in
            let id = ids[v.position] ?? Int32(ids.count)
            ids[v.position] = id
            return id
        }
        var uses: [SIMD2<Int32>: Int] = [:]
        for i in stride(from: 0, to: mesh.indices.count, by: 3) {
            for j in 0..<3 {
                let a = welded[Int(mesh.indices[i + j])], b = welded[Int(mesh.indices[i + (j + 1) % 3])]
                uses[SIMD2(min(a, b), max(a, b)), default: 0] += 1
            }
        }
        check(!uses.isEmpty && uses.allSatisfy { $0.key.x != $0.key.y && $0.value == 2 },
              "Extreme \(part) 横截面、背面与端盖闭合")
        check(mesh.vertices.allSatisfy { v in
            let n = v.normal, p = v.position
            return p.x.isFinite && p.y.isFinite && p.z.isFinite && abs((n * n).sum() - 1) < 0.0001
        }, "Extreme \(part) 各表面法线有效")
    }
    for step in 0..<32 {
        let angle = CGFloat(step) * .pi / 16
        let pose = spec.flightPose(left: .init(x: Float(cos(angle)), yUp: Float(sin(angle)), pressed: false),
                                   twist: .init(x: 0, yUp: 0, pressed: false), in: spec.referenceSize)
        check(abs(hypot(pose.pitch, pose.roll) - Double(FlightGripSurface.maxTilt)) < 0.0001,
              "Extreme 绕圈时倾角一致")
    }
    let diagonal = spec.flightPose(left: .init(x: 1, yUp: -1, pressed: false),
                                   twist: .init(x: 1, yUp: 0, pressed: false), in: spec.referenceSize)
    check(abs(hypot(diagonal.pitch, diagonal.roll) - Double(FlightGripSurface.maxTilt)) < 0.0001 &&
          diagonal.twist == Double(FlightGripSurface.maxTwist), "Extreme 对角输入受限，扭转独立")
    let size = 36
    var bytes = [UInt8](repeating: 0, count: size * size * 4)
    for y in 3..<(size - 3) {
        for x in 3..<(size - 3) {
            let i = (y * size + x) * 4, edge = min(x, y, size - x - 1, size - y - 1)
            let key = (15...20).contains(x) && (15...20).contains(y)
            let value: UInt8 = edge == 3 ? 190 : (edge == 4 || key ? 236 : 36)
            for k in 0..<3 { bytes[i + k] = value }
            bytes[i + 3] = edge == 3 ? 200 : 255
        }
    }
    bytes.withUnsafeMutableBufferPointer { FlightStickHousing.removeEdgeMatte($0, width: size, height: size) }
    let outer = (17 * size + 3) * 4, inner = outer + 4, key = (17 * size + 17) * 4
    check(bytes[outer + 3] > 0 && Int(bytes[outer]) * 255 <= 42 * Int(bytes[outer + 3]) &&
          bytes[inner] < 50 && bytes[key] == 236, "Extreme 清除透明轮廓白底，保留内部浅色按键")
}
