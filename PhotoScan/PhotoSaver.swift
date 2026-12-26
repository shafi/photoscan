import UIKit
import Photos
import ImageIO
import UniformTypeIdentifiers

/// Saves scanned pictures to the Photos library with date, location, caption,
/// people and any writing from the back, written both into the file
/// (EXIF / GPS / IPTC) and onto the Photos item.
enum PhotoSaver {
    enum SaveError: LocalizedError {
        case notAuthorized, encodeFailed
        var errorDescription: String? {
            switch self {
            case .notAuthorized: return "PhotoScan isn't allowed to add to your photo library. Allow it in Settings › Privacy › Photos."
            case .encodeFailed: return "Couldn't encode the picture."
            }
        }
    }

    /// Where saved pictures go besides the main library.
    enum AlbumChoice: Equatable {
        case none
        case existing(id: String, title: String)
        case new(title: String)
    }

    /// The user's own albums, alphabetically. Needs full library access.
    static func userAlbums() async -> [(id: String, title: String)] {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else { return [] }
        let result = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
        var albums: [(String, String)] = []
        result.enumerateObjects { c, _, _ in
            if c.canPerform(.addContent) { albums.append((c.localIdentifier, c.localizedTitle ?? "Untitled")) }
        }
        return albums.sorted { $0.1.localizedCaseInsensitiveCompare($1.1) == .orderedAscending }
    }

    /// Saves the pictures; returns each picture's id with its new Photos asset id.
    static func save(_ photos: [ScannedPhoto], album: AlbumChoice = .none,
                     includeBacks: Bool = false) async throws -> [(UUID, String)] {
        // Adding to an album needs full access; plain saving only needs add-only.
        let level: PHAccessLevel = album == .none ? .addOnly : .readWrite
        let status = await PHPhotoLibrary.requestAuthorization(for: level)
        guard status == .authorized || status == .limited else { throw SaveError.notAuthorized }

        var collection: PHAssetCollection?
        switch album {
        case .none: break
        case .existing(let id, _):
            collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
        case .new(let title):
            var newID: String?
            try await PHPhotoLibrary.shared().performChanges {
                newID = PHAssetCollectionChangeRequest
                    .creationRequestForAssetCollection(withTitle: title)
                    .placeholderForCreatedAssetCollection.localIdentifier
            }
            if let newID {
                collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [newID], options: nil).firstObject
            }
        }

