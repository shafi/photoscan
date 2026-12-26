import UIKit
import CoreImage

/// Runs a capture through detection → crop → glare removal → orientation →
/// metadata, and owns everything the user changes afterwards.
@MainActor
final class ScanPipeline: ObservableObject {
    /// First capture is the main shot; any others are extra angles used to remove glare.
    @Published var captures: [UIImage] = [] {
        didSet { capturesDirty = true; sources = nil; scheduleSave() }
    }
    @Published var photos: [ScannedPhoto] = [] {
        didSet { scheduleSave() }
    }
    @Published var status: String?
    @Published var errorMessage: String?
    @Published var isProcessing = false
    @Published var draftRestoredAt: Date?

    let usage = UsageStore.shared
    let people = PeopleStore.shared
    let history = ScanHistory.shared

    /// Main capture and aligned extra shots, kept to re-cut pictures.
    private var sources: (main: CIImage, aligned: [CIImage], glare: Bool)?
    private var capturesDirty = false
    private var saveTask: Task<Void, Never>?
    private var loading = true

    init() {
        Task {
            let draft = await Task.detached(priority: .userInitiated) { DraftStore.load() }.value
            if let draft, captures.isEmpty, photos.isEmpty {
                captures = draft.captures
                photos = draft.photos
                draftRestoredAt = draft.photos.isEmpty ? nil : draft.savedAt
                capturesDirty = false
            }
            loading = false
            refreshSuggestions()
        }
    }

    func reset() {
        saveTask?.cancel()
        captures = []
        photos = []
        status = nil
        errorMessage = nil
        draftRestoredAt = nil
        usage.resetSession()
        DraftStore.clear()
    }

    // MARK: Scanning

    func process(settings: AppSettings) async {
        guard !captures.isEmpty else { return }
        isProcessing = true
        errorMessage = nil
        draftRestoredAt = nil
        status = "Finding pictures…"
        let caps = captures
        let glare = settings.removeGlare

        let (found, src) = await Task.detached(priority: .userInitiated) {
            Self.findPhotos(captures: caps, removeGlare: glare)
        }.value
        sources = src
        photos = found

        if found.isEmpty {
            errorMessage = "No pictures found. Try a darker, plain background with a little space between prints."
            isProcessing = false
            status = nil
            return
        }

        status = settings.apiKey == nil ? "Reading dates on the prints…" : "Asking Claude about dates and places…"
        await analyze(ids: found.map(\.id), settings: settings, applyRotation: true)
        status = "Looking for faces and earlier scans…"
        for p in photos { await refreshDerived(p.id) }
        await batchCheck(settings: settings)
        status = nil
        isProcessing = false
    }

    /// Re-runs date/location estimation for one picture.
    func reanalyze(_ id: UUID, settings: AppSettings) async {
        await analyze(ids: [id], settings: settings, applyRotation: false)
    }

    /// Looks at all included pictures together to improve dates and places.
    func batchCheck(settings: AppSettings) async {
        let items = photos.filter(\.include).map {
            MetadataEstimator.BatchItem(id: $0.id, front: $0.original, back: $0.back,
                                        metadata: $0.metadata, people: $0.peopleNames)
        }
        guard settings.apiKey != nil, items.count >= 2 else { return }
        let previous = status
        status = "Comparing the pictures as a batch…"
        let result = await MetadataEstimator.reconcile(items, settings: settings)
        result.usage.forEach(usage.record)
        for (id, m) in result.updates {
            guard let i = index(id) else { continue }
            photos[i].metadata = photos[i].metadata.merging(estimate: m)
        }
        if let e = result.error { errorMessage = "Batch check: \(e)" }
        status = previous
    }

    private func analyze(ids: [UUID], settings: AppSettings, applyRotation: Bool) async {
        for id in ids { if let i = index(id) { photos[i].isAnalyzing = true } }
        // A few requests at a time keeps things quick without tripping rate limits.
        await withTaskGroup(of: Void.self) { group in
            var next = 0
            for _ in 0..<min(3, ids.count) {
                let id = ids[next]; next += 1
                group.addTask { await self.analyzeOne(id, settings: settings, applyRotation: applyRotation) }
            }
            while await group.next() != nil {
                if next < ids.count {
                    let id = ids[next]; next += 1
                    group.addTask { await self.analyzeOne(id, settings: settings, applyRotation: applyRotation) }
                }
            }
        }
    }

