import AppKit

// Measures where each key really sits in the shipped controller artwork and prints the result as
// Swift literals for Sources/.../GamepadArtwork/GamepadKeyShapes.swift. Shapes come from the
// artwork's own pixels, never from eye-balling. Three measurements are used:
//  * grow: a key face is smooth and the line around it (a gap, a shadow or a rim) is a step, so a
//    flood from the middle of the key that only crosses small colour differences stops at the edge;
//  * trace: where a key reads clearly darker or lighter than the shell, its pixels are taken
//    directly and enclosed lighter areas (a printed logo, a highlight) are filled in;
//  * disc: a round key is located by the dark gap around it (48 rays, least-squares circle).
// The outline of the result is traced through pixel corners, resampled every pixel, smoothed and
// simplified. Re-run after replacing an artwork:
//
//   swift scripts/calibrate-gamepad-keys.swift [--review <dir>] [--only <skin>]
//
// --review additionally writes <dir>/<skin>-keys.png: the artwork at 2x with every measured
// shape stroked in red, so alignment can be checked by eye before pasting the literals.

struct Bitmap {
    let width: Int
    let height: Int
    let red: [Double]
    let green: [Double]
    let blue: [Double]
    let alpha: [Double]

    init?(url: URL) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.bitsPerPixel == 32, image.bitsPerComponent == 8,
              let data = image.dataProvider?.data else { return nil }
        width = image.width
        height = image.height
        let count = width * height
        let bytes = [UInt8](data as Data)
        let row = image.bytesPerRow
        let first = image.alphaInfo == .premultipliedFirst || image.alphaInfo == .first || image.alphaInfo == .noneSkipFirst
        let premultiplied = image.alphaInfo == .premultipliedFirst || image.alphaInfo == .premultipliedLast
        let hasAlpha = image.alphaInfo != .none && image.alphaInfo != .noneSkipFirst && image.alphaInfo != .noneSkipLast
        var reds = [Double](repeating: 0, count: count), greens = reds, blues = reds, alphas = reds
        for y in 0..<height {
            for x in 0..<width {
                let offset = y * row + x * 4, index = y * width + x
                let a = hasAlpha ? Double(bytes[first ? offset : offset + 3]) / 255 : 1
                alphas[index] = a
                let divide = premultiplied && a > 0 ? a : 1
                reds[index] = min(1, Double(bytes[first ? offset + 1 : offset]) / 255 / divide)
                greens[index] = min(1, Double(bytes[offset + (first ? 2 : 1)]) / 255 / divide)
                blues[index] = min(1, Double(bytes[offset + (first ? 3 : 2)]) / 255 / divide)
            }
        }
        red = reds
        green = greens
        blue = blues
        alpha = alphas
    }

    func luminance(_ index: Int) -> Double { 0.299 * red[index] + 0.587 * green[index] + 0.114 * blue[index] }

    func colourDistance(_ a: Int, _ b: Int) -> Double {
        let dr = red[a] - red[b], dg = green[a] - green[b], db = blue[a] - blue[b]
        return (dr * dr + dg * dg + db * db).squareRoot()
    }

    func index(_ x: Int, _ y: Int) -> Int? {
        guard x >= 0, y >= 0, x < width, y < height else { return nil }
        return y * width + x
    }

    /// Bilinear luminance; transparent pixels do not take part.
    func luminance(x: Double, y: Double) -> Double {
        var total = 0.0, weight = 0.0
        for dy in 0...1 {
            for dx in 0...1 {
                let px = Int(x.rounded(.down)) + dx, py = Int(y.rounded(.down)) + dy
                let wx = 1 - abs(Double(px) - x), wy = 1 - abs(Double(py) - y)
                guard let i = index(px, py), wx > 0, wy > 0 else { continue }
                let w = wx * wy * min(1, alpha[i] * 4)
                total += luminance(i) * w
                weight += w
            }
        }
        return weight > 0 ? total / weight : 0
    }
}

struct Window {
    let minX: Int, maxX: Int, minY: Int, maxY: Int

    init(_ rect: CGRect, _ bitmap: Bitmap) {
        minX = max(0, Int(rect.minX))
        minY = max(0, Int(rect.minY))
        maxX = min(bitmap.width - 1, Int(rect.maxX))
        maxY = min(bitmap.height - 1, Int(rect.maxY))
    }

    func contains(_ x: Int, _ y: Int) -> Bool { x >= minX && x <= maxX && y >= minY && y <= maxY }

    /// Floods the window's border over everything that is not in the region; what the flood never
    /// reaches lies inside the key and is added to it.
    func fillingHoles(_ region: Set<Int>, _ bitmap: Bitmap) -> Set<Int> {
        var outside = Set<Int>()
        var flood = [Int]()
        for y in minY...maxY {
            for x in minX...maxX {
                guard x == minX || x == maxX || y == minY || y == maxY, let i = bitmap.index(x, y), !region.contains(i) else { continue }
                if outside.insert(i).inserted { flood.append(i) }
            }
        }
        var head = 0
        while head < flood.count {
            let current = flood[head]
            head += 1
            let x = current % bitmap.width, y = current / bitmap.width
            for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                let nx = x + dx, ny = y + dy
                guard contains(nx, ny), let i = bitmap.index(nx, ny), !region.contains(i), !outside.contains(i) else { continue }
                outside.insert(i)
                flood.append(i)
            }
        }
        var filled = region
        for y in minY...maxY {
            for x in minX...maxX {
                if let i = bitmap.index(x, y), !filled.contains(i), !outside.contains(i) { filled.insert(i) }
            }
        }
        return filled
    }
}

func flood(_ bitmap: Bitmap, _ window: Window, seeds: [Int], diagonals: Bool = false, accepts: (Int, Int) -> Bool) -> Set<Int> {
    let offsets = diagonals ? [(1, 0), (-1, 0), (0, 1), (0, -1), (1, 1), (1, -1), (-1, 1), (-1, -1)] : [(1, 0), (-1, 0), (0, 1), (0, -1)]
    var region = Set(seeds)
    var queue = seeds
    var head = 0
    while head < queue.count {
        let current = queue[head]
        head += 1
        let x = current % bitmap.width, y = current / bitmap.width
        for (dx, dy) in offsets {
            let nx = x + dx, ny = y + dy
            guard window.contains(nx, ny), let i = bitmap.index(nx, ny), !region.contains(i), accepts(current, i) else { continue }
            region.insert(i)
            queue.append(i)
        }
    }
    return region
}

