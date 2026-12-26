import UIKit
import CoreImage
import CoreImage.CIFilterBuiltins

enum ImageUtils {
    static let context = CIContext(options: [.cacheIntermediates: false])

    /// CIImage with the UIImage's EXIF orientation baked in.
    static func ciImage(from image: UIImage) -> CIImage? {
        if let ci = image.ciImage { return ci }
        guard let cg = image.cgImage else { return nil }
        return CIImage(cgImage: cg).oriented(CGImagePropertyOrientation(image.imageOrientation))
    }

    static func uiImage(from ci: CIImage) -> UIImage? {
        let extent = ci.extent.integral
        guard let cg = context.createCGImage(ci, from: extent, format: .RGBA8,
                                             colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { return nil }
        return UIImage(cgImage: cg)
    }

    /// Scales so the longest side is at most `maxSide`. Never upscales.
    static func downscaled(_ ci: CIImage, maxSide: CGFloat) -> CIImage {
        let longest = max(ci.extent.width, ci.extent.height)
        guard longest > maxSide else { return ci }
        let s = maxSide / longest
        let f = CIFilter.lanczosScaleTransform()
        f.inputImage = ci
        f.scale = Float(s)
        f.aspectRatio = 1
        return f.outputImage ?? ci
    }

    /// Rotates by quarter turns clockwise and moves the result back to the origin.
    static func rotated(_ ci: CIImage, quarterTurnsClockwise turns: Int) -> CIImage {
        let t = ((turns % 4) + 4) % 4
        guard t != 0 else { return ci }
        let orientation: CGImagePropertyOrientation = [.up, .right, .down, .left][t]
        let out = ci.oriented(orientation)
        return out.transformed(by: CGAffineTransform(translationX: -out.extent.minX, y: -out.extent.minY))
    }

    static func rotated(_ image: UIImage, quarterTurnsClockwise turns: Int) -> UIImage {
        guard let ci = ciImage(from: image) else { return image }
        return uiImage(from: rotated(ci, quarterTurnsClockwise: turns)) ?? image
    }

    static func cgImage(_ ci: CIImage) -> CGImage? {
        context.createCGImage(ci, from: ci.extent.integral)
    }

    static func jpegData(_ image: UIImage, maxSide: CGFloat, quality: CGFloat) -> Data? {
        guard let ci = ciImage(from: image) else { return nil }
        let small = downscaled(ci, maxSide: maxSide)
        return uiImage(from: small)?.jpegData(compressionQuality: quality)
    }
}

extension CGImagePropertyOrientation {
    init(_ o: UIImage.Orientation) {
        switch o {
        case .up: self = .up
        case .down: self = .down
        case .left: self = .left
        case .right: self = .right
        case .upMirrored: self = .upMirrored
        case .downMirrored: self = .downMirrored
        case .leftMirrored: self = .leftMirrored
        case .rightMirrored: self = .rightMirrored
        @unknown default: self = .up
        }
    }
}
