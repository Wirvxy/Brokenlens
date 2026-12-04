import AVFoundation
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

    func toggleFavorite(_ asset: PHAsset) {
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest(for: asset).isFavorite = !asset.isFavorite
        }, completionHandler: nil)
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
