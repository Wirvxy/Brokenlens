import AVFoundation
import CoreLocation
import ImageIO
import Observation
import Photos
import UIKit

/// What the camera should be doing right now.
struct CapturePlan: Equatable {
    let lens: LensKind
    let profile: CaptureProfile
    let deviceZoom: CGFloat
    let mirror: Bool
    let mode: CaptureMode
    let video: VideoSpec
    /// The Ultra Wide stands in for the missing main lens: run it in its sharpest sensor mode.
    let sharpCrop: Bool
    let audio: Bool
    /// Lens Lab only: send live frames to the frame checker.
    let monitor: Bool
    let torch: AVCaptureDevice.TorchMode
    let enhancedStabilization: Bool
    let format: PhotoFormat
    let live: Bool
    let lensCorrection: Bool
    let fastShooting: Bool
    /// Photo mode: look for QR codes in the picture.
    let scanCodes: Bool
    /// Auto Macro (telephoto, Photo mode): live frames go to the blur check.
    let focusCheck: Bool

    /// True when only zoom / torch / HEIF↔JPEG differ, which can change without rebuilding the session.
    func sameSetup(as other: CapturePlan) -> Bool {
        guard lens == other.lens, profile == other.profile, mirror == other.mirror, mode == other.mode,
              sharpCrop == other.sharpCrop, audio == other.audio, monitor == other.monitor,
              lensCorrection == other.lensCorrection else { return false }
        if mode.isVideo {
            return video == other.video && enhancedStabilization == other.enhancedStabilization
        }
        return live == other.live && (format == .raw) == (other.format == .raw) && fastShooting == other.fastShooting
            && scanCodes == other.scanCodes && focusCheck == other.focusCheck
    }
}

/// Runs the capture session. UI state is observed per property (@Observable), so a
/// zoom change only redraws the zoom buttons, not the whole screen.
@Observable
final class CameraManager {
    // MARK: UI state (main thread only)
    private(set) var authorization: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    private(set) var ready = false
    private(set) var hardwareLenses: [LensKind] = []
    private(set) var bases: [LensKind: CGFloat] = [.ultraWide: 0.5, .wide: 1, .telephoto: 3, .front: 1]
    private(set) var activeLens: LensKind?
    private(set) var activeProfile: CaptureProfile?
    private(set) var activeVideo: VideoSpec?
    private(set) var mode: CaptureMode = .photo
    private(set) var zoom: CGFloat = 1
    private(set) var isFront = false
    private(set) var previewAspect: CGFloat = 3.0 / 4.0
    private(set) var flashSupported = false
    private(set) var torchSupported = false
    private(set) var liveSupported = false
    private(set) var rawSupported = false
    var flashMode: AVCaptureDevice.FlashMode = .off
    private(set) var torchMode: AVCaptureDevice.TorchMode = .off
    /// Exposure compensation from the controls card (stays until you change it).
    private(set) var exposureBias: Float = 0
    /// The sun next to the focus square (resets on the next tap, like Apple's Camera).
    private(set) var tapBias: Float = 0
    /// Goes up when the focus square should disappear (the scene changed or the lens switched).
    private(set) var focusResets = 0
    private(set) var aeafLocked = false
    private(set) var switching = false
    private(set) var isRecording = false
    private(set) var recordingStarted: Date?
    private(set) var countdown: Int?
    /// The photo just taken, shown until the camera roll has it.
    private(set) var thumbnail: UIImage?
    private(set) var toast: String?
    private(set) var blink = false
    private(set) var noWorkingCamera = false
    private(set) var labActive = false
    private(set) var infoLine = ""
    /// The QR code in the picture right now (cleared a moment after it leaves the frame).
    private(set) var detectedCode: DetectedCode?
    /// QuickTake: filming from Photo mode while you hold the shutter.
    private(set) var quickTaking = false
    /// QuickTake slid to the lock: it keeps filming after you let go.
    private(set) var quickLocked = false
    /// Photos taken so far in a burst (slide the shutter left).
    private(set) var burstCount = 0
    /// Auto Macro: the Ultra Wide is making 3× (same framing, yellow flower) because the subject is too close for the telephoto.
    private(set) var macroActive = false
    /// "Show camera info on screen": live focus reading (to see what Auto Macro sees).
    private(set) var focusReadout = ""
    var statusLine = ""

    let session = AVCaptureSession()
    let store: LensStore
    let library: PhotoLibrary

    /// True when iOS doesn't offer the main (1×) lens to apps at all.
    var mainLensMissing: Bool { ready && !hardwareLenses.contains(.wide) }

    /// Speed of animated zooms, in doublings per second.
    static let rampRate: Float = 7

    // MARK: Session-queue state
    private let sessionQueue = DispatchQueue(label: "brokenlens.session", qos: .userInitiated)
    private let frameQueue = DispatchQueue(label: "brokenlens.frames")
    private let photoOutput = AVCapturePhotoOutput()
    private let movieOutput = AVCaptureMovieFileOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let metadataOutput = AVCaptureMetadataOutput()
    private let codeScanner = CodeScanner()
    private let metadataQueue = DispatchQueue(label: "brokenlens.codes")
    /// Where you are, for tagging photos (only while the camera is open and the setting is on).
    private let locator = LocationTagger()
    private let monitor = FrameMonitor()
    private let generationLock = NSLock()
    @ObservationIgnored private var devices: [LensKind: AVCaptureDevice] = [:]
    @ObservationIgnored private var deviceInput: AVCaptureDeviceInput?
    @ObservationIgnored private var audioInput: AVCaptureDeviceInput?
    @ObservationIgnored private var configuredPlan: CapturePlan?
    @ObservationIgnored private var sessionBias: Float = 0
    @ObservationIgnored private var captureDelegates: [Int64: NSObject] = [:]
    @ObservationIgnored private var movieDelegate: MovieRecordingDelegate?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var pressureObservation: NSKeyValueObservation?
    /// Session queue only. Goes up after a camera error in photo mode so the camera heals itself:
    /// 1 = no responsive capture / fast-capture priority and the normal (lighter) sensor mode.
    @ObservationIgnored private var photoSafeLevel = 0