/// The opaque pixel nearest to a point.
func nearest(_ bitmap: Bitmap, _ point: CGPoint, where condition: (Int) -> Bool = { _ in true }) -> Int? {
    var best: Int?
    for radius in 0...8 {
        for y in (Int(point.y) - radius)...(Int(point.y) + radius) {
            for x in (Int(point.x) - radius)...(Int(point.x) + radius) {
                guard let i = bitmap.index(x, y), condition(i) else { continue }
                let d = hypot(Double(x) + 0.5 - point.x, Double(y) + 0.5 - point.y)
                if best == nil || d < hypot(Double(best! % bitmap.width) + 0.5 - point.x, Double(best! / bitmap.width) + 0.5 - point.y) { best = i }
            }
        }
        if best != nil { return best }
    }
    return best
}

func dilate(_ region: Set<Int>, _ bitmap: Bitmap, _ window: Window, radius: Int) -> Set<Int> {
    guard radius > 0 else { return region }
    var grown = region
    for i in region {
        let x = i % bitmap.width, y = i / bitmap.width
        for dy in -radius...radius {
            for dx in -radius...radius where dx * dx + dy * dy <= radius * radius + radius {
                if window.contains(x + dx, y + dy), let j = bitmap.index(x + dx, y + dy), bitmap.alpha[j] >= 0.5 { grown.insert(j) }
            }
        }
    }
    return grown
}

/// The key face under a point: a flood that only crosses small colour differences between
/// neighbours (the line around the key is a step), grown by the thickness of that line.
func grown(_ bitmap: Bitmap, seed: CGPoint, window rect: CGRect, tolerance: Double, line: Int) -> Set<Int>? {
    let window = Window(rect, bitmap)
    guard let start = nearest(bitmap, seed, where: { bitmap.alpha[$0] >= 0.9 }) else { return nil }
    let face = flood(bitmap, window, seeds: [start]) { bitmap.alpha[$0] >= 0.9 && bitmap.alpha[$1] >= 0.9 && bitmap.colourDistance($0, $1) <= tolerance }
    return window.fillingHoles(dilate(face, bitmap, window, radius: line), bitmap)
}

/// A key that reads clearly darker or brighter than the shell, with its enclosed lighter areas.
func traced(_ bitmap: Bitmap, seed: CGPoint, window rect: CGRect, isKey: @escaping (Int) -> Bool) -> Set<Int>? {
    let window = Window(rect, bitmap)
    guard let start = nearest(bitmap, seed, where: isKey) else { return nil }
    // 8-connected, so a key that only touches itself diagonally stays one piece.
    let region = flood(bitmap, window, seeds: [start], diagonals: true) { isKey($1) }
    return window.fillingHoles(region, bitmap)
}

/// The four arms of a one-piece cross. The horizontal bar's rows are read near the left tip and
/// the vertical bar's columns near the top, so the cut follows the key's own plus shape: the arms
/// stop where the shared centre begins and neither overlap nor leave a gap.
func arms(_ bitmap: Bitmap, _ cross: Set<Int>) -> (up: Set<Int>, down: Set<Int>, left: Set<Int>, right: Set<Int>) {
    let box = bounds(cross, bitmap)
    guard box.maxX >= box.minX, box.maxY >= box.minY else { return ([], [], [], []) }
    // Median extent over the first stretch of each arm: the rounded tip and the shoulders where
    // the arms meet would otherwise read as part of the bar.
    func median(_ values: [Int]) -> Int { values.sorted()[values.count / 2] }
    let leftArm = (box.minX + 2...min(box.maxX, box.minX + 14)).map { column -> (Int, Int) in
        let ys = (box.minY...box.maxY).filter { cross.contains(bitmap.index(column, $0)!) }
        return (ys.first ?? box.minY, (ys.last ?? box.minY) + 1)
    }
    let topArm = (box.minY + 2...min(box.maxY, box.minY + 14)).map { row -> (Int, Int) in
        let xs = (box.minX...box.maxX).filter { cross.contains(bitmap.index($0, row)!) }
        return (xs.first ?? box.minX, (xs.last ?? box.minX) + 1)
    }
    let bar = (median(leftArm.map { $0.0 }), median(leftArm.map { $0.1 }))
    let post = (median(topArm.map { $0.0 }), median(topArm.map { $0.1 }))
    var up = Set<Int>(), down = Set<Int>(), left = Set<Int>(), right = Set<Int>()
    for i in cross {
        let x = i % bitmap.width, y = i / bitmap.width
        if y < bar.0 { up.insert(i) } else if y >= bar.1 { down.insert(i) }
        else if x < post.0 { left.insert(i) } else if x >= post.1 { right.insert(i) }
    }
    print(String(format: "   cross bars: horizontal rows %d…%d, vertical columns %d…%d", bar.0, bar.1, post.0, post.1))
    return (up, down, left, right)
}

func bounds(_ region: Set<Int>, _ bitmap: Bitmap) -> (minX: Int, maxX: Int, minY: Int, maxY: Int) {
    var minX = bitmap.width, maxX = -1, minY = bitmap.height, maxY = -1
    for i in region {
        let x = i % bitmap.width, y = i / bitmap.width
        minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
    }
    return (minX, maxX, minY, maxY)
}

