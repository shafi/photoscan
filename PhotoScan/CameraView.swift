import SwiftUI
import AVFoundation
import Vision
import UIKit

/// Owns the capture session. Reports why the camera can't run instead of
/// silently showing black, and finds prints in the live preview.
final class CameraController: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate,
                              AVCaptureVideoDataOutputSampleBufferDelegate {
    enum Status: Equatable {
        case starting, running, capturing
        case denied
        case unavailable(String)
        case interrupted(String)

        var isTimeout: Bool {
            if case .unavailable(let s) = self { return s.hasPrefix("The camera hasn't started") }
            return false
        }
    }

    @Published var status: Status = .starting
    /// Prints found in the live preview: corners normalised 0…1, origin bottom left.
    @Published var liveQuads: [[CGPoint]] = []
    /// True when the same prints have been in the same place for about a second.
    @Published var isSteady = false
    @Published var bufferSize = CGSize(width: 3, height: 4)

    let session = AVCaptureSession()
    private let output = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "camera.session")
    private let videoQueue = DispatchQueue(label: "camera.frames")
    private var configured = false
    private var onPhoto: ((UIImage) -> Void)?
    private var observers: [NSObjectProtocol] = []
    private var lastDetection = Date.distantPast
    private var recent: [(time: Date, quads: [DetectedQuad])] = []

    static var hasCamera: Bool {
        AVCaptureDevice.default(for: .video) != nil
    }

    func start(onPhoto: @escaping (UIImage) -> Void) {
        self.onPhoto = onPhoto
        // If nothing has happened after a few seconds, say so instead of staying black.
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            if self.status == .starting {
                self.status = .unavailable("The camera hasn't started. If you're controlling this iPhone with iPhone Mirroring, the camera can't be used. Pick up the iPhone and use it directly. Otherwise, close PhotoScan and open it again.")
            }
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            run()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                DispatchQueue.main.async { ok ? self.run() : (self.status = .denied) }
            }
        default:
            status = .denied
        }
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        queue.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    private func run() {
        observeInterruptions()
        queue.async {
            if !self.configured {
                if let problem = self.configure() {
                    DispatchQueue.main.async { self.status = .unavailable(problem) }
                    return
                }
                self.configured = true
            }
            self.session.startRunning()
            DispatchQueue.main.async {
                if self.session.isRunning, self.status == .starting || self.status.isTimeout { self.status = .running }
            }
        }
    }

    /// Returns a description of what went wrong, or nil on success.
    private func configure() -> String? {
        // A multi-lens virtual camera switches to the ultra-wide (macro) lens
        // automatically when you get close to the prints.
        let types: [AVCaptureDevice.DeviceType] = [.builtInTripleCamera, .builtInDualWideCamera,
                                                   .builtInDualCamera, .builtInWideAngleCamera]
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .back)
        guard let device = types.lazy.compactMap({ t in discovery.devices.first { $0.deviceType == t } }).first else {
            return "No back camera found."
        }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .photo
        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else { return "The camera couldn't be opened." }
            session.addInput(input)
        } catch {
            return "The camera couldn't be opened: \(error.localizedDescription)"
        }
        guard session.canAddOutput(output) else { return "The camera can't take photos right now." }
        session.addOutput(output)
        output.maxPhotoQualityPrioritization = .quality
        if let maxDims = device.activeFormat.supportedMaxPhotoDimensions.max(by: { $0.width * $0.height < $1.width * $1.height }) {
            output.maxPhotoDimensions = maxDims
        }

        // Live frames for finding prints in the preview (optional: skip if unsupported).
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(videoOutput) {
            session.addOutput(videoOutput)
            if let conn = videoOutput.connection(with: .video), conn.isVideoRotationAngleSupported(90) {
                conn.videoRotationAngle = 90
            }
        }
        return nil
    }

    private func observeInterruptions() {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int
            let reason = raw.flatMap(AVCaptureSession.InterruptionReason.init(rawValue:))
            let text: String
            switch reason {
            case .videoDeviceInUseByAnotherClient:
                text = "Another app is using the camera (for example a Mac using this iPhone as a webcam). Close it and come back."
            case .videoDeviceNotAvailableWithMultipleForegroundApps:
                text = "The camera isn't available while another app is on screen."
            case .videoDeviceNotAvailableDueToSystemPressure:
                text = "The iPhone is too warm to use the camera. Let it cool down."
            default:
                text = "The camera was interrupted."
            }
            self?.status = .interrupted(text)
        })
        observers.append(nc.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: .main) { [weak self] _ in
            self?.status = .running
        })
        observers.append(nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: .main) { [weak self] note in
            let err = note.userInfo?[AVCaptureSessionErrorKey] as? Error
            self?.status = .unavailable("Camera error: \(err?.localizedDescription ?? "unknown"). Try closing and reopening.")
        })
    }

    func capture() {
        guard status == .running else { return }
        status = .capturing
        queue.async {
            let settings = AVCapturePhotoSettings()
            settings.flashMode = .off                      // flash = glare on glossy prints
            settings.photoQualityPrioritization = .quality
            settings.maxPhotoDimensions = self.output.maxPhotoDimensions
            if let conn = self.output.connection(with: .video), conn.isVideoRotationAngleSupported(90) {
                conn.videoRotationAngle = 90               // the app is portrait-only
            }
            self.output.capturePhoto(with: settings, delegate: self)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let image = photo.fileDataRepresentation().flatMap(UIImage.init(data:))
        DispatchQueue.main.async {
            if let image { self.onPhoto?(image) }
            if self.status == .capturing { self.status = .running }
        }
    }

    // MARK: Live detection

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = Date()
        guard now.timeIntervalSince(lastDetection) > 0.25,
              let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastDetection = now

        let req = VNDetectRectanglesRequest()
        req.maximumObservations = 0
        req.minimumConfidence = 0.5
        req.minimumAspectRatio = 0.25
        req.maximumAspectRatio = 1.0
        req.minimumSize = 0.08
        req.quadratureTolerance = 25
        try? VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up, options: [:]).perform([req])
        var quads = (req.results ?? []).map {
            DetectedQuad(topLeft: $0.topLeft, topRight: $0.topRight, bottomRight: $0.bottomRight,
                         bottomLeft: $0.bottomLeft, confidence: $0.confidence)
        }.filter { $0.area < 0.9 }
        quads = PhotoDetector.removeNestedAndDuplicates(quads)

        recent.append((now, quads))
        recent.removeAll { now.timeIntervalSince($0.time) > 1.1 }
        let steady = Self.steady(recent)
        let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))

        DispatchQueue.main.async {
            self.liveQuads = quads.map(\.points)
            self.isSteady = steady
            if self.bufferSize != size { self.bufferSize = size }
        }
    }

    /// Same number of prints in roughly the same places for the last second.
    private static func steady(_ frames: [(time: Date, quads: [DetectedQuad])]) -> Bool {
        guard frames.count >= 4, let last = frames.last, !last.quads.isEmpty,
              let first = frames.first, last.time.timeIntervalSince(first.time) > 0.7 else { return false }
        for f in frames {
            guard f.quads.count == last.quads.count else { return false }
            for q in f.quads {
                let moved = last.quads.map { hypot($0.center.x - q.center.x, $0.center.y - q.center.y) }.min() ?? 1
                if moved > 0.012 { return false }
            }
        }
        return true
    }
}

