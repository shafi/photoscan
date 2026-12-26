import SwiftUI
import MapKit
import CoreLocation

// MARK: - Corner editor

/// Drag the four corners of a picture on the original capture. Also used to
/// draw a box around a print the detector missed.
struct CornerEditorView: View {
    let display: UIImage          // downscaled copy of the capture, same orientation
    let extent: CGRect            // the capture's Core Image extent (full resolution)
    let title: String
    var onDone: (DetectedQuad) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var corners: [CGPoint]
    private let initialCorners: [CGPoint]
    @State private var dragging: Int?
    @State private var dragPoint: CGPoint = .zero

    init(display: UIImage, extent: CGRect, quad: DetectedQuad?, title: String, onDone: @escaping (DetectedQuad) -> Void) {
        self.display = display
        self.extent = extent
        self.title = title
        self.onDone = onDone
        let q = quad ?? DetectedQuad(
            topLeft: CGPoint(x: extent.minX + extent.width * 0.3, y: extent.minY + extent.height * 0.65),
            topRight: CGPoint(x: extent.minX + extent.width * 0.7, y: extent.minY + extent.height * 0.65),
            bottomRight: CGPoint(x: extent.minX + extent.width * 0.7, y: extent.minY + extent.height * 0.35),
            bottomLeft: CGPoint(x: extent.minX + extent.width * 0.3, y: extent.minY + extent.height * 0.35),
            confidence: 1)
        _corners = State(initialValue: q.points)
        initialCorners = q.points
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                let rect = fitRect(in: geo.size)
                ZStack(alignment: .topLeading) {
                    Color.black
                    Image(uiImage: display).resizable()
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)

                    let pts = corners.map { toView($0, rect) }
                    Path { p in p.addLines(pts); p.closeSubpath() }
                        .fill(Color.yellow.opacity(0.15))
                    Path { p in p.addLines(pts); p.closeSubpath() }
                        .stroke(Color.yellow, lineWidth: 2)

                    ForEach(0..<4, id: \.self) { i in
                        Circle()
                            .fill(Color.yellow.opacity(dragging == i ? 0.25 : 0.6))
                            .overlay(Circle().stroke(.white, lineWidth: 2))
                            .frame(width: 34, height: 34)
                            .position(pts[i])
                            .gesture(
                                DragGesture(minimumDistance: 0, coordinateSpace: .named("editor"))
                                    .onChanged { v in
                                        dragging = i
                                        let x = min(max(v.location.x, rect.minX), rect.maxX)
                                        let y = min(max(v.location.y, rect.minY), rect.maxY)
                                        dragPoint = CGPoint(x: x, y: y)
                                        corners[i] = toImage(dragPoint, rect)
                                    }
                                    .onEnded { _ in dragging = nil }
                            )
                    }

                    if dragging != nil {
                        loupe(rect: rect)
                            .position(x: dragPoint.x < geo.size.width / 2 ? geo.size.width - 75 : 75, y: 75)
                    }
                }
                .coordinateSpace(name: "editor")
            }
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        onDone(ForegroundRefiner.ordered(corners))
                        dismiss()
                    }
                }
                ToolbarItem(placement: .bottomBar) {
                    Button("Reset") { corners = initialCorners }
                }
            }
        }
    }

    /// Magnified view of the spot under your finger, so the corner can be placed exactly.
    private func loupe(rect: CGRect) -> some View {
        let size: CGFloat = 130, zoom: CGFloat = 3
        return ZStack(alignment: .topLeading) {
            Color.black
            Image(uiImage: display).resizable()
                .frame(width: rect.width * zoom, height: rect.height * zoom)
                .offset(x: size / 2 - (dragPoint.x - rect.minX) * zoom,
                        y: size / 2 - (dragPoint.y - rect.minY) * zoom)
            Path { p in
                p.move(to: CGPoint(x: size / 2, y: size / 2 - 12)); p.addLine(to: CGPoint(x: size / 2, y: size / 2 + 12))
                p.move(to: CGPoint(x: size / 2 - 12, y: size / 2)); p.addLine(to: CGPoint(x: size / 2 + 12, y: size / 2))
            }
            .stroke(Color.yellow, lineWidth: 1.5)
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().stroke(.white, lineWidth: 3))
        .shadow(radius: 6)
        .allowsHitTesting(false)
    }

    private func fitRect(in size: CGSize) -> CGRect {
        let s = min(size.width / display.size.width, size.height / display.size.height)
        let w = display.size.width * s, h = display.size.height * s
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    /// Core Image pixel (y up) → view point (y down).
    private func toView(_ p: CGPoint, _ r: CGRect) -> CGPoint {
        CGPoint(x: r.minX + (p.x - extent.minX) / extent.width * r.width,
                y: r.minY + (1 - (p.y - extent.minY) / extent.height) * r.height)
    }

    private func toImage(_ v: CGPoint, _ r: CGRect) -> CGPoint {
        CGPoint(x: extent.minX + (v.x - r.minX) / r.width * extent.width,
                y: extent.minY + (1 - (v.y - r.minY) / r.height) * extent.height)
    }
}

// MARK: - Map picker