/// Outer outline of a pixel region as a closed loop through pixel corners (a pixel spans
/// [x, x+1] × [y, y+1]), with collinear runs removed. Edges keep the region on their right; at a
/// corner shared by two edges the walk takes the sharpest left turn, which follows the outer
/// boundary and treats pixels that touch diagonally as joined.
func outline(_ region: Set<Int>, _ bitmap: Bitmap) -> [CGPoint] {
    struct Corner: Hashable { let x: Int, y: Int }
    var edges = [Corner: [Corner]]()
    func add(_ from: Corner, _ to: Corner) { edges[from, default: []].append(to) }
    for i in region {
        let x = i % bitmap.width, y = i / bitmap.width
        func solid(_ dx: Int, _ dy: Int) -> Bool {
            bitmap.index(x + dx, y + dy).map { region.contains($0) } ?? false
        }
        if !solid(0, -1) { add(Corner(x: x, y: y), Corner(x: x + 1, y: y)) }
        if !solid(1, 0) { add(Corner(x: x + 1, y: y), Corner(x: x + 1, y: y + 1)) }
        if !solid(0, 1) { add(Corner(x: x + 1, y: y + 1), Corner(x: x, y: y + 1)) }
        if !solid(-1, 0) { add(Corner(x: x, y: y + 1), Corner(x: x, y: y)) }
    }
    var used = Set<String>()
    func key(_ a: Corner, _ b: Corner) -> String { "\(a.x),\(a.y)>\(b.x),\(b.y)" }
    // Ranking: left turn first, then straight, then right turn; a U-turn only when nothing else is left.
    func turn(_ incoming: (Int, Int), _ from: Corner, _ to: Corner) -> Int {
        let dx = to.x - from.x, dy = to.y - from.y
        if incoming == (0, 0) { return 0 }
        let cross = incoming.0 * dy - incoming.1 * dx
        let dot = incoming.0 * dx + incoming.1 * dy
        if dot < 0 { return 3 }
        return cross < 0 ? 0 : (cross > 0 ? 2 : 1)
    }
    var best = [Corner]()
    for start in edges.keys.sorted(by: { ($0.y, $0.x) < ($1.y, $1.x) }) where edges[start]?.contains(where: { !used.contains(key(start, $0)) }) == true {
        var loop = [start]
        var current = start
        var incoming = (0, 0)
        // A walk that dead-ends gives its edges back; only a closed loop keeps them.
        var taken = [String]()
        for _ in 0...edges.count {
            let options = (edges[current] ?? []).filter { !used.contains(key(current, $0)) }
            guard let next = options.min(by: { turn(incoming, current, $0) < turn(incoming, current, $1) }) else { break }
            let edge = key(current, next)
            used.insert(edge)
            taken.append(edge)
            incoming = (next.x - current.x, next.y - current.y)
            loop.append(next)
            current = next
            if next == start { break }
        }
        guard loop.last == start else {
            for edge in taken { used.remove(edge) }
            continue
        }
        if loop.count > best.count { best = loop }
    }
    var points = [CGPoint]()
    for index in 0..<best.count {
        let a = best[(index + best.count - 1) % best.count], b = best[index], c = best[(index + 1) % best.count]
        if (b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x) != 0 {
            points.append(CGPoint(x: b.x, y: b.y))
        }
    }
    return points
}

/// A vertex every pixel along a closed loop. An outline traced through pixel corners has a vertex
/// at every step of a staircase but only the two ends of a straight edge, and a smoothing that
/// weighs by vertex would pull those ends a long way inward.
func resampled(_ points: [CGPoint]) -> [CGPoint] {
    guard points.count > 2 else { return points }
    var result = [CGPoint]()
    for index in points.indices {
        let a = points[index], b = points[(index + 1) % points.count]
        let steps = max(1, Int(hypot(b.x - a.x, b.y - a.y).rounded()))
        for step in 0..<steps {
            let t = Double(step) / Double(steps)
            result.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
        }
    }
    return result
}

/// A traced outline is a staircase on every slanted edge. Three binomial passes (1-2-1) on a loop
/// resampled every pixel iron it out; a real corner loses about a pixel, which the rounded key faces
/// do not miss. Applied before simplifying, so that a straight edge collapses to two points instead
/// of keeping every step.
func smoothed(_ points: [CGPoint]) -> [CGPoint] {
    guard points.count > 6 else { return points }
    var current = points
    for _ in 0..<3 {
        current = current.indices.map { index in
            let a = current[(index + current.count - 1) % current.count], b = current[index], c = current[(index + 1) % current.count]
            return CGPoint(x: (a.x + 2 * b.x + c.x) / 4, y: (a.y + 2 * b.y + c.y) / 4)
        }
    }
    return current
}

/// Ramer–Douglas–Peucker on a closed loop.
func simplified(_ points: [CGPoint], epsilon: Double) -> [CGPoint] {
    guard points.count > 4 else { return points }
    func distance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y
        let length = dx * dx + dy * dy
        guard length > 0 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = min(1, max(0, ((p.x - a.x) * dx + (p.y - a.y) * dy) / length))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }
    // Anchor the recursion on the point farthest from the first so no side of the loop is skipped.
    let first = points.indices.max { distance(points[$0], points[0], points[0]) < distance(points[$1], points[0], points[0]) } ?? 0
    func keep(_ from: Int, _ to: Int) -> [Int] {
        guard to > from + 1 else { return [] }
        var worst = 0.0, at = 0
        for i in (from + 1)..<to {
            let d = distance(points[i], points[from], points[to])
            if d > worst { worst = d; at = i }
        }
        guard worst > epsilon else { return [] }
        return keep(from, at) + [at] + keep(at, to)
    }
    return ([0] + keep(0, first) + [first] + keep(first, points.count - 1)).map { points[$0] }
}

func report(_ name: String, _ region: Set<Int>, _ bitmap: Bitmap, _ points: [CGPoint]) {
    let box = bounds(region, bitmap)
    print("\(name): \(points.count) points, bounds x \(box.minX)…\(box.maxX + 1), y \(box.minY)…\(box.maxY + 1), \(region.count) px")
}

func polygon(_ name: String, _ region: Set<Int>?, _ bitmap: Bitmap, epsilon: Double) -> [CGPoint] {
    guard let region, !region.isEmpty else {
        print("!! \(name): nothing measured")
        return []
    }
    let points = simplified(smoothed(resampled(outline(region, bitmap))), epsilon: epsilon)
    report(name, region, bitmap, points)
    return points
}

/// Centre, angle (radians, image coordinates with y down), length and thickness of a pill-shaped key.
func pill(_ name: String, _ region: Set<Int>?, _ bitmap: Bitmap) -> (centre: CGPoint, angle: Double, length: Double, thickness: Double)? {
    guard let region, region.count > 16 else {
        print("!! \(name): nothing measured")
        return nil
    }
    var sx = 0.0, sy = 0.0
    for i in region { sx += Double(i % bitmap.width) + 0.5; sy += Double(i / bitmap.width) + 0.5 }
    let cx = sx / Double(region.count), cy = sy / Double(region.count)
    var sxx = 0.0, sxy = 0.0, syy = 0.0
    for i in region {
        let x = Double(i % bitmap.width) + 0.5 - cx, y = Double(i / bitmap.width) + 0.5 - cy
        sxx += x * x; sxy += x * y; syy += y * y
    }
    let theta = 0.5 * atan2(2 * sxy, sxx - syy)
    let ux = cos(theta), uy = sin(theta)
    var along = [Double](), across = [Double]()
    for i in region {
        let x = Double(i % bitmap.width) + 0.5 - cx, y = Double(i / bitmap.width) + 0.5 - cy
        along.append(x * ux + y * uy)
        across.append(-x * uy + y * ux)
    }
    func span(_ values: [Double], low: Double, high: Double) -> Double {
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int(Double(sorted.count) * high))] - sorted[min(sorted.count - 1, Int(Double(sorted.count) * low))]
    }
    let length = span(along, low: 0.0, high: 1.0)
    let middle = along.sorted()[along.count / 2]
    // Thickness is measured away from the rounded ends.
    let thickness = span(zip(along, across).filter { abs($0.0 - middle) < length * 0.2 }.map { $0.1 }, low: 0.0, high: 1.0)
    print(String(format: "%@: centre (%.1f, %.1f), angle %.1f°, length %.1f, thickness %.1f, %d px",
                 name, cx, cy, theta * 180 / .pi, length, thickness, region.count))
    return (CGPoint(x: cx, y: cy), theta, length, thickness)
}

