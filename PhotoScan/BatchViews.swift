import SwiftUI
import CoreLocation
import UIKit

// MARK: - Edit all

/// Sets one date and/or one place on every picture in the scan at once.
struct BulkEditView: View {
    @EnvironmentObject var pipeline: ScanPipeline
    @Environment(\.dismiss) private var dismiss

    @State private var setDate = true
    @State private var date = Date()
    @State private var precision: DatePrecision = .year

    @State private var setPlace = false
    @State private var placeQuery = ""
    @State private var resolvedName: String?
    @State private var coordinate: CLLocationCoordinate2D?
    @State private var lookingUp = false
    @State private var lookupError: String?
    @State private var showMap = false

    @State private var onlyMissing = false

    private var targets: [Int] { pipeline.photos.indices.filter { pipeline.photos[$0].include } }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Set date", isOn: $setDate)
                    if setDate {
                        DatePicker("Taken", selection: $date, displayedComponents: .date)
                        Picker("Accuracy", selection: $precision) {
                            ForEach(DatePrecision.allCases.filter { $0 != .unknown }, id: \.self) {
                                Text($0.rawValue.capitalized)
                            }
                        }
                    }
                } footer: {
                    Text("For a year or decade, any day in it will do. The accuracy controls how the date is shown and recorded.")
                }

                Section {
                    Toggle("Set location", isOn: $setPlace)
                    if setPlace {
                        Button { showMap = true } label: { Label("Choose on Map", systemImage: "map") }
                        HStack {
                            TextField("Or type a place (e.g. Paris, France)", text: $placeQuery)
                                .textInputAutocapitalization(.words)
                                .onSubmit { Task { await lookUp() } }
                            if lookingUp { ProgressView() } else {
                                Button("Look Up") { Task { await lookUp() } }
                                    .disabled(placeQuery.isEmpty).buttonStyle(.borderless)
                            }
                        }
                        if let c = coordinate {
                            Label(resolvedName ?? "Selected place", systemImage: "mappin.and.ellipse")
                            Text(String(format: "%.4f, %.4f", c.latitude, c.longitude))
                                .font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        if let lookupError { Text(lookupError).font(.caption).foregroundStyle(.red) }
                    }
                }

                Section {
                    Toggle("Only fill in pictures that have none", isOn: $onlyMissing)
                } footer: {
                    Text(onlyMissing
                         ? "Pictures that already have a date or location keep theirs."
                         : "Replaces the date and/or location on all \(targets.count) pictures being saved. Values you set here are kept if pictures are re-estimated.")
                }
            }
            .navigationTitle("Edit All")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") { apply(); dismiss() }
                        .disabled(!setDate && !(setPlace && coordinate != nil))
                }
            }
            .sheet(isPresented: $showMap) {
                MapPickerView(initial: coordinate, initialName: resolvedName) { c, name in
                    coordinate = c
                    resolvedName = name
                    lookupError = nil
                }
            }
        }
    }

    private func apply() {
        let noon = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: date) ?? date
        for i in targets {
            var m = pipeline.photos[i].metadata
            if setDate, !(onlyMissing && m.date != nil) {
                m.date = noon
                m.datePrecision = precision
                m.dateReasoning = "Set for the whole batch."
                m.dateSetByUser = true
            }
            if setPlace, let coordinate, !(onlyMissing && m.coordinate != nil) {
                m.coordinate = coordinate
                m.placeName = resolvedName
                m.locationReasoning = "Set for the whole batch."
                m.placeSetByUser = true
            }
            pipeline.photos[i].metadata = m
        }
    }

    private func lookUp() async {
        lookingUp = true
        lookupError = nil
        defer { lookingUp = false }
        guard let mark = try? await CLGeocoder().geocodeAddressString(placeQuery).first,
              let loc = mark.location else {
            lookupError = "Couldn't find “\(placeQuery)”."
            return
        }
        coordinate = loc.coordinate
        resolvedName = PlaceName.from(mark)
    }
}