/// Pick a location by searching or tapping the map.
struct MapPickerView: View {
    var onPick: (CLLocationCoordinate2D, String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var position: MapCameraPosition
    @State private var pin: CLLocationCoordinate2D?
    @State private var pinName: String?
    @State private var query = ""
    @State private var results: [MKMapItem] = []

    init(initial: CLLocationCoordinate2D?, initialName: String?, onPick: @escaping (CLLocationCoordinate2D, String?) -> Void) {
        self.onPick = onPick
        _pin = State(initialValue: initial)
        _pinName = State(initialValue: initialName)
        _position = State(initialValue: initial.map {
            .region(MKCoordinateRegion(center: $0, latitudinalMeters: 40_000, longitudinalMeters: 40_000))
        } ?? .automatic)
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                MapReader { proxy in
                    Map(position: $position) {
                        if let pin { Marker(pinName ?? "Selected place", coordinate: pin) }
                    }
                    .onTapGesture { pt in
                        if let c = proxy.convert(pt, from: .local) { select(c, name: nil, zoom: false) }
                    }
                }
                if !results.isEmpty {
                    List(results, id: \.self) { item in
                        Button {
                            select(item.placemark.coordinate, name: item.name, zoom: true)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(item.name ?? "Unnamed place")
                                if let t = item.placemark.title { Text(t).font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                    }
                    .listStyle(.plain)
                    .frame(maxHeight: 280)
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search for a place")
            .onSubmit(of: .search) { Task { await search() } }
            .safeAreaInset(edge: .bottom) {
                Text(pin == nil ? "Search, or tap the map to drop a pin." : (pinName ?? "Pin dropped"))
                    .font(.callout).padding().frame(maxWidth: .infinity).background(.bar)
            }
            .navigationTitle("Choose Location")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Use") {
                        if let pin { onPick(pin, pinName) }
                        dismiss()
                    }
                    .disabled(pin == nil)
                }
            }
        }
    }

    private func select(_ c: CLLocationCoordinate2D, name: String?, zoom: Bool) {
        pin = c
        pinName = name
        results = []
        if zoom {
            position = .region(MKCoordinateRegion(center: c, latitudinalMeters: 5_000, longitudinalMeters: 5_000))
        }
        if name == nil {
            Task {
                if let mark = try? await CLGeocoder().reverseGeocodeLocation(CLLocation(latitude: c.latitude, longitude: c.longitude)).first,
                   pin?.latitude == c.latitude, pin?.longitude == c.longitude {
                    pinName = PlaceName.from(mark)
                }
            }
        }
    }

    private func search() async {
        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = query
        results = (try? await MKLocalSearch(request: req).start())?.mapItems ?? []
    }
}

// MARK: - People

/// Name a face: confirm the suggestion, pick a known person or type a new name.
struct NameFaceView: View {
    let face: Face
    let thumbnail: UIImage?
    var onName: (String?) -> Void
    var onRemove: () -> Void

    @EnvironmentObject var people: PeopleStore
    @Environment(\.dismiss) private var dismiss
    @State private var newName = ""

    var body: some View {
        NavigationStack {
            Form {
                if let thumbnail {
                    Section {
                        Image(uiImage: thumbnail).resizable().scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: 160)
                    }
                }
                if let s = face.suggestion {
                    Section("Suggested") {
                        Button("This is \(s)") { pick(s) }
                    }
                }
                Section("New name") {
                    HStack {
                        TextField("Name", text: $newName)
                            .textInputAutocapitalization(.words)
                            .onSubmit { pick(newName) }
                        Button("Add") { pick(newName) }.disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                if !people.names.isEmpty {
                    Section("People") {
                        ForEach(people.names, id: \.self) { n in
                            Button {
                                pick(n)
                            } label: {
                                HStack {
                                    Text(n).foregroundStyle(.primary)
                                    Spacer()
                                    if face.name == n { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    }
                }
                Section {
                    if face.name != nil {
                        Button("Clear Name") { onName(nil); dismiss() }
                    }
                    Button("Not a Face", role: .destructive) { onRemove(); dismiss() }
                }
            }
            .navigationTitle(face.name ?? "Who is this?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }

    private func pick(_ name: String) {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        onName(n)
        dismiss()
    }
}

/// Rename or remove the people PhotoScan knows.
struct PeopleView: View {
    @EnvironmentObject var people: PeopleStore
    @State private var renaming: PeopleStore.Person?
    @State private var newName = ""

    var body: some View {
        List {
            if people.people.isEmpty {
                Text("No one yet. Tap a face in a scanned picture to name it.").foregroundStyle(.secondary)
            }
            ForEach(people.people) { p in
                Button {
                    renaming = p
                    newName = p.name
                } label: {
                    HStack {
                        Text(p.name).foregroundStyle(.primary)
                        Spacer()
                        Text("\(p.samples.count) face\(p.samples.count == 1 ? "" : "s")").foregroundStyle(.secondary)
                    }
                }
            }
            .onDelete { idx in idx.map { people.people[$0].id }.forEach(people.delete) }
        }
        .navigationTitle("People")
        .alert("Rename", isPresented: .init(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Save") { if let r = renaming { people.rename(r.id, to: newName) } }
            Button("Cancel", role: .cancel) {}
        }
    }
}
