import Foundation

/// Coordinates are in the shipped 1510 × 1112 reference photographs. X points
/// right, Y up the screen and Z towards the viewer. The two photographs define
/// a cross-section even on the side that the overhead camera cannot see.
struct FlightGripSurface {
    enum Part: CaseIterable { case shell, rest, trigger }
    struct Vertex {
        let position: SIMD3<Float>
        let normal: SIMD3<Float>
        let uv: CGPoint
    }
    struct Mesh {
        let vertices: [Vertex]
        let indices: [Int32]
    }
    struct Bitmap {
        let width: Int
        let height: Int
        var rgba: [UInt8]  // premultiplied sRGB, top-left origin

        func over(_ base: Bitmap) -> Bitmap {
            precondition(width == base.width && height == base.height)
            var combined = self
            for i in stride(from: 0, to: rgba.count, by: 4) where rgba[i + 3] < 255 {
                let back = 255 - Int(rgba[i + 3])
                for k in 0..<4 {
                    combined.rgba[i + k] = UInt8(clamping: Int(rgba[i + k]) + (Int(base.rgba[i + k]) * back + 127) / 255)
                }
            }
            return combined
        }

        func sample(x: Float, y: Float) -> SIMD3<Float> {
            let px = min(Float(width - 1), max(0, x - 0.5)), py = min(Float(height - 1), max(0, y - 0.5))
            let ix = Int(px), iy = Int(py), fx = px - Float(ix), fy = py - Float(iy)
            func rgb(_ x: Int, _ y: Int) -> SIMD3<Float> {
                let i = (y * width + x) * 4
                return SIMD3(Float(rgba[i]), Float(rgba[i + 1]), Float(rgba[i + 2]))
            }
            let nx = min(ix + 1, width - 1), ny = min(iy + 1, height - 1)
            let a = rgb(ix, iy) * (1 - fx) + rgb(nx, iy) * fx
            let b = rgb(ix, ny) * (1 - fx) + rgb(nx, ny) * fx
            return a * (1 - fy) + b * fy
        }
    }

    // Projecting the profile's leading tip, neck and rear palm ledge into the
    // overhead shot gives these two image-space coefficients.
    private static let a: Float = 0.932, b: Float = 0.139
    static let scale = sqrt(a * a + b * b)
    static let up = SIMD3<Float>(0, b / scale, a / scale)
    static let forward = SIMD3<Float>(0, a / scale, -b / scale)
    static let maxTilt: Float = 17
    static let maxTwist: Float = 22
    private static let sideOrigin = SIMD2<Float>(764, 700)
    let pivot: SIMD2<Float>

    static func tiltRotation(pitch: Double, roll: Double) -> SIMD4<Float> {
        let p = Float(pitch), r = Float(roll), angle = hypot(p, r)
        guard angle > 0 else { return SIMD4(1, 0, 0, 0) }
        let axis = (forward * r - SIMD3(p, 0, 0)) / angle
        return SIMD4(axis, angle * .pi / 180)
    }

    static func twistRotation(degrees: Double) -> SIMD4<Float> {
        SIMD4(up, -Float(degrees) * .pi / 180)
    }

