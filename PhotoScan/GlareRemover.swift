import CoreImage
import CoreImage.CIFilterBuiltins
import Vision
import simd

/// Removes glare (specular reflections off glossy prints).
///
/// Two techniques, combined when possible:
/// 1. **Multiple shots.** Glare moves when the phone moves, but the picture doesn't.
///    Extra shots taken from a slightly different angle are aligned onto the first
///    one, and inside the glare areas the darkest aligned value wins, since glare
///    only ever adds light.
/// 2. **Single shot.** Whatever glare is left is filled from the surrounding
///    colours (normalised convolution at several scales), keeping any fine detail
///    that survived under partial glare.
enum GlareRemover {

    // MARK: Glare mask

    struct Mask {
        var hard: CIImage      // dilated binary mask, 1 = glare
        var soft: CIImage      // feathered version for blending
        var fraction: Double   // share of the picture covered by glare
    }

    /// Glare shows up as near-white, colourless pixels: all three channels high.
    /// The bright core is found first, then grown outward (hysteresis) into the
    /// partly washed-out halo around it, which a single threshold misses.
    static func glareMask(_ image: CIImage, threshold: Float = 0.94, halo: Float = 0.4) -> Mask {
        let extent = image.extent
        let maxDim = max(extent.width, extent.height)

        let minComp = CIFilter.minimumComponent()
        minComp.inputImage = image
        let level = minComp.outputImage!.cropped(to: extent)
        let core = thresholded(level, threshold)
        let haloCandidates = thresholded(level, halo)

        // Grow the core into connected halo pixels, at most ~4 % of the picture.
        var grown = core
        for _ in 0..<10 {
            grown = multiply(dilated(grown, radius: maxDim * 0.004), haloCandidates)
        }
        let hard = dilated(grown, radius: max(3, maxDim * 0.012))

        let soft = hard.clampedToExtent()
            .applyingGaussianBlur(sigma: Double(max(2, maxDim * 0.005)))
            .cropped(to: extent)

        return Mask(hard: hard, soft: soft, fraction: averageLuminance(core))
    }

    private static func thresholded(_ image: CIImage, _ t: Float) -> CIImage {
        let f = CIFilter.colorThreshold()
        f.inputImage = image
        f.threshold = t
        return f.outputImage!.cropped(to: image.extent)
    }

    private static func dilated(_ image: CIImage, radius: CGFloat) -> CIImage {
        let f = CIFilter.morphologyMaximum()
        f.inputImage = image
        f.radius = Float(radius)
        return f.outputImage!.cropped(to: image.extent)
    }

    static func averageLuminance(_ image: CIImage) -> Double {
        let avg = CIFilter.areaAverage()
        avg.inputImage = image
        avg.extent = image.extent
        guard let out = avg.outputImage else { return 0 }
        var px = [Float](repeating: 0, count: 4)
        ImageUtils.context.render(out, toBitmap: &px, rowBytes: 16,
                                  bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                                  format: .RGBAf, colorSpace: nil)
        return Double(px[0])
    }

    // MARK: Single-image repair

    /// Returns nil when there is no glare worth fixing. Large bright areas
    /// (snow, sky, a white wall) are left alone rather than smeared.
    static func removeGlare(from image: CIImage) -> (image: CIImage, fraction: Double)? {
        let mask = glareMask(image)
        guard mask.fraction > 0.0008, mask.fraction < 0.30 else { return nil }
        return (inpaint(image, mask: mask), mask.fraction)
    }

    static func inpaint(_ image: CIImage, mask: Mask) -> CIImage {
        let extent = image.extent
        let maxDim = max(extent.width, extent.height)

        let invert = CIFilter.colorInvert()
        invert.inputImage = mask.hard
        let valid = invert.outputImage!.cropped(to: extent)          // 1 where usable

        let premultiplied = multiply(image, valid)

        // Normalised convolution: blur(image·valid) / blur(valid). Work from the
        // coarsest scale (always fills) to the finest (most faithful), letting each
        // finer scale win wherever it had enough valid pixels nearby.
        var fill: CIImage?
        for fraction in [0.08, 0.03, 0.012] {
            let sigma = Double(maxDim * fraction)
            let num = premultiplied.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: extent)
            let den = valid.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: extent)
            let div = CIFilter.divideBlendMode()
            div.inputImage = den        // divisor
            div.backgroundImage = num   // dividend
            let scaleFill = div.outputImage!.cropped(to: extent)