func capsule(_ fit: (centre: CGPoint, angle: Double, length: Double, thickness: Double)) -> [CGPoint] {
    // Two semicircles joined by straight sides, as one closed loop.
    let ux = CGPoint(x: cos(fit.angle), y: sin(fit.angle)), uy = CGPoint(x: -sin(fit.angle), y: cos(fit.angle))
    let radius = fit.thickness / 2, half = max(0, (fit.length - fit.thickness) / 2)
    func rim(_ centre: CGPoint, _ from: Double, _ to: Double) -> [CGPoint] {
        (0...12).map { step in
            let t = from + (to - from) * Double(step) / 12
            return CGPoint(x: centre.x + (ux.x * cos(t) + uy.x * sin(t)) * radius,
                           y: centre.y + (ux.y * cos(t) + uy.y * sin(t)) * radius)
        }
    }
    // From the +uy side of the far end round the tip to its -uy side, back along the -uy side,
    // round the near end, and close along the +uy side.
    return rim(CGPoint(x: fit.centre.x + ux.x * half, y: fit.centre.y + ux.y * half), .pi / 2, -.pi / 2)
        + rim(CGPoint(x: fit.centre.x - ux.x * half, y: fit.centre.y - ux.y * half), -.pi / 2, -3 * .pi / 2).dropFirst()
}

/// Locates a round key: marches outward from an approximate centre along 48 rays, records the
/// darkest point of each ray (the gap that separates the key from the shell) and fits a circle.
func disc(_ bitmap: Bitmap, _ name: String, seed: CGPoint, rMin: Double, rMax: Double) -> (centre: CGPoint, radius: Double)? {
    var points: [(Double, Double)] = []
    for step in 0..<48 {
        let angle = Double(step) * 2 * Double.pi / 48
        var best = rMin, bestValue = Double.greatestFiniteMagnitude, radius = rMin
        while radius <= rMax {
            let x = seed.x + radius * cos(angle), y = seed.y + radius * sin(angle)
            let value = (bitmap.luminance(x: x, y: y) * 2
                + bitmap.luminance(x: x + cos(angle), y: y + sin(angle))
                + bitmap.luminance(x: x - cos(angle), y: y - sin(angle))) / 4
            if value < bestValue { bestValue = value; best = radius }
            radius += 0.5
        }
        points.append((seed.x + best * cos(angle), seed.y + best * sin(angle)))
    }
    func fit(_ points: [(Double, Double)]) -> (Double, Double, Double)? {
        guard points.count >= 12 else { return nil }
        var sx = 0.0, sy = 0.0, sxx = 0.0, syy = 0.0, sxy = 0.0, sz = 0.0, szx = 0.0, szy = 0.0
        for (x, y) in points {
            let z = x * x + y * y
            sx += x; sy += y; sxx += x * x; syy += y * y; sxy += x * y; sz += z; szx += z * x; szy += z * y
        }
        var matrix = [[sxx, sxy, sx, -szx], [sxy, syy, sy, -szy], [sx, sy, Double(points.count), -sz]]
        for column in 0..<3 {
            var pivot = column
            for row in (column + 1)..<3 where abs(matrix[row][column]) > abs(matrix[pivot][column]) { pivot = row }
            guard abs(matrix[pivot][column]) > 1e-9 else { return nil }
            matrix.swapAt(column, pivot)
            for row in 0..<3 where row != column {
                let factor = matrix[row][column] / matrix[column][column]
                for cell in column..<4 { matrix[row][cell] -= factor * matrix[column][cell] }
            }
        }
        let d = matrix[0][3] / matrix[0][0], e = matrix[1][3] / matrix[1][1]
        let cx = -d / 2, cy = -e / 2
        let radius = (cx * cx + cy * cy - matrix[2][3] / matrix[2][2]).squareRoot()
        guard radius.isFinite, radius > 0 else { return nil }
        return (cx, cy, radius)
    }
    guard var fitted = fit(points) else { return nil }
    var kept = points
    for _ in 0..<3 {
        let errors = kept.map { hypot($0.0 - fitted.0, $0.1 - fitted.1) - fitted.2 }
        let meanSquare = errors.reduce(0) { $0 + $1 * $1 } / Double(errors.count)
        let limit = max(1.5, 2.2 * meanSquare.squareRoot())
        let next = zip(kept, errors).filter { abs($0.1) <= limit }.map { $0.0 }
        if next.count < 12 || next.count == kept.count { break }
        kept = next
        if let again = fit(kept) { fitted = again }
    }
    let error = (kept.map { hypot($0.0 - fitted.0, $0.1 - fitted.1) - fitted.2 }.reduce(0) { $0 + $1 * $1 } / Double(kept.count)).squareRoot()
    print(String(format: "%@: centre (%.1f, %.1f), radius %.1f, inliers %d/48, error %.2f", name, fitted.0, fitted.1, fitted.2, kept.count, error))
    return (CGPoint(x: fitted.0, y: fitted.1), fitted.2)
}

func circle(_ fit: (centre: CGPoint, radius: Double), _ name: String) -> [CGPoint] {
    // An ellipse needs two radii; callers that measured a circle use this to report a polygon.
    return (0..<48).map { angle in CGPoint(x: fit.centre.x + cos(Double(angle) * .pi / 24) * fit.radius, y: fit.centre.y + sin(Double(angle) * .pi / 24) * fit.radius) }
}