        var saved: [(UUID, String)] = []
        for (n, photo) in photos.enumerated() {
            guard let data = jpegWithMetadata(photo) else { throw SaveError.encodeFailed }
            let backData = includeBacks ? photo.back.flatMap { jpegWithMetadata(photo, image: $0, isBack: true) } : nil
            var assetID: String?
            try await PHPhotoLibrary.shared().performChanges {
                var placeholders: [PHObjectPlaceholder] = []
                func add(_ data: Data, name: String) -> PHAssetCreationRequest {
                    let req = PHAssetCreationRequest.forAsset()
                    let opts = PHAssetResourceCreationOptions()
                    opts.originalFilename = name
                    req.addResource(with: .photo, data: data, options: opts)
                    if let date = photo.metadata.date { req.creationDate = date }
                    if let c = photo.metadata.coordinate {
                        req.location = CLLocation(latitude: c.latitude, longitude: c.longitude)
                    }
                    if let ph = req.placeholderForCreatedAsset { placeholders.append(ph) }
                    return req
                }
                let front = add(data, name: fileName(for: photo, index: n + 1))
                assetID = front.placeholderForCreatedAsset?.localIdentifier
                if let backData {
                    let back = add(backData, name: fileName(for: photo, index: n + 1, back: true))
                    // A second later, so the back sorts right after its front.
                    if let d = photo.metadata.date { back.creationDate = d.addingTimeInterval(1) }
                }
                if let collection, let albumReq = PHAssetCollectionChangeRequest(for: collection) {
                    albumReq.addAssets(placeholders as NSArray)
                }
            }
            if let assetID { saved.append((photo.id, assetID)) }
        }
        return saved
    }

    /// Writes the pictures (with all their metadata) to temporary JPEG files for sharing.
    static func exportFiles(_ photos: [ScannedPhoto], includeBacks: Bool = false) throws -> [URL] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("PhotoScanShare", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var urls: [URL] = []
        for (i, photo) in photos.enumerated() {
            guard let data = jpegWithMetadata(photo) else { throw SaveError.encodeFailed }
            let url = dir.appendingPathComponent(fileName(for: photo, index: i + 1))
            try data.write(to: url)
            urls.append(url)
            if includeBacks, let back = photo.back, let bd = jpegWithMetadata(photo, image: back, isBack: true) {
                let bu = dir.appendingPathComponent(fileName(for: photo, index: i + 1, back: true))
                try bd.write(to: bu)
                urls.append(bu)
            }
        }
        return urls
    }

    /// "Photo 1987-06-14 #3.jpg", or "Photo #3.jpg" when undated.
    static func fileName(for photo: ScannedPhoto, index: Int, back: Bool = false) -> String {
        let suffix = back ? " (back)" : ""
        guard let d = photo.metadata.date else { return "Photo #\(index)\(suffix).jpg" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        switch photo.metadata.datePrecision {
        case .day: f.dateFormat = "yyyy-MM-dd"
        case .month: f.dateFormat = "yyyy-MM"
        default: f.dateFormat = "yyyy"
        }
        return "Photo \(f.string(from: d)) #\(index)\(suffix).jpg"
    }

    /// The caption as saved: description, people and writing from the back.
    static func fullCaption(_ photo: ScannedPhoto) -> String {
        var parts: [String] = []
        let m = photo.metadata
        if !m.caption.isEmpty { parts.append(m.caption) }
        let names = photo.peopleNames
        if !names.isEmpty { parts.append("With \(ListFormatter.localizedString(byJoining: names)).") }
        if let back = m.backText { parts.append("Written on the back: “\(back)”") }
        return parts.joined(separator: " ")
    }

    static func jpegWithMetadata(_ photo: ScannedPhoto, image: UIImage? = nil, isBack: Bool = false) -> Data? {
        guard let cg = (image ?? photo.finalImage).cgImage else { return nil }
        let m = photo.metadata
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }

        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let now = fmt.string(from: Date())

        var notes: [String] = []
        if !m.dateReasoning.isEmpty { notes.append("Date (\(m.datePrecision.rawValue)): \(m.dateReasoning)") }
        if !m.locationReasoning.isEmpty { notes.append("Location: \(m.locationReasoning)") }
        notes.append("Estimated by \(m.source); scanned with PhotoScan \(now)")
        let note = notes.joined(separator: " | ")
        let caption = (isBack ? "Back of the print. " : "") + fullCaption(photo)

        var exif: [CFString: Any] = [
            kCGImagePropertyExifDateTimeDigitized: now,   // when it was scanned
            kCGImagePropertyExifUserComment: note,
        ]
        if let d = m.date { exif[kCGImagePropertyExifDateTimeOriginal] = fmt.string(from: d) }

        var tiff: [CFString: Any] = [
            kCGImagePropertyTIFFSoftware: "PhotoScan",
            kCGImagePropertyTIFFOrientation: 1,
        ]
        if !caption.isEmpty { tiff[kCGImagePropertyTIFFImageDescription] = caption }

        var iptc: [CFString: Any] = [
            kCGImagePropertyIPTCKeywords: ["Scanned print"] + photo.peopleNames + (isBack ? ["Back of print"] : []),
            kCGImagePropertyIPTCSpecialInstructions: note,
        ]
        if !caption.isEmpty { iptc[kCGImagePropertyIPTCCaptionAbstract] = caption }
        if let place = m.placeName { iptc[kCGImagePropertyIPTCContentLocationName] = place }

        var props: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.92,
            kCGImagePropertyOrientation: 1,
            kCGImagePropertyExifDictionary: exif,
            kCGImagePropertyTIFFDictionary: tiff,
            kCGImagePropertyIPTCDictionary: iptc,
        ]
        if let c = m.coordinate {
            props[kCGImagePropertyGPSDictionary] = [
                kCGImagePropertyGPSLatitude: abs(c.latitude),
                kCGImagePropertyGPSLatitudeRef: c.latitude >= 0 ? "N" : "S",
                kCGImagePropertyGPSLongitude: abs(c.longitude),
                kCGImagePropertyGPSLongitudeRef: c.longitude >= 0 ? "E" : "W",
            ] as [CFString: Any]
        }

        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}
