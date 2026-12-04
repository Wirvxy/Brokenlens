import AVFoundation
import CoreLocation
import ImageIO
import Observation
import Photos
import UIKit
import UniformTypeIdentifiers

/// The camera roll, for the in-app viewer and the thumbnail next to the shutter.
@Observable
final class PhotoLibrary {
    private(set) var status: PHAuthorizationStatus
    /// Newest 1000 photos and videos, oldest first (newest is last, like the camera roll).
    private(set) var assets: [PHAsset] = []
    private(set) var newestID: String?
    private(set) var latestThumbnail: UIImage?
    /// Your own albums, for "Add To" in the viewer's ⋯ menu.
    private(set) var albums: [Album] = []
    /// ♡ taps shown at once, before Photos has saved them.
    private(set) var favoriteOverrides: [String: Bool] = [:]

    struct Album: Identifiable, Hashable {
        let id: String
        let title: String
    }

    @ObservationIgnored let imageManager = PHCachingImageManager()
    @ObservationIgnored private var observer: ChangeObserver?
    @ObservationIgnored private var cached: [PHAsset] = []
    @ObservationIgnored private let queue = DispatchQueue(label: "brokenlens.library", qos: .userInitiated)

    var canRead: Bool { status == .authorized || status == .limited }

    init() {
        status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if canRead {
            // Photos is opened just after the camera, so it never slows the launch.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.refreshStatus() }
        }
    }

    func refreshStatus() {
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if current != status { status = current }
        if canRead {
            startWatching()
            reload()
        }
    }

