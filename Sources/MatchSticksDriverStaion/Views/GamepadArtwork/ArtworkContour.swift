import AppKit

enum ArtworkContour {
    private struct Point: Hashable {
        let x: Int, y: Int
    }
    private struct Edge: Hashable {
        let from: Point, to: Point
    }

    static func paths(image: CGImage) -> [NSBezierPath] {
        let width = image.width, height = image.height
        guard let context = bitmapContext(image), width > 0, height > 0 else { return [] }
        let pixels = context.data!.bindMemory(to: UInt8.self, capacity: width * height * 4)
        func opaque(_ x: Int, _ y: Int) -> Bool {
            guard x >= 0, y >= 0, x < width, y < height else { return false }
            return pixels[(y * width + x) * 4 + 3] >= 128
        }
        var edges = [Point: [Point]]()
        func add(_ from: Point, _ to: Point) { edges[from, default: []].append(to) }
        for y in 0..<height {
            for x in 0..<width where opaque(x, y) {
                if !opaque(x, y - 1) { add(Point(x: x, y: y), Point(x: x + 1, y: y)) }
                if !opaque(x + 1, y) { add(Point(x: x + 1, y: y), Point(x: x + 1, y: y + 1)) }
                if !opaque(x, y + 1) { add(Point(x: x + 1, y: y + 1), Point(x: x, y: y + 1)) }
                if !opaque(x - 1, y) { add(Point(x: x, y: y + 1), Point(x: x, y: y)) }
            }
        }
        let starts = edges.keys.sorted { ($0.y, $0.x) < ($1.y, $1.x) }
        var used = Set<Edge>()
        var result = [(path: NSBezierPath, area: Double)]()
        for start in starts {
            var current = start
            var points = [start]
            for _ in 0..<(width * height * 4) {
                guard let next = edges[current]?.first(where: { !used.contains(Edge(from: current, to: $0)) }) else { break }
                used.insert(Edge(from: current, to: next))
                points.append(next)
                if next == start { break }
                current = next
            }
            guard points.count > 4, points.last == start else { continue }
            let path = NSBezierPath()
            path.windingRule = .nonZero
            var previous = points[0]
            path.move(to: CGPoint(x: previous.x, y: previous.y))
            for index in 1..<(points.count - 1) {
                let point = points[index], next = points[index + 1]
                let first = (point.x - previous.x, point.y - previous.y)
                let second = (next.x - point.x, next.y - point.y)
                if first.0 == second.0 && first.1 == second.1 { continue }
                path.line(to: CGPoint(x: point.x, y: point.y))
                previous = point
            }
            path.close()
            if path.elementCount > 3 {
                let area = points.enumerated().reduce(0.0) { partial, item in
                    let next = points[(item.offset + 1) % points.count]
                    return partial + Double(item.element.x * next.y - next.x * item.element.y)
                } / 2
                result.append((path, area))
            }
        }
        guard let outer = result.max(by: { abs($0.area) < abs($1.area) }) else { return [] }
        return result.map { path, area in
            area * outer.area > 0 && path !== outer.path ? path.reversed : path
        }
    }

    static func cleanedBase(image: CGImage, handle: CGImage, pivot: CGPoint) -> CGImage? {
        let width = image.width, height = image.height
        guard let context = bitmapContext(image), let handleContext = bitmapContext(handle),
              handle.width == width, handle.height == height,
              let pixels = context.data, let handlePixels = handleContext.data else { return nil }
        let count = width * height * 4
        let bytes = UnsafeMutableBufferPointer(start: pixels.bindMemory(to: UInt8.self, capacity: count), count: count)
        let grip = handlePixels.bindMemory(to: UInt8.self, capacity: count)
        guard FlightStickHousing.restore(bytes, width: width, height: height, pivotX: pivot.x,
                                         gripAlpha: { x, y in grip[(y * width + x) * 4 + 3] }) else { return nil }
        FlightStickHousing.removeEdgeMatte(bytes, width: width, height: height)
        return context.makeImage()
    }

    private static func bitmapContext(_ image: CGImage) -> CGContext? {
        let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context
    }
}
