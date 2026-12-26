import CoreImage
import CoreGraphics

/// Tightens detected pictures against the background surface.
///
/// Vision's rectangle detector tends to place edges slightly outside a print,
/// and when prints touch it can return one box around several of them. Both
/// leave table showing in the crop. This works on a small copy of the capture:
/// 1. Estimate the background colour from pixels outside the detected prints.
/// 2. Find solid blobs that differ from it. A blob that's clearly rectangular is a
///    print: it replaces a detection that covers several prints, and is added if
///    Vision missed it altogether.
/// 3. Pull each edge of each picture inward while the strip along it is mostly
///    background.
enum ForegroundRefiner {

    static func refine(_ quads: [DetectedQuad], in image: CIImage) -> [DetectedQuad] {
        let extent = image.extent
        guard let bmp = Bitmap(ImageUtils.downscaled(image, maxSide: 800)) else { return quads }
        let s = CGFloat(bmp.w) / extent.width
        func toSmall(_ p: CGPoint) -> CGPoint { CGPoint(x: (p.x - extent.minX) * s, y: (p.y - extent.minY) * s) }
        func toFull(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x / s + extent.minX, y: p.y / s + extent.minY) }
        func mapQuad(_ q: DetectedQuad, _ f: (CGPoint) -> CGPoint) -> DetectedQuad {
            DetectedQuad(topLeft: f(q.topLeft), topRight: f(q.topRight), bottomRight: f(q.bottomRight),
                         bottomLeft: f(q.bottomLeft), confidence: q.confidence)
        }

        var small = quads.map { mapQuad($0, toSmall) }
        guard let bg = backgroundModel(bmp, excluding: small) else { return quads }
        let fg = foregroundMask(bmp, bg: bg)

        // Blobs that are clearly single prints.
        let blobs = rectangularBlobs(fg, w: bmp.w, h: bmp.h)
        for blob in blobs {
            let containing = small.indices.filter { small[$0].contains(blob.center) }
            if containing.isEmpty {
                small.append(blob)                     // a print Vision missed
            }
        }
        // A detection holding the centres of two or more clean blobs is a box
        // around several prints: replace it with those blobs.
        small = small.flatMap { q -> [DetectedQuad] in
            let inside = blobs.filter { q.contains($0.center) && $0.area < q.area * 0.8 }
            return inside.count >= 2 ? inside : [q]
        }
        small = PhotoDetector.removeNestedAndDuplicates(small)

