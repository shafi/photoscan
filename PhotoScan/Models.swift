import UIKit
import CoreLocation

/// How precisely a date could be determined from the picture.
enum DatePrecision: String, Codable, CaseIterable {
    case day, month, year, decade, unknown
}

/// What we know about when and where a picture was taken.
struct PhotoMetadata: Codable, Equatable {
    var date: Date?
    var datePrecision: DatePrecision = .unknown
    var dateReasoning: String = ""
    var placeName: String?
    var latitude: Double?
    var longitude: Double?
    var locationReasoning: String = ""
    var caption: String = ""
    /// Writing found on the back of the print (or its margins).
    var backText: String?
    var source: String = "on-device"   // "Claude", "Claude (batch)" or "on-device"

    // Set when the user typed a value, so later estimates never overwrite it.
    var dateSetByUser = false
    var placeSetByUser = false
    var captionSetByUser = false

    var coordinate: CLLocationCoordinate2D? {
        get {
            guard let latitude, let longitude else { return nil }
            return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        }
        set {
            latitude = newValue?.latitude
            longitude = newValue?.longitude
        }
    }

    /// Takes fresh estimates but keeps whatever the user entered by hand.
    func merging(estimate new: PhotoMetadata) -> PhotoMetadata {
        var m = new
        m.dateSetByUser = dateSetByUser
        m.placeSetByUser = placeSetByUser
        m.captionSetByUser = captionSetByUser
        if dateSetByUser {
            m.date = date; m.datePrecision = datePrecision; m.dateReasoning = dateReasoning
        }
        if placeSetByUser {
            m.placeName = placeName; m.latitude = latitude; m.longitude = longitude
            m.locationReasoning = locationReasoning
        }
        if captionSetByUser { m.caption = caption }
        if m.backText == nil { m.backText = backText }
        return m
    }
}

/// A face found in a picture. `rect` is normalised to the upright picture,
/// origin at the bottom left (Vision's convention).
struct Face: Identifiable, Codable, Equatable {
    var id = UUID()
    var rect: CGRect
    var printData: Data?
    var name: String?
    var suggestion: String?
}

/// One picture pulled out of a capture.
struct ScannedPhoto: Identifiable {
    let id: UUID
    /// Cropped, perspective-corrected and upright, without glare removal.
    var original: UIImage
    /// Same picture with glare removed, if glare was found.
    var deglared: UIImage?
    /// Colour-restored version of whichever base image is in use.
    var restored: UIImage?
    var glareFraction: Double = 0
    var useDeglared = true
    var restoreColor = false
    var metadata = PhotoMetadata()
    var include = true

    /// Where it sits in the main capture (Core Image pixel coordinates), so it can be re-cut.
    var quad: DetectedQuad
    /// Clockwise quarter turns applied after cutting it out.
    var quarterTurns = 0
    /// Centre in the capture, normalised 0…1 (y up). Used to pair fronts with backs.
    var center: CGPoint = .zero

    var back: UIImage?
    var faces: [Face] = []
    /// Set when this looks like a picture that was saved before.
    var duplicateNote: String?
    var featurePrint: Data?
    var savedAssetID: String?
    var claudeRotationChecked = false

    var isAnalyzing = false
    var analysisError: String?
    /// Bumped whenever the pixels change, so drafts know what to rewrite.
    var imageRevision = 0

    init(id: UUID = UUID(), original: UIImage, quad: DetectedQuad) {
        self.id = id
        self.original = original
        self.quad = quad
    }

    /// The base image: glare-removed when available and wanted.
    var baseImage: UIImage { (useDeglared ? deglared : nil) ?? original }

    var finalImage: UIImage { (restoreColor ? restored : nil) ?? baseImage }

    var peopleNames: [String] {
        var seen: [String] = []
        for f in faces { if let n = f.name, !seen.contains(n) { seen.append(n) } }
        return seen
    }
}
