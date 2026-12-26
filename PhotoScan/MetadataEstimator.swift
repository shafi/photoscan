import UIKit
import Vision
import CoreLocation

/// Estimates when and where a picture was taken from what it shows.
///
/// With a Claude API key: Claude studies each picture (and its back, when
/// scanned): date imprints, handwriting, film and print style, fashion, cars,
/// landmarks, signage... and double-checks which way is up. A second, batch
/// pass looks at the whole pile together, since prints from one stack often
/// share an event, a roll of film or a date stamp.
/// Without a key: on-device text recognition looks for a printed or written date.
enum MetadataEstimator {

    struct Estimate {
        var metadata: PhotoMetadata
        var extraQuarterTurns: Int   // further clockwise rotation needed to be upright
        var isPhotograph: Bool
        var usage: ClaudeClient.Usage?
    }

    static func estimate(front: UIImage, back: UIImage?, settings: AppSettings) async -> (Estimate, String?) {
        let frontText = recognizeText(front)
        let backText = back.map(recognizeText) ?? ""
        var fallback = Estimate(metadata: onDeviceMetadata(ocrText: [backText, frontText].joined(separator: " | ")),
                                extraQuarterTurns: 0, isPhotograph: true, usage: nil)
        if !backText.isEmpty { fallback.metadata.backText = backText }

        guard let key = settings.apiKey, !key.isEmpty else { return (fallback, nil) }
        do {
            var est = try await askClaude(front: front, back: back, frontText: frontText, backText: backText,
                                          client: ClaudeClient(apiKey: key, model: settings.model))
            if est.metadata.coordinate == nil, let place = est.metadata.placeName {
                est.metadata.coordinate = await geocode(place)
            }
            return (est, nil)
        } catch {
            return (fallback, error.localizedDescription)
        }
    }

    // MARK: Claude, one picture

    private static let system = """
    You are an expert archivist who dates and locates old printed photographs from \
    their visual content. You are given a scan of one physical print, sometimes with \
    a scan of its back. Be accurate and calibrated: a careful best estimate with honest \
    precision beats a confident guess. Never invent a specific place or day you have \
    no evidence for.
    """

    private static func prompt(hasBack: Bool, frontText: String, backText: String) -> String {
        """
        Analyse this scanned print\(hasBack ? " and the scan of its back" : "") and fill in every field.

        Orientation: give how many degrees the FRONT image must be rotated CLOCKWISE so \
        that it is upright as the photographer intended (0 if it already is). Use \
        people, sky, horizon, buildings, text and gravity cues.

        \(hasBack ? """
        The back: transcribe any handwriting, stamps or printed text into back_text \
        exactly as written (keep spelling and abbreviations). Notes like "Grandma's, \
        summer '72" or a photo-lab date stamp are often the best evidence of all; use \
        them for the date and location. Ignore manufacturer watermark patterns \
        (e.g. repeating "Kodak paper") unless they help date the paper.

        """ : "")Date — look for, in roughly this order of reliability:
        - writing or stamps on the back or margins, and camera date imprints (often \
          orange/red seven-segment digits in a corner, e.g. '98 6 14 or 6 14 '98);
        - photo-lab and paper characteristics: border style (deckled white borders \
          suggest ~1940s–60s, square prints ~1960s–70s, rounded corners, instant-film \
          frames), colour cast and fading typical of the era, aspect ratio;
        - clothing, hairstyles, eyewear, cars and their plates, electronics, \
          packaging, signage, architecture and other datable objects;
        - the apparent ages of people if that combines with other cues.
        best_guess must be YYYY-MM-DD; when only the year or decade is known, pick the \
        middle of the likely range and set precision accordingly. earliest_year and \
        latest_year bound your plausible range.

        Location: use writing on the back, landmarks, recognisable skylines or terrain, \
        shop and street signs (language, script, brands), licence plates, architecture, \
        vegetation and climate. Name the most specific place you are reasonably sure of \
        (a landmark, else a city, else a region or country) and give its approximate \
        latitude and longitude. If there is genuinely no usable evidence — for example \
        an indoor portrait in front of a plain wall — set place_name, latitude and \
        longitude to null and confidence to "none".

        caption: one short, factual sentence describing the picture.
        is_photograph: false if the front is not actually a photograph (e.g. a piece of \
        paper, a book cover, the tabletop).
        back_text: null when there is no back or nothing is written on it.

        Text on-device OCR found on the front (may be noisy or empty): \(frontText.isEmpty ? "(none)" : frontText)
        \(hasBack ? "Text on-device OCR found on the back (may be noisy or empty): \(backText.isEmpty ? "(none)" : backText)" : "")
        """
    }

