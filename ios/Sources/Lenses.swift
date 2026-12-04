import AVFoundation
import Foundation

/// The physical cameras we use directly. We never open Apple's "virtual"
/// multi-camera device, because that is what drags the broken lens in.
enum LensKind: String, CaseIterable, Identifiable {
    case ultraWide, wide, telephoto, front

    var id: String { rawValue }

    var name: String {
        switch self {
        case .ultraWide: return "Ultra Wide"
        case .wide: return "Wide (main)"
        case .telephoto: return "Telephoto"
        case .front: return "Front"
        }
    }

    var isBack: Bool { self != .front }

    private var deviceType: AVCaptureDevice.DeviceType {
        switch self {
        case .ultraWide: return .builtInUltraWideCamera
        case .wide, .front: return .builtInWideAngleCamera
        case .telephoto: return .builtInTelephotoCamera
        }
    }

    func device() -> AVCaptureDevice? {
        let position: AVCaptureDevice.Position = isBack ? .back : .front
        if let direct = AVCaptureDevice.default(deviceType, for: .video, position: position) {
            return direct
        }
        // If iOS hides a lens on its own, it can still be reachable through
        // the multi-camera device it belongs to.
        guard isBack else { return nil }
        let virtualTypes: [AVCaptureDevice.DeviceType] = [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera]
        for virtualType in virtualTypes {
            if let virtual = AVCaptureDevice.default(virtualType, for: .video, position: .back),
               let member = virtual.constituentDevices.first(where: { $0.deviceType == deviceType }) {
                return member
            }
        }
        return nil
    }

    /// Every camera iOS reports, for the info panel.
    static func diagnostics() -> [String] {
        let types: [AVCaptureDevice.DeviceType] = [
            .builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera,
            .builtInDualCamera, .builtInDualWideCamera, .builtInTripleCamera, .builtInTrueDepthCamera,
        ]
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified)
        return discovery.devices.map { device in
            let side = device.position == .front ? "Front" : "Back"
            let type = device.deviceType.rawValue.replacingOccurrences(of: "AVCaptureDeviceTypeBuiltIn", with: "")
            return "\(side) · \(type) · \(device.localizedName)"
        }
    }

    /// Zoom value shown in the UI for each lens (wide = 1x).
    /// Read from the phone's own lens switch-over points; this only looks the
    /// device up, it does not open any camera.
    static func computeBases() -> [LensKind: CGFloat] {
        var bases: [LensKind: CGFloat] = [.ultraWide: 0.5, .wide: 1, .telephoto: 3, .front: 1]
        if let triple = AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back) {
            let f = triple.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
            if f.count >= 2, f[0] > 0 {
                bases[.ultraWide] = 1 / f[0]
                bases[.telephoto] = f[1] / f[0]
            }
        } else if let dual = AVCaptureDevice.default(.builtInDualCamera, for: .video, position: .back) {
            let f = dual.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
            if let first = f.first { bases[.telephoto] = first }
        } else if let dualWide = AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back) {
            let f = dualWide.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
            if let first = f.first, first > 0 { bases[.ultraWide] = 1 / first }
        }
        return bases
    }
}

/// The two modes, in Apple's order.
enum CaptureMode: String, CaseIterable, Identifiable {
    case video = "VIDEO"
    case photo = "PHOTO"

    var id: String { rawValue }
    var isVideo: Bool { self == .video }
}

/// File type of photos.
enum PhotoFormat: String, CaseIterable {
    case heif = "HEIF"
    case jpeg = "JPEG"
    case raw = "RAW"

    var title: String {
        switch self {
        case .heif: return "HEIF · High Efficiency"
        case .jpeg: return "JPEG · Most Compatible"
        case .raw: return "Apple ProRAW"
        }
    }
}

/// How much processing each photo gets: more detail, or a faster shutter.
enum PhotoQuality: String, CaseIterable {
    case max = "MAX"
    case balanced = "BAL"
    case fast = "FAST"

    var title: String {
        switch self {
        case .max: return "Maximum"
        case .balanced: return "Balanced"
        case .fast: return "Fastest"
        }
    }

    var av: AVCapturePhotoOutput.QualityPrioritization {
        switch self {
        case .max: return .quality
        case .balanced: return .balanced
        case .fast: return .speed
        }
    }

    var next: PhotoQuality {
        switch self {
        case .max: return .balanced
        case .balanced: return .fast
        case .fast: return .max
        }
    }
}

