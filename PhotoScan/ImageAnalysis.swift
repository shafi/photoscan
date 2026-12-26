import UIKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Vision

// MARK: - Colour restoration

/// Undoes fading and colour casts typical of old prints.
///
/// Each channel is stretched so its darkest 0.5 % becomes black and its
/// brightest 0.5 % white. Faded prints have compressed channels, and a cast
/// (the typical orange or magenta of ageing dyes) shows as channels offset from
/// each other, so stretching them separately fixes both. A touch of vibrance
/// restores the colour the fading took away.
enum ColorRestorer {
    static func restore(_ image: UIImage) -> UIImage? {
        guard let ci = ImageUtils.ciImage(from: image) else { return nil }
        let small = ImageUtils.downscaled(ci, maxSide: 512)

        let hist = CIFilter.areaHistogram()
        hist.inputImage = small
        hist.extent = small.extent
        hist.count = 256
        hist.scale = 1
        guard let histImage = hist.outputImage else { return nil }
        var bins = [Float](repeating: 0, count: 256 * 4)
        ImageUtils.context.render(histImage, toBitmap: &bins, rowBytes: 256 * 16,
                                  bounds: CGRect(x: 0, y: 0, width: 256, height: 1),
                                  format: .RGBAf, colorSpace: nil)

        func range(_ channel: Int) -> (lo: CGFloat, hi: CGFloat) {
            let counts = (0..<256).map { bins[$0 * 4 + channel] }
            let total = counts.reduce(0, +)
            guard total > 0 else { return (0, 1) }
            var acc: Float = 0, lo = 0, hi = 255
            for (i, c) in counts.enumerated() { acc += c; if acc >= total * 0.005 { lo = i; break } }
            acc = 0
            for (i, c) in counts.enumerated().reversed() { acc += c; if acc >= total * 0.005 { hi = i; break } }
            if hi - lo < 12 { return (0, 1) }       // flat channel: leave it alone
            return (CGFloat(lo) / 255, CGFloat(hi) / 255)
        }

        let r = range(0), g = range(1), b = range(2)
        func vec(_ r: (lo: CGFloat, hi: CGFloat), _ at: Int) -> (CIVector, CGFloat) {
            let s = 1 / (r.hi - r.lo)
            var v = [CGFloat](repeating: 0, count: 4)
            v[at] = s
            return (CIVector(x: v[0], y: v[1], z: v[2], w: v[3]), -r.lo * s)
        }
        let (rv, rb) = vec(r, 0), (gv, gb) = vec(g, 1), (bv, bb) = vec(b, 2)

        let m = CIFilter.colorMatrix()
        m.inputImage = ci
        m.rVector = rv
        m.gVector = gv
        m.bVector = bv
        m.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        m.biasVector = CIVector(x: rb, y: gb, z: bb, w: 0)

        let clamp = CIFilter.colorClamp()
        clamp.inputImage = m.outputImage
        let vib = CIFilter.vibrance()
        vib.inputImage = clamp.outputImage
        vib.amount = 0.2
        guard let out = vib.outputImage?.cropped(to: ci.extent) else { return nil }
        return ImageUtils.uiImage(from: out)
    }
}

// MARK: - Fingerprints

enum Fingerprint {
    /// Vision feature print, archived so it can be stored.
    static func make(_ cg: CGImage) -> Data? {
        let req = VNGenerateImageFeaturePrintRequest()
        try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
        guard let obs = req.results?.first else { return nil }
        return try? NSKeyedArchiver.archivedData(withRootObject: obs, requiringSecureCoding: true)
    }

    static func make(_ image: UIImage, maxSide: CGFloat = 512) -> Data? {
        guard let ci = ImageUtils.ciImage(from: image),
              let cg = ImageUtils.cgImage(ImageUtils.downscaled(ci, maxSide: maxSide)) else { return nil }
        return make(cg)
    }

    static func observation(_ data: Data) -> VNFeaturePrintObservation? {
        try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: data)
    }

    static func distance(_ a: VNFeaturePrintObservation, _ b: VNFeaturePrintObservation) -> Float? {
        var d: Float = 0
        do { try a.computeDistance(&d, to: b) } catch { return nil }
        return d
    }

    /// Prints of all four rotations, so a picture saved upright still matches a
    /// re-scan that hasn't been turned yet.
    static func rotations(_ image: UIImage) -> [VNFeaturePrintObservation] {
        guard let ci = ImageUtils.ciImage(from: image) else { return [] }
        let small = ImageUtils.downscaled(ci, maxSide: 512)
        return (0..<4).compactMap { t in
            ImageUtils.cgImage(ImageUtils.rotated(small, quarterTurnsClockwise: t))
                .flatMap(make).flatMap(observation)
        }
    }
}

// MARK: - Faces

enum FaceFinder {
    /// Faces large enough to be worth naming, each with a feature print of the
    /// face area for matching against named people.
    static func faces(in image: UIImage) -> [Face] {
        guard let ci = ImageUtils.ciImage(from: image) else { return [] }
        let small = ImageUtils.downscaled(ci, maxSide: 1600)
        guard let cg = ImageUtils.cgImage(small) else { return [] }
        let req = VNDetectFaceRectanglesRequest()
        try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
        let w = small.extent.width, h = small.extent.height
        return (req.results ?? [])
            .filter { $0.confidence > 0.6 && $0.boundingBox.width * w > 40 }
            .map { obs in
                // A slightly larger square around the face gives a steadier print.
                let b = obs.boundingBox
                let side = max(b.width * w, b.height * h) * 1.4
                let cx = b.midX * w, cy = b.midY * h
                let crop = CGRect(x: cx - side / 2, y: cy - side / 2, width: side, height: side)
                    .intersection(small.extent)
                let print = ImageUtils.cgImage(small.cropped(to: crop)).flatMap(Fingerprint.make)
                return Face(rect: b, printData: print)
            }
    }

    /// A square crop of the face for display.
    static func thumbnail(_ face: Face, in image: UIImage) -> UIImage? {
        guard let ci = ImageUtils.ciImage(from: image) else { return nil }
        let e = ci.extent
        let r = face.rect
        let side = max(r.width * e.width, r.height * e.height) * 1.5
        let crop = CGRect(x: r.midX * e.width - side / 2, y: r.midY * e.height - side / 2,
                          width: side, height: side).intersection(e)
        return ImageUtils.uiImage(from: ImageUtils.downscaled(ci.cropped(to: crop), maxSide: 160))
    }
}
