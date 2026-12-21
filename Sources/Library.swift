// Photos library access (PhotoKit) and on-device analysis (Vision). Read-only except deletePhotos.
import AppKit
import CoreGraphics
import Photos
import Vision

struct ScanOptions {
    var limit: Int?               // nil = whole library
    var allowICloud: Bool         // let Photos fetch previews from your own iCloud Photos
}

enum LibraryError: LocalizedError {
    case notAuthorized
    var errorDescription: String? {
        L("No access to Photos. In System Settings > Privacy & Security > Photos, choose “Full Access” for PhotoCleaner, then reopen the app.")
    }
}

final class PhotoLibrary {
    enum Access { case full, limited, denied }

    /// Asks once; later calls only read the current state. "Limited" (only photos you picked) still works.
    static func authorize() async -> Access {
        var s = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if s == .notDetermined { s = await PHPhotoLibrary.requestAuthorization(for: .readWrite) }
        switch s {
        case .authorized: return .full
        case .limited: return .limited
        default: return .denied
        }
    }

    /// System Settings > Privacy & Security > Photos.
    static func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Opens Apple's Photos app, for example to look at Recently Deleted.
    static func openPhotosApp() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Photos") else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
    }

    /// Newest first.
    static func fetchAssets(limit: Int?) -> [PHAsset] {
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        opts.includeHiddenAssets = true
        if let limit { opts.fetchLimit = limit }
        let r = PHAsset.fetchAssets(with: .image, options: opts)
        var out: [PHAsset] = []
        out.reserveCapacity(r.count)
        r.enumerateObjects { a, _, _ in out.append(a) }
        return out
    }

    /// Everything deleting the asset frees: the photo, the video half of a Live Photo, a RAW pair, edited renders.
    static func totalSize(_ res: [PHAssetResource]) -> Int64 {
        res.reduce(Int64(0)) { $0 + ((($1.value(forKey: "fileSize") as? NSNumber)?.int64Value) ?? 0) }
    }

    struct VideoItem: Identifiable {
        let id: String
        let date: Date?
        let duration: Double     // seconds
        let bytes: Int64
    }

    /// All videos, largest first. Reads sizes only, no video data.
    static func fetchVideos() -> (items: [VideoItem], assets: [String: PHAsset]) {
        let opts = PHFetchOptions()
        opts.includeHiddenAssets = true
        let r = PHAsset.fetchAssets(with: .video, options: opts)
        var list: [PHAsset] = []
        r.enumerateObjects { a, _, _ in list.append(a) }
        var items: [VideoItem] = []
        items.reserveCapacity(list.count)
        for a in list {
            autoreleasepool {
                let size = totalSize(PHAssetResource.assetResources(for: a))
                items.append(VideoItem(id: a.localIdentifier, date: a.creationDate, duration: a.duration, bytes: size))
            }
        }
        items.sort { $0.bytes > $1.bytes }
        let map = Dictionary(list.map { ($0.localIdentifier, $0) }, uniquingKeysWith: { a, _ in a })
        return (items, map)
    }

    /// Every photo that sits in one of your albums (your own, shared or synced).
    static func idsInUserAlbums() -> Set<String> {
        var ids = Set<String>()
        let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        albums.enumerateObjects { col, _, _ in
            PHAsset.fetchAssets(in: col, options: nil).enumerateObjects { a, _, _ in ids.insert(a.localIdentifier) }
        }
        return ids
    }

    static func baseFeatures(_ a: PHAsset, albumIDs: Set<String>) -> PhotoFeatures {
        let res = PHAssetResource.assetResources(for: a)
        let edited = res.contains { $0.type == .adjustmentData || $0.type == .fullSizePhoto }
        let size = PhotoLibrary.totalSize(res)
        return PhotoFeatures(id: a.localIdentifier, date: a.creationDate,
                             pixelWidth: a.pixelWidth, pixelHeight: a.pixelHeight, fileSize: size,
                             isScreenshot: a.mediaSubtypes.contains(.photoScreenshot),
                             isFavorite: a.isFavorite, isEdited: edited,
                             inUserAlbum: albumIDs.contains(a.localIdentifier), isHidden: a.isHidden,
                             isBurstPick: a.representsBurst && !a.burstSelectionTypes.intersection([.userPick, .autoPick]).isEmpty)
    }

    /// A small preview for analysis. Tries the copy on this Mac first; if there is none and iCloud is allowed,
    /// Photos downloads a preview of about `side` pixels from your iCloud Photos, never the original file.
    /// Order: the preview already on this Mac, then the small local thumbnail if it is big enough,
    /// then (if allowed) a small preview from iCloud, then whatever local thumbnail there is.
    static func image(for a: PHAsset, side: CGFloat, allowICloud: Bool) -> CGImage? {
        if let img = request(a, side: side, network: false, fast: false) { return img }
        let thumb = request(a, side: side, network: false, fast: true)
        if let t = thumb, min(t.width, t.height) >= 300 { return t }
        if allowICloud, let img = request(a, side: side, network: true, fast: false) { return img }
        return thumb
    }

    private static func request(_ a: PHAsset, side: CGFloat, network: Bool, fast: Bool) -> CGImage? {
        let o = PHImageRequestOptions()
        o.isSynchronous = true
        o.deliveryMode = fast ? .fastFormat : .highQualityFormat
        o.resizeMode = .fast
        o.isNetworkAccessAllowed = network
        var out: CGImage?
        PHImageManager.default().requestImage(for: a, targetSize: CGSize(width: side, height: side),
                                              contentMode: .aspectFit, options: o) { img, _ in
            if let img { out = img.cgImage(forProposedRect: nil, context: nil, hints: nil) }
        }
        return out
    }

    /// Deletes through PhotoKit. macOS shows its own confirmation; photos go to Recently Deleted.
    /// Returns the ids that were deleted (those that still existed when you confirmed).
    static func deletePhotos(ids: [String]) async throws -> Set<String> {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        var found = Set<String>()
        assets.enumerateObjects { a, _, _ in found.insert(a.localIdentifier) }
        guard !found.isEmpty else { return [] }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(assets)
        }
        return found
    }

    /// Hides photos (for ones with ID or card numbers). macOS asks to confirm.
    static func hidePhotos(ids: [String]) async throws {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        var list: [PHAsset] = []
        assets.enumerateObjects { a, _, _ in list.append(a) }
        try await PHPhotoLibrary.shared().performChanges {
            for a in list { PHAssetChangeRequest(for: a).isHidden = true }
        }
    }
}