enum PhotoAspect: String, CaseIterable {
    case fourThree = "4:3"
    case square = "1:1"
    case wide = "16:9"

    /// Width / height of the preview in portrait.
    var portraitRatio: CGFloat {
        switch self {
        case .fourThree: return 3.0 / 4.0
        case .square: return 1
        case .wide: return 9.0 / 16.0
        }
    }

    /// Long side ÷ short side of the saved photo.
    var longToShort: CGFloat {
        switch self {
        case .fourThree: return 4.0 / 3.0
        case .square: return 1
        case .wide: return 16.0 / 9.0
        }
    }

    var next: PhotoAspect {
        switch self {
        case .fourThree: return .square
        case .square: return .wide
        case .wide: return .fourThree
        }
    }
}

struct VideoSpec: Equatable {
    var resolution: VideoResolution
    var fps: Int
    var hdr: Bool

    var label: String { "\(resolution.rawValue) · \(fps)" + (hdr ? " · HDR" : "") }
}

enum VideoResolution: String, CaseIterable {
    case hd = "HD"
    case uhd = "4K"

    var width: Int32 { self == .hd ? 1920 : 3840 }
    var height: Int32 { self == .hd ? 1080 : 2160 }
}

/// One way of running a lens. Ordered from best quality to "safest" for a damaged lens.
struct CaptureProfile: Identifiable, Hashable {
    enum Resolution: Hashable { case max, p1080, p720 }
    enum Focus: Hashable { case auto, locked }
    enum Quality: Hashable {
        case best, balanced, fast
        var av: AVCapturePhotoOutput.QualityPrioritization {
            switch self {
            case .best: return .quality
            case .balanced: return .balanced
            case .fast: return .speed
            }
        }
    }

    let id: String
    let name: String
    let detail: String
    let resolution: Resolution
    let focus: Focus
    let quality: Quality

    static let all: [CaptureProfile] = [
        CaptureProfile(id: "full", name: "Full quality",
                       detail: "Highest resolution · autofocus · full Apple processing",
                       resolution: .max, focus: .auto, quality: .best),
        CaptureProfile(id: "full-fixed", name: "Full · fixed focus",
                       detail: "Highest resolution · focus motor stays still",
                       resolution: .max, focus: .locked, quality: .balanced),
        CaptureProfile(id: "full-fast", name: "Full · fast",
                       detail: "Highest resolution · fixed focus · light processing",
                       resolution: .max, focus: .locked, quality: .fast),
        CaptureProfile(id: "hd", name: "HD mode",
                       detail: "1080p sensor mode · autofocus (like WhatsApp)",
                       resolution: .p1080, focus: .auto, quality: .balanced),
        CaptureProfile(id: "hd-fixed", name: "HD · fixed focus",
                       detail: "1080p sensor mode · focus motor stays still",
                       resolution: .p1080, focus: .locked, quality: .fast),
        CaptureProfile(id: "safe", name: "Safe mode",
                       detail: "720p sensor mode · fixed focus · lightest load",
                       resolution: .p720, focus: .locked, quality: .fast),
    ]
}

/// Remembers the user's settings and which mode each lens uses ("off" = never open it).
final class LensStore: ObservableObject {
    static let offID = "off"