    // MARK: Main-thread helpers
    @ObservationIgnored private var appliedPlan: CapturePlan?
    @ObservationIgnored private var wantsStart = false
    @ObservationIgnored private var autoFallback = true
    @ObservationIgnored private var pinchBase: CGFloat = 1
    @ObservationIgnored private var pinching = false
    @ObservationIgnored private var holdLens: LensKind?
    @ObservationIgnored private var pendingZoom: CGFloat?
    @ObservationIgnored private var bridgeWork: DispatchWorkItem?
    @ObservationIgnored private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    @ObservationIgnored private var previewObservation: NSKeyValueObservation?
    @ObservationIgnored private var toastWork: DispatchWorkItem?
    @ObservationIgnored private var countdownTask: Task<Void, Never>?
    @ObservationIgnored private weak var previewLayer: AVCaptureVideoPreviewLayer?
    @ObservationIgnored private var codeClear: DispatchWorkItem?
    @ObservationIgnored private var quickPending = false
    @ObservationIgnored private var burstTask: Task<Void, Never>?
    @ObservationIgnored private var macroTimer: Timer?
    @ObservationIgnored private var macroOffByUser = false
    @ObservationIgnored private var nearSince: Date?
    @ObservationIgnored private var manualMacro = false
    @ObservationIgnored private var focusSamples: [FocusSample] = []
    @ObservationIgnored private var farSince: Date?
    @ObservationIgnored private var macroEnteredAt: Date?
    @ObservationIgnored private var macroCooldownUntil = Date.distantPast
    @ObservationIgnored private var macroExits: [Date] = []
    @ObservationIgnored private var sharpSince: Date?
    /// Auto Macro handed back to the 3× lens by itself (or you tapped the yellow flower): when,
    /// to learn whether that happened too early or too late.
    @ObservationIgnored private var autoExitAt: Date?
    @ObservationIgnored private var manualExitAt: Date?
    /// The 3× blur check was running when the camera hit an error: it stays off until the app restarts.
    @ObservationIgnored private var focusCheckOff = false
    /// Where the Ultra Wide's focus settles while you use it normally (to learn "far away" for this lens).
    @ObservationIgnored private var wideFocusLog: [Float] = []
    @ObservationIgnored private var wideFocusNew = 0
    /// The Ultra Wide's focus position for far-away things: about 0.84 on the 13 Pro (1.0 is past infinity).
    @ObservationIgnored private var wideFar: Float = {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: "macro.wideFar") == nil ? 0.84 : defaults.float(forKey: "macro.wideFar")
    }()
    /// Learned nudge to the switch-back point (+ = wait until farther away).
    @ObservationIgnored private var macroReturnBias: Float = UserDefaults.standard.float(forKey: "macro.returnBias")
    /// The 3× sharpness readings of the last second (nil = too plain to judge).
    @ObservationIgnored private var sharpSamples: [(time: Date, value: Double?)] = []
    @ObservationIgnored private var tickLens: LensKind?
    @ObservationIgnored private var lensSince = Date()

    private struct Configured {
        let aspect: CGFloat
        let flash: Bool
        let torch: Bool
        var live: Bool
        var raw: Bool
        /// What really got switched on (checked after the new setup is committed).
        var liveOn = false
        var rawOn = false
        let video: VideoSpec?
        let info: String
    }

    private enum Outcome {
        case skipped
        case fast
        case configured(Configured)
        case failed
    }

    init(store: LensStore, library: PhotoLibrary) {
        self.store = store
        self.library = library

        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(monitor, queue: frameQueue)
        metadataOutput.setMetadataObjectsDelegate(codeScanner, queue: metadataQueue)
        codeScanner.onCode = { [weak self] text in
            DispatchQueue.main.async { self?.sawCode(text) }
        }

        // Looking cameras up can be slow on a phone with a damaged lens,
        // so do it once, off the main thread, and reuse the results.
        sessionQueue.async {
            var found: [LensKind: AVCaptureDevice] = [:]
            for lens in LensKind.allCases {
                if let device = lens.device() { found[lens] = device }
            }
            let bases = LensKind.computeBases()
            self.devices = found
            DispatchQueue.main.async {
                self.bases = bases
                self.hardwareLenses = LensKind.allCases.filter { found[$0] != nil }
                self.ready = true
                if self.wantsStart { self.start() }
            }
        }

        let center = NotificationCenter.default
        center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: .main) { [weak self] note in
            guard let self else { return }
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            var text = error.map { "Camera error \($0.code)" } ?? "Camera error"
            if let inner = error?.userInfo[NSUnderlyingErrorKey] as? NSError { text += " (\(inner.code))" }
            let message = text
            if self.appliedPlan?.focusCheck == true, !self.focusCheckOff {
                // The 3× blur check was running: rebuild without it (and in the lighter photo setup).
                // Auto Macro then goes by the focus alone, and the info line says so.
                self.focusCheckOff = true
                self.sessionQueue.async {
                    if self.photoSafeLevel < 1 { self.photoSafeLevel = 1 }
                    self.configuredPlan = nil
                    DispatchQueue.main.async { self.applyCurrentPlan() }
                }
                return
            }
            self.sessionQueue.async {
                let photoPlan = self.configuredPlan?.mode == .photo ? self.configuredPlan : nil
                if photoPlan != nil, self.photoSafeLevel < 1 {
                    // Step 1: rebuild once in the lighter, safer photo setup.
                    self.photoSafeLevel = 1
                    self.configuredPlan = nil
                    DispatchQueue.main.async { self.applyCurrentPlan() }
                    return
                }
                if let plan = photoPlan, plan.live || plan.format == .raw {
                    // Step 2: this lens can't do Live / RAW here: turn it off rather than keep failing.
                    DispatchQueue.main.async {
                        let feature = plan.live ? "Live Photo" : "RAW"
                        if plan.live { self.store.livePhoto = false }
                        if plan.format == .raw { self.store.photoFormat = .heif }
                        self.showToast("\(feature) isn't working on the \(plan.lens.name) · turned off")
                        self.settingsChanged()
                    }
                    return
                }
                DispatchQueue.main.async { self.showToast(message + " · restarting") }
                if !self.session.isRunning { self.session.startRunning() }
            }
        }
        center.addObserver(forName: AVCaptureDevice.subjectAreaDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.resetFocusToContinuous()
        }

        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.macroTick() }
        RunLoop.main.add(timer, forMode: .common)
        macroTimer = timer
    }

    // MARK: - Zoom / lens mapping

    func base(_ lens: LensKind) -> CGFloat { bases[lens] ?? 1 }

    var usableBackLenses: [LensKind] {
        [LensKind.ultraWide, .wide, .telephoto]
            .filter { hardwareLenses.contains($0) && store.profile(for: $0) != nil }
            .sorted { base($0) < base($1) }
    }

    var zoomRange: ClosedRange<CGFloat> {
        if isFront { return 1...2 }
        let usable = usableBackLenses
        guard let low = usable.first.map(base), let high = usable.last.map(base) else { return 1...1 }
        let top: CGFloat = usable.contains(.telephoto) ? 15 : min(15, high * 10)
        // A lens can't be swapped mid-recording, so stay on the one that's filming.
        if isRecording, let active = activeLens, active.isBack {
            let floor = base(active)
            return floor...max(floor, top)
        }
        return low...max(low, top)
    }

    /// The round buttons (.5, 1, 3): 1× is always offered, even when another lens has to make it.
    var zoomPresets: [CGFloat] {
        guard !isFront else { return [] }
        let range = zoomRange
        var presets = Set(hardwareLenses.filter(\.isBack).map(base))
        presets.insert(1)
        return presets.filter { range.contains($0) }.sorted()
    }

    /// e.g. "using the Ultra Wide" when the main lens can't be used.
    var servingNote: String? {
        guard !isFront, let active = activeLens else { return nil }
        let natural = hardwareLenses.filter(\.isBack).sorted { base($0) < base($1) }.last { base($0) <= zoom + 0.01 }
        guard let natural, natural != active else { return nil }
        return "using the \(active.name)"
    }

    private func backLens(for zoom: CGFloat) -> LensKind? {
        let usable = usableBackLenses
        return usable.last { base($0) <= zoom + 0.01 } ?? usable.first
    }

    private func makePlan(lens: LensKind, profile: CaptureProfile, deviceZoom: CGFloat,
                          mode planMode: CaptureMode, monitor: Bool) -> CapturePlan {
        let photo = planMode == .photo && !monitor
        let format: PhotoFormat = photo ? store.photoFormat : .heif
        let live = photo && store.livePhoto && format != .raw
        let micAllowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        return CapturePlan(
            lens: lens, profile: profile, deviceZoom: deviceZoom,
            mirror: lens == .front && store.mirrorFront,
            mode: planMode,
            // QuickTake films HD 30 like Apple's; the Video mode uses your choice.
            video: quickTaking && mode == .photo
                ? VideoSpec(resolution: .hd, fps: 30, hdr: false)
                : VideoSpec(resolution: store.videoResolution, fps: store.videoFPS, hdr: store.hdrVideo),
            sharpCrop: lens == .ultraWide && !hardwareLenses.contains(.wide),
            audio: (planMode.isVideo || live) && micAllowed,
            monitor: monitor,
            torch: planMode.isVideo && lens.isBack ? torchMode : .off,
            enhancedStabilization: store.enhancedStabilization && !(quickTaking && mode == .photo),
            format: format,
            live: live,
            lensCorrection: store.lensCorrection,
            fastShooting: store.fasterShooting,
            scanCodes: photo && store.scanCodes,
            focusCheck: photo && lens == .telephoto && store.autoMacro && usableBackLenses.contains(.ultraWide)
                && !focusCheckOff
        )
    }

    private func currentPlan() -> CapturePlan? {
        let planMode: CaptureMode = labActive ? .photo : (quickTaking ? .video : mode)
        if isFront {
            guard hardwareLenses.contains(.front), let profile = store.profile(for: .front) else { return nil }
            return makePlan(lens: .front, profile: profile, deviceZoom: zoom, mode: planMode, monitor: labActive)
        }
        guard var lens = backLens(for: zoom) else { return nil }
        if let hold = holdLens, usableBackLenses.contains(hold), zoom >= base(hold) - 0.01 {
            // Mid lens-change animation: stay on (or open) this lens for now.
            lens = hold
        } else if pinching || isRecording, let active = activeLens, active.isBack,
                  usableBackLenses.contains(active), zoom >= base(active) - 0.01 {
            // While pinching in (or filming), keep the current lens and zoom digitally so the
            // preview never freezes mid-gesture; the lens switch happens when the fingers lift.
            lens = active
        }
        // Auto Macro: the telephoto can't focus this close, the Ultra Wide (cropped in) can.
        if macroActive, lens == .telephoto, zoom >= base(.telephoto) - 0.01, usableBackLenses.contains(.ultraWide) {
            lens = .ultraWide
        }
        guard let profile = store.profile(for: lens) else { return nil }
        return makePlan(lens: lens, profile: profile, deviceZoom: zoom / base(lens), mode: planMode, monitor: labActive)
    }

    // MARK: - Public controls (main thread)

    func start() {
        guard ready else {
            wantsStart = true
            return
        }
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        authorization = status
        switch status {
        case .authorized:
            applyCurrentPlan()
            if store.saveLocation { locator.start() }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { _ in
                DispatchQueue.main.async { self.start() }
            }
        default:
            break
        }
    }

    func stop() {
        cancelCountdown()
        if isRecording { stopMovie() }
        locator.stop()
        detectedCode = nil
        sessionQueue.async {
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    func setMode(_ newMode: CaptureMode) {
        guard newMode != mode, !isRecording, !labActive, !quickTaking, burstTask == nil else { return }
        cancelCountdown()
        cancelBridge()
        mode = newMode
        if newMode.isVideo { askForMicrophone() }
        applyCurrentPlan()
    }

    /// Swipe on the viewfinder: right = the mode on the left, left = the mode on the right.
    func swipeMode(towardsRight: Bool) {
        let modes = CaptureMode.allCases
        guard let index = modes.firstIndex(of: mode) else { return }
        let next = towardsRight ? index - 1 : index + 1
        if modes.indices.contains(next) { setMode(modes[next]) }
    }

    /// Settings that need a new sensor mode (video format, Live, RAW…) changed.
    /// Save Location was switched on or off.
    func locationSettingChanged() {
        if store.saveLocation { locator.start() } else { locator.stop(forget: true) }
    }

    func settingsChanged() {
        guard !labActive, !isRecording else { return }
        applyCurrentPlan()
    }

    private func askForMicrophone() {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined else { return }
        AVCaptureDevice.requestAccess(for: .audio) { _ in
            DispatchQueue.main.async { self.applyCurrentPlan() }
        }
    }

    func toggleLive() {
        store.livePhoto.toggle()
        if store.livePhoto {
            if store.photoFormat == .raw { store.photoFormat = .heif }
            askForMicrophone()
            showToast("Live On")
        } else {
            showToast("Live Off")
        }
    }

    func cycleFormat() {
        let order: [PhotoFormat] = rawSupported ? [.heif, .jpeg, .raw] : [.heif, .jpeg]
        let index = order.firstIndex(of: store.photoFormat) ?? -1
        let next = order[(index + 1) % order.count]
        store.photoFormat = next
        if next == .raw, store.livePhoto { store.livePhoto = false }
        showToast(next.title + (next == .raw ? " · Live Off" : ""))
    }

    func cycleQuality() {
        store.photoQuality = store.photoQuality.next
        showToast("Photo Quality · \(store.photoQuality.title)")
    }

    func clearThumbnail() {
        if thumbnail != nil { thumbnail = nil }
    }

    func setZoom(_ value: CGFloat, animated: Bool = false) {
        cancelBridge()
        let range = zoomRange
        let clamped = min(max(value, range.lowerBound), range.upperBound)
        if clamped < base(.telephoto) - 0.01 { resetMacro() }
        if animated, !isFront, !isRecording, let active = activeLens, active.isBack,
           let target = backLens(for: clamped), target != active, abs(clamped - zoom) > 0.01 {
            bridge(from: active, to: target, zoom: clamped)
            return
        }
        if clamped != zoom { zoom = clamped }
        applyCurrentPlan(ramp: animated)
    }

    /// Apple-style lens change: the picture zooms smoothly, and the lens swap happens under it.
    private func bridge(from active: LensKind, to target: LensKind, zoom value: CGFloat) {
        if base(target) > base(active) {
            // Zooming in (1× → 3×): zoom the current lens to the new framing first, then swap.
            let start = max(zoom, 0.01)
            holdLens = active
            zoom = value
            applyCurrentPlan(ramp: true)
            let doublings = log2(max(value / start, 1))
            let delay = Double(doublings) / Double(Self.rampRate) + 0.05
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.bridgeWork = nil
                self.holdLens = nil
                self.applyCurrentPlan()
            }
            bridgeWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        } else {
            // Zooming out (3× → 1×): open the wider lens at today's framing, then zoom it out.
            holdLens = target
            pendingZoom = value
            applyCurrentPlan()
        }
    }

    private func cancelBridge() {
        bridgeWork?.cancel()
        bridgeWork = nil
        holdLens = nil
        pendingZoom = nil
    }

    func pinch(scale: CGFloat, state: UIGestureRecognizer.State) {
        switch state {
        case .began:
            cancelBridge()
            pinchBase = zoom
            pinching = true
        case .changed:
            break
        default:
            pinching = false
            applyCurrentPlan() // now move to the right lens for this zoom
            return
        }
        setZoom(pinchBase * scale)
    }

    func flip() {
        guard !isRecording else { return }
        if !isFront {
            guard hardwareLenses.contains(.front), store.profile(for: .front) != nil else {
                showToast("Front camera is off · turn it on in Lens Lab")
                return
            }
        }
        cancelCountdown()
        cancelBridge()
        resetMacro()
        isFront.toggle()
        zoom = 1
        applyCurrentPlan()
    }

    func cycleFlash() {
        if mode.isVideo {
            torchMode = torchMode == .on ? .off : .on
            showToast(torchMode == .on ? "Light On" : "Light Off")
            applyCurrentPlan()
            return
        }
        switch flashMode {
        case .off: flashMode = .auto
        case .auto: flashMode = .on
        default: flashMode = .off
        }
        showToast(flashMode == .auto ? "Flash Auto" : flashMode == .on ? "Flash On" : "Flash Off")
    }

    func setExposureBias(_ value: Float) {
        let clamped = min(max(value, -2), 2)
        guard clamped != exposureBias else { return }
        exposureBias = clamped
        applyBias()
    }

    /// The sun slider: ±3 stops on top of the controls-card setting.
    func setTapBias(_ value: Float) {
        let stepped = (min(max(value, -3), 3) * 20).rounded() / 20
        guard stepped != tapBias else { return }
        tapBias = stepped
        applyBias()
    }

    /// Both settings drive the sensor's real exposure (Apple's exposure target bias): the camera
    /// changes shutter speed and ISO, so the photo comes out exactly as bright as the preview.
    private func applyBias() {
        let total = exposureBias + tapBias
        sessionQueue.async {
            self.sessionBias = total
            guard let device = self.deviceInput?.device, (try? device.lockForConfiguration()) != nil else { return }
            device.setExposureTargetBias(min(max(total, device.minExposureTargetBias), device.maxExposureTargetBias),
                                         completionHandler: nil)
            device.unlockForConfiguration()
        }
    }

    func attach(_ layer: AVCaptureVideoPreviewLayer) {
        previewLayer = layer
        if let lens = activeLens { refreshRotation(for: lens) }
    }

    /// Tap: focus and expose there, then go back to automatic when the scene changes.
    func focus(at devicePoint: CGPoint) {
        aeafLocked = false
        if tapBias != 0 {
            tapBias = 0
            applyBias()
        }
        setPointOfInterest(devicePoint, lock: false)
    }

    /// Long press: AE/AF LOCK — focus and exposure stay put until the next tap.
    func lockFocusAndExposure(at devicePoint: CGPoint) {
        aeafLocked = true
        if tapBias != 0 {
            tapBias = 0
            applyBias()
        }
        setPointOfInterest(devicePoint, lock: true)
    }

    /// Like Apple's Camera: a tap focuses there once and keeps metering the light at that spot
    /// (so it still follows the light); AE/AF LOCK measures once and then holds everything.
    private func setPointOfInterest(_ devicePoint: CGPoint, lock: Bool) {
        let lockedFocus = activeProfile?.focus == .locked
        sessionQueue.async {
            guard let device = self.deviceInput?.device, (try? device.lockForConfiguration()) != nil else { return }
            if !lockedFocus, device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.autoFocus) {
                device.focusPointOfInterest = devicePoint
                device.focusMode = .autoFocus
            }
            if device.isExposurePointOfInterestSupported {
                let mode: AVCaptureDevice.ExposureMode = lock ? .autoExpose : .continuousAutoExposure
                if device.isExposureModeSupported(mode) {
                    device.exposurePointOfInterest = devicePoint
                    device.exposureMode = mode
                } else if device.isExposureModeSupported(.autoExpose) {
                    device.exposurePointOfInterest = devicePoint
                    device.exposureMode = .autoExpose
                }
            }
            device.isSubjectAreaChangeMonitoringEnabled = !lock
            device.unlockForConfiguration()
        }
    }

    private func resetFocusToContinuous() {
        guard !aeafLocked else { return }
        focusResets += 1
        if tapBias != 0 {
            tapBias = 0
            applyBias()
        }
        let autoFocus = activeProfile?.focus == .auto
        sessionQueue.async {
            guard let device = self.deviceInput?.device, (try? device.lockForConfiguration()) != nil else { return }
            let center = CGPoint(x: 0.5, y: 0.5)
            if autoFocus, device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusPointOfInterest = center
                device.focusMode = .continuousAutoFocus
            }
            if device.isExposurePointOfInterestSupported, device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposurePointOfInterest = center
                device.exposureMode = .continuousAutoExposure
            }
            device.isSubjectAreaChangeMonitoringEnabled = false
            device.unlockForConfiguration()
        }
    }

    // MARK: - Shutter

    /// Shutter button, volume buttons and the self-timer all come through here.
    func shutterPressed() {
        if countdown != nil {
            cancelCountdown()
            return
        }
        if isRecording {
            stopMovie()
            return
        }
        guard activeLens != nil, !labActive else { return }
        if mode == .photo, store.photoTimer > 0 {
            runCountdown(store.photoTimer)
        } else {
            fireShutter()
        }
    }

    private func fireShutter() {
        if mode == .photo {
            capture()
        } else {
            startMovie()
        }
    }

    private func runCountdown(_ seconds: Int) {
        countdownTask?.cancel()
        countdownTask = Task { @MainActor [weak self] in
            for remaining in stride(from: seconds, through: 1, by: -1) {
                self?.countdown = remaining
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
            }
            self?.countdown = nil
            self?.fireShutter()
        }
    }

    func cancelCountdown() {
        countdownTask?.cancel()
        countdownTask = nil
        if countdown != nil { countdown = nil }
    }

    // MARK: - Lens Lab hooks

    func labOpened() {
        cancelCountdown()
        cancelBridge()
        labActive = true
        autoFallback = false
        statusLine = ""
        applyCurrentPlan() // photo mode with the frame checker attached
    }

    func labClosed() {
        guard labActive else { return }
        labActive = false
        autoFallback = true
        isFront = false
        zoom = 1
        applyCurrentPlan()
    }

    /// For the Lens Lab's live dot: frames are arriving and aren't black.
    func pictureIsLive() -> Bool {
        let s = monitor.snapshot()
        return s.sinceLastFrame < 1.0 && s.sinceLastBright < 2.0
    }

    /// Opens one lens in one mode and checks that a real picture comes out.
    @MainActor
    func test(lens: LensKind, profile: CaptureProfile) async -> Bool {
        guard labActive else { return false }
        let plan = makePlan(lens: lens, profile: profile, deviceZoom: 1, mode: .photo, monitor: true)
        statusLine = "Opening \(lens.name) · \(profile.name)…"
        let gen = nextGeneration()
        let outcome: Outcome = await withCheckedContinuation { continuation in
            sessionQueue.async {
                continuation.resume(returning: self.execute(plan, generation: gen, ramp: false))
            }
        }
        didExecute(plan, outcome, generation: gen)
        if case .failed = outcome {
            statusLine = "✗ \(lens.name) · \(profile.name): couldn't open"
            return false
        }
        monitor.reset()
        let started = Date()
        while Date().timeIntervalSince(started) < 5 {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard labActive else { return false }
            let s = monitor.snapshot()
            if s.frames >= 10 && s.brightSamples >= 3 {
                statusLine = "✓ \(lens.name) · \(profile.name) works"
                return true
            }
        }
        statusLine = "✗ \(lens.name) · \(profile.name): no picture"
        return false
    }

    // MARK: - Applying plans

    func applyCurrentPlan(ramp: Bool = false) {
        guard ready, authorization == .authorized else { return }
        let range = zoomRange
        let clamped = min(max(zoom, range.lowerBound), range.upperBound)
        if clamped != zoom { zoom = clamped }
        guard let plan = currentPlan() else {
            if !noWorkingCamera { noWorkingCamera = true }
            return
        }
        if noWorkingCamera { noWorkingCamera = false }
        // Rebuilding the session takes a moment: blur the viewfinder meanwhile, like Apple does.
        if !(appliedPlan?.sameSetup(as: plan) ?? false), !switching { switching = true }
        let gen = nextGeneration()
        sessionQueue.async {
            let outcome = self.execute(plan, generation: gen, ramp: ramp)
            DispatchQueue.main.async { self.didExecute(plan, outcome, generation: gen) }
        }
    }

    private func nextGeneration() -> Int {
        generationLock.lock()
        defer { generationLock.unlock() }
        generation += 1
        return generation
    }

    private func currentGeneration() -> Int {
        generationLock.lock()
        defer { generationLock.unlock() }
        return generation
    }

    /// Runs on the session queue. Older requests are skipped so fast pinches don't pile up.
    private func execute(_ plan: CapturePlan, generation gen: Int, ramp: Bool) -> Outcome {
        guard gen == currentGeneration() else { return .skipped }

        if let current = configuredPlan, current.sameSetup(as: plan), let device = deviceInput?.device {
            if (try? device.lockForConfiguration()) != nil {
                let target = clampZoom(device, plan.deviceZoom)
                if ramp, abs(device.videoZoomFactor - target) > 0.01 {
                    device.ramp(toVideoZoomFactor: target, withRate: Self.rampRate)
                } else {
                    if device.isRampingVideoZoom { device.cancelVideoZoomRamp() }
                    device.videoZoomFactor = target
                }
                if device.hasTorch, device.torchMode != plan.torch, device.isTorchModeSupported(plan.torch) {
                    device.torchMode = plan.torch
                }
                device.unlockForConfiguration()
            }
            if plan.mode == .photo, current.format != plan.format {
                preparePhotoSettings(format: plan.format)
            }
            configuredPlan = plan
            if !session.isRunning { session.startRunning() }
            return .fast
        }

        guard var result = configure(plan) else {
            configuredPlan = nil
            return .failed
        }
        configuredPlan = plan
        monitor.reset()
        if plan.mode == .photo, !plan.monitor {
            // Live Photo / RAW support only shows once the new setup is committed: switch on what's missing now.
            let wantLive = plan.live && !photoOutput.isLivePhotoCaptureEnabled && photoOutput.isLivePhotoCaptureSupported
            let wantRaw = plan.format == .raw && !photoOutput.isAppleProRAWEnabled && photoOutput.isAppleProRAWSupported
            if wantLive || wantRaw {
                session.beginConfiguration()
                if wantLive { photoOutput.isLivePhotoCaptureEnabled = true }
                if wantRaw { photoOutput.isAppleProRAWEnabled = true }
                session.commitConfiguration()
            }
            result.live = photoOutput.isLivePhotoCaptureSupported
            result.raw = photoOutput.isAppleProRAWSupported
            result.liveOn = photoOutput.isLivePhotoCaptureEnabled
            result.rawOn = photoOutput.isAppleProRAWEnabled
        }
        if !session.isRunning { session.startRunning() }
        if plan.mode == .photo, !plan.monitor {
            // Get the photo pipeline ready now, so the first shot is as fast as the next ones.
            preparePhotoSettings(format: plan.format)
        }
        return .configured(result)
    }

    private func setOutput(_ output: AVCaptureOutput, attached: Bool) {
        let present = session.outputs.contains(output)
        if attached, !present, session.canAddOutput(output) {
            session.addOutput(output)
        } else if !attached, present {
            session.removeOutput(output)
        }
    }

    /// Turns off the photo features that can't run alongside filming (or must be re-checked).
    private func relaxPhotoOutput() {
        if photoOutput.isAutoDeferredPhotoDeliveryEnabled { photoOutput.isAutoDeferredPhotoDeliveryEnabled = false }
        if photoOutput.isFastCapturePrioritizationEnabled { photoOutput.isFastCapturePrioritizationEnabled = false }
        if photoOutput.isResponsiveCaptureEnabled { photoOutput.isResponsiveCaptureEnabled = false }
        if photoOutput.isLivePhotoCaptureEnabled { photoOutput.isLivePhotoCaptureEnabled = false }
        if photoOutput.isAppleProRAWEnabled { photoOutput.isAppleProRAWEnabled = false }
    }

    /// Everything goes into ONE begin/commit block, so the camera pipeline is rebuilt once.
    private func configure(_ plan: CapturePlan) -> Configured? {
        guard let device = devices[plan.lens] else { return nil }

        session.beginConfiguration()
        defer { session.commitConfiguration() }

        // Live Photo and Apple ProRAW: let iOS choose its own photo mode (the one Apple's Camera uses).
        // They fail on the Ultra Wide's heavy full-sensor stream and aren't offered on the plain ones.
        let photoPreset = plan.mode == .photo && !plan.monitor && (plan.live || plan.format == .raw)
            && plan.profile.resolution == .max
        let preset: AVCaptureSession.Preset = photoPreset ? .photo : .inputPriority
        if session.sessionPreset != preset, session.canSetSessionPreset(preset) {
            session.sessionPreset = preset
        }
        if plan.mode.isVideo { relaxPhotoOutput() }

        // Camera input: only swapped when the lens really changes.
        if deviceInput?.device != device {
            if let old = deviceInput {
                session.removeInput(old)
                deviceInput = nil
            }
            guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return nil }
            session.addInput(input)
            deviceInput = input
            pressureObservation = device.observe(\.systemPressureState, options: [.new]) { [weak self] device, _ in
                self?.handlePressure(device)
            }
        }

        // Microphone: only for video and Live Photos (otherwise iOS shows the orange dot for nothing).
        if plan.audio {
            if audioInput == nil, let mic = AVCaptureDevice.default(for: .audio),
               let input = try? AVCaptureDeviceInput(device: mic), session.canAddInput(input) {
                session.addInput(input)
                audioInput = input
            }
        } else if let input = audioInput {
            session.removeInput(input)
            audioInput = nil
        }

        // Only the outputs this mode needs: every extra one costs smoothness.
        setOutput(photoOutput, attached: true)
        setOutput(movieOutput, attached: plan.mode.isVideo)
        // Auto Macro looks at the 3× picture to tell when it's too close to focus
        // (off for good only if the camera had an error while it was running).
        let focusCheck = plan.focusCheck && !plan.monitor
        monitor.setFocusCheck(focusCheck)
        setOutput(videoOutput, attached: plan.monitor || focusCheck)
        // QR codes: off after a camera error (one less thing for the camera to run).
        let scan = plan.mode == .photo && plan.scanCodes && !plan.monitor && photoSafeLevel < 1
        setOutput(metadataOutput, attached: scan)
        if scan, metadataOutput.availableMetadataObjectTypes.contains(.qr), metadataOutput.metadataObjectTypes != [.qr] {
            metadataOutput.metadataObjectTypes = [.qr]
        }

        var applied: VideoSpec?
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            if plan.mode.isVideo {
                if let choice = Self.pickVideoFormat(device, plan.video, sharpCrop: plan.sharpCrop) {
                    device.activeFormat = choice.format
                    applied = choice.spec
                }
            } else if !photoPreset {
                // When the Ultra Wide makes 1×–3× for the missing main lens, give it its
                // full-sensor stream so the zoomed-in view stays sharp. Live Photo and RAW can't run
                // on that heavy stream (the camera fails with -11800), so they get the normal one.
                let fullSensor = plan.sharpCrop && !plan.live && plan.format != .raw && photoSafeLevel < 1
                let maxPreviewWidth: Int32 = fullSensor ? 4032 : 2016
                if let format = Self.pickFormat(device, plan.profile.resolution, maxPreviewWidth: maxPreviewWidth) {
                    device.activeFormat = format
                }
            }

            let hdr = applied?.hdr ?? false
            session.automaticallyConfiguresCaptureDeviceForWideColor = !hdr
            if hdr, device.activeFormat.supportedColorSpaces.contains(.HLG_BT2020) {
                device.activeColorSpace = .HLG_BT2020
            }

            switch plan.profile.focus {
            case .auto:
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                if device.isSmoothAutoFocusSupported {
                    // Smooth focus for video (no hunting "pumps"), quick focus for photos.
                    device.isSmoothAutoFocusEnabled = plan.mode.isVideo
                }
            case .locked:
                if device.isLockingFocusWithCustomLensPositionSupported {
                    device.setFocusModeLocked(lensPosition: 0.8, completionHandler: nil)
                } else if device.isFocusModeSupported(.locked) {
                    device.focusMode = .locked
                }
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
            device.isSubjectAreaChangeMonitoringEnabled = false
            device.setExposureTargetBias(min(max(sessionBias, device.minExposureTargetBias), device.maxExposureTargetBias),
                                         completionHandler: nil)
            if device.isLowLightBoostSupported {
                device.automaticallyEnablesLowLightBoostWhenAvailable = true
            }
            if device.isGeometricDistortionCorrectionSupported {
                device.isGeometricDistortionCorrectionEnabled = plan.lensCorrection
            }
            device.videoZoomFactor = clampZoom(device, plan.deviceZoom)

            let ranges = device.activeFormat.videoSupportedFrameRateRanges
            func supports(_ fps: Double) -> Bool { ranges.contains { $0.minFrameRate <= fps && fps <= $0.maxFrameRate } }
            if let video = applied {
                // Video: a fixed frame rate, like Apple's Camera.
                if supports(Double(video.fps)) {
                    let duration = CMTime(value: 1, timescale: CMTimeScale(video.fps))
                    Self.setFrameDurations(device, fastest: duration, slowest: duration)
                }
            } else if supports(30) {
                // Photo: steady 30 fps preview, never dropping below 24 fps in dim light.
                let fastest = CMTime(value: 1, timescale: 30)
                Self.setFrameDurations(device, fastest: fastest,
                                       slowest: supports(24) ? CMTime(value: 1, timescale: 24) : fastest)
            }

            if device.hasTorch, device.isTorchModeSupported(plan.torch) {
                device.torchMode = plan.torch
            }
        } catch {
            return nil
        }

        configurePhotoOutput(for: plan, device: device, video: applied)

        var stabilization = "off"
        if plan.mode.isVideo, let connection = movieOutput.connection(with: .video) {
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = plan.mirror
            }
            if connection.isVideoStabilizationSupported {
                // Standard stabilization keeps filming light and lag-free; the heavier
                // "extended" mode is the Enhanced Stabilization setting.
                let format = device.activeFormat
                var wanted: [AVCaptureVideoStabilizationMode] =
                    plan.enhancedStabilization ? [.cinematicExtended, .cinematic, .standard] : [.standard]
                if plan.enhancedStabilization, #available(iOS 18.0, *) {
                    wanted.insert(.cinematicExtendedEnhanced, at: 0)
                }
                let chosen = wanted.first { format.isVideoStabilizationModeSupported($0) } ?? .off
                connection.preferredVideoStabilizationMode = chosen
                stabilization = Self.name(of: chosen)
            }
            if movieOutput.availableVideoCodecTypes.contains(.hevc) {
                movieOutput.setOutputSettings([AVVideoCodecKey: AVVideoCodecType.hevc], for: connection)
            }
        }

        // The live preview is never stabilized: that's what keeps it instant.
        for connection in session.connections where connection.videoPreviewLayer != nil {
            if connection.isVideoStabilizationSupported, connection.preferredVideoStabilizationMode != .off {
                connection.preferredVideoStabilizationMode = .off
            }
        }

        let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let w = CGFloat(dims.width), h = CGFloat(dims.height)
        let aspect = w > 0 && h > 0 ? min(w, h) / max(w, h) : 3.0 / 4.0
        let frame = device.activeVideoMinFrameDuration.seconds
        let fps = frame > 0 ? Int((1 / frame).rounded()) : 0
        let info: String
        if let video = applied {
            info = "\(plan.lens.name) · video \(dims.width)×\(dims.height) @\(fps)fps\(video.hdr ? " HDR" : "") · stabilization \(stabilization)"
        } else {
            let photo = photoOutput.maxPhotoDimensions
            var extras: [String] = []
            if photoOutput.isLivePhotoCaptureEnabled { extras.append("Live") }
            if photoOutput.isAppleProRAWEnabled { extras.append("ProRAW") }
            if photoOutput.isResponsiveCaptureEnabled { extras.append("responsive") }
            if photoOutput.isAutoDeferredPhotoDeliveryEnabled { extras.append("deferred") }
            info = "\(plan.lens.name) · \(plan.profile.name) · preview \(dims.width)×\(dims.height) @\(fps)fps · photo \(photo.width)×\(photo.height)"
                + (extras.isEmpty ? "" : " · " + extras.joined(separator: " · "))
        }
        return Configured(
            aspect: aspect,
            flash: photoOutput.supportedFlashModes.contains(.on),
            torch: device.hasTorch && device.isTorchModeSupported(.on),
            live: photoOutput.isLivePhotoCaptureSupported,
            raw: photoOutput.isAppleProRAWSupported,
            video: applied,
            info: info
        )
    }

    /// Photo mode: full quality and the fastest shutter. While filming: light stills, so the video stays smooth.
    private func configurePhotoOutput(for plan: CapturePlan, device: AVCaptureDevice, video: VideoSpec?) {
        guard session.outputs.contains(photoOutput) else { return }
        let sizes = device.activeFormat.supportedMaxPhotoDimensions
            .sorted { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }

        relaxPhotoOutput()
        if plan.mode == .photo {
            if let largest = sizes.last { photoOutput.maxPhotoDimensions = largest }
            photoOutput.maxPhotoQualityPrioritization = .quality
            if plan.live, photoOutput.isLivePhotoCaptureSupported {
                photoOutput.isLivePhotoCaptureEnabled = true
            }
            if plan.format == .raw, photoOutput.isAppleProRAWSupported {
                photoOutput.isAppleProRAWEnabled = true
            }
            if photoOutput.isContentAwareDistortionCorrectionSupported {
                photoOutput.isContentAwareDistortionCorrectionEnabled = plan.lensCorrection
            }
            if photoOutput.isZeroShutterLagSupported, !photoOutput.isZeroShutterLagEnabled {
                photoOutput.isZeroShutterLagEnabled = true
            }
            // The next photo can start while the last one is still processing.
            // (Switched off for good if this phone's camera ever errors with them on.)
            if photoSafeLevel < 1, photoOutput.isResponsiveCaptureSupported {
                photoOutput.isResponsiveCaptureEnabled = true
            }
            if photoSafeLevel < 1, plan.fastShooting, photoOutput.isFastCapturePrioritizationSupported {
                photoOutput.isFastCapturePrioritizationEnabled = true
            }
            // Lets the camera tell whether Auto flash would fire (Sharper Zoom can't use the flash).
            if photoOutput.supportedFlashModes.contains(.auto) {
                let monitoring = AVCapturePhotoSettings()
                monitoring.flashMode = .auto
                photoOutput.photoSettingsForSceneMonitoring = monitoring
            }
        } else {
            if photoOutput.isZeroShutterLagEnabled { photoOutput.isZeroShutterLagEnabled = false }
            photoOutput.maxPhotoQualityPrioritization = .balanced
            let videoWidth = Int32(video?.resolution.width ?? 1920)
            if let size = sizes.first(where: { $0.width >= videoWidth }) ?? sizes.last {
                photoOutput.maxPhotoDimensions = size
            }
        }
        if let connection = photoOutput.connection(with: .video), connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = plan.mirror
        }
    }

    /// Session queue only. Every option is checked first: a wrong one would crash the camera.
    private func makePhotoSettings(format: PhotoFormat, flash: AVCaptureDevice.FlashMode,
                                   quality: AVCapturePhotoOutput.QualityPrioritization, live: Bool) -> AVCapturePhotoSettings {
        let output = photoOutput
        let settings: AVCapturePhotoSettings
        var isRaw = false
        if format == .raw, output.isAppleProRAWEnabled,
           let rawType = output.availableRawPhotoPixelFormatTypes.first(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }) {
            settings = AVCapturePhotoSettings(rawPixelFormatType: rawType)
            isRaw = true
        } else if format == .jpeg, output.availablePhotoCodecTypes.contains(.jpeg) {
            settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
        } else if output.availablePhotoCodecTypes.contains(.hevc) {
            settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
        } else {
            settings = AVCapturePhotoSettings()
        }
        settings.maxPhotoDimensions = output.maxPhotoDimensions
        let maxQuality = output.maxPhotoQualityPrioritization
        settings.photoQualityPrioritization = quality.rawValue <= maxQuality.rawValue ? quality : maxQuality
        if output.supportedFlashModes.contains(flash) {
            settings.flashMode = flash
        }
        if !isRaw, output.isContentAwareDistortionCorrectionEnabled {
            settings.isAutoContentAwareDistortionCorrectionEnabled = true
        }
        if live, !isRaw, output.isLivePhotoCaptureEnabled {
            settings.livePhotoMovieFileURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension("mov")
            if output.availableLivePhotoVideoCodecTypes.contains(.hevc) {
                settings.livePhotoVideoCodecType = .hevc
            }
        }
        return settings
    }

    /// Sharper Zoom: the same exposure several times in a row (as many as the camera allows, up to 4).
    private func makeBracketSettings(format: PhotoFormat) -> AVCapturePhotoBracketSettings? {
        let output = photoOutput
        let count = min(4, output.maxBracketedCapturePhotoCount)
        guard count >= 2 else { return nil }
        let codec: AVVideoCodecType
        if format == .jpeg, output.availablePhotoCodecTypes.contains(.jpeg) {
            codec = .jpeg
        } else if output.availablePhotoCodecTypes.contains(.hevc) {
            codec = .hevc
        } else if output.availablePhotoCodecTypes.contains(.jpeg) {
            codec = .jpeg
        } else {
            return nil
        }
        let bias = AVCaptureDevice.currentExposureTargetBias
        let frames = (0..<count).map { _ in
            AVCaptureAutoExposureBracketedStillImageSettings.autoExposureSettings(exposureTargetBias: bias)
        }
        let settings = AVCapturePhotoBracketSettings(rawPixelFormatType: 0,
                                                     processedFormat: [AVVideoCodecKey: codec],
                                                     bracketedSettings: frames)
        settings.maxPhotoDimensions = output.maxPhotoDimensions
        settings.photoQualityPrioritization = .speed
        return settings
    }

    private func preparePhotoSettings(format: PhotoFormat) {
        guard session.outputs.contains(photoOutput) else { return }
        let settings = makePhotoSettings(format: format, flash: .off,
                                         quality: photoOutput.maxPhotoQualityPrioritization, live: false)
        photoOutput.setPreparedPhotoSettingsArray([settings], completionHandler: nil)
    }

    private static func name(of mode: AVCaptureVideoStabilizationMode) -> String {
        switch mode {
        case .cinematicExtended: return "extended"
        case .cinematic: return "cinematic"
        case .standard: return "standard"
        case .off: return "off"
        default: return "enhanced"
        }
    }

    /// The fastest frame duration may never be longer than the slowest one, so set them in a safe order.
    private static func setFrameDurations(_ device: AVCaptureDevice, fastest: CMTime, slowest: CMTime) {
        if fastest > device.activeVideoMaxFrameDuration {
            device.activeVideoMaxFrameDuration = slowest
            device.activeVideoMinFrameDuration = fastest
        } else {
            device.activeVideoMinFrameDuration = fastest
            device.activeVideoMaxFrameDuration = slowest
        }
    }

    private func clampZoom(_ device: AVCaptureDevice, _ value: CGFloat) -> CGFloat {
        min(max(value, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
    }

    private static func dimensions(_ format: AVCaptureDevice.Format) -> CMVideoDimensions {
        CMVideoFormatDescriptionGetDimensions(format.formatDescription)
    }

    private static func photoArea(_ format: AVCaptureDevice.Format) -> Int {
        format.supportedMaxPhotoDimensions.map { Int($0.width) * Int($0.height) }.max() ?? 0
    }

    /// Picks the sensor mode for a photo profile: biggest photos for "max",
    /// or a light 1080p/720p mode for the safer profiles.
    static func pickFormat(_ device: AVCaptureDevice, _ resolution: CaptureProfile.Resolution,
                           maxPreviewWidth: Int32 = 2016) -> AVCaptureDevice.Format? {
        let candidates = device.formats.filter { format in
            CMFormatDescriptionGetMediaSubType(format.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                && format.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 29 }
        }
        func videoArea(_ f: AVCaptureDevice.Format) -> Int { Int(dimensions(f).width) * Int(dimensions(f).height) }

        switch resolution {
        case .max:
            let fourByThree = candidates.filter {
                let d = dimensions($0)
                return d.height > 0 && abs(Double(d.width) / Double(d.height) - 4.0 / 3.0) < 0.01
            }
            let all = fourByThree.isEmpty ? candidates : fourByThree
            let bestPhoto = all.map(photoArea).max() ?? 0
            let light = all.filter { dimensions($0).width <= maxPreviewWidth && Double(photoArea($0)) >= Double(bestPhoto) * 0.95 }
            let pool = light.isEmpty ? all.filter { dimensions($0).width <= maxPreviewWidth } : light
            let finalPool = pool.isEmpty ? all : pool
            return finalPool.max { a, b in
                if photoArea(a) != photoArea(b) { return photoArea(a) < photoArea(b) }
                return videoArea(a) < videoArea(b) // sharpest preview stream allowed
            }
        case .p1080, .p720:
            let width: Int32 = resolution == .p1080 ? 1920 : 1280
            let height: Int32 = resolution == .p1080 ? 1080 : 720
            return candidates
                .filter { dimensions($0).width == width && dimensions($0).height == height }
                .max { photoArea($0) < photoArea($1) }
        }
    }

    struct VideoChoice {
        let format: AVCaptureDevice.Format
        let spec: VideoSpec
    }

    /// Picks the sensor mode for video. If the exact request isn't possible on this lens
    /// (say 4K 60 HDR), it drops HDR, then the frame rate, then the resolution.
    static func pickVideoFormat(_ device: AVCaptureDevice, _ spec: VideoSpec, sharpCrop: Bool) -> VideoChoice? {
        let tenBit = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let videoRange8 = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let eightBit: Set<FourCharCode> = [videoRange8, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        func subtype(_ f: AVCaptureDevice.Format) -> FourCharCode { CMFormatDescriptionGetMediaSubType(f.formatDescription) }
        func maxFPS(_ f: AVCaptureDevice.Format) -> Double { f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0 }
        func isHDR(_ f: AVCaptureDevice.Format) -> Bool {
            subtype(f) == tenBit && f.supportedColorSpaces.contains(.HLG_BT2020)
        }
        // Higher is better. When the Ultra Wide makes 1×, prefer modes that read more of the
        // sensor (higher upscale threshold) so 2× digital zoom stays sharp. Otherwise prefer
        // the lightest mode that does the job.
        func rank(_ f: AVCaptureDevice.Format) -> (Double, Int, Int) {
            let upscale = sharpCrop ? Double(f.videoZoomFactorUpscaleThreshold) : 0
            let light = -Int(maxFPS(f))   // a 30 fps mode is lighter than a 240 fps one
            let videoRange = subtype(f) == videoRange8 || subtype(f) == tenBit ? 1 : 0
            return (upscale, light, videoRange)
        }

        var attempts: [VideoSpec] = []
        let rates = [spec.fps] + [60, 30].filter { $0 < spec.fps }
        for fps in rates {
            if spec.hdr { attempts.append(VideoSpec(resolution: spec.resolution, fps: fps, hdr: true)) }
            attempts.append(VideoSpec(resolution: spec.resolution, fps: fps, hdr: false))
        }
        if spec.resolution != .hd {
            attempts.append(VideoSpec(resolution: .hd, fps: min(spec.fps, 30), hdr: false))
        }

        for attempt in attempts {
            let matches = device.formats.filter { f in
                let d = dimensions(f)
                return d.width == attempt.resolution.width && d.height == attempt.resolution.height
                    && maxFPS(f) >= Double(attempt.fps) - 0.5
                    && (attempt.hdr ? isHDR(f) : eightBit.contains(subtype(f)))
            }
            if let best = matches.max(by: { rank($0) < rank($1) }) {
                return VideoChoice(format: best, spec: attempt)
            }
        }
        return nil
    }

    private func didExecute(_ plan: CapturePlan, _ outcome: Outcome, generation gen: Int) {
        switch outcome {
        case .skipped:
            return
        case .fast:
            appliedPlan = plan
        case .configured(let result):
            appliedPlan = plan
            infoLine = result.info
            activeLens = plan.lens
            activeProfile = plan.profile
            activeVideo = result.video
            previewAspect = result.aspect
            flashSupported = result.flash
            torchSupported = result.torch
            if plan.mode == .photo && !plan.monitor {
                liveSupported = result.live || result.liveOn
                // The back lenses of Pro iPhones all do ProRAW; it's offered even when today's
                // sensor mode doesn't report it, because choosing RAW switches to one that does.
                rawSupported = plan.lens.isBack || result.raw || result.rawOn
                if !labActive, plan.format == .raw, !result.rawOn {
                    store.photoFormat = .heif
                    showToast("RAW isn't available on the \(plan.lens.name) · using HEIF")
                }
                if !labActive, plan.live, !result.liveOn {
                    store.livePhoto = false
                    showToast("Live Photo isn't available on the \(plan.lens.name)")
                }
            }
            if aeafLocked { aeafLocked = false }
            // A new lens starts metering the whole picture again: the focus square goes away.
            focusResets += 1
            if tapBias != 0 {
                tapBias = 0
                applyBias()
            }
            refreshRotation(for: plan.lens)
            if let video = result.video, video != plan.video, !labActive {
                showToast("\(plan.video.label) isn't available on the \(plan.lens.name) · using \(video.label)")
            }
        case .failed:
            appliedPlan = nil
            cancelBridge()
            if autoFallback { handleFailure(lens: plan.lens, profile: plan.profile) }
        }
        if gen == currentGeneration(), switching { switching = false }

        // QuickTake: the filming setup is ready, start recording.
        if quickPending, quickTaking, gen == currentGeneration() {
            switch outcome {
            case .configured, .fast:
                if plan.mode.isVideo {
                    quickPending = false
                    startMovie()
                }
            case .failed:
                quickPending = false
                quickTaking = false
                quickLocked = false
                showToast("Couldn't start filming")
            case .skipped:
                break
            }
        }

        // Second half of a 3× → 1× change: the wider lens is open, now zoom it out smoothly.
        if let pending = pendingZoom, holdLens == plan.lens, gen == currentGeneration() {
            pendingZoom = nil
            holdLens = nil
            zoom = pending
            applyCurrentPlan(ramp: true)
        }
    }

    private func refreshRotation(for lens: LensKind) {
        guard let device = devices[lens] else { return }
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        rotationCoordinator = coordinator
        previewObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak self] coord, _ in
            let angle = coord.videoRotationAngleForHorizonLevelPreview
            DispatchQueue.main.async {
                guard let connection = self?.previewLayer?.connection, connection.isVideoRotationAngleSupported(angle) else { return }
                connection.videoRotationAngle = angle
            }
        }
    }

    /// A lens couldn't be opened: step down to its next safer mode, or turn it off.
    private func handleFailure(lens: LensKind, profile: CaptureProfile) {
        let all = CaptureProfile.all
        let index = all.firstIndex(of: profile) ?? 0
        let next = index + 1 < all.count ? all[index + 1] : nil
        store.setProfile(next, for: lens)
        if let next {
            showToast("\(lens.name) didn't open · trying \(next.name)")
        } else {
            showToast("\(lens.name) isn't working · turned off (retry in Lens Lab)")
            if lens == .front {
                isFront = false
                zoom = 1
            }
        }
        applyCurrentPlan()
    }

    // MARK: - Photos

    func capture() {
        takePhoto(burst: false)
    }

    /// One photo, or one frame of a burst (fast, no flash, no Live).
    private func takePhoto(burst: Bool) {
        guard activeLens != nil else { return }
        let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture
        let photoMode = mode == .photo
        let flash: AVCaptureDevice.FlashMode = photoMode && !burst ? flashMode : .off
        var quality = photoMode ? store.photoQuality.av : .speed
        if let cap = activeProfile?.quality.av, cap.rawValue < quality.rawValue { quality = cap }
        if burst { quality = .speed }
        var format: PhotoFormat = photoMode ? store.photoFormat : .heif
        if burst, format == .raw { format = .heif }
        let crop: CGFloat? = photoMode && format != .raw ? store.photoAspect.longToShort : nil
        let live = photoMode && store.livePhoto && !burst
        // Sharper Zoom: only where the Ultra Wide is cropped in (1×–3× and Auto Macro).
        let cropped = appliedPlan.map { $0.lens == .ultraWide && $0.sharpCrop && $0.deviceZoom >= 1.5 } ?? false
        let merge = photoMode && !burst && !isRecording && store.sharperZoom && cropped
            && format != .raw && !live && flash != .on
        if !burst { UIImpactFeedbackGenerator(style: .light).impactOccurred() }

        sessionQueue.async {
            guard self.deviceInput != nil, self.session.outputs.contains(self.photoOutput) else { return }
            // A burst skips a frame while the camera is still busy with the last ones.
            if burst, self.captureDelegates.count >= 3 { return }
            if let connection = self.photoOutput.connection(with: .video), let angle,
               connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }

            if merge, flash == .off || !self.photoOutput.isFlashScene,
               let bracket = self.makeBracketSettings(format: format) {
                let id = bracket.uniqueID
                let delegate = BracketCaptureDelegate(
                    willCapture: { DispatchQueue.main.async { self.flashBlink() } },
                    completion: { frames in
                        self.sessionQueue.async { self.captureDelegates[id] = nil }
                        self.saveMerged(frames, jpeg: format == .jpeg, longToShort: crop)
                    }
                )
                self.captureDelegates[id] = delegate
                self.photoOutput.capturePhoto(with: bracket, delegate: delegate)
                return
            }

            let settings = self.makePhotoSettings(format: format, flash: flash, quality: quality, live: live)
            let id = settings.uniqueID
            let delegate = PhotoCaptureDelegate(
                willCapture: {
                    DispatchQueue.main.async {
                        if burst {
                            if self.burstTask != nil { self.burstCount += 1 }
                        } else {
                            self.flashBlink()
                        }
                    }
                },
                completion: { data, liveURL, isProxy in
                    self.sessionQueue.async { self.captureDelegates[id] = nil }
                    if let data, isProxy {
                        self.saveProxy(data)
                    } else if let data {
                        self.savePhoto(data, liveURL: liveURL, longToShort: crop)
                    } else {
                        if let liveURL { try? FileManager.default.removeItem(at: liveURL) }
                        DispatchQueue.main.async { self.showToast("Photo failed · try again") }
                    }
                }
            )
            self.captureDelegates[id] = delegate
            self.photoOutput.capturePhoto(with: settings, delegate: delegate)
        }
    }

    /// Sharper Zoom: the frames are merged off the main thread; the first one is used if merging can't be done.
    private func saveMerged(_ frames: [Data], jpeg: Bool, longToShort: CGFloat?) {
        guard let first = frames.first else {
            DispatchQueue.main.async { self.showToast("Photo failed · try again") }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            if let thumb = Self.thumbnail(from: first) {
                DispatchQueue.main.async { self.thumbnail = thumb }
            }
            let merged = frames.count > 1 ? FrameMerger.merge(frames, jpeg: jpeg) : nil
            self.savePhoto(merged ?? first, liveURL: nil, longToShort: longToShort)
        }
    }

    private func savePhoto(_ data: Data, liveURL: URL?, longToShort: CGFloat?) {
        DispatchQueue.global(qos: .userInitiated).async {
            var output = data
            var live = liveURL
            if let ratio = longToShort, let cropped = Self.crop(data, longToShort: ratio) {
                output = cropped
                // A cropped picture no longer matches its Live video, so it's saved as a still.
                if let url = live {
                    try? FileManager.default.removeItem(at: url)
                    live = nil
                }
            }
            if let thumb = Self.thumbnail(from: output) {
                DispatchQueue.main.async { self.thumbnail = thumb }
            }
            let pairedVideo = live
            self.addToLibrary({ request in
                request.addResource(with: .photo, data: output, options: nil)
                if let pairedVideo {
                    let options = PHAssetResourceCreationOptions()
                    options.shouldMoveFile = true
                    request.addResource(with: .pairedVideo, fileURL: pairedVideo, options: options)
                }
            }, failed: {
                if let pairedVideo { try? FileManager.default.removeItem(at: pairedVideo) }
            })
        }
    }

    /// A deferred photo: saved now as a "proxy", and Photos finishes Apple's processing in the background.
    private func saveProxy(_ data: Data) {
        DispatchQueue.global(qos: .userInitiated).async {
            if let thumb = Self.thumbnail(from: data) {
                DispatchQueue.main.async { self.thumbnail = thumb }
            }
            self.addToLibrary { request in
                request.addResource(with: .photoProxy, data: data, options: nil)
            }
        }
    }

    /// Center-crops a photo to 1:1 or 16:9 (keeps its format and metadata).
    /// Returns nil when no crop is needed or it can't be done.
    static func crop(_ data: Data, longToShort target: CGFloat) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let long = max(w, h), short = min(w, h)
        guard short > 0, abs(long / short - target) > 0.01 else { return nil }
        var newLong = long, newShort = short
        if long / short > target {
            newLong = (short * target).rounded()
        } else {
            newShort = (long / target).rounded()
        }
        let cropW = w >= h ? newLong : newShort
        let cropH = w >= h ? newShort : newLong
        let rect = CGRect(x: ((w - cropW) / 2).rounded(), y: ((h - cropH) / 2).rounded(), width: cropW, height: cropH)
        guard let cropped = image.cropping(to: rect) else { return nil }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, type, 1, nil) else { return nil }
        var properties = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]) ?? [:]
        let exifKey = kCGImagePropertyExifDictionary as String
        if var exif = properties[exifKey] as? [String: Any] {
            exif[kCGImagePropertyExifPixelXDimension as String] = cropped.width
            exif[kCGImagePropertyExifPixelYDimension as String] = cropped.height
            properties[exifKey] = exif
        }
        properties[kCGImageDestinationLossyCompressionQuality as String] = 0.92
        CGImageDestinationAddImage(destination, cropped, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    private static func thumbnail(from data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 240,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }

    private func addToLibrary(_ change: @escaping (PHAssetCreationRequest) -> Void, failed: (() -> Void)? = nil) {
        library.requestAccessForSaving { allowed in
            guard allowed else {
                DispatchQueue.main.async { self.showToast("Allow Photos access in Settings to save") }
                failed?()
                return
            }
            let location = self.locator.latest
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                change(request)
                if let location { request.location = location }
            }) { ok, _ in
                if !ok {
                    DispatchQueue.main.async { self.showToast("Couldn't save to Photos") }
                    failed?()
                }
            }
        }
    }

    // MARK: - Video

    private func startMovie() {
        guard activeLens != nil else { return }
        let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture
        isRecording = true
        recordingStarted = nil
        cancelBridge()
        UIApplication.shared.isIdleTimerDisabled = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        sessionQueue.async {
            guard self.session.outputs.contains(self.movieOutput), !self.movieOutput.isRecording,
                  let connection = self.movieOutput.connection(with: .video) else {
                DispatchQueue.main.async {
                    self.showToast("Camera isn't ready to film yet")
                    self.recordingEnded()
                }
                return
            }
            if let angle, connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension("mov")
            let delegate = MovieRecordingDelegate(
                onStart: {
                    DispatchQueue.main.async { self.recordingStarted = Date() }
                },
                onFinish: { fileURL, error in
                    var success = true
                    if let error = error as NSError? {
                        success = (error.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool) ?? false
                    }
                    self.sessionQueue.async { self.movieDelegate = nil }
                    DispatchQueue.main.async {
                        self.recordingEnded()
                        if success {
                            self.saveVideo(fileURL)
                        } else {
                            try? FileManager.default.removeItem(at: fileURL)
                            self.showToast("Recording failed")
                        }
                    }
                }
            )
            self.movieDelegate = delegate
            self.movieOutput.startRecording(to: url, recordingDelegate: delegate)
        }
    }

    private func stopMovie() {
        sessionQueue.async {
            if self.movieOutput.isRecording {
                self.movieOutput.stopRecording()
            } else {
                DispatchQueue.main.async { self.recordingEnded() }
            }
        }
    }

    private func recordingEnded() {
        isRecording = false
        recordingStarted = nil
        quickTaking = false
        quickLocked = false
        quickPending = false
        UIApplication.shared.isIdleTimerDisabled = false
        // Back to the right lens for the current zoom.
        applyCurrentPlan()
    }

    private func saveVideo(_ url: URL) {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 240)
        generator.generateCGImageAsynchronously(for: .zero) { image, _, _ in
            if let image {
                let thumb = UIImage(cgImage: image)
                DispatchQueue.main.async { self.thumbnail = thumb }
            }
            self.addToLibrary({ request in
                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = true
                request.addResource(with: .video, fileURL: url, options: options)
            }, failed: {
                try? FileManager.default.removeItem(at: url)
            })
        }
    }

    // MARK: - Heat

    /// When the phone gets hot, 60 fps drops to 30 so the picture keeps flowing instead of stuttering
    /// (or iOS stopping the camera). The next mode or lens change restores the normal rate.
    private func handlePressure(_ device: AVCaptureDevice) {
        let level = device.systemPressureState.level
        guard level == .serious || level == .critical else { return }
        sessionQueue.async {
            guard self.deviceInput?.device == device, (try? device.lockForConfiguration()) != nil else { return }
            defer { device.unlockForConfiguration() }
            let frame = device.activeVideoMinFrameDuration.seconds
            guard frame > 0, 1 / frame > 31 else { return }
            let cap = CMTime(value: 1, timescale: 30)
            let slowest = device.activeVideoMaxFrameDuration > cap ? device.activeVideoMaxFrameDuration : cap
            Self.setFrameDurations(device, fastest: cap, slowest: slowest)
            DispatchQueue.main.async { self.showToast("Phone is warm · 30 fps to stay smooth") }
        }
    }

    // MARK: - Small UI helpers

    private func flashBlink() {
        blink = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.blink = false }
    }

    // MARK: - QuickTake and burst (hold / slide the shutter in Photo mode)

    func startQuickTake() {
        guard mode == .photo, !isRecording, !quickTaking, burstTask == nil, activeLens != nil, !labActive else { return }
        cancelCountdown()
        cancelBridge()
        quickTaking = true
        quickLocked = false
        quickPending = true
        applyCurrentPlan()
    }

    func lockQuickTake() {
        guard quickTaking, !quickLocked else { return }
        quickLocked = true
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func stopQuickTake() {
        guard quickTaking else { return }
        if isRecording {
            stopMovie()
        } else {
            quickPending = false
            quickTaking = false
            quickLocked = false
            applyCurrentPlan()
        }
    }

    func startBurst() {
        guard mode == .photo, !isRecording, !quickTaking, burstTask == nil, activeLens != nil, !labActive else { return }
        cancelCountdown()
        burstCount = 0
        burstTask = Task { @MainActor [weak self] in
            var attempts = 0
            while attempts < 300, !Task.isCancelled {
                guard let self else { return }
                self.takePhoto(burst: true)
                attempts += 1
                try? await Task.sleep(nanoseconds: 110_000_000)
            }
        }
    }

    func stopBurst() {
        guard let task = burstTask else { return }
        task.cancel()
        burstTask = nil
        let count = burstCount
        burstCount = 0
        if count > 1 { showToast("\(count) photos") }
    }

    // MARK: - Auto Macro

    private struct FocusSample {
        let time: Date
        let position: Float
        let adjusting: Bool
    }

    /// The flower button shows at 3× and beyond (when both lenses can be used), so macro can always
    /// be switched by hand too: yellow = the Ultra Wide is taking the close-up.
    var macroOffered: Bool {
        macroActive || (store.autoMacro && ready && !isFront && !labActive
            && usableBackLenses.contains(.telephoto) && usableBackLenses.contains(.ultraWide)
            && zoom >= base(.telephoto) - 0.01)
    }

    /// The flower button.
    func toggleMacro() {
        if macroActive {
            // Like Apple's: tapping the yellow flower goes back to the 3× lens, and Auto Macro waits
            // until the 3× picture is sharp again (you moved away) before it can switch by itself.
            if !manualMacro { manualExitAt = Date() }
            macroOffByUser = true
            setMacro(false)
        } else {
            macroOffByUser = false
            macroExits = []
            manualMacro = true
            setMacro(true)
        }
    }

    private func setMacro(_ on: Bool) {
        guard on != macroActive else { return }
        macroActive = on
        if !on { manualMacro = false }
        macroEnteredAt = on ? Date() : nil
        nearSince = nil
        farSince = nil
        sharpSince = nil
        sharpSamples.removeAll()
        focusSamples.removeAll()
        UISelectionFeedbackGenerator().selectionChanged()
        applyCurrentPlan()
    }

    /// Zoomed out of the 3× range, flipped or turned off: start fresh.
    private func resetMacro() {
        autoExitAt = nil
        manualExitAt = nil
        macroOffByUser = false
        manualMacro = false
        macroExits = []
        nearSince = nil
        farSince = nil
        sharpSince = nil
        sharpSamples.removeAll()
        focusSamples.removeAll()
        if macroActive {
            macroActive = false
            macroEnteredAt = nil
        }
    }

    func macroSettingChanged() {
        if !store.autoMacro, macroActive { resetMacro() }
        // The 3× blur check (live frames) starts or stops with the setting.
        applyCurrentPlan()
    }

    /// The Ultra Wide focus position at which the subject is far enough for the 3× lens again.
    /// Apple's Camera decides by distance against each lens's closest focus (3× ≈ 60 cm, Ultra Wide 2 cm);
    /// apps can't read the distance, but the Ultra Wide's focus position goes roughly with 1 ÷ distance:
    /// 0 at its closest focus, `wideFar` for far away. Back to 3× at about 1.3× the 3×'s closest focus,
    /// nudged later if it came back too early before (or sooner if you had to tap the flower).
    private var macroExitPosition: Float {
        let wideMin = Float(devices[.ultraWide]?.minimumFocusDistance ?? -1)
        let teleMin = Float(devices[.telephoto]?.minimumFocusDistance ?? -1)
        let closest = wideMin > 0 ? wideMin : 20
        let teleClosest = teleMin > 0 ? teleMin : 600
        let position = wideFar * (1 - closest / (teleClosest * 1.3)) + macroReturnBias
        return min(wideFar - 0.004, position)
    }

    private func nudgeReturn(_ step: Float) {
        macroReturnBias = min(0.03, max(-0.03, macroReturnBias + step))
        UserDefaults.standard.set(macroReturnBias, forKey: "macro.returnBias")
    }

    /// While you use the Ultra Wide normally (most things are far away), note where its focus settles:
    /// the upper part of that is this lens's "far away" position.
    private func learnWideFar(now: Date) {
        guard activeLens == .ultraWide, !macroActive, !switching, !labActive, !aeafLocked,
              now.timeIntervalSince(lensSince) >= 1, let wide = devices[.ultraWide],
              wide.focusMode == .continuousAutoFocus, !wide.isAdjustingFocus else { return }
        let position = wide.lensPosition
        guard position > 0.05, position < 0.995 else { return } // 1.0 = not focused yet
        wideFocusLog.append(position)
        if wideFocusLog.count > 600 { wideFocusLog.removeFirst(wideFocusLog.count - 600) }
        wideFocusNew += 1
        guard wideFocusLog.count >= 120, wideFocusNew >= 20 else { return } // every 5 s of use
        wideFocusNew = 0
        let sorted = wideFocusLog.sorted()
        let measured = sorted[(sorted.count - 1) * 3 / 4]
        wideFar = min(0.99, max(0.6, wideFar * 0.7 + measured * 0.3))
        UserDefaults.standard.set(wideFar, forKey: "macro.wideFar")
    }

    /// Too close for the 3×: the Ultra Wide takes over with the same framing (flower turns yellow).
    private func enterAutoMacro(now: Date) {
        // It came straight back after handing over to the 3× by itself: the subject was still
        // too close, so next time wait until it's a little farther.
        if let handedBack = autoExitAt, now.timeIntervalSince(handedBack) < 10 { nudgeReturn(0.006) }
        autoExitAt = nil
        manualExitAt = nil
        manualMacro = false
        setMacro(true)
    }

    /// The last second of 3× sharpness readings: about 0.06+ when sharp, about 0.03 badly out of focus.
    /// `blurry` = blurry the whole second; `clear` = clearly sharp the whole second.
    private func sharpnessSummary(now: Date) -> (mean: Double?, blurry: Bool, clear: Bool) {
        let values = sharpSamples.compactMap { $0.value }
        guard let first = sharpSamples.first, now.timeIntervalSince(first.time) >= 0.7,
              values.count >= 3, values.count * 2 >= sharpSamples.count else {
            return (values.isEmpty ? nil : values.reduce(0, +) / Double(values.count), false, false)
        }
        let mean = values.reduce(0, +) / Double(values.count)
        let highest = values.max() ?? 0
        let lowest = values.min() ?? 0
        return (mean, mean < 0.04 && highest < 0.055, mean >= 0.05 && lowest >= 0.04)
    }

    /// Four times a second. Apps can't read how far away the subject is (Apple's Camera can, from all
    /// its lenses at once), so the 3× picture tells: it stays blurry although the telephoto has focused
    /// (or keeps trying) → too close for it. On the Ultra Wide, its focus position tells when the
    /// subject is far enough again.
    private func macroTick() {
        let now = Date()
        if activeLens != tickLens {
            tickLens = activeLens
            lensSince = now
            sharpSamples.removeAll()
        }
        learnWideFar(now: now)
        let tele = devices[.telephoto]
        let checking = appliedPlan?.focusCheck == true && activeLens == .telephoto && tele != nil
        if checking, let tele {
            let point = tele.isFocusPointOfInterestSupported ? tele.focusPointOfInterest : CGPoint(x: 0.5, y: 0.5)
            monitor.setFocusRegion(point: point, zoom: tele.videoZoomFactor)
        }
        if checking, let reading = monitor.latestSharpness() {
            sharpSamples.append((now, reading.value))
        }
        sharpSamples.removeAll { now.timeIntervalSince($0.time) > 1.0 }
        let sharp = sharpnessSummary(now: now)

        if store.showInfo, let lens = activeLens, let device = devices[lens] {
            var text = String(format: "focus %.2f", device.lensPosition)
            if device.isAdjustingFocus { text += " ⟳" }
            if checking {
                if let mean = sharp.mean {
                    text += String(format: " · sharp %.3f", mean) + (sharp.blurry ? " blurry" : "")
                } else {
                    text += " · sharp –"
                }
            } else if lens == .telephoto, store.autoMacro, mode == .photo, focusCheckOff {
                text += " · blur check off (camera error)"
            }
            if lens == .telephoto, store.autoMacro {
                if macroOffByUser { text += " · auto off" }
                if aeafLocked { text += " · AE/AF lock" }
            }
            if macroActive {
                text += manualMacro ? " · macro" : String(format: " · macro · 3× at %.2f", macroExitPosition)
            }
            if text != focusReadout { focusReadout = text }
        } else if !focusReadout.isEmpty {
            focusReadout = ""
        }

        let eligible = store.autoMacro && ready && !isFront && !labActive && !isRecording && !switching
            && !quickTaking && holdLens == nil && !pinching
            && usableBackLenses.contains(.telephoto) && usableBackLenses.contains(.ultraWide)
            && zoom >= base(.telephoto) - 0.01
        guard eligible else {
            nearSince = nil
            farSince = nil
            sharpSince = nil
            sharpSamples.removeAll()
            focusSamples.removeAll()
            return
        }

        if !macroActive {
            // Long-press AE/AF Lock is left alone.
            guard activeLens == .telephoto, let tele, now >= macroCooldownUntil, !aeafLocked,
                  now.timeIntervalSince(lensSince) >= 0.6,
                  tele.focusMode == .continuousAutoFocus || tele.focusMode == .autoFocus else {
                nearSince = nil
                sharpSince = nil
                focusSamples.removeAll()
                return
            }
            if checking {
                // Sharp right after the last hand-over to the 3×: that switch-back point was right.
                // Sharp right after you tapped the yellow flower: it could have switched back sooner.
                if let handedBack = autoExitAt, now.timeIntervalSince(handedBack) >= 10 { autoExitAt = nil }
                if let tapped = manualExitAt, now.timeIntervalSince(tapped) >= 8 { manualExitAt = nil }
                if sharp.clear {
                    if autoExitAt != nil {
                        autoExitAt = nil
                        nudgeReturn(-0.002)
                    }
                    if manualExitAt != nil {
                        manualExitAt = nil
                        nudgeReturn(-0.004)
                    }
                }
                // You turned macro off, then the 3× got sharp again (moved away): Auto Macro may come back.
                if macroOffByUser, sharp.clear {
                    if sharpSince == nil { sharpSince = now }
                    if let since = sharpSince, now.timeIntervalSince(since) >= 1.0 {
                        macroOffByUser = false
                        macroExits = []
                        sharpSince = nil
                    }
                } else {
                    sharpSince = nil
                }
                // Blurry for a whole second while focused somewhere near (or still searching):
                // not a far-away blur like fog.
                let near = tele.isAdjustingFocus || tele.lensPosition <= 0.7
                if sharp.blurry, near, !macroOffByUser {
                    enterAutoMacro(now: now)
                }
                return
            }

            // No live frames to look at (Video mode): judge by the focus alone.
            guard !macroOffByUser else {
                nearSince = nil
                focusSamples.removeAll()
                return
            }
            let position = tele.lensPosition
            focusSamples.append(FocusSample(time: now, position: position, adjusting: tele.isAdjustingFocus))
            focusSamples.removeAll { now.timeIntervalSince($0.time) > 2 }

            // 1. Parked at (or near) its closest focus.
            if position <= 0.15 {
                if nearSince == nil { nearSince = now }
            } else {
                nearSince = nil
            }
            let parked = nearSince.map { now.timeIntervalSince($0) >= 0.7 } ?? false
            // 2. Hunting near its closest focus and never settling.
            let span = focusSamples.first.map { now.timeIntervalSince($0.time) } ?? 0
            let busy = Double(focusSamples.filter { $0.adjusting }.count) / Double(max(focusSamples.count, 1))
            let closest = focusSamples.map(\.position).min() ?? 1
            let hunting = span >= 1.5 && busy >= 0.7 && closest <= 0.3

            if parked || hunting {
                enterAutoMacro(now: now)
            }
        } else {
            // Switched on by itself: back to the 3× lens once the subject is far enough, like Apple's.
            // (Turned on with the flower: stays until you tap it again or zoom out.)
            guard !manualMacro, activeLens == .ultraWide, let wide = devices[.ultraWide] else {
                farSince = nil
                return
            }
            if let entered = macroEnteredAt, now.timeIntervalSince(entered) < 1.5 { return } // let it focus first
            let far = !wide.isAdjustingFocus && wide.lensPosition >= macroExitPosition
            if far {
                if farSince == nil { farSince = now }
            } else {
                farSince = nil
            }
            if let since = farSince, now.timeIntervalSince(since) >= 1.0 {
                setMacro(false)
                autoExitAt = now
                macroCooldownUntil = now.addingTimeInterval(2)
                macroExits = macroExits.filter { now.timeIntervalSince($0) < 30 } + [now]
                // It keeps flipping back and forth: leave it to the flower until the 3× is sharp again.
                if macroExits.count >= 3 {
                    macroOffByUser = true
                    macroExits = []
                }
            }
        }
    }

    // MARK: - QR codes

    private func sawCode(_ text: String) {
        guard mode == .photo, !isRecording else { return }
        if detectedCode?.text != text { detectedCode = DetectedCode(text) }
        codeClear?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.detectedCode = nil }
        codeClear = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    /// Opens the link in the QR code, or copies its text.
    func openDetectedCode() {
        guard let code = detectedCode else { return }
        if let url = code.url {
            UIApplication.shared.open(url) { opened in
                if !opened {
                    UIPasteboard.general.string = code.text
                    self.showToast("Copied")
                }
            }
        } else {
            UIPasteboard.general.string = code.text
            showToast("Copied")
        }
        detectedCode = nil
    }

    func showToast(_ text: String) {
        toast = text
        toastWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.toast = nil }
        toastWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: work)
    }
}