    private func analyzeOne(_ id: UUID, settings: AppSettings, applyRotation: Bool) async {
        guard let p = photo(id) else { return }
        let (estimate, error) = await MetadataEstimator.estimate(front: p.original, back: p.back, settings: settings)
        if let u = estimate.usage { usage.record(u) }
        guard let i = index(id) else { return }
        var q = photos[i]
        q.metadata = q.metadata.merging(estimate: estimate.metadata)
        q.analysisError = error
        q.isAnalyzing = false
        if applyRotation, estimate.usage != nil, !q.claudeRotationChecked {
            q.claudeRotationChecked = true
            if estimate.extraQuarterTurns != 0 { Self.rotate(&q, turns: estimate.extraQuarterTurns) }
        }
        if !estimate.isPhotograph { q.include = false }
        photos[i] = q
    }

    // MARK: Editing

    func rotate(_ id: UUID, clockwise: Bool) {
        guard let i = index(id) else { return }
        Self.rotate(&photos[i], turns: clockwise ? 1 : 3)
    }

    func setGlareRemoval(_ id: UUID, on: Bool) {
        guard let i = index(id) else { return }
        photos[i].useDeglared = on
        photos[i].restored = nil
        if photos[i].restoreColor { Task { await refreshRestored(id) } }
    }

    func setColorRestore(_ id: UUID, on: Bool) {
        guard let i = index(id) else { return }
        photos[i].restoreColor = on
        if on && photos[i].restored == nil { Task { await refreshRestored(id) } }
    }

    func setColorRestoreForAll(_ on: Bool) {
        for p in photos where p.include { setColorRestore(p.id, on: on) }
    }

    /// Re-cuts a picture from the capture with corners the user adjusted.
    func updateQuad(_ id: UUID, to quad: DetectedQuad, settings: AppSettings) async {
        guard let old = photo(id), let src = await ensureSources(settings) else { return }
        let fresh = await Task.detached(priority: .userInitiated) {
            Self.makePhoto(quad, main: src.main, aligned: src.aligned, removeGlare: src.glare, turns: old.quarterTurns)
        }.value
        guard let fresh, let i = index(id) else { return }
        var p = photos[i]
        p.original = fresh.original
        p.deglared = fresh.deglared
        p.glareFraction = fresh.glareFraction
        p.quad = quad
        p.center = fresh.center
        p.restored = nil
        p.faces = []
        p.imageRevision += 1
        photos[i] = p
        await refreshDerived(id)
    }

    /// Adds a picture the detector missed, from corners drawn by the user.
    func addPhoto(quad: DetectedQuad, settings: AppSettings) async {
        guard let src = await ensureSources(settings) else { return }
        let fresh = await Task.detached(priority: .userInitiated) {
            Self.makePhoto(quad, main: src.main, aligned: src.aligned, removeGlare: src.glare, turns: nil)
        }.value
        guard let fresh else { return }
        photos.append(fresh)
        await analyze(ids: [fresh.id], settings: settings, applyRotation: true)
        await refreshDerived(fresh.id)
    }

    func remove(_ id: UUID) { photos.removeAll { $0.id == id } }

    /// The main capture as Core Image sees it, for the corner editor.
    func mainCapture(settings: AppSettings) async -> CIImage? {
        await ensureSources(settings)?.main
    }

    // MARK: Backs

    /// Finds the backs of the prints (turned over in place) in `image` and pairs
    /// each with its front by position. Returns a summary for the user.
    func attachBacks(from image: UIImage, settings: AppSettings) async -> String {
        status = "Matching backs to fronts…"
        let backs: [(UIImage, CGPoint)] = await Task.detached(priority: .userInitiated) {
            guard let ci = ImageUtils.ciImage(from: image) else { return [] }
            let quads = (try? PhotoDetector.detect(in: ci)) ?? []
            return quads.compactMap { q in
                guard let crop = PhotoDetector.extract(q, from: ci) else { return nil }
                let turns = OrientationDetector.detect(crop).quarterTurnsClockwise
                guard let img = ImageUtils.uiImage(from: ImageUtils.rotated(crop, quarterTurnsClockwise: turns)) else { return nil }
                let c = CGPoint(x: (q.center.x - ci.extent.minX) / ci.extent.width,
                                y: (q.center.y - ci.extent.minY) / ci.extent.height)
                return (img, c)
            }
        }.value
        guard !backs.isEmpty else {
            status = nil
            return "No prints found in that photo. Leave them where they were, turned over, and shoot from the same spot."
        }

        // If the framing shifted a little between shots, line the layouts up first.
        let fronts = photos.map(\.center)
        var offset = CGPoint.zero
        if fronts.count == backs.count {
            let fm = fronts.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
            let bm = backs.map(\.1).reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
            let n = CGFloat(fronts.count)
            offset = CGPoint(x: (bm.x - fm.x) / n, y: (bm.y - fm.y) / n)
        }
        var pairs: [(front: Int, back: Int, d: CGFloat)] = []
        for (fi, f) in fronts.enumerated() {
            for (bi, b) in backs.enumerated() {
                pairs.append((fi, bi, hypot(b.1.x - offset.x - f.x, b.1.y - offset.y - f.y)))
            }
        }
        pairs.sort { $0.d < $1.d }
        var usedF = Set<Int>(), usedB = Set<Int>(), matched: [UUID] = []
        for pair in pairs where pair.d < 0.2 && !usedF.contains(pair.front) && !usedB.contains(pair.back) {
            usedF.insert(pair.front); usedB.insert(pair.back)
            photos[pair.front].back = backs[pair.back].0
            photos[pair.front].imageRevision += 1
            matched.append(photos[pair.front].id)
        }

        if !matched.isEmpty {
            status = "Reading the backs…"
            await analyze(ids: matched, settings: settings, applyRotation: false)
            await batchCheck(settings: settings)
        }
        status = nil
        return "Matched \(matched.count) of \(backs.count) back\(backs.count == 1 ? "" : "s") to \(photos.count) picture\(photos.count == 1 ? "" : "s")."
    }

