# PhotoScan

An iPhone app that scans a pile of printed photos in one shot. It:

1. **Finds every print** in the picture (Vision rectangle detection, ignoring rectangles nested inside other prints) and flattens each one's perspective.
2. **Turns each one upright**: on-device face and text detection picks the rotation, and Claude double-checks it when a key is set.
3. **Removes glare**:
   - Best results: take 1–2 extra shots from a slightly different angle. The shots are aligned (homography), and inside glare areas the darkest value across shots wins, since glare only adds light.
   - With a single shot, glare spots are filled in from their surroundings, keeping any fine detail that survived.
   - You can turn this off for any picture in the review screen.
4. **Estimates the date and location** from what's in each picture. Claude looks at date imprints, print and film style, fashion, cars, landmarks, signage and so on. Place names are turned into coordinates with Apple's geocoder. Without a key, on-device text recognition still reads printed date stamps.
5. **Saves each picture to Photos** with the date, GPS coordinates, caption and Claude's reasoning in the EXIF/GPS/IPTC metadata. The date and location are also set on the Photos item itself, so the pictures land in the right place in your timeline and on the map.

### Also

- **Live outlines and auto-capture.** The camera outlines prints as it finds them. Once they've stayed put for about a second, it takes the first shot by itself. You can switch this off on the camera screen or in Settings.
- **Adjust corners / add a missed picture.** Drag the corners on the original capture; a magnifier shows exactly where each one sits. The same editor lets you draw around a print the detector missed (••• › Add Missing Picture).
- **Restore faded colors** per picture or for all of them. Hold "Hold to compare" to see the picture before glare removal and color restoration.
- **Backs of prints.** Turn the prints over where they lie and take one more photo (••• › Scan Backs). Each back is matched to its front by position. Writing on it is read and used for the date and place, and goes into the caption. You can save the backs too.
- **Batch check.** After each picture is analysed on its own, Claude looks at the whole set together, so a dated picture can date the others from the same event.
- **People.** Tap a face to name it. Names are saved as keywords and in the caption. Matching faces in later scans get a suggested name, which you confirm.
- **Map picker** for the location, per picture or for all of them (Edit All).
- **Duplicate warning.** A small fingerprint of each saved picture is kept, so scanning the same print again shows a warning.
- **Drafts.** An unfinished scan is kept if the app is closed, and is restored when it reopens.
- **Cost display.** The review screen shows the estimated Claude cost of the current scan. Settings shows the all-time total.

## Build & run

Requires Xcode 16+ and an iPhone on iOS 17+.

```sh
sudo xcodebuild -license accept      # once, if Xcode has never been opened
brew install xcodegen                # already installed on this Mac
xcodegen generate                    # regenerates PhotoScan.xcodeproj from project.yml
open PhotoScan.xcodeproj
```

`PhotoScan.xcodeproj` is generated and not checked in. Run `xcodegen generate` after cloning and whenever you add or remove a source file. Signing settings live in `project.yml` (`DEVELOPMENT_TEAM`, `bundleIdPrefix`, `PRODUCT_BUNDLE_IDENTIFIER`). To build under another Apple ID, change them there, not in Xcode, or the next `xcodegen generate` will undo the change.

In Xcode, check the **PhotoScan** target › *Signing & Capabilities* shows your Team (a free Apple ID works). Plug in your iPhone, select it as the run destination and press ⌘R. The first time, on the iPhone, go to *Settings › General › VPN & Device Management* and trust your developer certificate. Also turn on *Settings › Privacy & Security › Developer Mode*.

## Claude API key

Date and location estimation from image contents uses the Claude API (model `claude-opus-5-6` by default; you can switch to Sonnet or Haiku in the app's Settings to cut costs). Create a key at https://platform.claude.com and paste it into the app's Settings screen. It's stored only in the iPhone's Keychain. What gets sent to Anthropic's API:

- Each picture once, downscaled to 1568 px, together with its back if you scanned one.
- If there are two or more pictures, one batch call per 16 pictures. It sends 900 px copies plus a short text summary of each picture (date, place, names you entered).
- **Re-estimate** and **Compare as a Batch Again** send them again.

The review screen shows the estimated cost of the current scan, and Settings shows the all-time total.

## Data kept on the iPhone

Everything stays in the app's own storage on the iPhone. Nothing is uploaded except the Claude calls above.

- **The draft** (`Application Support/Draft`): the unfinished scan, so it survives the app being closed. It's deleted by Start Over.
- **`scan-history.json`**: a fingerprint of each picture you've saved, used for the duplicate warning. It doesn't contain the pictures, and you can clear it in Settings.
- **`people.json`**: the names you've given faces, plus face fingerprints for name suggestions. Manage it in Settings › People.
- **`usage.json`**: the Claude usage totals.

## Tips for good scans

- Use a dark, plain background (a dark tablecloth works well) and leave small gaps between prints.
- Shoot from straight above in even light. For glossy prints, add another shot after tilting the phone a little so the reflections move.
- Hold the phone still for a second and auto-capture takes the shot once the outlines turn green.
- For backs: turn each print over in place and shoot again from about the same spot, so the backs can be matched to their fronts.
- Check everything in the review screen before saving. You can rotate, fix corners, toggle glare removal and color restoration, edit the date (and how precise it is), set a place, name people, or leave a picture out. Values you set by hand are never overwritten by re-estimating or the batch pass.

## Known limitations

- Name suggestions use Vision's general image fingerprints, not a face-identity model. They can be wrong, so they always need confirming.
- The duplicate threshold (`ScanHistory`, 0.42) and the auto-capture steadiness check (`CameraController.steady`) are untested on real prints and may need tuning.

## Code map

| File | What it does |
|---|---|
| `PhotoDetector.swift` | Finds prints, removes nested and duplicate detections, perspective-crops |
| `OrientationDetector.swift` | Scores the 4 rotations by upright faces and readable text |
| `GlareRemover.swift` | Glare mask (bright core + grown halo), multi-shot alignment and fusion, single-shot inpainting |
| `MetadataEstimator.swift` | Claude prompt + JSON schema, on-device date-stamp OCR, geocoding |
| `ClaudeClient.swift` | Raw HTTPS Messages API call (structured output, retries, refusal fallback) |
| `ForegroundRefiner.swift` | Trims background from detected boxes; finds prints rectangle detection missed |
| `ImageAnalysis.swift` | Color restoration, image fingerprints (duplicates), face finding |
| `Stores.swift` | Claude usage totals, people, scan history, draft autosave |
| `PhotoSaver.swift` | Writes EXIF/GPS/IPTC (people, back text) and creates the Photos items and albums |
| `ScanPipeline.swift` | Runs the steps in order; analyses 3 pictures at a time, then the batch pass |
| `CameraView.swift` | Camera with live print outlines and auto-capture |
| `EditorViews.swift` | Corner editor, map picker, face naming, people list |
| `ContentView` / `ReviewView` / `BatchViews` / `SettingsView` | UI |