    // Row, left and right edge of each moulding in the overhead photograph.
    // The pale wedges beside the palm rest belong to the fixed silver housing.
    private static let upper: [Part: [SIMD3<Float>]] = [
        .shell: [
            .init(80,750,750), .init(85,697,800), .init(94,672,818), .init(111,652,838),
            .init(137,642,851), .init(177,636,864), .init(217,636,868), .init(265,640,866),
            .init(312,647,864), .init(337,650,859), .init(354,638,856), .init(374,625,852),
            .init(389,619,847), .init(405,617,841), .init(422,620,837), .init(449,628,833),
            .init(475,638,833), .init(521,657,839), .init(573,679,848), .init(617,690,854),
            .init(657,694,857), .init(692,696,858), .init(723,710,852), .init(744,734,839),
            .init(752,797,797)
        ],
        .rest: [
            .init(589,751,751), .init(596,729,803), .init(608,716,858), .init(626,714,914),
            .init(649,716,948), .init(675,720,965), .init(703,730,975), .init(733,744,982),
            .init(759,759,984), .init(781,781,976), .init(799,805,956), .init(815,839,925),
            .init(823,878,878)
        ],
        .trigger: [
            .init(39,759,759), .init(42,741,778), .init(47,730,785), .init(65,727,786),
            .init(84,728,789), .init(105,726,790), .init(122,736,782), .init(126,758,758)
        ]
    ]
    // Two independent outlines in the profile, ordered around the physical
    // moulding. The hand ledge is a thin plate under the thick curved grip.
    private static let profile: [Part: [SIMD2<Float>]] = [
        .shell: [
            .init(306,53),.init(349,53),.init(420,61),.init(496,78),.init(548,92),
            .init(601,113),.init(640,141),.init(671,177),.init(705,218),.init(743,265),
            .init(769,310),.init(796,362),.init(821,421),.init(844,481),.init(867,545),
            .init(886,580),.init(910,605),.init(932,618),.init(901,630),.init(824,646),
            .init(712,642),.init(681,615),.init(685,593),.init(671,545),.init(650,495),
            .init(629,445),.init(608,391),.init(586,337),.init(570,302),.init(549,256),
            .init(526,219),.init(491,190),.init(457,170),.init(405,150),.init(354,123),
            .init(320,94),.init(307,71)
        ],
        .rest: [
            .init(661,611),.init(690,605),.init(771,607),.init(853,613),.init(924,618),
            .init(974,612),.init(1009,608),.init(1015,616),.init(1015,644),.init(1005,650),
            .init(938,658),.init(852,664),.init(743,663),.init(665,656),.init(657,648),.init(657,619)
        ]
    ]

    /// The narrow isolated PNG leaves part of the thumb-button bezel in
    /// the base layer. Use the moulding's full outline when clearing the seat.
    static func thumbBezelLeft(at y: Float) -> Float? {
        guard (332...757).contains(y), let rows = upper[.shell],
              let hi = rows.firstIndex(where: { $0.x >= y }), hi > 0 else { return nil }
        let a = rows[hi - 1], b = rows[hi]
        return a.y + (b.y - a.y) * (y - a.x) / (b.x - a.x)
    }

    struct Section {
        let y: Float, x: Float, rx: Float, z: Float, rz: Float
    }
    private let sections: [Part: [Section]]

    init(pivot: CGPoint) {
        let origin = SIMD2(Float(pivot.x), Float(pivot.y))
        self.pivot = origin
        var all: [Part: [Section]] = [:]
        for part in Part.allCases {
            let outline = Self.upper[part]!
            let poly = (Self.profile[part] ?? []).map { p -> SIMD2<Float> in
                let d = p - Self.sideOrigin
                return SIMD2(origin.y + Self.a * d.x + Self.b * d.y, Self.b * d.x - Self.a * d.y)
            }
            let lower = poly.map(\.x).min() ?? 0, upper = poly.map(\.x).max() ?? 0
            let first = Int(outline[0].x), last = Int(outline.last!.x)
            var rows: [Section] = [], segment = 0
            for row in first...last {
                let y = Float(row)
                while segment + 2 < outline.count && outline[segment + 1].x < y { segment += 1 }
                let lo = outline[segment], hi = outline[segment + 1]
                let t = (y - lo.x) / (hi.x - lo.x)
                let left = lo.y + t * (hi.y - lo.y), right = lo.z + t * (hi.z - lo.z)
                let mid: Float, depth: Float
                if part == .trigger {
                    // The leading trigger is seen past the head in the top photograph.
                    mid = 438 + 0.27 * (y - 39); depth = 26
                } else {
                    // At the extreme tips the two camera silhouettes may differ by
                    // a few pixels. Sample inside the profile then close the end.
                    let sample = min(upper - 0.1, max(lower + 0.1, y))
                    var near = -Float.greatestFiniteMagnitude, far = Float.greatestFiniteMagnitude
                    for i in poly.indices {
                        let p = poly[i], q = poly[(i + 1) % poly.count]
                        guard (p.x <= sample && sample < q.x) || (q.x <= sample && sample < p.x) else { continue }
                        let z = p.y + (q.y - p.y) * (sample - p.x) / (q.x - p.x)
                        near = max(near, z); far = min(far, z)
                    }
                    mid = (near + far) * 0.5; depth = max(3, (near - far) * 0.5)
                }
                let end = min(1, sqrt(max(0, min(y - Float(first), Float(last) - y)) / 6))
                rows.append(Section(y: y, x: (left + right) / 2, rx: (right - left) / 2,
                                    z: mid, rz: depth * end))
            }
            all[part] = rows
        }
        sections = all
    }