/// Boundary of a key seen from its centre: along each ray, the first place where the artwork
/// stops reading as key (for a few samples in a row) is the key's edge. Each sample is the darkest
/// pixel within 0.7 of the ray, so a thin dark outline is never stepped over.
func rays(_ bitmap: Bitmap, _ name: String, centre: CGPoint, count: Int = 48, maxRadius: Double,
          inside: (Double) -> Bool, epsilon: Double) -> [CGPoint] {
    var radii = [Double]()
    for step in 0..<count {
        let angle = Double(step) * 2 * Double.pi / Double(count)
        var radius = 1.0, outside = 0, edge = maxRadius, started = false
        while radius <= maxRadius {
            let x = centre.x + radius * cos(angle), y = centre.y + radius * sin(angle)
            var value = bitmap.luminance(x: x, y: y)
            for dx in [-0.7, 0.7] { value = min(value, bitmap.luminance(x: x + dx, y: y)) }
            for dy in [-0.7, 0.7] { value = min(value, bitmap.luminance(x: x, y: y + dy)) }
            // A printed icon or a highlight in the middle of the key is skipped: the edge is the
            // first run of non-key samples after the ray has been on the key.
            if !started { started = inside(value) } else if inside(value) { outside = 0 } else {
                outside += 1
                if outside == 3 { edge = radius - 1.0; break }
            }
            radius += 0.5
        }
        radii.append(edge)
    }
    // Rounding so a single stray sample cannot put a spike on the outline.
    var rounded = radii
    for _ in 0..<3 {
        rounded = rounded.indices.map { (rounded[($0 + rounded.count - 1) % rounded.count] + rounded[$0] * 2 + rounded[($0 + 1) % rounded.count]) / 4 }
    }
    let points = rounded.enumerated().map { step, radius in
        let angle = Double(step) * 2 * Double.pi / Double(count)
        return CGPoint(x: centre.x + radius * cos(angle), y: centre.y + radius * sin(angle))
    }
    let box = bounds(Set(points.enumerated().map { offset, point in
        bitmap.index(Int(point.x), Int(point.y)).map { $0 + offset * 0 } ?? 0
    }), bitmap)
    print(String(format: "%@: centre (%.1f, %.1f), radius %.1f…%.1f, bounds x %d…%d, y %d…%d%@",
                 name, centre.x, centre.y, rounded.min() ?? 0, rounded.max() ?? 0, box.minX, box.maxX + 1, box.minY, box.maxY + 1,
                 rounded.contains { $0 >= maxRadius } ? "  !! a ray reached the search limit" : ""))
    return simplified(points + [points[0]], epsilon: epsilon).dropLast().map { $0 }
}

/// The seam under a trigger seen from the front: per column, the darkest pixel within four rows
/// of a prior polyline that was read off the artwork (the seam is where the trigger's dark face
/// meets the lighter shoulder below it; further down lies the shoulder's own shadow).
func seam(_ bitmap: Bitmap, _ name: String, prior: [CGPoint], x0: Int, x1: Int, epsilon: Double) -> [CGPoint] {
    func expected(_ x: Double) -> Double {
        for (a, b) in zip(prior, prior.dropFirst()) where x >= a.x && x <= b.x {
            return a.y + (b.y - a.y) * (x - a.x) / (b.x - a.x)
        }
        return x < prior[0].x ? prior[0].y : prior[prior.count - 1].y
    }
    var points = [CGPoint]()
    for x in x0...x1 {
        let middle = Int(expected(Double(x)).rounded())
        var bestY = middle, bestValue = Double.greatestFiniteMagnitude
        for y in (middle - 4)...(middle + 4) {
            let value = (bitmap.luminance(x: Double(x), y: Double(y - 1)) + bitmap.luminance(x: Double(x), y: Double(y)) * 2 + bitmap.luminance(x: Double(x), y: Double(y + 1))) / 4
            if value < bestValue { bestValue = value; bestY = y }
        }
        points.append(CGPoint(x: Double(x) + 0.5, y: Double(bestY) + 0.5))
    }
    var result = [CGPoint]()
    if let lowest = points.indices.max(by: { points[$0].y < points[$1].y }) {
        func halve(_ slice: ArraySlice<CGPoint>) -> [CGPoint] {
            var closed = Array(slice)
            closed += [CGPoint(x: closed.last!.x, y: -1_000), CGPoint(x: closed.first!.x, y: -1_000)]
            return simplified(closed, epsilon: epsilon).filter { $0.y >= 0 }
        }
        result = halve(points[...lowest]) + Array(halve(points[lowest...]).dropFirst())
    }
    let values = points.map { bitmap.luminance(x: $0.x, y: $0.y) }
    print(String(format: "%@: %d columns, %d points, seam luminance %.2f…%.2f", name, points.count, result.count, values.min() ?? 0, values.max() ?? 0))
    for point in result { print(String(format: "   (%.1f, %.1f)", point.x, point.y)) }
    return result
}

/// A rounded rectangle outline, sampled as a polygon (three samples per corner).
func roundRect(_ rect: CGRect, radius: CGFloat) -> [CGPoint] {
    let radius = min(radius, rect.width / 2, rect.height / 2)
    let corners: [(CGPoint, CGFloat)] = [(CGPoint(x: rect.maxX - radius, y: rect.minY + radius), -.pi / 2),
                                         (CGPoint(x: rect.maxX - radius, y: rect.maxY - radius), 0),
                                         (CGPoint(x: rect.minX + radius, y: rect.maxY - radius), .pi / 2),
                                         (CGPoint(x: rect.minX + radius, y: rect.minY + radius), .pi)]
    return corners.flatMap { centre, start in
        (0...3).map { step in
            let t = start + CGFloat(step) / 3 * (.pi / 2)
            return CGPoint(x: centre.x + radius * cos(t), y: centre.y + radius * sin(t))
        }
    }
}