        let refined = small.map { tighten($0, fg: fg, w: bmp.w, h: bmp.h) }
        return refined.map { mapQuad($0, toFull) }
    }

    // MARK: Bitmap

    /// RGBA8 pixels in Core Image orientation: `y` counts up from the bottom row.
    struct Bitmap {
        let w: Int, h: Int
        let px: [UInt8]

        init?(_ image: CIImage) {
            let img = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
            w = Int(img.extent.width.rounded(.down))
            h = Int(img.extent.height.rounded(.down))
            guard w > 8, h > 8 else { return nil }
            var buf = [UInt8](repeating: 0, count: w * h * 4)
            ImageUtils.context.render(img, toBitmap: &buf, rowBytes: w * 4,
                                      bounds: CGRect(x: 0, y: 0, width: w, height: h),
                                      format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            px = buf
        }

        /// Pixel at (x, y) with y measured up from the bottom, as in Core Image.
        @inline(__always) func rgb(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let row = h - 1 - y                         // bitmaps are stored top row first
            let i = (row * w + x) * 4
            return (Int(px[i]), Int(px[i + 1]), Int(px[i + 2]))
        }
    }

    // MARK: Background

    struct Background { var r, g, b: Int; var threshold: Int }

    /// Median colour of pixels outside every detection (slightly enlarged),
    /// with a threshold from how much that background varies.
    static func backgroundModel(_ bmp: Bitmap, excluding quads: [DetectedQuad]) -> Background? {
        let grown = quads.map { q -> DetectedQuad in
            let c = q.center
            func f(_ p: CGPoint) -> CGPoint { CGPoint(x: c.x + (p.x - c.x) * 1.06, y: c.y + (p.y - c.y) * 1.06) }
            return DetectedQuad(topLeft: f(q.topLeft), topRight: f(q.topRight), bottomRight: f(q.bottomRight),
                                bottomLeft: f(q.bottomLeft), confidence: q.confidence)
        }
        var hr = [Int](repeating: 0, count: 256), hg = hr, hb = hr
        var samples: [(Int, Int, Int)] = []
        let step = 3
        for y in stride(from: 0, to: bmp.h, by: step) {
            for x in stride(from: 0, to: bmp.w, by: step) {
                let p = CGPoint(x: CGFloat(x), y: CGFloat(y))
                if grown.contains(where: { $0.contains(p) }) { continue }
                let c = bmp.rgb(x, y)
                hr[c.0] += 1; hg[c.1] += 1; hb[c.2] += 1
                samples.append(c)
            }
        }
        // Too little uncovered area to judge the background reliably.
        guard samples.count > (bmp.w / step) * (bmp.h / step) / 25 else { return nil }

        func median(_ hist: [Int]) -> Int {
            var acc = 0
            for (v, n) in hist.enumerated() { acc += n; if acc * 2 >= samples.count { return v } }
            return 0
        }
        var bg = Background(r: median(hr), g: median(hg), b: median(hb), threshold: 0)
        // 90th percentile of the background's own colour distance, with a floor.
        var d = samples.map { distance($0, bg) }
        d.sort()
        let p90 = d[min(d.count - 1, d.count * 9 / 10)]
        bg.threshold = max(28, p90 * 3 / 2)
        return bg
    }

    @inline(__always) static func distance(_ c: (Int, Int, Int), _ bg: Background) -> Int {
        max(abs(c.0 - bg.r), abs(c.1 - bg.g), abs(c.2 - bg.b))
    }

    /// true = differs from the background (part of a print).
    static func foregroundMask(_ bmp: Bitmap, bg: Background) -> [Bool] {
        var raw = [Bool](repeating: false, count: bmp.w * bmp.h)
        for y in 0..<bmp.h { for x in 0..<bmp.w { raw[y * bmp.w + x] = distance(bmp.rgb(x, y), bg) > bg.threshold } }
        // 3×3 majority vote removes speckle (table texture, sensor noise).
        var out = raw
        for y in 1..<(bmp.h - 1) {
            for x in 1..<(bmp.w - 1) {
                var n = 0
                for dy in -1...1 { for dx in -1...1 where raw[(y + dy) * bmp.w + x + dx] { n += 1 } }
                out[y * bmp.w + x] = n >= 5
            }
        }
        return out
    }

    // MARK: Blobs

    /// Connected foreground regions whose shape is close to a filled rectangle.
    static func rectangularBlobs(_ fg: [Bool], w: Int, h: Int) -> [DetectedQuad] {
        var label = [Int32](repeating: 0, count: w * h)
        var next: Int32 = 0
        var result: [DetectedQuad] = []
        let minArea = w * h / 100
        var stack: [Int] = []

        for start in 0..<(w * h) where fg[start] && label[start] == 0 {
            next += 1
            label[start] = next
            stack.append(start)
            var points: [CGPoint] = []
            var touchesFrame = false
            while let i = stack.popLast() {
                let x = i % w, y = i / w
                points.append(CGPoint(x: x, y: y))
                if x == 0 || y == 0 || x == w - 1 || y == h - 1 { touchesFrame = true }
                for (nx, ny) in [(x + 1, y), (x - 1, y), (x, y + 1), (x, y - 1)]
                where nx >= 0 && ny >= 0 && nx < w && ny < h {
                    let j = ny * w + nx
                    if fg[j] && label[j] == 0 { label[j] = next; stack.append(j) }
                }
            }
            // A blob cut off by the frame edge is a partial print; don't trust its shape.
            guard points.count >= minArea, !touchesFrame else { continue }
            guard let rect = minAreaRect(convexHull(points)) else { continue }
            let rectArea = rect.area
            let fill = CGFloat(points.count) / max(rectArea, 1)
            let b = rect.boundingBox
            let aspect = min(b.width, b.height) > 0 ? sideAspect(rect) : 0
            if fill > 0.9, aspect > 0.25 { result.append(rect) }
        }
        return result
    }

    private static func sideAspect(_ q: DetectedQuad) -> CGFloat {
        func len(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
        let a = len(q.topLeft, q.topRight), b = len(q.topRight, q.bottomRight)
        return min(a, b) / max(a, b, 1)
    }

    /// Andrew's monotone chain.
    static func convexHull(_ pts: [CGPoint]) -> [CGPoint] {
        let p = pts.sorted { $0.x == $1.x ? $0.y < $1.y : $0.x < $1.x }
        guard p.count > 2 else { return p }
        func cross(_ o: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
            (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
        }
        var lower: [CGPoint] = [], upper: [CGPoint] = []
        for pt in p {
            while lower.count >= 2 && cross(lower[lower.count - 2], lower[lower.count - 1], pt) <= 0 { lower.removeLast() }
            lower.append(pt)
        }
        for pt in p.reversed() {
            while upper.count >= 2 && cross(upper[upper.count - 2], upper[upper.count - 1], pt) <= 0 { upper.removeLast() }
            upper.append(pt)
        }
        return Array(lower.dropLast() + upper.dropLast())
    }

    /// Smallest rectangle enclosing a convex hull (one side lies on a hull edge).
    static func minAreaRect(_ hull: [CGPoint]) -> DetectedQuad? {
        guard hull.count >= 3 else { return nil }
        var best: (area: CGFloat, corners: [CGPoint])?
        for i in 0..<hull.count {
            let a = hull[i], b = hull[(i + 1) % hull.count]
            let len = hypot(b.x - a.x, b.y - a.y)
            guard len > 0 else { continue }
            let ux = (b.x - a.x) / len, uy = (b.y - a.y) / len   // along the edge
            let vx = -uy, vy = ux                                  // perpendicular
            var minU = CGFloat.infinity, maxU = -CGFloat.infinity, minV = CGFloat.infinity, maxV = -CGFloat.infinity
            for p in hull {
                let u = p.x * ux + p.y * uy, v = p.x * vx + p.y * vy
                minU = min(minU, u); maxU = max(maxU, u); minV = min(minV, v); maxV = max(maxV, v)
            }
            let area = (maxU - minU) * (maxV - minV)
            if best == nil || area < best!.area {
                func pt(_ u: CGFloat, _ v: CGFloat) -> CGPoint { CGPoint(x: u * ux + v * vx, y: u * uy + v * vy) }
                best = (area, [pt(minU, minV), pt(maxU, minV), pt(maxU, maxV), pt(minU, maxV)])
            }
        }
        guard let corners = best?.corners else { return nil }
        // Pixel centres sit half a pixel inside the true edge.
        return ordered(corners, grow: 0.5)
    }

    /// Orders corners top-left, top-right, bottom-right, bottom-left (y up),
    /// optionally pushing each outward by `grow` pixels.
    static func ordered(_ pts: [CGPoint], grow: CGFloat = 0) -> DetectedQuad {
        let c = CGPoint(x: pts.map(\.x).reduce(0, +) / 4, y: pts.map(\.y).reduce(0, +) / 4)
        // Clockwise when y points up = decreasing angle.
        var sorted = pts.sorted { atan2($0.y - c.y, $0.x - c.x) > atan2($1.y - c.y, $1.x - c.x) }
        // Start from the corner that is most "top-left": largest y − x.
        let start = sorted.indices.max { (sorted[$0].y - sorted[$0].x) < (sorted[$1].y - sorted[$1].x) }!
        sorted = Array(sorted[start...] + sorted[..<start])
        func g(_ p: CGPoint) -> CGPoint {
            let dx = p.x - c.x, dy = p.y - c.y, l = max(hypot(dx, dy), 1)
            return CGPoint(x: p.x + dx / l * grow, y: p.y + dy / l * grow)
        }
        return DetectedQuad(topLeft: g(sorted[0]), topRight: g(sorted[1]), bottomRight: g(sorted[2]),
                            bottomLeft: g(sorted[3]), confidence: 1)
    }

    // MARK: Edge tightening

    /// Moves each corner inward, edge by edge, past any strip of background.
    static func tighten(_ q: DetectedQuad, fg: [Bool], w: Int, h: Int) -> DetectedQuad {
        func isBackground(_ p: CGPoint) -> Bool? {
            let x = Int(p.x.rounded()), y = Int(p.y.rounded())
            guard x >= 0, y >= 0, x < w, y < h else { return nil }   // off the frame: no vote
            return !fg[y * w + x]
        }
        var c = q.points
        for _ in 0..<2 {
            let center = CGPoint(x: c.map(\.x).reduce(0, +) / 4, y: c.map(\.y).reduce(0, +) / 4)
            let shortSide = min(hypot(c[0].x - c[1].x, c[0].y - c[1].y), hypot(c[1].x - c[2].x, c[1].y - c[2].y))
            let maxShift = Int(shortSide * 0.12)
            var moved = c
            for i in 0..<4 {
                var shift = CGPoint.zero
                for j in [(i + 1) % 4, (i + 3) % 4] {                // the two edges meeting at corner i
                    let a = c[i], b = c[j]
                    let dx = b.x - a.x, dy = b.y - a.y
                    let len = hypot(dx, dy)
                    guard len > 4 else { continue }
                    var nx = -dy / len, ny = dx / len
                    if nx * (center.x - a.x) + ny * (center.y - a.y) < 0 { nx = -nx; ny = -ny }

                    // Look at the stretch of this edge nearest the corner.
                    func backgroundShare(at t: CGFloat) -> CGFloat {
                        var bgCount = 0, total = 0
                        for k in 0..<16 {
                            let u = 0.04 + 0.31 * CGFloat(k) / 15
                            let p = CGPoint(x: a.x + dx * u + nx * t, y: a.y + dy * u + ny * t)
                            if let isBG = isBackground(p) { total += 1; if isBG { bgCount += 1 } }
                        }
                        return total == 0 ? 0 : CGFloat(bgCount) / CGFloat(total)
                    }
                    var t = 0
                    while t < maxShift && backgroundShare(at: CGFloat(t)) > 0.4 { t += 1 }
                    if t > 0 { t += 1 }                                  // clear the soft edge too
                    shift.x += nx * CGFloat(t)
                    shift.y += ny * CGFloat(t)
                }
                moved[i] = CGPoint(x: c[i].x + shift.x, y: c[i].y + shift.y)
            }
            c = moved
        }
        return DetectedQuad(topLeft: c[0], topRight: c[1], bottomRight: c[2], bottomLeft: c[3], confidence: q.confidence)
    }
}