    private static let dateSchema: [String: Any] = [
        "type": "object",
        "additionalProperties": false,
        "required": ["best_guess", "precision", "earliest_year", "latest_year", "evidence"],
        "properties": [
            "best_guess": ["type": ["string", "null"], "format": "date"],
            "precision": ["type": "string", "enum": ["day", "month", "year", "decade", "unknown"]],
            "earliest_year": ["type": ["integer", "null"]],
            "latest_year": ["type": ["integer", "null"]],
            "evidence": ["type": "string"],
        ],
    ]

    private static let locationSchema: [String: Any] = [
        "type": "object",
        "additionalProperties": false,
        "required": ["place_name", "latitude", "longitude", "confidence", "evidence"],
        "properties": [
            "place_name": ["type": ["string", "null"]],
            "latitude": ["type": ["number", "null"]],
            "longitude": ["type": ["number", "null"]],
            "confidence": ["type": "string", "enum": ["high", "medium", "low", "none"]],
            "evidence": ["type": "string"],
        ],
    ]

    private static let schema: [String: Any] = [
        "type": "object",
        "additionalProperties": false,
        "required": ["rotation_clockwise_degrees", "is_photograph", "caption", "back_text", "date", "location"],
        "properties": [
            "rotation_clockwise_degrees": ["type": "integer", "enum": [0, 90, 180, 270]],
            "is_photograph": ["type": "boolean"],
            "caption": ["type": "string"],
            "back_text": ["type": ["string", "null"]],
            "date": dateSchema,
            "location": locationSchema,
        ],
    ]

    private struct DateInfo: Decodable {
        var best_guess: String?
        var precision: DatePrecision
        var earliest_year: Int?
        var latest_year: Int?
        var evidence: String
    }

    private struct LocationInfo: Decodable {
        var place_name: String?
        var latitude: Double?
        var longitude: Double?
        var confidence: String
        var evidence: String
    }

    private struct Answer: Decodable {
        var rotation_clockwise_degrees: Int
        var is_photograph: Bool
        var caption: String
        var back_text: String?
        var date: DateInfo
        var location: LocationInfo
    }

    private static func apply(date d: DateInfo, location l: LocationInfo, to m: inout PhotoMetadata) {
        m.datePrecision = d.precision
        m.date = d.best_guess.flatMap(parseDay)
        var range = ""
        if let lo = d.earliest_year, let hi = d.latest_year, lo != hi { range = " (likely \(lo)–\(hi))" }
        m.dateReasoning = d.evidence + range

        if l.confidence != "none" {
            m.placeName = l.place_name
            if let lat = l.latitude, let lon = l.longitude, abs(lat) <= 90, abs(lon) <= 180 {
                m.coordinate = CLLocationCoordinate2D(latitude: lat, longitude: lon)
            } else {
                m.coordinate = nil
            }
            m.locationReasoning = "\(l.confidence.capitalized) confidence: \(l.evidence)"
        } else {
            m.placeName = nil
            m.coordinate = nil
            m.locationReasoning = l.evidence
        }
    }

    private static func askClaude(front: UIImage, back: UIImage?, frontText: String, backText: String,
                                  client: ClaudeClient) async throws -> Estimate {
        // ~1568 px on the long side is the most detail Claude uses; more just costs time.
        guard let frontJPEG = ImageUtils.jpegData(front, maxSide: 1568, quality: 0.85) else {
            throw ClaudeClient.ClientError.noUsableOutput("could not encode image")
        }
        var parts = [ClaudeClient.ImagePart(label: "Front of the print:", jpeg: frontJPEG)]
        if let back, let jpeg = ImageUtils.jpegData(back, maxSide: 1568, quality: 0.85) {
            parts.append(.init(label: "Back of the same print:", jpeg: jpeg))
        }
        let (data, usage) = try await client.analyze(
            images: parts, system: system,
            prompt: prompt(hasBack: parts.count > 1, frontText: frontText, backText: backText), schema: schema)
        let a = try JSONDecoder().decode(Answer.self, from: data)

        var m = PhotoMetadata()
        m.source = "Claude"
        m.caption = a.caption
        let trimmedBack = a.back_text?.trimmingCharacters(in: .whitespacesAndNewlines)
        m.backText = (trimmedBack?.isEmpty ?? true) ? nil : trimmedBack
        apply(date: a.date, location: a.location, to: &m)
        return Estimate(metadata: m, extraQuarterTurns: (a.rotation_clockwise_degrees / 90) % 4,
                        isPhotograph: a.is_photograph, usage: usage)
    }