    private func section(_ part: Part, t: Float) -> Section {
        let rows = sections[part]!, f = max(0, min(1, t)) * Float(rows.count - 1)
        let i = Int(f), a = rows[i], b = rows[min(i + 1, rows.count - 1)], u = f - Float(i)
        return Section(y: a.y + u * (b.y - a.y), x: a.x + u * (b.x - a.x),
                       rx: a.rx + u * (b.rx - a.rx), z: a.z + u * (b.z - a.z), rz: a.rz + u * (b.rz - a.rz))
    }

    private func position(_ s: Section, cosAngle c: Float, sinAngle l: Float) -> SIMD3<Float> {
        SIMD3(s.x + s.rx * c - pivot.x, pivot.y - s.y, s.z + s.rz * l)
    }

    func frontHeight(at point: CGPoint, part: Part) -> CGFloat {
        let rows = sections[part]!
        let s = section(part, t: (Float(point.y) - rows[0].y) / Float(rows.count - 1))
        let u = (Float(point.x) - s.x) / max(1, s.rx)
        return CGFloat(s.z + s.rz * sqrt(max(0, 1 - u * u)))
    }

    func mesh(_ part: Part) -> Mesh {
        let segments = 80, levels = max(22, sections[part]!.count / 6)
        var vertices: [Vertex] = [], indices: [Int32] = []
        func pole(_ t: Float) -> Vertex {
            Vertex(position: position(section(part, t: t), cosAngle: 0, sinAngle: 0),
                   normal: SIMD3(0, t == 0 ? 1 : -1, 0), uv: CGPoint(x: 0.5, y: CGFloat(t)))
        }
        vertices.append(pole(0))
        for row in 1..<levels {
            let t = Float(row) / Float(levels), s = section(part, t: t)
            let before = section(part, t: t - 0.5 / Float(levels)), after = section(part, t: t + 0.5 / Float(levels))
            for j in 0...segments {
                let angle = 2 * Float.pi * Float(j % segments) / Float(segments) - .pi / 2
                let c = cos(angle), l = sin(angle)
                let across = SIMD3(-s.rx * l, 0, s.rz * c)
                let along = position(after, cosAngle: c, sinAngle: l) - position(before, cosAngle: c, sinAngle: l)
                let n = SIMD3(across.y * along.z - across.z * along.y, across.z * along.x - across.x * along.z,
                              across.x * along.y - across.y * along.x)
                let length = sqrt(n.x * n.x + n.y * n.y + n.z * n.z)
                vertices.append(Vertex(position: position(s, cosAngle: c, sinAngle: l), normal: n / max(0.0001, length),
                                       uv: CGPoint(x: CGFloat(j) / CGFloat(segments), y: CGFloat(t))))
            }
        }
        let bottom = Int32(vertices.count)
        vertices.append(pole(1))
        for j in 0..<segments {
            indices.append(contentsOf: [0, Int32(j + 2), Int32(j + 1)])
            for row in 0..<(levels - 2) {
                let a = Int32(1 + row * (segments + 1) + j), c = a + Int32(segments + 1)
                indices.append(contentsOf: [a, a + 1, c, a + 1, c + 1, c])
            }
            let end = bottom - Int32(segments + 1) + Int32(j)
            indices.append(contentsOf: [end, end + 1, bottom])
        }
        return Mesh(vertices: vertices, indices: indices)
    }

