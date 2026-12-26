import SwiftUI
import PhotosUI
import CoreLocation

/// What the corner editor needs: a display copy of the capture and which picture (nil = new).
struct EditorContext: Identifiable {
    let id = UUID()
    let display: UIImage
    let extent: CGRect
    let quad: DetectedQuad?
    let photoID: UUID?
}

extension ScanPipeline {
    func editorContext(for photoID: UUID?, settings: AppSettings) async -> EditorContext? {
        guard let main = await mainCapture(settings: settings) else { return nil }
        let display = await Task.detached { ImageUtils.uiImage(from: ImageUtils.downscaled(main, maxSide: 2048)) }.value
        guard let display else { return nil }
        let quad = photoID.flatMap { id in photos.first { $0.id == id }?.quad }
        return EditorContext(display: display, extent: main.extent, quad: quad, photoID: photoID)
    }
}

struct ReviewView: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var pipeline: ScanPipeline
    @EnvironmentObject var usage: UsageStore
    @State private var saving = false
    @State private var resultMessage: String?
    @State private var showBulkEdit = false
    @State private var showSaveOptions = false
    @State private var shareFiles: ShareFiles?
    @State private var editor: EditorContext?
    @State private var showBacksDialog = false
    @State private var showBacksCamera = false
    @State private var showBacksPicker = false
    @State private var backsItem: PhotosPickerItem?

    private let columns = [GridItem(.adaptive(minimum: 150), spacing: 12)]

    private var included: [ScannedPhoto] { pipeline.photos.filter(\.include) }
    private var busy: Bool { saving || pipeline.isProcessing || pipeline.status != nil }
    private var allRestored: Bool { !included.isEmpty && included.allSatisfy(\.restoreColor) }

    var body: some View {
        ScrollView {
            header
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(pipeline.photos) { photo in
                    NavigationLink {
                        PhotoDetailView(id: photo.id)
                    } label: {
                        PhotoCell(photo: photo)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding()
        }
        .safeAreaInset(edge: .bottom) { bottomBar }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("Edit All") { showBulkEdit = true }
                    .disabled(busy || included.isEmpty)
            }
            ToolbarItem(placement: .topBarTrailing) { moreMenu }
        }
        .sheet(isPresented: $showBulkEdit) { BulkEditView() }
        .sheet(isPresented: $showSaveOptions) {
            SaveOptionsView(count: pipeline.unsavedCount, hasBacks: included.contains { $0.back != nil }) { album, backs in
                Task { await save(album: album, includeBacks: backs) }
            }
        }
        .sheet(item: $shareFiles) { ShareSheet(items: $0.urls) }
        .sheet(item: $editor) { ctx in
            CornerEditorView(display: ctx.display, extent: ctx.extent, quad: ctx.quad,
                             title: "Draw Around the Picture") { quad in
                Task { await pipeline.addPhoto(quad: quad, settings: settings) }
            }
        }
        .confirmationDialog("Scan the Backs", isPresented: $showBacksDialog, titleVisibility: .visible) {
            if CameraController.hasCamera { Button("Take Photo") { showBacksCamera = true } }
            Button("Choose from Library") { showBacksPicker = true }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Turn each print over where it lies, without moving it, then take one photo from about the same spot. Each back is matched to its front by position, and any writing on it is read.")
        }
        .fullScreenCover(isPresented: $showBacksCamera) {
            CameraScreen(singleShot: true, hint: "Prints turned over, from the same spot") { image in
                Task { resultMessage = await pipeline.attachBacks(from: image, settings: settings) }
            }
        }
        .photosPicker(isPresented: $showBacksPicker, selection: $backsItem, matching: .images)
        .onChange(of: backsItem) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                    resultMessage = await pipeline.attachBacks(from: image, settings: settings)
                }
                backsItem = nil
            }
        }
        .alert("PhotoScan", isPresented: .init(get: { resultMessage != nil }, set: { if !$0 { resultMessage = nil } })) {
            Button("OK") {}
        } message: {
            Text(resultMessage ?? "")
        }
    }

    @ViewBuilder private var header: some View {
        VStack(spacing: 6) {
            if let restored = pipeline.draftRestoredAt {
                Label("Resumed your unfinished scan from \(restored.formatted(date: .abbreviated, time: .shortened)).",
                      systemImage: "clock.arrow.circlepath")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let status = pipeline.status { ProgressView(status) }
            if let error = pipeline.errorMessage {
                Text(error).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
            }
            if usage.session.calls > 0 {
                Text("Claude: \(usage.session.calls) call\(usage.session.calls == 1 ? "" : "s") · about \(UsageStore.format(usage.session.cost)) for this scan")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal)
        .padding(.top, 8)
    }

    private var moreMenu: some View {
        Menu {
            Button {
                Task { editor = await pipeline.editorContext(for: nil, settings: settings) }
            } label: { Label("Add Missing Picture", systemImage: "plus.viewfinder") }
            Button { showBacksDialog = true } label: { Label("Scan Backs…", systemImage: "rectangle.on.rectangle.angled") }
            if settings.apiKey != nil {
                Button {
                    Task { await pipeline.batchCheck(settings: settings) }
                } label: { Label("Compare as a Batch Again", systemImage: "square.stack.3d.up") }
            }
            Button {
                pipeline.setColorRestoreForAll(!allRestored)
            } label: {
                Label(allRestored ? "Undo Color Restore for All" : "Restore Colors for All", systemImage: "paintpalette")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .disabled(busy)
    }

    private var bottomBar: some View {
        HStack {
            Button("Start Over", role: .destructive) { pipeline.reset() }
                .buttonStyle(.bordered)
            Button {
                share(included)
            } label: {
                Image(systemName: "square.and.arrow.up")
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Share pictures")
            .disabled(busy || included.isEmpty)
            Button {
                showSaveOptions = true
            } label: {
                if saving { ProgressView() } else if pipeline.unsavedCount == 0 && !included.isEmpty {
                    Label("Saved", systemImage: "checkmark").frame(maxWidth: .infinity)
                } else {
                    Label("Save \(pipeline.unsavedCount)", systemImage: "square.and.arrow.down")
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(busy || pipeline.unsavedCount == 0)
        }
        .controlSize(.large)
        .padding()
        .background(.bar)
    }

    private func save(album: PhotoSaver.AlbumChoice, includeBacks: Bool) async {
        saving = true
        defer { saving = false }
        do {
            let n = try await pipeline.save(album: album, includeBacks: includeBacks)
            var msg = "Saved \(n) picture\(n == 1 ? "" : "s") to your library"
            switch album {
            case .none: msg += "."
            case .existing(_, let title), .new(let title): msg += " and the “\(title)” album."
            }
            resultMessage = msg
        } catch {
            resultMessage = error.localizedDescription
        }
    }

    private func share(_ photos: [ScannedPhoto]) {
        do {
            shareFiles = ShareFiles(urls: try PhotoSaver.exportFiles(photos))
        } catch {
            resultMessage = error.localizedDescription
        }
    }
}

struct PhotoCell: View {
    let photo: ScannedPhoto

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Image(uiImage: photo.finalImage)
                .resizable().scaledToFit()
                .frame(maxWidth: .infinity, minHeight: 120, maxHeight: 180)
                .opacity(photo.include ? 1 : 0.35)
                .overlay(alignment: .topTrailing) {
                    HStack(spacing: 4) {
                        if photo.savedAssetID != nil { badge("checkmark.circle.fill", .green) }
                        if photo.duplicateNote != nil { badge("exclamationmark.triangle.fill", .orange) }
                        if !photo.include { badge("eye.slash.fill", .secondary) }
                        if photo.back != nil { badge("rectangle.on.rectangle.angled", .primary) }
                        if photo.faces.contains(where: { $0.name != nil }) { badge("person.fill", .primary) }
                    }
                    .padding(4)
                }
            if photo.isAnalyzing {
                ProgressView().controlSize(.small)
            } else {
                Text(DateLabel.text(photo.metadata)).font(.caption.bold()).lineLimit(1)
                Text(photo.metadata.placeName ?? "No location").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    private func badge(_ symbol: String, _ color: Color) -> some View {
        Image(systemName: symbol).font(.caption).foregroundStyle(color)
            .padding(5).background(.thinMaterial, in: Circle())
    }
}

enum DateLabel {
    static func text(_ m: PhotoMetadata) -> String {
        guard let d = m.date else { return "No date" }
        let f = DateFormatter()
        switch m.datePrecision {
        case .day: f.dateStyle = .medium
        case .month: f.setLocalizedDateFormatFromTemplate("MMMM yyyy")
        case .year: f.dateFormat = "yyyy"
        case .decade:
            let y = Calendar.current.component(.year, from: d)
            return "\(y / 10 * 10)s"
        case .unknown: f.dateFormat = "~yyyy"
        }
        return f.string(from: d)
    }
}

struct PhotoDetailView: View {
    let id: UUID
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var pipeline: ScanPipeline
    @EnvironmentObject var people: PeopleStore
    @State private var placeQuery = ""
    @State private var lookingUp = false
    @State private var shareFiles: ShareFiles?
    @State private var comparing = false
    @State private var showMap = false
    @State private var editor: EditorContext?
    @State private var namingFace: Face?
    @State private var faceThumbs: [UUID: UIImage] = [:]

    private var index: Int? { pipeline.photos.firstIndex { $0.id == id } }

    var body: some View {
        if let i = index {
            form(pipeline.photos[i], i)
        } else {
            ContentUnavailableView("Picture Removed", systemImage: "photo")
        }
    }

    private func bind<T>(_ kp: WritableKeyPath<ScannedPhoto, T>, _ fallback: T) -> Binding<T> {
        Binding(get: { index.map { pipeline.photos[$0][keyPath: kp] } ?? fallback },
                set: { v in if let i = index { pipeline.photos[i][keyPath: kp] = v } })
    }

    private func form(_ photo: ScannedPhoto, _ i: Int) -> some View {
        Form {
            imageSection(photo)

            Section {
                if photo.deglared != nil {
                    Toggle("Remove glare", isOn: Binding(get: { photo.useDeglared },
                                                         set: { pipeline.setGlareRemoval(id, on: $0) }))
                    Text("About \(Int((photo.glareFraction * 100).rounded(.up)))% of this picture had glare.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Restore faded colors", isOn: Binding(get: { photo.restoreColor },
                                                             set: { pipeline.setColorRestore(id, on: $0) }))
                Toggle("Save this picture", isOn: bind(\.include, true))
                if let dup = photo.duplicateNote {
                    Label(dup, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout)
                }
                if photo.savedAssetID != nil {
                    Label("Saved to Photos", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                }
            }

            peopleSection(photo)
            backSection(photo)
            dateSection(photo)
            locationSection(photo)

            Section("Caption") {
                TextField("Caption", text: Binding(
                    get: { photo.metadata.caption },
                    set: { pipeline.photos[i].metadata.caption = $0; pipeline.photos[i].metadata.captionSetByUser = true }),
                          axis: .vertical)
            }

            Section {
                if photo.isAnalyzing {
                    ProgressView("Analysing…")
                } else {
                    Button("Re-estimate Date & Location") {
                        Task { await pipeline.reanalyze(id, settings: settings) }
                    }
                }
                if let err = photo.analysisError {
                    Text(err).font(.caption).foregroundStyle(.red)
                }
                Text("Estimated by \(photo.metadata.source). Anything you set by hand is kept when re-estimating.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Button("Remove Picture from Scan", role: .destructive) { pipeline.remove(id) }
            }
        }
        .navigationTitle("Picture")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    if let urls = try? PhotoSaver.exportFiles([photo], includeBacks: true) { shareFiles = ShareFiles(urls: urls) }
                } label: { Image(systemName: "square.and.arrow.up") }
                .accessibilityLabel("Share picture")
            }
        }
        .sheet(item: $shareFiles) { ShareSheet(items: $0.urls) }
        .sheet(isPresented: $showMap) {
            MapPickerView(initial: photo.metadata.coordinate, initialName: photo.metadata.placeName) { c, name in
                guard let i = index else { return }
                pipeline.photos[i].metadata.coordinate = c
                pipeline.photos[i].metadata.placeName = name
                pipeline.photos[i].metadata.locationReasoning = "Set on the map."
                pipeline.photos[i].metadata.placeSetByUser = true
            }
        }
        .sheet(item: $editor) { ctx in
            CornerEditorView(display: ctx.display, extent: ctx.extent, quad: ctx.quad, title: "Adjust Corners") { quad in
                Task { await pipeline.updateQuad(id, to: quad, settings: settings) }
            }
        }
        .sheet(item: $namingFace) { face in
            NameFaceView(face: face, thumbnail: faceThumbs[face.id],
                         onName: { pipeline.nameFace(photo: id, face: face.id, name: $0) },
                         onRemove: { pipeline.removeFace(photo: id, face: face.id) })
        }
        .task(id: "\(photo.imageRevision)-\(photo.faces.count)") {
            let img = photo.original, faces = photo.faces
            let thumbs = await Task.detached {
                Dictionary(uniqueKeysWithValues: faces.compactMap { f in FaceFinder.thumbnail(f, in: img).map { (f.id, $0) } })
            }.value
            faceThumbs = thumbs
        }
    }

    private func imageSection(_ photo: ScannedPhoto) -> some View {
        Section {
            Image(uiImage: comparing ? photo.original : photo.finalImage).resizable().scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: 380)
                .overlay {
                    GeometryReader { g in
                        ForEach(photo.faces) { f in
                            let r = CGRect(x: f.rect.minX * g.size.width, y: (1 - f.rect.maxY) * g.size.height,
                                           width: f.rect.width * g.size.width, height: f.rect.height * g.size.height)
                            Button { namingFace = f } label: {
                                RoundedRectangle(cornerRadius: 4)
                                    .stroke(f.name != nil ? Color.green : (f.suggestion != nil ? .orange : .white),
                                            style: StrokeStyle(lineWidth: 2, dash: f.name == nil ? [5, 3] : []))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .frame(width: r.width, height: r.height)
                            .position(x: r.midX, y: r.midY)
                            if let label = f.name ?? f.suggestion.map({ "\($0)?" }) {
                                Text(label).font(.caption2.bold()).foregroundStyle(.white)
                                    .padding(.horizontal, 4).background(.black.opacity(0.6), in: Capsule())
                                    .position(x: r.midX, y: min(r.maxY + 9, g.size.height - 6))
                            }
                        }
                    }
                    .opacity(comparing ? 0 : 1)
                }
            HStack {
                Button { pipeline.rotate(id, clockwise: false) } label: { Image(systemName: "rotate.left") }
                    .accessibilityLabel("Rotate left")
                Spacer()
                Button { pipeline.rotate(id, clockwise: true) } label: { Image(systemName: "rotate.right") }
                    .accessibilityLabel("Rotate right")
                Spacer()
                Button {
                    Task { editor = await pipeline.editorContext(for: id, settings: settings) }
                } label: { Label("Corners", systemImage: "crop") }
                Spacer()
                Text("Hold to compare")
                    .font(.caption.bold())
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(comparing ? Color.accentColor.opacity(0.3) : Color.secondary.opacity(0.15), in: Capsule())
                    .onLongPressGesture(minimumDuration: 60, pressing: { comparing = $0 }, perform: {})
                    .accessibilityHint("Shows the picture before glare removal and color restoration")
            }
            .buttonStyle(.borderless)
        }
    }

    @ViewBuilder private func peopleSection(_ photo: ScannedPhoto) -> some View {
        if !photo.faces.isEmpty {
            Section {
                ForEach(photo.faces) { f in
                    Button { namingFace = f } label: {
                        HStack {
                            if let t = faceThumbs[f.id] {
                                Image(uiImage: t).resizable().scaledToFill().frame(width: 40, height: 40)
                                    .clipShape(Circle())
                            } else {
                                Image(systemName: "person.crop.circle").font(.largeTitle).foregroundStyle(.secondary)
                            }
                            if let n = f.name {
                                Text(n).foregroundStyle(.primary)
                            } else if let s = f.suggestion {
                                Text("\(s)?").foregroundStyle(.orange)
                                Spacer()
                                Button("Confirm") { pipeline.nameFace(photo: id, face: f.id, name: s) }
                                    .buttonStyle(.borderless)
                            } else {
                                Text("Add name").foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } header: {
                Text("People")
            } footer: {
                Text("Names are saved with the picture and suggested for matching faces in later scans. Suggestions can be wrong, so they always need your OK.")
            }
        }
    }

    @ViewBuilder private func backSection(_ photo: ScannedPhoto) -> some View {
        Section("Back of the Print") {
            if let back = photo.back {
                Image(uiImage: back).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 200)
                if let text = photo.metadata.backText {
                    Text("“\(text)”").font(.callout.italic())
                } else {
                    Text("No writing found.").font(.caption).foregroundStyle(.secondary)
                }
                Button("Remove Back", role: .destructive) { pipeline.removeBack(id) }
            } else {
                Text("To add backs, use Scan Backs in the ••• menu on the review screen.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func dateSection(_ photo: ScannedPhoto) -> some View {
        Section("Date") {
            Toggle("Has date", isOn: Binding(
                get: { photo.metadata.date != nil },
                set: { on in
                    guard let i = index else { return }
                    pipeline.photos[i].metadata.date = on ? (photo.metadata.date ?? Date()) : nil
                    pipeline.photos[i].metadata.dateSetByUser = true
                }))
            if photo.metadata.date != nil {
                DatePicker("Taken", selection: Binding(
                    get: { photo.metadata.date ?? Date() },
                    set: { d in
                        guard let i = index else { return }
                        pipeline.photos[i].metadata.date = d
                        pipeline.photos[i].metadata.dateSetByUser = true
                        pipeline.photos[i].metadata.dateReasoning = "Set by hand."
                    }), displayedComponents: .date)
                Picker("Accuracy", selection: Binding(
                    get: { photo.metadata.datePrecision },
                    set: { p in
                        guard let i = index else { return }
                        pipeline.photos[i].metadata.datePrecision = p
                        pipeline.photos[i].metadata.dateSetByUser = true
                    })) {
                    ForEach(DatePrecision.allCases, id: \.self) { Text($0.rawValue.capitalized) }
                }
            }
            if !photo.metadata.dateReasoning.isEmpty {
                Text(photo.metadata.dateReasoning).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func locationSection(_ photo: ScannedPhoto) -> some View {
        Section("Location") {
            if let place = photo.metadata.placeName { Text(place) }
            if let c = photo.metadata.coordinate {
                Text(String(format: "%.4f, %.4f", c.latitude, c.longitude))
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            Button { showMap = true } label: { Label("Choose on Map", systemImage: "map") }
            HStack {
                TextField("Type a place (e.g. Paris, France)", text: $placeQuery)
                    .textInputAutocapitalization(.words)
                    .onSubmit { Task { await lookUp() } }
                if lookingUp { ProgressView() } else {
                    Button("Look Up") { Task { await lookUp() } }.disabled(placeQuery.isEmpty).buttonStyle(.borderless)
                }
            }
            if photo.metadata.coordinate != nil {
                Button("Remove Location", role: .destructive) {
                    guard let i = index else { return }
                    pipeline.photos[i].metadata.coordinate = nil
                    pipeline.photos[i].metadata.placeName = nil
                    pipeline.photos[i].metadata.locationReasoning = "Removed by hand."
                    pipeline.photos[i].metadata.placeSetByUser = true
                }
            }
            if !photo.metadata.locationReasoning.isEmpty {
                Text(photo.metadata.locationReasoning).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func lookUp() async {
        lookingUp = true
        defer { lookingUp = false }
        guard let mark = try? await CLGeocoder().geocodeAddressString(placeQuery).first,
              let loc = mark.location, let i = index else {
            if let i = index { pipeline.photos[i].metadata.locationReasoning = "Couldn't find “\(placeQuery)”." }
            return
        }
        pipeline.photos[i].metadata.coordinate = loc.coordinate
        pipeline.photos[i].metadata.placeName = PlaceName.from(mark)
        pipeline.photos[i].metadata.locationReasoning = "Set by hand."
        pipeline.photos[i].metadata.placeSetByUser = true
        placeQuery = ""
    }
}
