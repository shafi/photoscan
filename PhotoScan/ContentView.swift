import SwiftUI
import PhotosUI

struct ContentView: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var pipeline: ScanPipeline
    @State private var showCamera = false
    @State private var showSettings = false
    @State private var libraryItems: [PhotosPickerItem] = []

    var body: some View {
        NavigationStack {
            Group {
                if pipeline.photos.isEmpty {
                    captureScreen
                } else {
                    ReviewView()
                }
            }
            .navigationTitle("PhotoScan")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                }
            }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .fullScreenCover(isPresented: $showCamera) {
                CameraScreen { pipeline.captures.append($0) }
            }
            .onChange(of: libraryItems) { _, items in
                Task {
                    for item in items {
                        if let data = try? await item.loadTransferable(type: Data.self),
                           let image = UIImage(data: data) {
                            pipeline.captures.append(image)
                        }
                    }
                    libraryItems = []
                }
            }
        }
    }

    private var captureScreen: some View {
        ScrollView {
            VStack(spacing: 20) {
                if pipeline.captures.isEmpty {
                    instructions
                } else {
                    capturesStrip
                }

                if let error = pipeline.errorMessage {
                    Text(error).foregroundStyle(.red).font(.callout).multilineTextAlignment(.center)
                }

                if pipeline.isProcessing {
                    ProgressView(pipeline.status ?? "Working…").padding()
                } else {
                    buttons
                }
            }
            .padding()
        }
    }

    private var instructions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: "photo.stack").font(.system(size: 56)).foregroundStyle(.tint)
                .frame(maxWidth: .infinity)
            Text("Scan a pile of prints at once").font(.title2.bold())
            Label("Lay the pictures on a dark, plain surface with a little gap between them. Any orientation is fine.",
                  systemImage: "square.grid.2x2")
            Label("Take one photo from straight above.", systemImage: "camera")
            Label("Glossy prints? Add one or two more shots from a slightly different angle so the glare moves. PhotoScan combines them to erase it.",
                  systemImage: "sun.max")
            if settings.apiKey == nil {
                Label("Add a Claude API key in Settings to estimate each picture's date and location from what's in it.",
                      systemImage: "sparkles")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
    }

    private var capturesStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(pipeline.captures.count == 1 ? "1 shot" : "\(pipeline.captures.count) shots (first is the main one; the others remove glare)")
                .font(.subheadline).foregroundStyle(.secondary)
            ScrollView(.horizontal) {
                HStack {
                    ForEach(Array(pipeline.captures.enumerated()), id: \.offset) { i, image in
                        Image(uiImage: image).resizable().scaledToFill()
                            .frame(width: 140, height: 180).clipped()
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .overlay(alignment: .topTrailing) {
                                Button { pipeline.captures.remove(at: i) } label: {
                                    Image(systemName: "xmark.circle.fill").font(.title2)
                                        .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.6))
                                }.padding(4)
                            }
                    }
                }
            }
        }
    }

    private var buttons: some View {
        VStack(spacing: 12) {
            if CameraController.hasCamera {
                Button {
                    showCamera = true
                } label: {
                    Label(pipeline.captures.isEmpty ? "Take Photos" : "Add Another Angle", systemImage: "camera.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
            }

            PhotosPicker(selection: $libraryItems, maxSelectionCount: 4, matching: .images) {
                Label("Choose from Library", systemImage: "photo.on.rectangle").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered).controlSize(.large)

            if !pipeline.captures.isEmpty {
                Button {
                    Task { await pipeline.process(settings: settings) }
                } label: {
                    Label("Find Pictures", systemImage: "wand.and.stars").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).tint(.green).controlSize(.large)
            }
        }
    }
}
