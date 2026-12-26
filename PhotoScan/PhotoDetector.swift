import CoreImage
import CoreImage.CIFilterBuiltins
import Vision

/// A detected picture: its four corners in the source image's pixel space
/// (Core Image coordinates, origin at the bottom left).
struct DetectedQuad: Codable, Equatable {
    var topLeft: CGPoint
    var topRight: CGPoint
    var bottomRight: CGPoint
    var bottomLeft: CGPoint
    var confidence: Float

    var points: [CGPoint] { [topLeft, topRight, bottomRight, bottomLeft] }

    var area: CGFloat {
        // Shoelace formula.
        let p = points
        var s: CGFloat = 0
        for i in 0..<4 {
            let a = p[i], b = p[(i + 1) % 4]
            s += a.x * b.y - b.x * a.y
        }
        return abs(s) / 2
    }

    var center: CGPoint {
        CGPoint(x: points.map(\.x).reduce(0, +) / 4, y: points.map(\.y).reduce(0, +) / 4)
    }

    var boundingBox: CGRect {
        let xs = points.map(\.x), ys = points.map(\.y)
        return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
    }

    func contains(_ pt: CGPoint) -> Bool {
        // Convex polygon test: point is on the same side of every edge.
        let p = points
        var sign: CGFloat = 0
        for i in 0..<4 {
            let a = p[i], b = p[(i + 1) % 4]
            let cross = (b.x - a.x) * (pt.y - a.y) - (b.y - a.y) * (pt.x - a.x)
            if cross != 0 {
                if sign == 0 { sign = cross } else if (sign > 0) != (cross > 0) { return false }
            }
        }
        return true
    }

    /// Moves every corner toward the centre by `fraction` of the way,
    /// trimming a sliver of background or white border noise at the edge.
    func inset(by fraction: CGFloat) -> DetectedQuad {
        let c = center
        func f(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x + (c.x - p.x) * fraction, y: p.y + (c.y - p.y) * fraction) }
        return DetectedQuad(topLeft: f(topLeft), topRight: f(topRight), bottomRight: f(bottomRight),
                            bottomLeft: f(bottomLeft), confidence: confidence)
    }
}

enum PhotoDetector {
    /// Finds every rectangular print in a capture.
    static func detect(in image: CIImage) throws -> [DetectedQuad] {
        let extent = image.extent
        // Vision is fast and just as accurate on a reduced copy; coordinates are normalised.
        let small = ImageUtils.downscaled(image, maxSide: 1600)
        guard let cg = ImageUtils.cgImage(small) else { return [] }

        let request = VNDetectRectanglesRequest()
        request.maximumObservations = 0          // no limit
        request.minimumConfidence = 0.5
        request.minimumAspectRatio = 0.25
        request.maximumAspectRatio = 1.0
        request.minimumSize = 0.08                // relative to the shorter side
        request.quadratureTolerance = 25          // prints are rarely shot perfectly square-on

        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        try handler.perform([request])

        func toPixels(_ p: CGPoint) -> CGPoint {
            CGPoint(x: extent.minX + p.x * extent.width, y: extent.minY + p.y * extent.height)
        }

        var quads = (request.results ?? []).map {
            DetectedQuad(topLeft: toPixels($0.topLeft), topRight: toPixels($0.topRight),
                         bottomRight: toPixels($0.bottomRight), bottomLeft: toPixels($0.bottomLeft),
                         confidence: $0.confidence)
        }

        // Ignore anything that covers almost the whole frame when other pictures exist
        // (often the table edge or an album page), and any tiny specks.
        let frameArea = extent.width * extent.height
        quads = quads.filter { $0.area > frameArea * 0.01 }
        if quads.count > 1 {
            quads = quads.filter { $0.area < frameArea * 0.9 }
        }

        quads = removeNestedAndDuplicates(quads)

        if quads.isEmpty, let single = try documentFallback(cg: cg, extent: extent) {
            quads = [single]
        }

        // Snap edges to the prints, split boxes around several prints, add missed ones.
        quads = ForegroundRefiner.refine(quads, in: image)

        // Reading order: top-to-bottom rows, then left-to-right.
        let rowHeight = extent.height / 6
        quads.sort {
            let r0 = Int((extent.maxY - $0.center.y) / rowHeight)
            let r1 = Int((extent.maxY - $1.center.y) / rowHeight)
            return r0 == r1 ? $0.center.x < $1.center.x : r0 < r1
        }
        return quads.map { $0.inset(by: 0.003) }
    }

    /// Drops rectangles that sit inside a bigger one (a window or frame within
    /// a picture) and near-duplicates of the same picture.
    static func removeNestedAndDuplicates(_ quads: [DetectedQuad]) -> [DetectedQuad] {
        let sorted = quads.sorted { $0.area > $1.area }
        var kept: [DetectedQuad] = []
        for q in sorted {
            let insideBigger = kept.contains { big in big.contains(q.center) }
            if !insideBigger { kept.append(q) }
        }
        return kept
    }

    private static func documentFallback(cg: CGImage, extent: CGRect) throws -> DetectedQuad? {
        let request = VNDetectDocumentSegmentationRequest()
        try VNImageRequestHandler(cgImage: cg, options: [:]).perform([request])
        guard let r = request.results?.first, r.confidence > 0.5 else { return nil }
        func px(_ p: CGPoint) -> CGPoint {
            CGPoint(x: extent.minX + p.x * extent.width, y: extent.minY + p.y * extent.height)
        }
        return DetectedQuad(topLeft: px(r.topLeft), topRight: px(r.topRight),
                            bottomRight: px(r.bottomRight), bottomLeft: px(r.bottomLeft),
                            confidence: r.confidence)
    }

    /// Cuts one picture out of the capture and flattens its perspective.
    static func extract(_ quad: DetectedQuad, from image: CIImage) -> CIImage? {
        let f = CIFilter.perspectiveCorrection()
        f.inputImage = image
        f.topLeft = quad.topLeft
        f.topRight = quad.topRight
        f.bottomRight = quad.bottomRight
        f.bottomLeft = quad.bottomLeft
        f.crop = true
        guard let out = f.outputImage else { return nil }
        return out.transformed(by: CGAffineTransform(translationX: -out.extent.minX, y: -out.extent.minY))
    }
}
