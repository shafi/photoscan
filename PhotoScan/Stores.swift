import UIKit
import Vision

private func appSupport(_ name: String) -> URL {
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent(name)
}

// MARK: - Claude usage

/// Token use and estimated cost of Claude calls, this scan and all time.
@MainActor
final class UsageStore: ObservableObject {
    static let shared = UsageStore()

    struct Totals: Codable {
        var calls = 0
        var inputTokens = 0
        var outputTokens = 0
        var cost = 0.0
    }

    @Published var session = Totals()
    @Published var lifetime: Totals {
        didSet { try? JSONEncoder().encode(lifetime).write(to: Self.url) }
    }
    private static let url = appSupport("usage.json")

    init() {
        lifetime = (try? JSONDecoder().decode(Totals.self, from: Data(contentsOf: Self.url))) ?? Totals()
    }

    func record(_ u: ClaudeClient.Usage) {
        for t in [\UsageStore.session, \UsageStore.lifetime] {
            self[keyPath: t].calls += 1
            self[keyPath: t].inputTokens += u.inputTokens + u.cacheReadTokens + u.cacheWriteTokens
            self[keyPath: t].outputTokens += u.outputTokens
            self[keyPath: t].cost += u.estimatedCost
        }
    }

    func resetSession() { session = Totals() }
    func resetLifetime() { lifetime = Totals() }

    static func format(_ cost: Double) -> String {
        cost < 0.01 && cost > 0 ? "< $0.01" : String(format: "$%.2f", cost)
    }
}

// MARK: - People

/// Named people and face samples used to suggest names on new scans.
@MainActor
final class PeopleStore: ObservableObject {
    static let shared = PeopleStore()

    struct Person: Codable, Identifiable {
        var id = UUID()
        var name: String
        var samples: [Data] = []
    }

    @Published private(set) var people: [Person] = [] {
        didSet {
            cache = [:]
            try? JSONEncoder().encode(people).write(to: Self.url)
        }
    }
    private var cache: [UUID: [VNFeaturePrintObservation]] = [:]
    private static let url = appSupport("people.json")

    init() {
        people = (try? JSONDecoder().decode([Person].self, from: Data(contentsOf: Self.url))) ?? []
    }

    var names: [String] { people.map(\.name).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending } }

    func addSample(name: String, print: Data?) {
        if let i = people.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            if let print { people[i].samples = Array((people[i].samples + [print]).suffix(30)) }
        } else {
            people.append(Person(name: name, samples: print.map { [$0] } ?? []))
        }
    }

    func rename(_ id: UUID, to name: String) {
        guard let i = people.firstIndex(where: { $0.id == id }) else { return }
        people[i].name = name
    }

    func delete(_ id: UUID) { people.removeAll { $0.id == id } }

    /// The closest known person, if close enough to be worth suggesting.
    /// Vision's general-purpose feature prints are not a face-identity model,
    /// so these are only ever offered as suggestions to confirm.
    func suggestion(for print: Data?) -> String? {
        guard let print, let obs = Fingerprint.observation(print) else { return nil }
        var scored: [(String, Float)] = []
        for p in people {
            let samples = cache[p.id] ?? p.samples.compactMap(Fingerprint.observation)
            cache[p.id] = samples
            if let d = samples.compactMap({ Fingerprint.distance(obs, $0) }).min() { scored.append((p.name, d)) }
        }
        scored.sort { $0.1 < $1.1 }
        guard let best = scored.first, best.1 < 0.6 else { return nil }
        if scored.count > 1, scored[1].1 - best.1 < 0.05 { return nil }   // too close to call
        return best.0
    }
}

// MARK: - Scan history (duplicate check)

/// Fingerprints of pictures already saved, to warn about re-scanning a print.
@MainActor
final class ScanHistory: ObservableObject {
    static let shared = ScanHistory()

    struct Entry: Codable {
        var print: Data
        var savedAt: Date
        var assetID: String?
    }

    @Published private(set) var entries: [Entry] = [] {
        didSet {
            observations = nil
            try? JSONEncoder().encode(entries).write(to: Self.url)
        }
    }
    private var observations: [(VNFeaturePrintObservation, Date)]?
    private static let url = appSupport("scan-history.json")

    /// Below this distance two pictures are very likely the same print.
    /// Measured: re-cropped/recoloured/blurred/glared copies 0.07–0.36,
    /// unrelated pictures 0.84–0.96.
    static let threshold: Float = 0.42

    init() {
        entries = (try? JSONDecoder().decode([Entry].self, from: Data(contentsOf: Self.url))) ?? []
    }

    func add(print: Data, assetID: String?) {
        entries.append(Entry(print: print, savedAt: Date(), assetID: assetID))
    }

    func clear() { entries = [] }