    /// Centre of the palm ledge's underside, then the tips of its two axes.
    /// These three points rotate with the part, so its soft contact shadow
    /// changes shape and direction on the stationary surfaces below it.
    var palmShadowAxes: [SIMD3<Float>] {
        let s = section(.rest, t: 0.55)
        let centre = position(s, cosAngle: 0, sinAngle: -1)
        return [centre, centre + SIMD3(77, -132, 0), centre + SIMD3(91, 53, 0)]
    }

    enum Mount: CaseIterable { case rim, boot, neck }

    /// A section through the moulded socket and its captive ball, in the
    /// device's horizontal plane. The neck is mounted on the moving gimbal.
    static func mount(_ part: Mount) -> Mesh {
        let profile: [SIMD2<Float>]
        switch part {
        case .rim:
            profile = [.init(194,-13), .init(194,-5), .init(191,0), .init(185,3), .init(179,2),
                       .init(174,0), .init(171,2), .init(168,6), .init(161,7), .init(157,4),
                       .init(151,3), .init(143,4), .init(136,9), .init(128,11), .init(119,12),
                       .init(112,9), .init(109,5), .init(99,4)]
        case .boot:
            profile = [.init(112,2), .init(107,7), .init(102,13), .init(96,18), .init(87,22),
                       .init(79,25), .init(72,31), .init(63,36), .init(52,39), .init(38,43), .init(0,44)]
        case .neck:
            profile = [.init(41,12), .init(44,19), .init(43,30), .init(39,34), .init(38,67),
                       .init(43,71), .init(43,78), .init(0,78)]
        }
        let steps = 96, ratio: Float = part == .rim ? 1.07 : 1
        var vertices: [Vertex] = [], indices: [Int32] = []
        for i in profile.indices {
            let section = profile[i]
            let delta = profile[min(i + 1, profile.count - 1)] - profile[max(0, i - 1)]
            for j in 0..<steps {
                let angle = 2 * Float.pi * Float(j) / Float(steps), c = cos(angle), s = sin(angle)
                let xy = section.x * c, fore = section.x * s * ratio
                let position = SIMD3(xy, 0, 0) + forward * fore + up * section.y
                let n = SIMD3(c * delta.y, 0, 0) + forward * (s * delta.y / ratio) - up * delta.x
                let length = sqrt(n.x * n.x + n.y * n.y + n.z * n.z)
                vertices.append(Vertex(position: position, normal: n / max(0.001, length),
                                       uv: CGPoint(x: CGFloat(section.x / 194), y: 0.5)))
                if i > 0 {
                    let offset = Int32((i - 1) * steps), a = offset + Int32(j), b = offset + Int32((j + 1) % steps)
                    let c = a + Int32(steps), d = b + Int32(steps)
                    indices.append(contentsOf: [a,b,c])
                    if section.x > 0 { indices.append(contentsOf: [b,d,c]) }
                }
            }
        }
        return Mesh(vertices: vertices, indices: indices)
    }

    /// The left arc of the stationary socket is visible in the neutral image.
    /// Read its actual rubber seam and raised lip without sampling the grip.
    static func rimTexture(base: Bitmap, pivot: CGPoint) -> Bitmap {
        let size = 256
        var pixels = [UInt8](repeating: 255, count: size * 4)
        for i in 0..<size {
            let radius = max(99, 194 * (Float(i) + 0.5) / Float(size))
            var colour = SIMD3<Float>.zero
            for offset in -4...4 {
                colour += base.sample(x: Float(pivot.x) - radius, y: Float(pivot.y) + Float(offset))
            }
            colour /= 9
            for k in 0..<3 { pixels[i * 4 + k] = UInt8(clamping: Int(colour[k].rounded())) }
        }
        return Bitmap(width: size, height: 1, rgba: pixels)
    }