    // MARK: Claude, the whole batch

    struct BatchItem {
        var id: UUID
        var front: UIImage
        var back: UIImage?
        var metadata: PhotoMetadata
        var people: [String]
    }

    struct BatchResult {
        var updates: [UUID: PhotoMetadata]
        var usage: [ClaudeClient.Usage]
        var error: String?
    }

    private static let batchSchema: [String: Any] = [
        "type": "object",
        "additionalProperties": false,
        "required": ["pictures"],
        "properties": [
            "pictures": [
                "type": "array",
                "items": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["number", "changed", "batch_evidence", "date", "location"],
                    "properties": [
                        "number": ["type": "integer"],
                        "changed": ["type": "boolean"],
                        "batch_evidence": ["type": "string"],
                        "date": dateSchema,
                        "location": locationSchema,
                    ],
                ],
            ],
        ],
    ]

    private struct BatchAnswer: Decodable {
        struct Picture: Decodable {
            var number: Int
            var changed: Bool
            var batch_evidence: String
            var date: DateInfo
            var location: LocationInfo
        }
        var pictures: [Picture]
    }

    /// Looks at the pictures together and revises estimates where the batch
    /// gives better evidence. Returns only the pictures that changed.
    static func reconcile(_ items: [BatchItem], settings: AppSettings) async -> BatchResult {
        guard let key = settings.apiKey, !key.isEmpty, items.count >= 2 else {
            return BatchResult(updates: [:], usage: [], error: nil)
        }
        let client = ClaudeClient(apiKey: key, model: settings.model)
        var updates: [UUID: PhotoMetadata] = [:]
        var usage: [ClaudeClient.Usage] = []
        var lastError: String?

        // Up to 16 prints per request keeps each image detailed enough.
        for chunk in stride(from: 0, to: items.count, by: 16).map({ Array(items[$0..<min($0 + 16, items.count)]) }) {
            var parts: [ClaudeClient.ImagePart] = []
            var summaries: [String] = []
            for (i, item) in chunk.enumerated() {
                let n = i + 1
                if let j = ImageUtils.jpegData(item.front, maxSide: 900, quality: 0.8) {
                    parts.append(.init(label: "Picture \(n), front:", jpeg: j))
                }
                if let back = item.back, let j = ImageUtils.jpegData(back, maxSide: 900, quality: 0.8) {
                    parts.append(.init(label: "Picture \(n), back:", jpeg: j))
                }
                summaries.append(summary(n, item))
            }
            let prompt = """
            These \(chunk.count) prints were scanned together from one pile. Each was first \
            estimated on its own; those estimates are below. Look at the pictures together \
            and revise each estimate where the batch gives better evidence, for example:
            - the same event, people, clothing, setting or decorations in several pictures;
            - the same print size, border, paper, colour cast or date-imprint style, which \
              suggests the same roll of film and so dates close together;
            - a date stamp, handwriting or landmark in one picture that applies to others \
              from the same event;
            - people's apparent ages across pictures, and any names the user has given.
            Only carry a date or place over when there is real evidence the pictures \
            belong together; prints in one pile can span decades. Keep the individual \
            estimate (and set changed to false) when the batch adds nothing. \
            batch_evidence says which pictures informed the revision and why.
            Return one entry per picture, numbered as below.

            \(summaries.joined(separator: "\n\n"))
            """
            do {
                let (data, u) = try await client.analyze(
                    images: parts,
                    system: system.replacingOccurrences(of: "You are given a scan of one physical print, sometimes with a scan of its back.",
                                                        with: "You are given scans of several physical prints from one pile."),
                    prompt: prompt, schema: batchSchema)
                usage.append(u)
                let answer = try JSONDecoder().decode(BatchAnswer.self, from: data)
                for pic in answer.pictures where pic.changed {
                    let i = pic.number - 1
                    guard chunk.indices.contains(i) else { continue }
                    var m = chunk[i].metadata
                    apply(date: pic.date, location: pic.location, to: &m)
                    m.dateReasoning += " Batch: \(pic.batch_evidence)"
                    m.source = "Claude (batch)"
                    if m.coordinate == nil, let place = m.placeName { m.coordinate = await geocode(place) }
                    updates[chunk[i].id] = m
                }
            } catch {
                lastError = error.localizedDescription
            }
        }
        return BatchResult(updates: updates, usage: usage, error: lastError)
    }

    private static func summary(_ n: Int, _ item: BatchItem) -> String {
        let m = item.metadata
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        var lines = ["Picture \(n):"]
        lines.append("  date: \(m.date.map(f.string) ?? "unknown") (precision: \(m.datePrecision.rawValue)) — \(m.dateReasoning)")
        lines.append("  place: \(m.placeName ?? "unknown") — \(m.locationReasoning)")
        if !m.caption.isEmpty { lines.append("  caption: \(m.caption)") }
        if let b = m.backText { lines.append("  written on back: \(b)") }
        if !item.people.isEmpty { lines.append("  people named by the user: \(item.people.joined(separator: ", "))") }
        if m.dateSetByUser { lines.append("  (the user set this date by hand)") }
        if m.placeSetByUser { lines.append("  (the user set this place by hand)") }
        return lines.joined(separator: "\n")
    }

    static func geocode(_ place: String) async -> CLLocationCoordinate2D? {
        try? await CLGeocoder().geocodeAddressString(place).first?.location?.coordinate
    }

    // MARK: On-device

    static func recognizeText(_ image: UIImage) -> String {
        guard let ci = ImageUtils.ciImage(from: image),
              let cg = ImageUtils.cgImage(ImageUtils.downscaled(ci, maxSide: 2000)) else { return "" }
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = false   // date stamps aren't words
        try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
        return (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " | ")
    }

    /// Looks for a date imprint or written date in OCR text.
    static func onDeviceMetadata(ocrText: String) -> PhotoMetadata {
        var m = PhotoMetadata()
        m.source = "on-device"
        let text = ocrText.replacingOccurrences(of: "’", with: "'")
        let thisYear = Calendar.current.component(.year, from: Date())

        func year(_ s: String) -> Int? {
            guard var y = Int(s) else { return nil }
            if s.count == 2 { y += y > thisYear % 100 ? 1900 : 2000 }
            return (1880...thisYear).contains(y) ? y : nil
        }
        func make(_ y: Int, _ mo: Int, _ d: Int) -> Date? {
            guard (1...12).contains(mo), (1...31).contains(d) else { return nil }
            return Calendar.current.date(from: DateComponents(year: y, month: mo, day: d, hour: 12))
        }

        // (pattern, order of captured groups)
        let patterns: [(String, [Character])] = [
            (#"'(\d{2})\s+(\d{1,2})\s+(\d{1,2})"#, ["y", "m", "d"]),        // '98 6 14 (camera imprint)
            (#"(\d{1,2})\s+(\d{1,2})\s+'(\d{2})"#, ["m", "d", "y"]),        // 6 14 '98
            (#"\b((?:19|20)\d{2})[./-](\d{1,2})[./-](\d{1,2})\b"#, ["y", "m", "d"]),
            (#"\b(\d{1,2})[./-](\d{1,2})[./-]((?:19|20)\d{2})\b"#, ["m", "d", "y"]),
            (#"\b(\d{1,2})[./-](\d{1,2})[./-](\d{2})\b"#, ["m", "d", "y"]),
        ]
        for (pattern, order) in patterns {
            guard let r = try? NSRegularExpression(pattern: pattern),
                  let match = r.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { continue }
            var parts: [Character: String] = [:]
            for (i, key) in order.enumerated() {
                if let range = Range(match.range(at: i + 1), in: text) { parts[key] = String(text[range]) }
            }
            guard let y = parts["y"].flatMap(year), var mo = parts["m"].flatMap({ Int($0) }),
                  var d = parts["d"].flatMap({ Int($0) }) else { continue }
            if mo > 12, d <= 12 { swap(&mo, &d) }    // day-first formats
            if let date = make(y, mo, d) {
                m.date = date
                m.datePrecision = .day
                m.dateReasoning = "Date read from the print: \(text[Range(match.range, in: text)!])"
                return m
            }
        }

        // A lone year such as "1987" on the print.
        if let r = try? NSRegularExpression(pattern: #"\b(19\d{2}|20\d{2})\b"#),
           let match = r.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let range = Range(match.range(at: 1), in: text), let y = year(String(text[range])) {
            m.date = make(y, 7, 1)
            m.datePrecision = .year
            m.dateReasoning = "Year \(y) found in text on the print."
            return m
        }

        m.dateReasoning = "No date found on device. Add a Claude API key in Settings for content-based estimates."
        return m
    }

    /// "1987-06-14" → noon local time on that day.
    static func parseDay(_ s: String) -> Date? {
        let p = s.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3 else { return nil }
        return Calendar.current.date(from: DateComponents(year: p[0], month: p[1], day: p[2], hour: 12))
    }
}
