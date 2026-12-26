import CoreImage
import Vision

/// Works out which way is up for a cropped print, on device.
///
/// Each of the four quarter-turn rotations is scored: upright faces count most,
/// then readable text (date stamps, signs, captions). A picture with neither
/// stays as captured; Claude (when configured) gets a second look later.
enum OrientationDetector {
    struct Result {
        var quarterTurnsClockwise: Int
        var confidence: Double   // 0...1, how clearly one rotation won
    }

    static func detect(_ image: CIImage) -> Result {
        let small = ImageUtils.downscaled(image, maxSide: 1024)
        var scores = [Double](repeating: 0, count: 4)
        for turns in 0..<4 {
            guard let cg = ImageUtils.cgImage(ImageUtils.rotated(small, quarterTurnsClockwise: turns)) else { continue }
            scores[turns] = faceScore(cg) * 3 + textScore(cg)
        }
        let best = scores.indices.max { scores[$0] < scores[$1] } ?? 0
        let total = scores.reduce(0, +)
        guard total > 0.05 else { return Result(quarterTurnsClockwise: 0, confidence: 0) }
        let runnerUp = scores.enumerated().filter { $0.offset != best }.map(\.element).max() ?? 0
        let margin = (scores[best] - runnerUp) / max(scores[best], 0.0001)
        return Result(quarterTurnsClockwise: best, confidence: margin)
    }

    /// Sum of confidences of faces that look upright (small roll angle).
    private static func faceScore(_ cg: CGImage) -> Double {
        let req = VNDetectFaceRectanglesRequest()
        try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
        return (req.results ?? []).reduce(0) { acc, face in
            let roll = abs(face.roll?.doubleValue ?? 0)
            let upright = roll < .pi / 6
            // Larger faces are more trustworthy than tiny background ones.
            let sizeWeight = min(1, Double(face.boundingBox.width) * 6)
            return acc + (upright ? Double(face.confidence) * (0.5 + 0.5 * sizeWeight) : 0)
        }
    }

    /// Recognised text weighted by confidence and length. Upside-down or
    /// sideways text is either not found or found with very low confidence.
    private static func textScore(_ cg: CGImage) -> Double {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .fast
        req.usesLanguageCorrection = true
        try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
        return (req.results ?? []).reduce(0) { acc, obs in
            guard let top = obs.topCandidates(1).first else { return acc }
            let letters = top.string.filter { $0.isLetter || $0.isNumber }.count
            guard letters >= 3 else { return acc }
            return acc + Double(top.confidence) * min(Double(letters), 20) / 20
        }
    }
}