/// One of the four identical buttons of the DualSense D-pad: a rounded trapezoid that is wide at
/// its outer end, narrows towards the centre of the D-pad and has slightly concave sides. `outer`
/// and `inner` are the distances from the D-pad centre to the outer edge and to the inner tip.
func petal(centre: CGPoint, direction: Double, outer: Double, inner: Double, halfOuter: CGFloat, halfInner: CGFloat,
           roundOuter: CGFloat, roundInner: CGFloat, concave: CGFloat) -> [CGPoint] {
    // Built pointing up (towards smaller y), then turned around the D-pad centre.
    func place(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        let dx = x, dy = -(outer - y)
        return CGPoint(x: centre.x + dx * CGFloat(cos(direction)) - dy * CGFloat(sin(direction)),
                       y: centre.y + dx * CGFloat(sin(direction)) + dy * CGFloat(cos(direction)))
    }
    let top: CGFloat = 0, bottom = outer - inner, mid = (top + bottom) / 2
    let path = CGMutablePath()
    path.move(to: place(-halfOuter + roundOuter, top))
    path.addLine(to: place(halfOuter - roundOuter, top))
    path.addQuadCurve(to: place(halfOuter, top + roundOuter), control: place(halfOuter, top))
    path.addQuadCurve(to: place(halfInner, bottom - roundInner), control: place((halfOuter + halfInner) / 2 - concave, mid))
    path.addQuadCurve(to: place(halfInner - roundInner, bottom), control: place(halfInner, bottom))
    path.addLine(to: place(-halfInner + roundInner, bottom))
    path.addQuadCurve(to: place(-halfInner, bottom - roundInner), control: place(-halfInner, bottom))
    path.addQuadCurve(to: place(-halfOuter, top + roundOuter), control: place(-(halfOuter + halfInner) / 2 + concave, mid))
    path.addQuadCurve(to: place(-halfOuter + roundOuter, top), control: place(-halfOuter, top))
    path.closeSubpath()
    // Flatten the curves so the result is a plain polygon.
    var points = [CGPoint]()
    path.copy(dashingWithPhase: 0, lengths: [0.01]).applyWithBlock { element in
        if element.pointee.type == .moveToPoint || element.pointee.type == .addLineToPoint { points.append(element.pointee.points[0]) }
    }
    return simplified(points + [points[0]], epsilon: 0.35).dropLast().map { $0 }
}

func literal(_ points: [CGPoint]) -> String {
    "[" + points.map { String(format: "(%.1f, %.1f)", $0.x, $0.y) }.joined(separator: ", ") + "]"
}

func profile(_ bitmap: Bitmap, _ name: String, from: CGPoint, to: CGPoint) {
    let steps = Int(max(abs(to.x - from.x), abs(to.y - from.y)))
    let values = (0...steps).map { step in
        let t = Double(step) / Double(max(1, steps))
        return Int((bitmap.luminance(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t) * 16).rounded())
    }
    print("   \(name): " + values.map(String.init).joined(separator: ""))
}

// MARK: - Review image

func review(_ bitmap: Bitmap, shapes: [[CGPoint]], to url: URL) {
    let scale = 2
    let factor = CGFloat(scale)
    let context = CGContext(data: nil, width: bitmap.width * scale, height: bitmap.height * scale, bitsPerComponent: 8,
                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: bitmap.width * scale, height: bitmap.height * scale))
    var pixels = [UInt8](repeating: 0, count: bitmap.width * bitmap.height * 4)
    for i in 0..<(bitmap.width * bitmap.height) {
        pixels[i * 4] = UInt8(max(0, min(1, bitmap.red[i])) * 255)
        pixels[i * 4 + 1] = UInt8(max(0, min(1, bitmap.green[i])) * 255)
        pixels[i * 4 + 2] = UInt8(max(0, min(1, bitmap.blue[i])) * 255)
        pixels[i * 4 + 3] = UInt8(bitmap.alpha[i] * 255)
    }
    if let provider = CGDataProvider(data: Data(pixels) as CFData),
       let image = CGImage(width: bitmap.width, height: bitmap.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bitmap.width * 4,
                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                           provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) {
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: bitmap.width * scale, height: bitmap.height * scale))
    }
    context.setLineWidth(1.2)
    for shape in shapes where shape.count > 2 {
        context.setStrokeColor(red: 1, green: 0.2, blue: 0.2, alpha: 1)
        context.beginPath()
        // Image rows count from the top; CoreGraphics paths from the bottom.
        func screen(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x * factor, y: (CGFloat(bitmap.height) - point.y) * factor) }
        context.move(to: screen(shape[0]))
        for point in shape.dropFirst() { context.addLine(to: screen(point)) }
        context.closePath()
        context.strokePath()
    }
    if let out = context.makeImage(), let data = NSBitmapImageRep(cgImage: out).representation(using: .png, properties: [:]) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url)
    }
}

// MARK: - Main

let arguments = CommandLine.arguments
var reviewDirectory: String?
var only: String?
var index = 1
while index < arguments.count {
    switch arguments[index] {
    case "--review": index += 1; reviewDirectory = arguments[index]
    case "--only": index += 1; only = arguments[index]
    default: break
    }
    index += 1
}
let root = URL(fileURLWithPath: arguments[0]).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Sources/MatchSticksDriverStaion/Resources/Gamepads")

func load(_ file: String) -> Bitmap? {
    guard let bitmap = Bitmap(url: root.appendingPathComponent(file)) else {
        print("!! cannot read \(file)")
        return nil
    }
    return bitmap
}
func opaque(_ bitmap: Bitmap, _ test: @escaping (Double) -> Bool) -> (Int) -> Bool {
    { bitmap.alpha[$0] >= 0.9 && test(bitmap.luminance($0)) }
}
var shapes = [String: [[CGPoint]]]()