    func removeBack(_ id: UUID) {
        guard let i = index(id) else { return }
        photos[i].back = nil
        photos[i].metadata.backText = nil
        photos[i].imageRevision += 1
    }

    // MARK: People

    func nameFace(photo id: UUID, face faceID: UUID, name: String?) {
        guard let i = index(id), let f = photos[i].faces.firstIndex(where: { $0.id == faceID }) else { return }
        let trimmed = name?.trimmingCharacters(in: .whitespaces)
        let final = (trimmed?.isEmpty ?? true) ? nil : trimmed
        photos[i].faces[f].name = final
        photos[i].faces[f].suggestion = nil
        if let final { people.addSample(name: final, print: photos[i].faces[f].printData) }
        refreshSuggestions()
    }

    func removeFace(photo id: UUID, face faceID: UUID) {
        guard let i = index(id) else { return }
        photos[i].faces.removeAll { $0.id == faceID }
    }

    func refreshSuggestions() {
        for i in photos.indices {
            for f in photos[i].faces.indices where photos[i].faces[f].name == nil {
                let s = people.suggestion(for: photos[i].faces[f].printData)
                if photos[i].faces[f].suggestion != s { photos[i].faces[f].suggestion = s }
            }
        }
    }

    // MARK: Saving

    /// Saves included pictures that haven't been saved yet.
    func save(album: PhotoSaver.AlbumChoice, includeBacks: Bool) async throws -> Int {
        let pending = photos.filter { $0.include && $0.savedAssetID == nil }
        let saved = try await PhotoSaver.save(pending, album: album, includeBacks: includeBacks)
        for (id, assetID) in saved {
            guard let i = index(id) else { continue }
            photos[i].savedAssetID = assetID
            if let print = photos[i].featurePrint { history.add(print: print, assetID: assetID) }
        }
        return saved.count
    }

    var unsavedCount: Int { photos.filter { $0.include && $0.savedAssetID == nil }.count }

    /// Writes the draft now (e.g. when the app goes to the background).
    func flushDraft() {
        saveTask?.cancel()
        persist()
    }

    // MARK: Internals

    private func index(_ id: UUID) -> Int? { photos.firstIndex { $0.id == id } }
    private func photo(_ id: UUID) -> ScannedPhoto? { photos.first { $0.id == id } }