/// Live preview of the capture session.
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.backgroundColor = .black
        v.previewLayer.session = session
        v.previewLayer.videoGravity = .resizeAspect      // show exactly what will be captured
        return v
    }

    func updateUIView(_ v: PreviewView, context: Context) {}
}

/// Full-screen camera. Outlines prints as it finds them and, with auto-capture
/// on, takes the first shot by itself once the phone is steady. More shots can
/// follow (extra angles for glare) unless `singleShot` is set.
struct CameraScreen: View {
    var singleShot = false
    var hint = "Shoot from straight above"
    var onPhoto: (UIImage) -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var camera = CameraController()
    @AppStorage("autoCapture") private var autoCapture = true
    @State private var shots = 0
    @State private var flash = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(session: camera.session).ignoresSafeArea()
            outlines.ignoresSafeArea()
            Color.white.opacity(flash ? 0.6 : 0).ignoresSafeArea().allowsHitTesting(false)

            if let message {
                VStack(spacing: 16) {
                    Image(systemName: "camera.badge.exclamationmark").font(.system(size: 44))
                    Text(message).multilineTextAlignment(.center)
                    if camera.status == .denied {
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .foregroundStyle(.white)
                .padding(24)
                .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 16))
                .padding()
            }

            VStack {
                Text(hintText)
                    .font(.footnote).foregroundStyle(.white).multilineTextAlignment(.center)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.black.opacity(0.5), in: Capsule())
                    .padding(.top, 8)
                Spacer()
                HStack {
                    Button("Cancel") { dismiss() }
                        .foregroundStyle(.white).frame(width: 80)
                    Spacer()
                    Button(action: shoot) {
                        ZStack {
                            Circle().fill(.white).frame(width: 68, height: 68)
                            Circle().stroke(.white, lineWidth: 4).frame(width: 80, height: 80)
                            if camera.status == .capturing { ProgressView().tint(.black) }
                        }
                    }
                    .disabled(camera.status != .running)
                    .opacity(camera.status == .running || camera.status == .capturing ? 1 : 0.4)
                    .accessibilityLabel("Take photo")
                    Spacer()
                    if shots > 0 && !singleShot {
                        Button("Done") { dismiss() }
                            .font(.headline).foregroundStyle(.white).frame(width: 80)
                    } else {
                        Button {
                            autoCapture.toggle()
                        } label: {
                            VStack(spacing: 2) {
                                Image(systemName: autoCapture ? "a.circle.fill" : "a.circle")
                                    .font(.title2)
                                Text(autoCapture ? "Auto" : "Manual").font(.caption2)
                            }
                        }
                        .foregroundStyle(.white).frame(width: 80)
                        .accessibilityLabel(autoCapture ? "Auto capture on" : "Auto capture off")
                    }
                }
                .padding(.bottom, 24)
            }
        }
        .statusBarHidden()
        .onAppear {
            camera.start { image in
                onPhoto(image)
                shots += 1
                if singleShot { dismiss() }
            }
        }
        .onDisappear { camera.stop() }
        .onChange(of: camera.isSteady) { _, steady in
            if steady, autoCapture, shots == 0, camera.status == .running { shoot() }
        }
    }

    /// Yellow outlines over prints found in the preview; green once steady.
    private var outlines: some View {
        GeometryReader { geo in
            let b = camera.bufferSize
            let s = min(geo.size.width / b.width, geo.size.height / b.height)
            let r = CGRect(x: (geo.size.width - b.width * s) / 2, y: (geo.size.height - b.height * s) / 2,
                           width: b.width * s, height: b.height * s)
            ForEach(Array(camera.liveQuads.enumerated()), id: \.offset) { _, q in
                Path { p in
                    p.addLines(q.map { CGPoint(x: r.minX + $0.x * r.width, y: r.minY + (1 - $0.y) * r.height) })
                    p.closeSubpath()
                }
                .stroke(camera.isSteady ? Color.green : Color.yellow, lineWidth: 3)
            }
        }
        .allowsHitTesting(false)
    }

    private var hintText: String {
        if shots > 0 && !singleShot {
            return "\(shots) shot\(shots == 1 ? "" : "s"). Tilt a little and shoot again to remove glare, or tap Done"
        }
        let n = camera.liveQuads.count
        guard n > 0, camera.status == .running else { return hint }
        let found = "Found \(n) picture\(n == 1 ? "" : "s")"
        return autoCapture ? "\(found). Hold still…" : found
    }

    private var message: String? {
        switch camera.status {
        case .denied:
            return "PhotoScan doesn't have permission to use the camera. Turn on Camera for PhotoScan in Settings."
        case .unavailable(let s), .interrupted(let s):
            return s
        default:
            return nil
        }
    }

    private func shoot() {
        withAnimation(.easeOut(duration: 0.08)) { flash = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { withAnimation { flash = false } }
        camera.capture()
    }
}