/// Runs every Vision request on one preview image.
enum Vision2 {
    struct Result {
        var print: VNFeaturePrintObservation?
        var f: PhotoFeatures
    }

    static func analyse(_ base: PhotoFeatures, image cg: CGImage, wantText: Bool) -> Result {
        var f = base
        f.analysed = true

        let printReq = VNGenerateImageFeaturePrintRequest()
        let faceReq = VNDetectFaceCaptureQualityRequest()
        let marksReq = VNDetectFaceLandmarksRequest()
        let salReq = VNGenerateAttentionBasedSaliencyImageRequest()
        var reqs: [VNRequest] = [printReq, faceReq, marksReq, salReq]
        let aesReq = VNCalculateImageAestheticsScoresRequest()
        reqs.append(aesReq)
        let textReq = VNRecognizeTextRequest()
        if wantText {
            textReq.recognitionLevel = .fast
            textReq.recognitionLanguages = ["zh-Hans", "en-US"]
            textReq.usesLanguageCorrection = false
            reqs.append(textReq)
        }
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        try? handler.perform(reqs)

        let fp = printReq.results?.first as? VNFeaturePrintObservation
        if let faces = faceReq.results as? [VNFaceObservation], !faces.isEmpty {
            f.faceCount = faces.count
            f.faceQuality = faces.compactMap { $0.faceCaptureQuality }.max()
        }
        // eyes: only faces big enough to judge
        if let faces = marksReq.results as? [VNFaceObservation] {
            for face in faces where face.boundingBox.width >= 0.06 {
                guard let l = face.landmarks?.leftEye, let r = face.landmarks?.rightEye,
                      let lo = openness(l.normalizedPoints), let ro = openness(r.normalizedPoints) else { continue }
                f.facesWithEyes += 1
                if (lo + ro) / 2 < Rules().eyesClosedRatio { f.eyesClosed += 1 }
            }
        }
        // sharpness where it matters: the faces if there are any, else the main subject
        var region: CGRect?
        if let faces = faceReq.results as? [VNFaceObservation], !faces.isEmpty {
            region = faces.map { expand($0.boundingBox, by: 1.6) }.reduce(CGRect.null) { $0.union($1) }
        } else if let sal = salReq.results?.first as? VNSaliencyImageObservation,
                  let objs = sal.salientObjects, !objs.isEmpty {
            region = objs.map { $0.boundingBox }.reduce(CGRect.null) { $0.union($1) }
        }
        if let rg = region?.intersection(CGRect(x: 0, y: 0, width: 1, height: 1)), !rg.isNull,
           rg.width * rg.height < 0.85 {
            let W = CGFloat(cg.width), H = CGFloat(cg.height)
            // Vision boxes start at the bottom left; CGImage crops start at the top left
            let px = CGRect(x: rg.minX * W, y: (1 - rg.maxY) * H, width: rg.width * W, height: rg.height * H).integral
            if min(px.width, px.height) >= 48, let crop = cg.cropping(to: px), let g = grey(crop, maxSide: 256) {
                f.subjectSharpness = Metrics.sharpness(g.0, width: g.1, height: g.2)
            }
        }
        if let a = aesReq.results?.first as? VNImageAestheticsScoresObservation {
            f.aesthetics = a.overallScore
            f.isUtility = a.isUtility
        }
        if wantText, let lines = textReq.results as? [VNRecognizedTextObservation] {
            var area = 0.0
            var parts: [String] = []
            for l in lines {
                area += Double(l.boundingBox.width * l.boundingBox.height)
                if let s = l.topCandidates(1).first?.string { parts.append(s) }
            }
            f.textArea = min(area, 1)
            f.text = String(parts.joined(separator: " ").prefix(2000))   // bounded: memory and cache size
        }

        // grey metrics
        if let r = grey(cg, maxSide: 256) {
            f.sharpness = Metrics.sharpness(r.0, width: r.1, height: r.2)
            let e = Metrics.exposure(r.0)
            f.brightness = e.mean; f.darkFraction = e.dark; f.brightFraction = e.bright
        }
        if let r = grey(cg, width: 9, height: 8) { f.dHash = Metrics.dHash(r.0) }
        return Result(print: fp, f: f)
    }