// MARK: 飞智冰原狼 4：白色壳体。方向键是一个十字形整体键，Logo 是一圈深色描边包着浅色内区，
// 两个小键是带描边的斜向胶囊。
if only == nil || only == "direwolf4" {
    print("== direwolf4-reference.png")
    if let b = load("direwolf4-reference.png") {
        var all = [[CGPoint]]()
        var cross = grown(b, seed: CGPoint(x: 185, y: 168), window: CGRect(x: 142, y: 122, width: 92, height: 92), tolerance: 0.030, line: 1)
        // The lit bevel along the top of the upper arm is a step brighter than the arm's recessed
        // face, so the flood stops under it; the bevel is read on its own and added.
        if let bevel = traced(b, seed: CGPoint(x: 184, y: 129), window: CGRect(x: 170, y: 126, width: 31, height: 9), isKey: opaque(b) { $0 >= 0.80 }) {
            cross = cross.map { $0.union(bevel) } ?? bevel
        }
        // The lower-right shoulder is a step brighter than the recessed centre, so it is flooded
        // from the right arm's face and added; the window keeps the flood off the shell.
        if let face = grown(b, seed: CGPoint(x: 214, y: 170), window: CGRect(x: 198, y: 146, width: 31, height: 44), tolerance: 0.030, line: 0) {
            cross = cross.map { $0.union(face) } ?? face
        }
        // The diagonal on the right arm is real: the lit bevel between the centre and the shoulder.
        let pieces = cross.map { arms(b, $0) }
        for (name, part) in [("up", pieces?.up), ("down", pieces?.down), ("left", pieces?.left), ("right", pieces?.right)] {
            var shape = polygon("direwolf4 dpad \(name)", part, b, epsilon: 0.9)
            // The lit bevel cuts the right arm's face diagonally. The darker triangle between the bevel
            // and the hub is the same key, so the arm is closed along the hub's top-right corner instead
            // of along the bevel (the traced piece starts on the top edge and ends on the bottom edge).
            if name == "right", shape.count > 3 {
                shape.insert(CGPoint(x: 202, y: 153), at: 0)
            }
            all.append(shape)
        }
        for (name, seed) in [("back", CGPoint(x: 205, y: 84)), ("start", CGPoint(x: 281, y: 86))] {
            if let fit = pill("direwolf4 \(name)", grown(b, seed: seed, window: CGRect(x: seed.x - 24, y: seed.y - 22, width: 48, height: 44), tolerance: 0.035, line: 1), b) {
                all.append(capsule(fit))
            }
        }
        do {
            let window = Window(CGRect(x: 206, y: 36, width: 62, height: 40), b)
            let rect = CGRect(x: 206, y: 36, width: 62, height: 40)
            let core = traced(b, seed: CGPoint(x: 240, y: 70), window: rect, isKey: opaque(b) { $0 < 0.80 })
            let near = core.map { dilate($0, b, window, radius: 1) }
            let fringe = core.flatMap { core in near.map { near in
                flood(b, window, seeds: Array(core)) { near.contains($1) && b.alpha[$1] >= 0.9 && b.luminance($1) < 0.825 }
            } }
            let closed = fringe.map { window.fillingHoles($0, b) }
            all.append(polygon("direwolf4 guide (emblem)", closed, b, epsilon: 0.6))
        }
        shapes["direwolf4"] = all
        if let directory = reviewDirectory { review(b, shapes: all, to: URL(fileURLWithPath: directory).appendingPathComponent("direwolf4-keys.png")) }
    }
}

// MARK: Xbox Series：黑色壳体。方向键是圆盘里一个十字形抬起面，圆键用四周暗缝定位。
if only == nil || only == "xbox" {
    print("== xbox-series.png")
    if let b = load("xbox-series.png") {
        var all = [[CGPoint]]()
        for (name, seed, rMin, rMax) in [("guide", CGPoint(x: 511, y: 118), 30.0, 60.0), ("dpad disc", CGPoint(x: 381.5, y: 370), 60.0, 85.0)] {
            if let fit = disc(b, "xbox \(name)", seed: seed, rMin: rMin, rMax: rMax) { all.append(circle(fit, name)) }
        }
        // View, Menu and Share sit in a dark gap; the face and its printed icon are both lighter than it.
        for (name, centre) in [("back (View)", CGPoint(x: 441, y: 214)), ("start (Menu)", CGPoint(x: 582, y: 214)), ("share", CGPoint(x: 510, y: 266))] {
            all.append(rays(b, "xbox \(name)", centre: centre, maxRadius: name == "share" ? 30 : 26, inside: { $0 > 0.20 }, epsilon: 0.8))
        }
        // The raised cross inside the disc reads as plateaus: sample rows through the upper petal
        // and the side petals, and columns through the side petals, and print each plateau.
        for y in [320, 373, 385, 420] {
            profile(b, "dpad row \(y) (x 300→466, per pixel, hex)", from: CGPoint(x: 300, y: Double(y)), to: CGPoint(x: 466, y: Double(y)))
        }
        for x in [340, 384, 425] {
            profile(b, "dpad column \(x) (y 292→450, per pixel, hex)", from: CGPoint(x: Double(x), y: 292), to: CGPoint(x: Double(x), y: 450))
        }
        // 靠握把的一段是斜线（从 (214,80) 斜向上到 (262,62)），之后趋平。
        let leftSeam = [(213.0, 80.5), (222.0, 78.5), (230.0, 73.5), (238.0, 69.5), (246.0, 66.0), (254.0, 63.5), (262.0, 62.0),
                        (270.5, 59.5), (293.5, 55.5), (334.0, 52.3)].map { CGPoint(x: $0.0, y: $0.1) }
        all.append(seam(b, "xbox trigger L seam", prior: leftSeam, x0: 213, x1: 333, epsilon: 1.0))
        let rightSeam = leftSeam.map { CGPoint(x: 1023 - $0.x, y: $0.y) }.sorted { $0.x < $1.x }
        all.append(seam(b, "xbox trigger R seam", prior: rightSeam, x0: 690, x1: 810, epsilon: 1.0))
        shapes["xbox-series"] = all
        if let directory = reviewDirectory { review(b, shapes: all, to: URL(fileURLWithPath: directory).appendingPathComponent("xbox-series-keys.png")) }
    }
}

// MARK: PS5 DualSense：白色壳体。四颗方向键、两个小键和 PS 键都带暗描边或暗缝。
if only == nil || only == "dualsense" {
    print("== dualsense.png")
    if let b = load("dualsense.png") {
        var all = [[CGPoint]]()
        // The four buttons are the same light grey as the shell inside a thin dark outline, so the
        // upper button is measured with rays and the other three are the same shape turned 90°.
        let upper = rays(b, "dualsense dpad up", centre: CGPoint(x: 234, y: 172), maxRadius: 44, inside: { $0 > 0.84 }, epsilon: 1.0)
        let centre = CGPoint(x: 234, y: 225)
        for (name, angle) in [("up", 0.0), ("right", .pi / 2), ("down", .pi), ("left", -(.pi / 2))] {
            all.append(upper.map { point in
                let dx = point.x - centre.x, dy = point.y - centre.y
                return CGPoint(x: centre.x + dx * cos(angle) - dy * sin(angle), y: centre.y + dx * sin(angle) + dy * cos(angle))
            })
        }
        for (name, seed) in [("back (Create)", CGPoint(x: 322, y: 110)), ("start (Options)", CGPoint(x: 866, y: 110))] {
            if let fit = pill("dualsense \(name)", grown(b, seed: seed, window: CGRect(x: seed.x - 18, y: seed.y - 34, width: 36, height: 68), tolerance: 0.035, line: 1), b) {
                all.append(capsule(fit))
            }
        }
        all.append(rays(b, "dualsense guide (PS button)", centre: CGPoint(x: 596, y: 458), maxRadius: 34, inside: { $0 > 0.15 }, epsilon: 0.8))
        all.append(polygon("dualsense guide (PS button)", traced(b, seed: CGPoint(x: 595, y: 458), window: CGRect(x: 560, y: 444, width: 70, height: 26),
                                                                 isKey: opaque(b) { $0 > 0.15 }), b, epsilon: 0.8))
        if let pad = grown(b, seed: CGPoint(x: 590, y: 150), window: CGRect(x: 356, y: 24, width: 470, height: 262), tolerance: 0.030, line: 1) {
            // The dark edge between the touchpad and the light bar beside it only starts at (368, 47), so
            // the flood steps over its top end into the light bar. Cut the region along that line.
            let edge = pad.filter { Double($0 % b.width) + 1.04 * (Double($0 / b.width) - 47) >= 368 }
            all.append(polygon("dualsense touchpad", edge, b, epsilon: 1.5))
        }
        all.append(polygon("dualsense trigger L", traced(b, seed: CGPoint(x: 235, y: 38), window: CGRect(x: 156, y: 12, width: 162, height: 62),
                                                          isKey: opaque(b) { $0 < 0.3 }), b, epsilon: 1.2))
        all.append(polygon("dualsense trigger R", traced(b, seed: CGPoint(x: 958, y: 38), window: CGRect(x: 874, y: 12, width: 162, height: 62),
                                                          isKey: opaque(b) { $0 < 0.3 }), b, epsilon: 1.2))
        shapes["dualsense"] = all
        if let directory = reviewDirectory { review(b, shapes: all, to: URL(fileURLWithPath: directory).appendingPathComponent("dualsense-keys.png")) }
    }
}