    func requestAccess(_ completion: @escaping (Bool) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in
            DispatchQueue.main.async {
                self.refreshStatus()
                completion(self.canRead)
            }
        }
    }

    /// Asks once (full or limited access); falls back to "add only" so saving still works.
    func requestAccessForSaving(_ completion: @escaping (Bool) -> Void) {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized, .limited:
            completion(true)
        case .notDetermined:
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { result in
                DispatchQueue.main.async { self.refreshStatus() }
                if result == .authorized || result == .limited {
                    completion(true)
                } else {
                    Self.requestAddOnly(completion)
                }
            }
        default:
            Self.requestAddOnly(completion)
        }
    }

    private static func requestAddOnly(_ completion: @escaping (Bool) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { result in
            completion(result == .authorized || result == .limited)
        }
    }

    private func startWatching() {
        queue.async {
            guard self.observer == nil else { return }
            let watcher = ChangeObserver { [weak self] in
                DispatchQueue.main.async { self?.reload() }
            }
            PHPhotoLibrary.shared().register(watcher)
            self.observer = watcher
        }
    }

    func reload() {
        guard canRead else { return }
        queue.async {
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            options.predicate = NSPredicate(format: "mediaType == %d || mediaType == %d",
                                            PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
            options.fetchLimit = 1000
            let result = PHAsset.fetchAssets(with: options)
            var list: [PHAsset] = []
            list.reserveCapacity(result.count)
            result.enumerateObjects { asset, _, _ in list.append(asset) }
            list.reverse()
            let newest = list.last
            self.thumbnail(for: newest) { thumb in
                DispatchQueue.main.async {
                    self.assets = list
                    self.latestThumbnail = thumb
                    if !self.favoriteOverrides.isEmpty {
                        // Keep only the ♡ taps Photos hasn't caught up with yet.
                        let saved = Dictionary(list.suffix(400).map { ($0.localIdentifier, $0.isFavorite) },
                                               uniquingKeysWith: { first, _ in first })
                        self.favoriteOverrides = self.favoriteOverrides.filter { saved[$0.key] != $0.value }
                    }
                    if self.newestID != newest?.localIdentifier { self.newestID = newest?.localIdentifier }
                }
            }
        }
    }

    private func thumbnail(for asset: PHAsset?, completion: @escaping (UIImage?) -> Void) {
        guard let asset else {
            completion(nil)
            return
        }
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        imageManager.requestImage(for: asset, targetSize: CGSize(width: 160, height: 160),
                                  contentMode: .aspectFill, options: options) { image, _ in
            completion(image)
        }
    }

    // MARK: Viewer helpers

    private static let viewerSize = CGSize(width: 2400, height: 2400)

    private static func viewerOptions() -> PHImageRequestOptions {
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        return options
    }

    /// Loads a screen-sized picture (a quick blurry one first, then the sharp one). Calls back on the main thread.
    func requestImage(for asset: PHAsset, update: @escaping (UIImage?) -> Void) -> PHImageRequestID {
        imageManager.requestImage(for: asset, targetSize: Self.viewerSize, contentMode: .aspectFit,
                                  options: Self.viewerOptions()) { image, _ in
            DispatchQueue.main.async { update(image) }
        }
    }

    /// The Live Photo (picture + its short video) for touch-and-hold playback. Calls back on the main thread.
    func requestLivePhoto(for asset: PHAsset, update: @escaping (PHLivePhoto?) -> Void) -> PHImageRequestID {
        let options = PHLivePhotoRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        return imageManager.requestLivePhoto(for: asset, targetSize: Self.viewerSize, contentMode: .aspectFit,
                                             options: options) { live, _ in
            DispatchQueue.main.async { update(live) }
        }
    }

    /// Loads the photos on each side of the one on screen ahead of time, so swiping is instant.
    func preheat(around id: String?) {
        guard let id, let index = assets.lastIndex(where: { $0.localIdentifier == id }) else { return }
        let wanted = Array(assets[max(0, index - 2)...min(assets.count - 1, index + 2)])
        let stale = cached.filter { !wanted.contains($0) }
        let fresh = wanted.filter { !cached.contains($0) }
        if !stale.isEmpty {
            imageManager.stopCachingImages(for: stale, targetSize: Self.viewerSize, contentMode: .aspectFit,
                                           options: Self.viewerOptions())
        }
        if !fresh.isEmpty {
            imageManager.startCachingImages(for: fresh, targetSize: Self.viewerSize, contentMode: .aspectFit,
                                            options: Self.viewerOptions())
        }
        cached = wanted
    }

    func stopPreheating() {
        imageManager.stopCachingImagesForAllAssets()
        cached = []
    }

    func cancel(_ request: PHImageRequestID) {
        imageManager.cancelImageRequest(request)
    }

    /// A small square picture for the filmstrip.
    func requestThumbnail(for asset: PHAsset, update: @escaping (UIImage?) -> Void) -> PHImageRequestID {
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        return imageManager.requestImage(for: asset, targetSize: CGSize(width: 96, height: 96),
                                         contentMode: .aspectFill, options: options) { image, _ in
            DispatchQueue.main.async { update(image) }
        }
    }

    /// One sharp, screen-sized picture for the editor.
    func requestEditImage(for asset: PHAsset, completion: @escaping (UIImage?) -> Void) {
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .exact
        options.version = .current
        options.isNetworkAccessAllowed = true
        imageManager.requestImage(for: asset, targetSize: CGSize(width: 2048, height: 2048),
                                  contentMode: .aspectFit, options: options) { image, _ in
            DispatchQueue.main.async { completion(image) }
        }
    }

    func requestPlayerItem(for asset: PHAsset, completion: @escaping (AVPlayerItem?) -> Void) {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        imageManager.requestPlayerItem(forVideo: asset, options: options) { item, _ in
            DispatchQueue.main.async { completion(item) }
        }
    }

    /// Copies the original file to a temporary place so it can be shared.
    func exportFile(for asset: PHAsset, completion: @escaping (URL?) -> Void) {
        let finish: (URL?) -> Void = { url in DispatchQueue.main.async { completion(url) } }
        if asset.mediaType == .video {
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            options.version = .current
            options.deliveryMode = .highQualityFormat
            imageManager.requestAVAsset(forVideo: asset, options: options) { avAsset, _, _ in
                guard let source = (avAsset as? AVURLAsset)?.url else { return finish(nil) }
                let target = FileManager.default.temporaryDirectory
                    .appendingPathComponent("Video-\(UUID().uuidString.prefix(6))")
                    .appendingPathExtension(source.pathExtension.isEmpty ? "mov" : source.pathExtension)
                do {
                    try FileManager.default.copyItem(at: source, to: target)
                    finish(target)
                } catch {
                    finish(source)
                }
            }
        } else {
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true
            options.version = .current
            options.deliveryMode = .highQualityFormat
            imageManager.requestImageDataAndOrientation(for: asset, options: options) { data, uti, _, _ in
                guard let data else { return finish(nil) }
                let ext = uti.flatMap { UTType($0)?.preferredFilenameExtension } ?? "jpg"
                let target = FileManager.default.temporaryDirectory
                    .appendingPathComponent("Photo-\(UUID().uuidString.prefix(6))")
                    .appendingPathExtension(ext)
                do {
                    try data.write(to: target)
                    finish(target)
                } catch {
                    finish(nil)
                }
            }
        }
    }

    // MARK: The ⋯ menu

    func loadAlbums() {
        guard canRead else { return }
        queue.async {
            let result = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
            var list: [Album] = []
            result.enumerateObjects { collection, _, _ in
                if collection.canPerform(.addContent) {
                    list.append(Album(id: collection.localIdentifier, title: collection.localizedTitle ?? "Album"))
                }
            }
            list.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
            DispatchQueue.main.async { self.albums = list }
        }
    }

    func add(_ asset: PHAsset, to album: Album, completion: @escaping (Bool) -> Void) {
        guard let collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [album.id], options: nil).firstObject else {
            return completion(false)
        }
        change({
            let request = PHAssetCollectionChangeRequest(for: collection)
            request?.addAssets([asset] as NSArray)
        }, completion)
    }

    func addToNewAlbum(_ asset: PHAsset, title: String, completion: @escaping (Bool) -> Void) {
        change({
            let request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
            request.addAssets([asset] as NSArray)
        }) { ok in
            if ok { self.loadAlbums() }
            completion(ok)
        }
    }

    /// Moves it to Photos' Hidden album.
    func hide(_ asset: PHAsset, completion: @escaping (Bool) -> Void) {
        change({ PHAssetChangeRequest(for: asset).isHidden = true }, completion)
    }

    func setDate(_ date: Date, for asset: PHAsset, completion: @escaping (Bool) -> Void) {
        change({ PHAssetChangeRequest(for: asset).creationDate = date }, completion)
    }

    func removeLocation(of asset: PHAsset, completion: @escaping (Bool) -> Void) {
        setLocation(nil, for: asset, completion: completion)
    }

    func setLocation(_ location: CLLocation?, for asset: PHAsset, completion: @escaping (Bool) -> Void) {
        change({ PHAssetChangeRequest(for: asset).location = location }, completion)
    }

    /// Puts the photo (or video) on the clipboard, ready to paste in Messages, Notes…
    func copyToClipboard(_ asset: PHAsset, completion: @escaping (Bool) -> Void) {
        if asset.mediaType == .video {
            exportFile(for: asset) { url in
                guard let url, let data = try? Data(contentsOf: url) else { return completion(false) }
                let type = UTType(filenameExtension: url.pathExtension) ?? .quickTimeMovie
                UIPasteboard.general.setData(data, forPasteboardType: type.identifier)
                completion(true)
            }
        } else {
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true
            options.version = .current
            options.deliveryMode = .highQualityFormat
            imageManager.requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
                DispatchQueue.main.async {
                    guard let data, let image = UIImage(data: data) else { return completion(false) }
                    UIPasteboard.general.image = image
                    completion(true)
                }
            }
        }
    }

    /// A second copy in the library, with the same date and place.
    func duplicate(_ asset: PHAsset, completion: @escaping (Bool) -> Void) {
        let date = asset.creationDate
        let location = asset.location
        if asset.mediaType == .video {
            exportFile(for: asset) { url in
                guard let url else { return completion(false) }
                let ownCopy = url.path.hasPrefix(FileManager.default.temporaryDirectory.path)
                self.change({
                    let request = PHAssetCreationRequest.forAsset()
                    let options = PHAssetResourceCreationOptions()
                    options.shouldMoveFile = ownCopy
                    request.addResource(with: .video, fileURL: url, options: options)
                    request.creationDate = date
                    request.location = location
                }, completion)
            }
        } else {
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true
            options.version = .current
            options.deliveryMode = .highQualityFormat
            imageManager.requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
                guard let data else { return DispatchQueue.main.async { completion(false) } }
                self.change({
                    let request = PHAssetCreationRequest.forAsset()
                    request.addResource(with: .photo, data: data, options: nil)
                    request.creationDate = date
                    request.location = location
                }, completion)
            }
        }
    }

    /// Runs a library change; iOS may ask you to allow it. Calls back on the main thread.
    private func change(_ block: @escaping () -> Void, _ completion: @escaping (Bool) -> Void) {
        PHPhotoLibrary.shared().performChanges(block) { ok, _ in
            DispatchQueue.main.async { completion(ok) }
        }
    }

    // MARK: Info panel

    struct Details {
        var filename: String?
        var make: String?
        var model: String?
        var lens: String?
        var format: String?
        var codec: String?
        var fileSize: Int?
        var iso: Int?
        var focal35: Int?
        var digitalZoom: Double?
        var aperture: Double?
        var shutter: Double?
        var bias: Double?
        var fps: Double?
    }

    /// "IMG_1691" (the original file's name without its extension).
    private static func filename(of asset: PHAsset) -> String? {
        let resources = PHAssetResource.assetResources(for: asset)
        let original = resources.first { $0.type == .photo || $0.type == .video } ?? resources.first
        guard let name = original?.originalFilename, !name.isEmpty else { return nil }
        return (name as NSString).deletingPathExtension
    }

    private static func codecName(_ code: FourCharCode) -> String? {
        switch code {
        case kCMVideoCodecType_HEVC, kCMVideoCodecType_HEVCWithAlpha: return "HEVC"
        case kCMVideoCodecType_H264: return "H.264"
        case kCMVideoCodecType_AppleProRes422, kCMVideoCodecType_AppleProRes422HQ, kCMVideoCodecType_AppleProRes422LT,
             kCMVideoCodecType_AppleProRes422Proxy, kCMVideoCodecType_AppleProRes4444, kCMVideoCodecType_AppleProRes4444XQ:
            return "ProRes"
        default: return nil
        }
    }

    /// Camera, lens and exposure from a video's QuickTime metadata.
    private static func videoDetails(_ urlAsset: AVURLAsset, into details: inout Details) async {
        if let track = try? await urlAsset.loadTracks(withMediaType: .video).first {
            if let rate = try? await track.load(.nominalFrameRate) { details.fps = Double(rate) }
            if let format = try? await track.load(.formatDescriptions).first {
                details.codec = codecName(CMFormatDescriptionGetMediaSubType(format))
            }
        }
        guard let items = try? await urlAsset.load(.metadata) else { return }
        for item in items {
            let key = (item.identifier?.rawValue ?? "").lowercased()
            func text() async -> String? { try? await item.load(.stringValue) }
            func number() async -> Double? {
                if let value = try? await item.load(.numberValue) { return value.doubleValue }
                return (await text()).flatMap(Double.init)
            }
            if key.hasSuffix("quicktime.make") || key.hasSuffix("/make") || key == AVMetadataIdentifier.commonIdentifierMake.rawValue.lowercased() {
                if details.make == nil { details.make = await text() }
            } else if key.hasSuffix("quicktime.model") || key.hasSuffix("/model") || key == AVMetadataIdentifier.commonIdentifierModel.rawValue.lowercased() {
                if details.model == nil { details.model = await text() }
            } else if key.contains("camera.lens_model") {
                details.lens = await text()
            } else if key.contains("camera.focal_length.35mm_equivalent") {
                details.focal35 = (await number()).map { Int($0.rounded()) }
            }
        }
    }

    /// Camera, lens and exposure settings from the file (EXIF), or frame rate for a video.
    func loadDetails(for asset: PHAsset, completion: @escaping (Details) -> Void) {
        if asset.mediaType == .video {
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            options.version = .original
            imageManager.requestAVAsset(forVideo: asset, options: options) { avAsset, _, _ in
                var details = Details()
                details.filename = Self.filename(of: asset)
                guard let urlAsset = avAsset as? AVURLAsset else {
                    return DispatchQueue.main.async { completion(details) }
                }
                details.fileSize = (try? urlAsset.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
                details.format = urlAsset.url.pathExtension.uppercased()
                let found = details
                Task {
                    var result = found
                    await Self.videoDetails(urlAsset, into: &result)
                    let final = result
                    await MainActor.run { completion(final) }
                }
            }
        } else {
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true
            options.version = .original
            options.deliveryMode = .highQualityFormat
            imageManager.requestImageDataAndOrientation(for: asset, options: options) { data, uti, _, _ in
                var details = Details()
                details.filename = Self.filename(of: asset)
                if let data {
                    details.fileSize = data.count
                    details.format = uti.flatMap { UTType($0)?.preferredFilenameExtension?.uppercased() }
                    if let source = CGImageSourceCreateWithData(data as CFData, nil),
                       let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
                        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
                        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
                        details.make = tiff[kCGImagePropertyTIFFMake] as? String
                        details.model = tiff[kCGImagePropertyTIFFModel] as? String
                        details.lens = exif[kCGImagePropertyExifLensModel] as? String
                        details.iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first?.intValue
                        details.focal35 = (exif[kCGImagePropertyExifFocalLenIn35mmFilm] as? NSNumber)?.intValue
                        details.digitalZoom = (exif[kCGImagePropertyExifDigitalZoomRatio] as? NSNumber)?.doubleValue
                        details.aperture = (exif[kCGImagePropertyExifFNumber] as? NSNumber)?.doubleValue
                        details.shutter = (exif[kCGImagePropertyExifExposureTime] as? NSNumber)?.doubleValue
                        details.bias = (exif[kCGImagePropertyExifExposureBiasValue] as? NSNumber)?.doubleValue
                    }
                }
                DispatchQueue.main.async { completion(details) }
            }
        }
    }

    func isFavorite(_ asset: PHAsset) -> Bool {
        favoriteOverrides[asset.localIdentifier] ?? asset.isFavorite
    }

    /// The heart fills at once; Photos saves it in the background.
    func toggleFavorite(_ asset: PHAsset) {
        let id = asset.localIdentifier
        let value = !isFavorite(asset)
        favoriteOverrides[id] = value
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest(for: asset).isFavorite = value
        }) { ok, _ in
            if !ok { DispatchQueue.main.async { self.favoriteOverrides[id] = nil } }
        }
    }

    /// iOS asks the user to confirm.
    func delete(_ asset: PHAsset, completion: @escaping (Bool) -> Void) {
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.deleteAssets([asset] as NSArray)
        }) { ok, _ in
            DispatchQueue.main.async { completion(ok) }
        }
    }
}

private final class ChangeObserver: NSObject, PHPhotoLibraryChangeObserver {
    private let onChange: () -> Void

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
    }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        onChange()
    }
}