    func decal(rect: CGRect, part: Part) -> Mesh {
        let grid = 8, centre = CGPoint(x: rect.midX, y: rect.midY)
        let centreZ = frontHeight(at: centre, part: part)
        var vertices: [Vertex] = [], indices: [Int32] = []
        for row in 0...grid {
            for col in 0...grid {
                let u = CGFloat(col) / CGFloat(grid), v = CGFloat(row) / CGFloat(grid)
                let p = CGPoint(x: rect.minX + u * rect.width, y: rect.minY + v * rect.height)
                let z = frontHeight(at: p, part: part) - centreZ
                vertices.append(Vertex(position: SIMD3(Float(p.x-centre.x), Float(centre.y-p.y), Float(z)),
                                       normal: SIMD3(0, 0, 1), uv: CGPoint(x: u, y: v)))
                if row < grid && col < grid {
                    let a = Int32(row * (grid + 1) + col), b = a + Int32(grid + 1)
                    indices.append(contentsOf: [a,b,a+1,a+1,b,b+1])
                }
            }
        }
        return Mesh(vertices: vertices, indices: indices)
    }

    /// Unwrap both reference views onto an opaque atlas. Only the control deck
    /// uses its full top-view whites. The opposite flank has no thumb button.
    func texture(_ part: Part, overhead: Bitmap, side: Bitmap) -> Bitmap {
        let width = part == .shell ? 512 : 256, height = part == .shell ? 768 : 256
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        let den = Self.scale * Self.scale
        let angles = (0..<width).map { i -> SIMD2<Float> in
            let angle = (Float(i) + 0.5) / Float(width) * 2 * .pi - .pi / 2
            return SIMD2(cos(angle), sin(angle))
        }
        func smooth(_ t: Float) -> Float {
            let u = max(0, min(1, t))
            return u * u * (3 - 2 * u)
        }
        for y in 0..<height {
            let s = section(part, t: (Float(y) + 0.5) / Float(height))
            for x in 0..<width {
                let c = angles[x].x, l = angles[x].y
                let px = s.x + s.rx * c * 0.985
                let top = overhead.sample(x: px, y: s.y)
                let row = s.y - pivot.y, z = s.z + s.rz * l * 0.91
                let u = Self.sideOrigin.x + (Self.a * row + Self.b * z) / den
                let v = Self.sideOrigin.y + (Self.b * row - Self.a * z) / den
                var flank = side.sample(x: u, y: v)
                if part == .shell {
                    // The same silver thumb key is visible in both photos.
                    // Put it on the atlas once, registered to the overhead bezel.
                    let dx = (u - 600) / 73, dy = (v - 223 - 0.17 * (u - 600)) / 38
                    let coverage = smooth((1.32 - dx * dx - dy * dy) / 0.29)
                    if coverage > 0 {
                        let rubber = side.sample(x: 658 + 15 * dx, y: 271 + 8 * dy)
                        flank += (rubber - flank) * coverage
                    }
                }
                let peak = max(flank.x, flank.y, flank.z)
                if peak > 106 { flank *= 106 / peak }
                var crown = top
                let deck = part == .shell && px > 665 && px < 864 && s.y > 215 && s.y < 410
                let thumb = part == .shell && px > 628 && px < 676 && s.y > 338 && s.y < 438
                if !deck && !thumb {
                    let limit: Float = part == .shell && s.y < 175 ? 132 : 98
                    let peak = max(crown.x, crown.y, crown.z)
                    if peak > limit { crown *= limit / peak }
                }
                let overheadWeight = thumb ? smooth((l - 0.05) / 0.39) : smooth((l - 0.17) / 0.63)
                if part == .trigger { flank = SIMD3(43, 43, 45) }
                let albedo = flank * (1 - overheadWeight) + crown * overheadWeight
                let offset = (y * width + x) * 4
                for k in 0..<3 { pixels[offset + k] = UInt8(clamping: Int(albedo[k].rounded())) }
            }
        }
        return Bitmap(width: width, height: height, rgba: pixels)
    }
}