    @Published private(set) var choices: [LensKind: String]
    @Published var mirrorFront: Bool { didSet { save(mirrorFront, "mirrorFront") } }
    @Published var showInfo: Bool { didSet { save(showInfo, "showInfo") } }
    @Published var grid: Bool { didSet { save(grid, "grid") } }
    @Published var hdrVideo: Bool { didSet { save(hdrVideo, "hdrVideo") } }
    @Published var videoResolution: VideoResolution { didSet { save(videoResolution.rawValue, "videoResolution") } }
    @Published var videoFPS: Int { didSet { save(videoFPS, "videoFPS") } }
    @Published var photoAspect: PhotoAspect { didSet { save(photoAspect.rawValue, "photoAspect") } }
    @Published var enhancedStabilization: Bool { didSet { save(enhancedStabilization, "enhancedStabilization") } }
    @Published var photoFormat: PhotoFormat { didSet { save(photoFormat.rawValue, "photoFormat") } }
    @Published var photoQuality: PhotoQuality { didSet { save(photoQuality.rawValue, "photoQuality") } }
    @Published var livePhoto: Bool { didSet { save(livePhoto, "livePhoto") } }
    /// Apple's "Prioritize Faster Shooting": lighter processing when you shoot quickly.
    @Published var fasterShooting: Bool { didSet { save(fasterShooting, "fasterShooting") } }
    /// Straightens the Ultra Wide's curved edges.
    @Published var lensCorrection: Bool { didSet { save(lensCorrection, "lensCorrection") } }
    /// Adds where you were to photos and videos, like Apple's Camera.
    @Published var saveLocation: Bool { didSet { save(saveLocation, "saveLocation") } }
    /// The level line that turns yellow when the phone is straight.
    @Published var showLevel: Bool { didSet { save(showLevel, "showLevel") } }
    /// Shows an "Open" button when the camera sees a QR code.
    @Published var scanCodes: Bool { didSet { save(scanCodes, "scanCodes") } }
    /// 1×–3× on the Ultra Wide: several frames are merged into one cleaner, sharper photo.
    @Published var sharperZoom: Bool { didSet { save(sharperZoom, "sharperZoom") } }
    /// At 3×, a subject too close for the telephoto is filmed by the Ultra Wide (which focuses close).
    @Published var autoMacro: Bool { didSet { save(autoMacro, "autoMacro") } }
    /// Self-timer in seconds (0 = off). Not remembered between launches, like Apple's Camera.
    @Published var photoTimer = 0

    init() {
        let defaults = UserDefaults.standard
        var loaded: [LensKind: String] = [:]
        for lens in LensKind.allCases {
            loaded[lens] = defaults.string(forKey: "lens.\(lens.rawValue)") ?? CaptureProfile.all[0].id
        }
        choices = loaded
        mirrorFront = defaults.object(forKey: "mirrorFront") as? Bool ?? true
        showInfo = defaults.bool(forKey: "showInfo")
        grid = defaults.bool(forKey: "grid")
        hdrVideo = defaults.bool(forKey: "hdrVideo")
        videoResolution = VideoResolution(rawValue: defaults.string(forKey: "videoResolution") ?? "") ?? .hd
        videoFPS = defaults.object(forKey: "videoFPS") as? Int ?? 30
        photoAspect = PhotoAspect(rawValue: defaults.string(forKey: "photoAspect") ?? "") ?? .fourThree
        enhancedStabilization = defaults.bool(forKey: "enhancedStabilization")
        photoFormat = PhotoFormat(rawValue: defaults.string(forKey: "photoFormat") ?? "") ?? .heif
        photoQuality = PhotoQuality(rawValue: defaults.string(forKey: "photoQuality") ?? "") ?? .max
        livePhoto = defaults.bool(forKey: "livePhoto")
        fasterShooting = defaults.object(forKey: "fasterShooting") as? Bool ?? true
        lensCorrection = defaults.object(forKey: "lensCorrection") as? Bool ?? true
        saveLocation = defaults.object(forKey: "saveLocation") as? Bool ?? true
        showLevel = defaults.object(forKey: "showLevel") as? Bool ?? true
        scanCodes = defaults.object(forKey: "scanCodes") as? Bool ?? true
        sharperZoom = defaults.object(forKey: "sharperZoom") as? Bool ?? true
        autoMacro = defaults.object(forKey: "autoMacro") as? Bool ?? true
    }

    /// HD ↔ 4K (one tap), separate from the frame rate.
    func toggleVideoResolution() {
        videoResolution = videoResolution == .hd ? .uhd : .hd
    }

    /// 24 → 30 → 60 fps (one tap), separate from the resolution.
    func cycleVideoFPS() {
        let rates = [24, 30, 60]
        let index = rates.firstIndex(of: videoFPS) ?? 0
        videoFPS = rates[(index + 1) % rates.count]
    }

    private func save(_ value: Any, _ key: String) {
        UserDefaults.standard.set(value, forKey: key)
    }

    func profile(for lens: LensKind) -> CaptureProfile? {
        guard let id = choices[lens], id != Self.offID else { return nil }
        return CaptureProfile.all.first { $0.id == id } ?? CaptureProfile.all[0]
    }

    func setProfile(_ profile: CaptureProfile?, for lens: LensKind) {
        let id = profile?.id ?? Self.offID
        choices[lens] = id
        UserDefaults.standard.set(id, forKey: "lens.\(lens.rawValue)")
    }
}