/// Keeps one photo (its Live Photo video, or its deferred proxy) until it's finished, then hands them back.
final class PhotoCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    private let willCapture: () -> Void
    private let completion: (Data?, URL?, Bool) -> Void
    private var data: Data?
    private var liveURL: URL?
    private var isProxy = false

    init(willCapture: @escaping () -> Void, completion: @escaping (Data?, URL?, Bool) -> Void) {
        self.willCapture = willCapture
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        willCapture()
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if error == nil, let representation = photo.fileDataRepresentation() {
            data = representation
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCapturingDeferredPhotoProxy deferredPhotoProxy: AVCaptureDeferredPhotoProxy?,
                     error: Error?) {
        if error == nil, let representation = deferredPhotoProxy?.fileDataRepresentation() {
            data = representation
            isProxy = true
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingLivePhotoToMovieFileAt outputFileURL: URL,
                     duration: CMTime, photoDisplayTime: CMTime, resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        if error == nil {
            liveURL = outputFileURL
        } else {
            try? FileManager.default.removeItem(at: outputFileURL)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        completion(data, liveURL, isProxy)
    }
}

/// Reports when a video recording really starts and when its file is finished.
final class MovieRecordingDelegate: NSObject, AVCaptureFileOutputRecordingDelegate {
    private let onStart: () -> Void
    private let onFinish: (URL, Error?) -> Void

    init(onStart: @escaping () -> Void, onFinish: @escaping (URL, Error?) -> Void) {
        self.onStart = onStart
        self.onFinish = onFinish
    }

    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        onStart()
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        onFinish(outputFileURL, error)
    }
}