            if let coarser = fill {
                // Trust this scale where at least ~35 % of its neighbourhood was valid.
                let t = CIFilter.colorThreshold()
                t.inputImage = den
                t.threshold = 0.35
                let trust = t.outputImage!.clampedToExtent()
                    .applyingGaussianBlur(sigma: sigma * 0.3).cropped(to: extent)
                fill = blend(scaleFill, over: coarser, mask: trust)
            } else {
                fill = scaleFill
            }
        }

        // Keep the original's fine detail (high-pass) on top of the filled colour:
        // repaired = fill + (image − blur(image)).
        let detailSigma = Double(max(1.5, maxDim * 0.002))
        let lowPass = image.clampedToExtent().applyingGaussianBlur(sigma: detailSigma).cropped(to: extent)
        let highPass = add(image, scale(lowPass, by: -1, keepAlpha: false))
        let repaired = add(fill!, scale(highPass, by: 1, keepAlpha: false))
        let clamp = CIFilter.colorClamp()
        clamp.inputImage = repaired
        clamp.minComponents = CIVector(x: 0, y: 0, z: 0, w: 1)
        clamp.maxComponents = CIVector(x: 1, y: 1, z: 1, w: 1)

        return blend(clamp.outputImage!, over: image, mask: mask.soft).cropped(to: extent)
    }

    // MARK: Multi-shot fusion

    /// Aligns `secondary` onto `primary` (both whole captures of the same flat
    /// table). Returns nil when the shots can't be matched reliably.
    static func align(_ secondary: CIImage, onto primary: CIImage) -> CIImage? {
        let regSide: CGFloat = 1200
        let pSmall = ImageUtils.downscaled(primary, maxSide: regSide)
        let sSmall = ImageUtils.downscaled(secondary, maxSide: regSide)
        guard let pCG = ImageUtils.cgImage(pSmall), let sCG = ImageUtils.cgImage(sSmall) else { return nil }

        let request = VNHomographicImageRegistrationRequest(targetedCGImage: sCG, options: [:])
        try? VNImageRequestHandler(cgImage: pCG, options: [:]).perform([request])
        guard let obs = request.results?.first as? VNImageHomographicAlignmentObservation else { return nil }
        let h = obs.warpTransform

        let pScale = pSmall.extent.width / primary.extent.width
        let sw = sSmall.extent.width, sh = sSmall.extent.height, ph = pSmall.extent.height

        // Vision's matrix convention (direction and y-axis) isn't spelled out, so
        // try each interpretation and keep whichever lines the shots up best.
        var candidates: [CIImage] = []
        for matrix in [h, h.inverse] {
            for flipY in [false, true] {
                func map(_ p: CGPoint) -> CGPoint {
                    let y = flipY ? sh - p.y : p.y
                    let v = matrix * SIMD3<Float>(Float(p.x), Float(y), 1)
                    let mx = CGFloat(v.x / v.z), myRaw = CGFloat(v.y / v.z)
                    let my = flipY ? ph - myRaw : myRaw
                    return CGPoint(x: mx / pScale, y: my / pScale)
                }
                let f = CIFilter.perspectiveTransform()
                f.inputImage = secondary
                // Corners of the secondary (small-image coordinates, y up) → primary full-res.
                f.topLeft = map(CGPoint(x: 0, y: sh))
                f.topRight = map(CGPoint(x: sw, y: sh))
                f.bottomRight = map(CGPoint(x: sw, y: 0))
                f.bottomLeft = map(CGPoint(x: 0, y: 0))
                if let out = f.outputImage { candidates.append(out.cropped(to: primary.extent)) }
            }
        }

        let baseline = difference(primary, secondary.cropped(to: primary.extent))
        let scored = candidates.map { ($0, difference(primary, $0)) }
        guard let best = scored.min(by: { $0.1 < $1.1 }), best.1 < baseline * 0.9 || best.1 < 0.04 else {
            return nil
        }
        return best.0
    }

    /// Fuses aligned crops of the same print: inside the primary's glare, take the
    /// darkest value across shots. Remaining glare is then inpainted.
    static func fuse(primary: CIImage, aligned others: [CIImage]) -> (image: CIImage, fraction: Double)? {
        let extent = primary.extent
        let maxDim = max(extent.width, extent.height)
        let mask = glareMask(primary)
        guard mask.fraction > 0.0008 else { return nil }

        var darkest = primary
        for other in others {
            // Use a shot only where it actually covers the picture.
            let covered = other.cropped(to: extent).composited(over: primary)
            let d = CIFilter.darkenBlendMode()
            d.inputImage = covered
            d.backgroundImage = darkest
            darkest = d.outputImage!.cropped(to: extent)
        }

        // Glare only adds light, so wherever the main shot is clearly brighter than
        // another angle (and fairly bright to begin with) it is glare there.
        let diff = CIFilter.differenceBlendMode()
        diff.inputImage = darkest
        diff.backgroundImage = primary
        let brighter = CIFilter.maximumComponent()
        brighter.inputImage = diff.outputImage!.cropped(to: extent)
        let smoothedDiff = brighter.outputImage!.clampedToExtent()
            .applyingGaussianBlur(sigma: Double(max(1, maxDim * 0.002))).cropped(to: extent)
        let diffMask = thresholded(smoothedDiff, 0.05)
        let minComp = CIFilter.minimumComponent()
        minComp.inputImage = primary
        let brightEnough = thresholded(minComp.outputImage!.cropped(to: extent), 0.12)
        let union = CIFilter.maximumCompositing()
        union.inputImage = multiply(diffMask, brightEnough)
        union.backgroundImage = mask.hard
        let fuseMask = dilated(union.outputImage!.cropped(to: extent), radius: max(2, maxDim * 0.006))
            .clampedToExtent().applyingGaussianBlur(sigma: Double(max(2, maxDim * 0.004))).cropped(to: extent)

        let fused = blend(darkest, over: primary, mask: fuseMask).cropped(to: extent)

        // Anything glared in every shot gets filled in from its surroundings.
        if let rest = removeGlare(from: fused) {
            return (rest.image, mask.fraction)
        }
        return (fused, mask.fraction)
    }

    // MARK: Helpers

    private static func difference(_ a: CIImage, _ b: CIImage) -> Double {
        let small = 256.0 / max(a.extent.width, a.extent.height)
        let t = CGAffineTransform(scaleX: small, y: small)
        let d = CIFilter.differenceBlendMode()
        d.inputImage = b.transformed(by: t)
        d.backgroundImage = a.transformed(by: t)
        return averageLuminance(d.outputImage!.cropped(to: a.extent.applying(t)))
    }

    private static func multiply(_ a: CIImage, _ b: CIImage) -> CIImage {
        let m = CIFilter.multiplyCompositing()
        m.inputImage = a
        m.backgroundImage = b
        return m.outputImage!.cropped(to: a.extent)
    }

    private static func add(_ a: CIImage, _ b: CIImage) -> CIImage {
        let m = CIFilter.additionCompositing()
        m.inputImage = b
        m.backgroundImage = a
        return m.outputImage!.cropped(to: a.extent)
    }

    /// Multiplies RGB by `k`; alpha becomes 0 (so additions don't change alpha) unless kept.
    private static func scale(_ image: CIImage, by k: CGFloat, keepAlpha: Bool) -> CIImage {
        let m = CIFilter.colorMatrix()
        m.inputImage = image
        m.rVector = CIVector(x: k, y: 0, z: 0, w: 0)
        m.gVector = CIVector(x: 0, y: k, z: 0, w: 0)
        m.bVector = CIVector(x: 0, y: 0, z: k, w: 0)
        m.aVector = CIVector(x: 0, y: 0, z: 0, w: keepAlpha ? 1 : 0)
        m.biasVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        return m.outputImage!
    }

    private static func blend(_ top: CIImage, over bottom: CIImage, mask: CIImage) -> CIImage {
        let b = CIFilter.blendWithMask()
        b.inputImage = top
        b.backgroundImage = bottom
        b.maskImage = mask
        return b.outputImage!
    }
}