/// Restore only the area covered by the grip. The photographed shoulders supply
/// the rear silhouette and the surrounding housing supplies the colour of the gap.
enum FlightStickHousing {
    /// Replace contaminated edge colour from the same local material. This runs
    /// in premultiplied space and follows both the outline and the holes in the feet.
    static func removeEdgeMatte(_ bytes: UnsafeMutableBufferPointer<UInt8>, width: Int, height: Int) {
        guard width > 2, height > 2, bytes.count == width * height * 4 else { return }
        let original = Array(bytes), count = width * height
        var distance = [UInt8](repeating: 8, count: count), boundary: [Int] = []
        for i in 0..<count where original[4 * i + 3] < 128 { distance[i] = 0 }
        for y in 0..<height {
            for x in 0..<width {
                let i = y * width + x
                if x == 0 || y == 0 { distance[i] = min(1, distance[i]); continue }
                distance[i] = min(distance[i], 1 + min(distance[i - 1], distance[i - width]))
            }
        }
        for y in (0..<height).reversed() {
            for x in (0..<width).reversed() {
                let i = y * width + x
                if x == width - 1 || y == height - 1 { distance[i] = min(1, distance[i]) }
                else { distance[i] = min(distance[i], 1 + min(distance[i + 1], distance[i + width])) }
                if distance[i] <= 5 && original[4 * i + 3] > 0 { boundary.append(i) }
            }
        }
        let directions = [(-1,0),(1,0),(0,-1),(0,1),(-1,-1),(1,-1),(-1,1),(1,1)]
        for i in boundary {
            let x = i % width, y = i / width, idx = i * 4, alpha = Int(original[idx + 3])
            var best = i, lowAlpha = alpha
            for (dx, dy) in directions {
                let sx = min(width - 1, max(0, x + 5 * dx)), sy = min(height - 1, max(0, y + 5 * dy))
                let j = sy * width + sx
                if distance[j] > distance[best] && original[j * 4 + 3] >= 245 { best = j }
                if dx == 0 || dy == 0 {
                    let near = min(height - 1, max(0, y + dy)) * width + min(width - 1, max(0, x + dx))
                    lowAlpha = min(lowAlpha, Int(original[4 * near + 3]))
                }
            }
            if best == i && distance[i] == 0 {
                for k in 0..<4 { bytes[idx + k] = 0 }
                continue
            }
            let coverage = alpha - (alpha - lowAlpha) * 3 / 5
            let amount = Float(6 - distance[i]) / 6
            for k in 0..<3 {
                let edge = Float(original[idx + k]) * 255 / Float(alpha)
                let material = Float(original[best * 4 + k]) * 255 / Float(max(1, Int(original[best * 4 + 3])))
                let corrected = edge - max(0, edge - material) * min(1, amount * 1.65)
                bytes[idx + k] = UInt8(clamping: Int((corrected * Float(coverage) / 255).rounded()))
            }
            bytes[idx + 3] = UInt8(coverage)
        }
    }