    /// Eye height divided by eye width, from the landmark outline. Open eyes are about 0.3 or more.
    static func openness(_ pts: [CGPoint]) -> Double? {
        guard pts.count >= 4, let x0 = pts.map({ $0.x }).min(), let x1 = pts.map({ $0.x }).max(),
              let y0 = pts.map({ $0.y }).min(), let y1 = pts.map({ $0.y }).max(), x1 - x0 > 0 else { return nil }
        return Double((y1 - y0) / (x1 - x0))
    }

    static func expand(_ r: CGRect, by k: CGFloat) -> CGRect {
        r.insetBy(dx: -r.width * (k - 1) / 2, dy: -r.height * (k - 1) / 2)
    }

    static func grey(_ cg: CGImage, maxSide: Int) -> ([UInt8], Int, Int)? {
        let s = Double(maxSide) / Double(max(cg.width, cg.height))
        let w = max(3, Int(Double(cg.width) * min(s, 1))), h = max(3, Int(Double(cg.height) * min(s, 1)))
        return grey(cg, width: w, height: h)
    }

    static func grey(_ cg: CGImage, width w: Int, height h: Int) -> ([UInt8], Int, Int)? {
        var buf = [UInt8](repeating: 0, count: w * h)
        let ok: Bool = buf.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? (buf, w, h) : nil
    }
}

/// Tells the app when photos change in Apple's Photos app (for example deleted there), so no stale photo stays on screen.
final class LibraryWatcher: NSObject, PHPhotoLibraryChangeObserver {
    private let onChange: (PHChange) -> Void
    init(onChange: @escaping (PHChange) -> Void) { self.onChange = onChange }
    func photoLibraryDidChange(_ changeInstance: PHChange) { onChange(changeInstance) }
}