    /// When the earlier copy was saved, if `candidates` (rotations of one picture) match one.
    func match(_ candidates: [VNFeaturePrintObservation]) -> Date? {
        if observations == nil {
            observations = entries.compactMap { e in Fingerprint.observation(e.print).map { ($0, e.savedAt) } }
        }
        var best: (Float, Date)?
        for (obs, date) in observations! {
            for c in candidates {
                if let d = Fingerprint.distance(c, obs), d < Self.threshold, best == nil || d < best!.0 { best = (d, date) }
            }
        }
        return best?.1
    }
}

// MARK: - Drafts

/// Keeps the current scan on disk so nothing is lost if the app closes.
enum DraftStore {
    private static var dir: URL { appSupport("Draft") }
    private static var manifestURL: URL { dir.appendingPathComponent("manifest.json") }

    struct Record: Codable {
        var id: UUID
        var metadata: PhotoMetadata
        var glareFraction: Double
        var useDeglared: Bool
        var restoreColor: Bool
        var include: Bool
        var quad: DetectedQuad
        var quarterTurns: Int
        var center: CGPoint
        var faces: [Face]
        var duplicateNote: String?
        var featurePrint: Data?
        var savedAssetID: String?
        var claudeRotationChecked: Bool
        var hasDeglared: Bool
        var hasBack: Bool
        var imageRevision: Int
    }

    struct Manifest: Codable {
        var captureCount: Int
        var photos: [Record]
        var savedAt: Date
    }

    private static func file(_ name: String) -> URL { dir.appendingPathComponent(name) }

    /// Writes only what changed: captures once, photo images per revision.
    static func save(captures: [UIImage], photos: [ScannedPhoto], capturesChanged: Bool) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if capturesChanged {
            for (i, c) in captures.enumerated() {
                try? c.jpegData(compressionQuality: 0.9)?.write(to: file("capture-\(i).jpg"))
            }
        }
        var keep = Set(["manifest.json"]).union((0..<captures.count).map { "capture-\($0).jpg" })
        var records: [Record] = []
        for p in photos {
            let stem = "\(p.id.uuidString)-r\(p.imageRevision)"
            func write(_ img: UIImage?, _ kind: String) {
                guard let img else { return }
                let name = "\(stem)-\(kind).jpg"
                keep.insert(name)
                if !FileManager.default.fileExists(atPath: file(name).path) {
                    try? img.jpegData(compressionQuality: 0.92)?.write(to: file(name))
                }
            }
            write(p.original, "original")
            write(p.deglared, "deglared")
            write(p.back, "back")
            records.append(Record(id: p.id, metadata: p.metadata, glareFraction: p.glareFraction,
                                  useDeglared: p.useDeglared, restoreColor: p.restoreColor, include: p.include,
                                  quad: p.quad, quarterTurns: p.quarterTurns, center: p.center, faces: p.faces,
                                  duplicateNote: p.duplicateNote, featurePrint: p.featurePrint,
                                  savedAssetID: p.savedAssetID, claudeRotationChecked: p.claudeRotationChecked,
                                  hasDeglared: p.deglared != nil, hasBack: p.back != nil,
                                  imageRevision: p.imageRevision))
        }
        let manifest = Manifest(captureCount: captures.count, photos: records, savedAt: Date())
        try? JSONEncoder().encode(manifest).write(to: manifestURL)

        // Remove files from older revisions.
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where !keep.contains(name) {
            try? FileManager.default.removeItem(at: file(name))
        }
    }

    static func load() -> (captures: [UIImage], photos: [ScannedPhoto], savedAt: Date)? {
        guard let data = try? Data(contentsOf: manifestURL),
              let m = try? JSONDecoder().decode(Manifest.self, from: data), !m.photos.isEmpty || m.captureCount > 0 else { return nil }
        let captures = (0..<m.captureCount).compactMap { UIImage(contentsOfFile: file("capture-\($0).jpg").path) }
        let photos: [ScannedPhoto] = m.photos.compactMap { r in
            let stem = "\(r.id.uuidString)-r\(r.imageRevision)"
            guard let original = UIImage(contentsOfFile: file("\(stem)-original.jpg").path) else { return nil }
            var p = ScannedPhoto(id: r.id, original: original, quad: r.quad)
            if r.hasDeglared { p.deglared = UIImage(contentsOfFile: file("\(stem)-deglared.jpg").path) }
            if r.hasBack { p.back = UIImage(contentsOfFile: file("\(stem)-back.jpg").path) }
            p.metadata = r.metadata
            p.glareFraction = r.glareFraction
            p.useDeglared = r.useDeglared
            p.restoreColor = r.restoreColor
            p.include = r.include
            p.quarterTurns = r.quarterTurns
            p.center = r.center
            p.faces = r.faces
            p.duplicateNote = r.duplicateNote
            p.featurePrint = r.featurePrint
            p.savedAssetID = r.savedAssetID
            p.claudeRotationChecked = r.claudeRotationChecked
            p.imageRevision = r.imageRevision
            return p
        }
        return (captures, photos, m.savedAt)
    }

    static func clear() { try? FileManager.default.removeItem(at: dir) }
}