// MARK: PS4 DualShock 4：黑色壳体。四颗方向键略亮于四周的凹槽，小键带亮边。
if only == nil || only == "dualshock4" {
    print("== dualshock4.png")
    if let b = load("dualshock4.png") {
        var all = [[CGPoint]]()
        for (name, seed) in [("up", CGPoint(x: 181, y: 131)), ("down", CGPoint(x: 181, y: 232)),
                             ("left", CGPoint(x: 130, y: 181)), ("right", CGPoint(x: 233, y: 181))] {
            all.append(rays(b, "dualshock4 dpad \(name)", centre: seed, maxRadius: 40, inside: { $0 > 0.17 }, epsilon: 1.0))
        }
        for (name, seed) in [("back (Share)", CGPoint(x: 284, y: 84)), ("start (Options)", CGPoint(x: 681, y: 84))] {
            if let fit = pill("dualshock4 \(name)", grown(b, seed: seed, window: CGRect(x: seed.x - 17, y: seed.y - 28, width: 34, height: 56), tolerance: 0.035, line: 1), b) {
                all.append(capsule(fit))
            }
        }
        all.append(rays(b, "dualshock4 guide (PS button)", centre: CGPoint(x: 484, y: 322), maxRadius: 32, inside: { $0 > 0.30 }, epsilon: 0.8))
        all.append(rays(b, "dualshock4 touchpad", centre: CGPoint(x: 484, y: 136), maxRadius: 190, inside: { $0 > 0.055 }, epsilon: 1.5))
        shapes["dualshock4"] = all
        if let directory = reviewDirectory { review(b, shapes: all, to: URL(fileURLWithPath: directory).appendingPathComponent("dualshock4-keys.png")) }
    }
}

// MARK: 罗技 F310：蓝灰色壳体。方向键是黑色十字（中央有高光脊线），小键带暗缝，罗技键是亮面。
if only == nil || only == "f310" {
    print("== f310.png")
    if let b = load("f310.png") {
        var all = [[CGPoint]]()
        // The cross and the recess around it are both too dark to tell apart by luminance, so its
        // outline is read off the artwork by hand (hex map of rows 182–290) and kept as polygons.
        for (name, points) in [
            ("up", [(164.0, 191.0), (198.0, 191.0), (202.0, 195.0), (202.0, 225.0), (160.0, 225.0), (160.0, 195.0)]),
            ("down", [(172.0, 250.0), (172.0, 283.0), (176.0, 287.0), (197.0, 287.0), (201.0, 283.0), (201.0, 250.0)]),
            ("left", [(160.0, 225.0), (160.0, 250.0), (140.0, 250.0), (135.0, 247.0), (135.0, 228.0), (140.0, 225.0)]),
            ("right", [(202.0, 225.0), (228.0, 225.0), (232.0, 228.0), (232.0, 247.0), (228.0, 250.0), (202.0, 250.0)])] {
            all.append(points.map { CGPoint(x: $0.0, y: $0.1) })
            print("f310 dpad \(name): polygon with \(points.count) corners")
        }
        // The small keys sit in a seam; the Logitech key is a light face with a printed logo.
        for (name, centre, size) in [("back", CGPoint(x: 309.8, y: 190.5), CGSize(width: 42, height: 24)), ("start", CGPoint(x: 451.1, y: 190.5), CGSize(width: 42, height: 24)),
                                     ("mode", CGPoint(x: 320.9, y: 251.2), CGSize(width: 32, height: 14))] {
            all.append(roundRect(CGRect(x: centre.x - size.width / 2, y: centre.y - size.height / 2, width: size.width, height: size.height), radius: size.height / 2))
            print("\(name): rounded rectangle \(size.width)x\(size.height) at \(centre)")
        }
        all.append(rays(b, "f310 guide (Logitech button)", centre: CGPoint(x: 379, y: 218), maxRadius: 52, inside: { $0 > 0.62 }, epsilon: 1.0))
        for (name, mirror) in [("L", false), ("R", true)] {
            let piece = [(170.0, 77.0), (214.0, 81.0), (236.0, 90.0), (240.0, 95.0), (236.0, 99.0), (150.0, 99.0), (143.0, 96.0), (146.0, 90.0), (160.0, 82.0)]
                .map { CGPoint(x: mirror ? 755 - $0.0 : $0.0, y: $0.1) }
            all.append(piece)
            print("f310 trigger \(name) (top piece): polygon with \(piece.count) corners")
        }
        shapes["f310"] = all
        if let directory = reviewDirectory { review(b, shapes: all, to: URL(fileURLWithPath: directory).appendingPathComponent("f310-keys.png")) }
    }
}

if let directory = reviewDirectory { print("review images written to \(directory)") }
// Final literals, grouped, for pasting.
for (skin, list) in shapes.sorted(by: { $0.key < $1.key }) {
    print("=== \(skin)")
    for shape in list { print(literal(shape)) }
}