enum PlaceName {
    /// "Eiffel Tower, Paris, France" without repeated parts.
    static func from(_ mark: CLPlacemark) -> String {
        [mark.name, mark.locality, mark.administrativeArea, mark.country]
            .compactMap { $0 }
            .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            .joined(separator: ", ")
    }
}

// MARK: - Save options

/// Asks which album (if any) the pictures should also go into, and whether to save backs.
struct SaveOptionsView: View {
    let count: Int
    let hasBacks: Bool
    var onSave: (PhotoSaver.AlbumChoice, Bool) -> Void
    @Environment(\.dismiss) private var dismiss

    fileprivate enum Mode: Hashable { case none, new, existing }
    @AppStorage("albumMode") private var modeRaw = "none"
    @AppStorage("lastAlbumID") private var lastAlbumID = ""
    @AppStorage("saveBacks") private var saveBacks = true
    @State private var newTitle = "Scanned Photos"
    @State private var selectedID = ""
    @State private var albums: [(id: String, title: String)] = []
    @State private var loadingAlbums = false

    private var mode: Mode { Mode(raw: modeRaw) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Album", selection: $modeRaw) {
                        Text("Library only").tag("none")
                        Text("New album").tag("new")
                        Text("Existing album").tag("existing")
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } footer: {
                    Text("Pictures always go into your library. An album is in addition to that.")
                }

                if mode == .new {
                    Section("New album name") {
                        TextField("Album name", text: $newTitle)
                    }
                }

                if mode == .existing {
                    Section("Choose album") {
                        if loadingAlbums {
                            ProgressView()
                        } else if albums.isEmpty {
                            Text("No albums found, or PhotoScan doesn't have full access to Photos.")
                                .foregroundStyle(.secondary)
                        } else {
                            Picker("Album", selection: $selectedID) {
                                ForEach(albums, id: \.id) { Text($0.title).tag($0.id) }
                            }
                            .pickerStyle(.inline)
                            .labelsHidden()
                        }
                    }
                }

                if hasBacks {
                    Section {
                        Toggle("Also save the backs", isOn: $saveBacks)
                    } footer: {
                        Text("Each back is saved right after its front, with the same date and place. Writing on the back is saved in the front's caption either way.")
                    }
                }
            }
            .navigationTitle("Save \(count) Picture\(count == 1 ? "" : "s")")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if mode == .existing { lastAlbumID = selectedID }
                        dismiss()
                        onSave(choice, hasBacks && saveBacks)
                    }
                    .disabled(!canSave)
                }
            }
            .task(id: modeRaw) {
                guard mode == .existing, albums.isEmpty else { return }
                loadingAlbums = true
                albums = await PhotoSaver.userAlbums()
                loadingAlbums = false
                if albums.contains(where: { $0.id == lastAlbumID }) { selectedID = lastAlbumID }
                else { selectedID = albums.first?.id ?? "" }
            }
        }
    }

    private var canSave: Bool {
        switch mode {
        case .none: return true
        case .new: return !newTitle.trimmingCharacters(in: .whitespaces).isEmpty
        case .existing: return !selectedID.isEmpty
        }
    }

    private var choice: PhotoSaver.AlbumChoice {
        switch mode {
        case .none: return .none
        case .new: return .new(title: newTitle.trimmingCharacters(in: .whitespaces))
        case .existing: return .existing(id: selectedID, title: albums.first { $0.id == selectedID }?.title ?? "")
        }
    }
}

fileprivate extension SaveOptionsView.Mode {
    init(raw: String) {
        switch raw {
        case "new": self = .new
        case "existing": self = .existing
        default: self = .none
        }
    }
}

// MARK: - Share

/// The system share sheet for a set of files.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

/// Identifiable wrapper so a list of files can drive `.sheet(item:)`.
struct ShareFiles: Identifiable {
    let id = UUID()
    let urls: [URL]
}