    private func scheduleSave() {
        guard !loading else { return }
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            persist()
        }
    }

    private func persist() {
        let caps = captures, ps = photos, dirty = capturesDirty
        capturesDirty = false
        if caps.isEmpty && ps.isEmpty { DraftStore.clear(); return }
        Task.detached(priority: .utility) { DraftStore.save(captures: caps, photos: ps, capturesChanged: dirty) }
    }

    private func ensureSources(_ settings: AppSettings) async -> (main: CIImage, aligned: [CIImage], glare: Bool)? {
        if let sources { return sources }
        let caps = captures, glare = settings.removeGlare
        let src = await Task.detached(priority: .userInitiated) { () -> (main: CIImage, aligned: [CIImage], glare: Bool)? in
            guard let first = caps.first, let main = ImageUtils.ciImage(from: first) else { return nil }
            let aligned = glare ? caps.dropFirst().compactMap { ImageUtils.ciImage(from: $0) }
                .compactMap { GlareRemover.align($0, onto: main) } : []
            return (main, aligned, glare)
        }.value
        sources = src
        return src
    }

    /// Colour restoration, faces and the duplicate check for one picture.
    private func refreshDerived(_ id: UUID) async {
        guard let p = photo(id) else { return }
        let base = p.baseImage, original = p.original, wantRestore = p.restoreColor
        let (restored, faces, print, rotations) = await Task.detached(priority: .utility) {
            (wantRestore ? ColorRestorer.restore(base) : nil,
             FaceFinder.faces(in: original),
             Fingerprint.make(original),
             Fingerprint.rotations(original))
        }.value
        guard let i = index(id), photos[i].imageRevision == p.imageRevision else { return }
        var q = photos[i]
        if wantRestore { q.restored = restored }
        // Keep names already given to faces that are still there.
        q.faces = faces.map { f in
            var f = f
            if let old = q.faces.first(where: { $0.rect.intersection(f.rect).width > f.rect.width * 0.5 }) {
                f.name = old.name
            }
            return f
        }
        q.featurePrint = print
        if q.savedAssetID == nil, let when = history.match(rotations) {
            q.duplicateNote = "Looks like a picture saved on \(when.formatted(date: .abbreviated, time: .omitted))."
        } else {
            q.duplicateNote = nil
        }
        photos[i] = q
        refreshSuggestions()
    }

    private func refreshRestored(_ id: UUID) async {
        guard let p = photo(id) else { return }
        let base = p.baseImage
        let restored = await Task.detached(priority: .userInitiated) { ColorRestorer.restore(base) }.value
        guard let i = index(id), photos[i].imageRevision == p.imageRevision,
              photos[i].useDeglared == p.useDeglared else { return }
        photos[i].restored = restored
    }

    /// Rotates every image of a picture and its face boxes.
    private static func rotate(_ p: inout ScannedPhoto, turns: Int) {
        let t = ((turns % 4) + 4) % 4
        guard t != 0 else { return }
        p.original = ImageUtils.rotated(p.original, quarterTurnsClockwise: t)
        p.deglared = p.deglared.map { ImageUtils.rotated($0, quarterTurnsClockwise: t) }
        p.restored = p.restored.map { ImageUtils.rotated($0, quarterTurnsClockwise: t) }
        p.quarterTurns = (p.quarterTurns + t) % 4
        p.imageRevision += 1
        // Clockwise quarter turn in normalised y-up coordinates: (x, y) → (y, 1 − x).
        for _ in 0..<t {
            for f in p.faces.indices {
                let r = p.faces[f].rect
                p.faces[f].rect = CGRect(x: r.minY, y: 1 - r.maxX, width: r.height, height: r.width)
            }
        }
    }

    // MARK: Image work (off the main thread)

    nonisolated static func findPhotos(captures: [UIImage], removeGlare: Bool)
        -> ([ScannedPhoto], (main: CIImage, aligned: [CIImage], glare: Bool)?) {
        guard let first = captures.first, let main = ImageUtils.ciImage(from: first) else { return ([], nil) }
        let quads = (try? PhotoDetector.detect(in: main)) ?? []
        let aligned: [CIImage] = removeGlare
            ? captures.dropFirst().compactMap { ImageUtils.ciImage(from: $0) }.compactMap { GlareRemover.align($0, onto: main) }
            : []
        var results: [ScannedPhoto] = []
        for quad in quads {
            autoreleasepool {
                if let p = makePhoto(quad, main: main, aligned: aligned, removeGlare: removeGlare, turns: nil) {
                    results.append(p)
                }
            }
        }
        return (results, (main, aligned, removeGlare))
    }

    /// Cuts out one picture, removes glare and turns it upright
    /// (detecting the rotation when `turns` is nil).
    nonisolated static func makePhoto(_ quad: DetectedQuad, main: CIImage, aligned: [CIImage],
                                      removeGlare: Bool, turns: Int?) -> ScannedPhoto? {
        guard let crop = PhotoDetector.extract(quad, from: main) else { return nil }
        var deglared: CIImage?
        var fraction = 0.0
        if removeGlare {
            let others = aligned.compactMap { PhotoDetector.extract(quad, from: $0) }
            let r = others.isEmpty ? GlareRemover.removeGlare(from: crop)
                                   : (GlareRemover.fuse(primary: crop, aligned: others) ?? GlareRemover.removeGlare(from: crop))
            deglared = r?.image
            fraction = r?.fraction ?? 0
        }
        // Faces and text decide which way is up.
        let t = turns ?? OrientationDetector.detect(crop).quarterTurnsClockwise
        guard let original = ImageUtils.uiImage(from: ImageUtils.rotated(crop, quarterTurnsClockwise: t)) else { return nil }
        var p = ScannedPhoto(original: original, quad: quad)
        p.deglared = deglared.flatMap { ImageUtils.uiImage(from: ImageUtils.rotated($0, quarterTurnsClockwise: t)) }
        p.glareFraction = fraction
        p.quarterTurns = t
        let e = main.extent
        p.center = CGPoint(x: (quad.center.x - e.minX) / e.width, y: (quad.center.y - e.minY) / e.height)
        return p
    }
}