    static func restore(_ rgba: UnsafeMutableBufferPointer<UInt8>, width: Int, height: Int,
                        pivotX: CGFloat, gripAlpha: (Int, Int) -> UInt8) -> Bool {
        guard width >= 32, height >= 32, rgba.count == width * height * 4 else { return false }
        func index(_ x: Int, _ y: Int) -> Int { (y * width + x) * 4 }
        func rgb(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let i = index(x, y)
            return SIMD3(Float(rgba[i]), Float(rgba[i + 1]), Float(rgba[i + 2]))
        }
        let lx = max(0, Int(pivotX) - width * 14 / 100), rx = min(width - 1, Int(pivotX) + width * 14 / 100)
        guard lx < rx, let ly = (0..<height).first(where: { rgba[index(lx, $0) + 3] > 230 }),
              let ry = (0..<height).first(where: { rgba[index(rx, $0) + 3] > 230 }) else { return false }
        // Even disconnected antialiasing fragments of the original head can
        // fall outside the isolated grip mask. Both rear shoulders are lower.
        for y in 0..<max(0, min(ly, ry) - max(1, height / 250)) {
            for x in lx...rx {
                let i = index(x, y)
                for k in 0..<4 { rgba[i + k] = 0 }
            }
        }
        let sampleOffset = max(1, height / 92)
        let leftColour = rgb(lx, min(height - 1, ly + sampleOffset))
        let rightColour = rgb(rx, min(height - 1, ry + sampleOffset))
        let spans: [Range<Int>?] = (0..<height).map { y in
            var lo = 0, hi = width
            while lo < hi && gripAlpha(lo, y) <= 16 { lo += 1 }
            while hi > lo && gripAlpha(hi - 1, y) <= 16 { hi -= 1 }
            return lo < hi ? lo..<hi : nil
        }
        let sx = Float(width) / 1510, sy = Float(height) / 1112
        func smooth(_ value: Float) -> Float {
            let t = max(0, min(1, value))
            return t * t * (3 - 2 * t)
        }
        // Swatches on either side of the occluded area stay on the same
        // material. Diffusing from the black rim would stain the silver deck.
        func swatch(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let cx = min(width - 1, Int(Float(x) * sx)), cy = min(height - 1, Int(Float(y) * sy))
            let r = max(1, Int(3 * sx))
            var sum = SIMD3<Float>.zero, count: Float = 0
            for py in max(0, cy - r)...min(height - 1, cy + r) {
                for px in max(0, cx - r)...min(width - 1, cx + r) {
                    sum += rgb(px, py)
                    count += 1
                }
            }
            return sum / count
        }
        // Reference row, then left and right swatch columns in the overhead shot.
        let samples = [(252,607,910), (320,613,910), (360,617,910), (406,645,911),
                       (495,585,945), (605,540,980), (714,573,1005), (765,625,1005),
                       (796,715,987), (840,692,982)]
        // Visible boundaries of the eighth fixed button where the thumb bezel
        // crosses it. Continue its photographed bevel across the missing cap.
        let keyEnd: [SIMD3<Float>] = [.init(598,396,472), .init(606,390,445), .init(612,387,438),
            .init(618,384,432), .init(624,381,426), .init(630,379,421), .init(636,379,416),
            .init(641,382,412), .init(645,388,409), .init(647,396,404), .init(648,402,402)]
        let ramp = samples.map { (y: Float($0.0), x1: Float($0.1), x2: Float($0.2),
                                  left: swatch($0.1, $0.0), right: swatch($0.2, $0.0)) }
        let py = max(1, Int(4 * sy)), first = spans.firstIndex { $0 != nil } ?? height
        guard let last = spans.lastIndex(where: { $0 != nil }), first < last else { return false }
        var row = 0
        for y in max(0, first - py)...min(height - 1, last + py) {
            let nearby = spans[max(0, y - py)...min(height - 1, y + py)].compactMap { $0 }
            guard let maskLeft = nearby.map(\.lowerBound).min(), let hi = nearby.map(\.upperBound).max() else { continue }
            let refY = Float(y) / sy
            let bezel = FlightGripSurface.thumbBezelLeft(at: refY)
            let lo = min(maskLeft, bezel.map { Int($0 * sx) } ?? maskLeft)
            while row + 2 < ramp.count && ramp[row + 1].y < refY { row += 1 }
            let a = ramp[row], b = ramp[row + 1], t = smooth((refY - a.y) / (b.y - a.y))
            let left = a.left + (b.left - a.left) * t, right = a.right + (b.right - a.right) * t
            let x1 = a.x1 + (b.x1 - a.x1) * t, x2 = a.x2 + (b.x2 - a.x2) * t
            let rightMargin = 14 + 36 * (1 - smooth((refY - 322) / 64))
            let margin = max(2, Int(sx * max(20, rightMargin)))
            for x in max(0, lo - margin)..<min(width, hi + margin) {
                let outside = Float(max(lo - x, x - hi, 0)) / sx
                let reach: Float = x < lo ? (bezel == nil ? 20 : 6) : rightMargin
                let coverage = 1 - smooth((outside - reach * 0.65) / (reach * 0.35))
                guard coverage > 0 else { continue }
                let refX = Float(x) / sx, across = max(0, min(1, (refX - x1) / (x2 - x1)))
                let lip = max(0, abs(refX - 754) - 101)
                let metal = smooth((refY - (235 + 0.0038 * lip * lip) + 0.75) / 1.5)
                let u = max(0, min(1, Float(x - lx) / Float(rx - lx)))
                // Continue the shallow curve where the two rear shoulders dip
                // behind the head; keep the transition tangent to the photographed edges.
                let bendL = smooth((refX - 589) / 55), bendR = smooth((922 - refX) / 48)
                let rearY = Float(ly) + Float(ry - ly) * u + 12 * sy * bendL * bendR
                let alpha = max(0, min(1, Float(y) - rearY + 0.5))
                let graphite = (leftColour + (rightColour - leftColour) * u) * (1 - 0.24 * bendL * bendR)
                var silver = left + (right - left) * across
                if (365...449).contains(refY), refX >= keyEnd[0].x,
                   let end = keyEnd.firstIndex(where: { $0.x >= refX }), end > 0 {
                    let l = keyEnd[end - 1], r = keyEnd[end]
                    let edge = l + (r - l) * ((refX - l.x) / (r.x - l.x))
                    let inside = min(refY - edge.y, edge.z - refY)
                    if inside > -1 {
                        let along = max(0, min(1, (refY - edge.y) / max(1, edge.z - edge.y)))
                        let key = rgb(Int(596 * sx), Int((397 + 75 * along) * sy))
                        silver += (key - silver) * smooth(inside + 0.5)
                    }
                }
                let fixed = (graphite + (silver - graphite) * metal) * alpha
                let i = index(x, y)
                let mixed = rgb(x, y) * (1 - coverage) + fixed * coverage
                for k in 0..<3 { rgba[i + k] = UInt8(clamping: Int(mixed[k].rounded())) }
                rgba[i + 3] = UInt8(clamping: Int((Float(rgba[i + 3]) * (1 - coverage) + 255 * alpha * coverage).rounded()))
            }
        }
        // The palm's lower-right lip extends past the isolated grip in the photo.
        // Join the restored silver above that seam to the photographed deck below.
        let palmColumns: ClosedRange<Float> = 804...985
        let palmRows = Int(775 * sy)...Int(835 * sy)
        for x in Int(palmColumns.lowerBound * sx)...Int(palmColumns.upperBound * sx) {
            guard let edge = palmRows.last(where: { gripAlpha(x, $0) > 16 }) else { continue }
            let top = edge - max(1, Int(3 * sy)), bottom = edge + max(2, Int(22 * sy))
            let above = rgb(x, top), below = rgb(x, bottom)
            let refX = Float(x) / sx
            let weight = smooth(min(refX - palmColumns.lowerBound, palmColumns.upperBound - refX) / 14)
            for y in (top + 1)..<bottom {
                let t = Float(y - top) / Float(bottom - top)
                let silver = above + (below - above) * t
                let original = rgb(x, y)
                let mixed = original + (silver - original) * weight
                let i = index(x, y)
                for k in 0..<3 { rgba[i + k] = UInt8(clamping: Int(mixed[k].rounded())) }
            }
        }
        return true
    }
}
