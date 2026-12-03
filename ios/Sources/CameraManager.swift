import AVFoundation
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

    var pipeline: CaptureMode.Pipeline { mode.pipeline }
    var stills: Bool { mode.usesPhotoOutput }

    /// True when only zoom / torch differ, which can change without rebuilding the session.
    func sameSetup(as other: CapturePlan) -> Bool {
        let videoMatters = pipeline == .movie || pipeline == .timelapse
        return lens == other.lens && profile == other.profile && mirror == other.mirror
            && pipeline == other.pipeline && stills == other.stills
            && (!videoMatters || (video == other.video && enhancedStabilization == other.enhancedStabilization))
            && sharpCrop == other.sharpCrop && audio == other.audio && monitor == other.monitor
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
    var flashMode: AVCaptureDevice.FlashMode = .auto
    private(set) var torchMode: AVCaptureDevice.TorchMode = .off
    private(set) var exposureBias: Float = 0
    private(set) var aeafLocked = false
    private(set) var switching = false
    /// Filming, time-lapse or panorama in progress.
    private(set) var isRecording = false
    private(set) var recordingStarted: Date?
    private(set) var countdown: Int?
    private(set) var panoPreview: UIImage?
    private(set) var processing: String?
    private(set) var thumbnail: UIImage?
    private(set) var toast: String?
    private(set) var blink = false
    private(set) var noWorkingCamera = false
    private(set) var labActive = false
    private(set) var infoLine = ""
    var statusLine = ""

    let session = AVCaptureSession()
    let store: LensStore

    /// True when iOS doesn't offer the main (1×) lens to apps at all.
    var mainLensMissing: Bool { ready && !hardwareLenses.contains(.wide) }

    /// Speed of animated zooms, in doublings per second.
    static let rampRate: Float = 7

    // MARK: Session-queue state
    private let sessionQueue = DispatchQueue(label: "brokenlens.session")
    private let frameQueue = DispatchQueue(label: "brokenlens.frames")
    private let photoOutput = AVCapturePhotoOutput()
    private let movieOutput = AVCaptureMovieFileOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let router = FrameRouter()
    private let monitor = FrameMonitor()
    private let generationLock = NSLock()
    @ObservationIgnored private var devices: [LensKind: AVCaptureDevice] = [:]
    @ObservationIgnored private var deviceInput: AVCaptureDeviceInput?
    @ObservationIgnored private var audioInput: AVCaptureDeviceInput?
    @ObservationIgnored private var configuredPlan: CapturePlan?
    @ObservationIgnored private var sessionBias: Float = 0
    @ObservationIgnored private var captureDelegates: [Int64: PhotoCaptureDelegate] = [:]
    @ObservationIgnored private var movieDelegate: MovieRecordingDelegate?
    @ObservationIgnored private var generation = 0

    // MARK: Main-thread helpers
    @ObservationIgnored private var appliedPlan: CapturePlan?
    @ObservationIgnored private var wantsStart = false
    @ObservationIgnored private var autoFallback = true
    @ObservationIgnored private var pinchBase: CGFloat = 1
    @ObservationIgnored private var pinching = false
    @ObservationIgnored private var holdLens: LensKind?
    @ObservationIgnored private var pendingZoom: CGFloat?
    @ObservationIgnored private var bridgeWork: DispatchWorkItem?
    @ObservationIgnored private var recordingMode: CaptureMode?
    @ObservationIgnored private var timelapse: TimelapseRecorder?
    @ObservationIgnored private var pano: PanoStitcher?
    @ObservationIgnored private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    @ObservationIgnored private var previewObservation: NSKeyValueObservation?
    @ObservationIgnored private var toastWork: DispatchWorkItem?
    @ObservationIgnored private var countdownTask: Task<Void, Never>?
    @ObservationIgnored private weak var previewLayer: AVCaptureVideoPreviewLayer?

    private struct Configured {
        let aspect: CGFloat
        let flash: Bool
        let torch: Bool
        let video: VideoSpec?
        let info: String
    }

    private enum Outcome {
        case skipped
        case fast
        case configured(Configured)
        case failed
    }

    init(store: LensStore) {
        self.store = store

        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(router, queue: frameQueue)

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
            if let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError {
                self.showToast("Camera error \(error.code) · restarting")
            }
            self.sessionQueue.async {
                if !self.session.isRunning { self.session.startRunning() }
            }
        }
        center.addObserver(forName: AVCaptureDevice.subjectAreaDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.resetFocusToContinuous()
        }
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

    private func videoSpec(for mode: CaptureMode) -> VideoSpec {
        switch mode {
        case .slomo: return VideoSpec(resolution: .hd, fps: store.sloMoFPS, hdr: false)
        case .cinematic, .timelapse: return VideoSpec(resolution: .hd, fps: 30, hdr: false)
        default: return VideoSpec(resolution: store.videoResolution, fps: store.videoFPS, hdr: store.hdrVideo)
        }
    }

    private func makePlan(lens: LensKind, profile: CaptureProfile, deviceZoom: CGFloat,
                          mode planMode: CaptureMode, monitor: Bool) -> CapturePlan {
        let audio = planMode.recordsSound && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        return CapturePlan(
            lens: lens, profile: profile, deviceZoom: deviceZoom,
            mirror: lens == .front && store.mirrorFront,
            mode: planMode, video: videoSpec(for: planMode),
            sharpCrop: lens == .ultraWide && !hardwareLenses.contains(.wide),
            audio: audio, monitor: monitor,
            torch: planMode.isVideo && lens.isBack ? torchMode : .off,
            enhancedStabilization: store.enhancedStabilization
        )
    }

    private func currentPlan() -> CapturePlan? {
        let planMode: CaptureMode = labActive ? .photo : mode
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
        if isRecording { stopCapture() }
        sessionQueue.async {
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    func setMode(_ newMode: CaptureMode) {
        guard newMode != mode, !isRecording, !labActive else { return }
        cancelCountdown()
        cancelBridge()
        mode = newMode
        if newMode == .pano && isFront {
            isFront = false
            zoom = 1
        }
        if newMode.recordsSound, AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                DispatchQueue.main.async { self.applyCurrentPlan() }
            }
        }
        applyCurrentPlan()
    }

    /// Swipe on the viewfinder: right = the mode on the left, left = the mode on the right.
    func swipeMode(towardsRight: Bool) {
        let modes = CaptureMode.allCases
        guard let index = modes.firstIndex(of: mode) else { return }
        let next = towardsRight ? index - 1 : index + 1
        if modes.indices.contains(next) { setMode(modes[next]) }
    }

    /// Settings that need a new sensor mode (video format, mirroring…) changed.
    func settingsChanged() {
        guard !labActive, !isRecording else { return }
        applyCurrentPlan()
    }

    func setZoom(_ value: CGFloat, animated: Bool = false) {
        cancelBridge()
        let range = zoomRange
        let clamped = min(max(value, range.lowerBound), range.upperBound)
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
        if mode == .pano {
            showToast("Pano uses the back camera")
            return
        }
        if !isFront {
            guard hardwareLenses.contains(.front), store.profile(for: .front) != nil else {
                showToast("Front camera is off · turn it on in Lens Lab")
                return
            }
        }
        cancelCountdown()
        cancelBridge()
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
        guard mode != .pano else { return }
        switch flashMode {
        case .auto: flashMode = .on
        case .on: flashMode = .off
        default: flashMode = .auto
        }
        showToast(flashMode == .auto ? "Flash Auto" : flashMode == .on ? "Flash On" : "Flash Off")
    }

    func setExposureBias(_ value: Float) {
        let clamped = min(max(value, -2), 2)
        guard clamped != exposureBias else { return }
        exposureBias = clamped
        sessionQueue.async {
            self.sessionBias = clamped
            guard let device = self.deviceInput?.device, (try? device.lockForConfiguration()) != nil else { return }
            device.setExposureTargetBias(min(max(clamped, device.minExposureTargetBias), device.maxExposureTargetBias),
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
        setPointOfInterest(devicePoint, followScene: true)
    }

    /// Long press: AE/AF LOCK — focus and exposure stay put until the next tap.
    func lockFocusAndExposure(at devicePoint: CGPoint) {
        aeafLocked = true
        setPointOfInterest(devicePoint, followScene: false)
    }

    private func setPointOfInterest(_ devicePoint: CGPoint, followScene: Bool) {
        let lockedFocus = activeProfile?.focus == .locked
        sessionQueue.async {
            guard let device = self.deviceInput?.device, (try? device.lockForConfiguration()) != nil else { return }
            // .autoFocus / .autoExpose adjust once and then hold (lock) by themselves.
            if !lockedFocus, device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.autoFocus) {
                device.focusPointOfInterest = devicePoint
                device.focusMode = .autoFocus
            }
            if device.isExposurePointOfInterestSupported, device.isExposureModeSupported(.autoExpose) {
                device.exposurePointOfInterest = devicePoint
                device.exposureMode = .autoExpose
            }
            device.isSubjectAreaChangeMonitoringEnabled = followScene
            device.unlockForConfiguration()
        }
    }

    private func resetFocusToContinuous() {
        guard !aeafLocked else { return }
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
            stopCapture()
            return
        }
        guard activeLens != nil, !labActive else { return }
        if mode == .cinematic, processing != nil {
            showToast("Still adding the blur to the last video…")
            return
        }
        let delay = mode.hasSelfTimer ? store.photoTimer : 0
        if delay > 0 {
            runCountdown(delay)
        } else {
            fireShutter()
        }
    }

    private func fireShutter() {
        switch mode.pipeline {
        case .photo: capture()
        case .movie: startMovie()
        case .timelapse: startTimelapse()
        case .pano: startPano()
        }
    }

    private func stopCapture() {
        switch recordingMode?.pipeline {
        case .movie?: stopMovie()
        case .timelapse?: stopTimelapse()
        case .pano?: stopPano()
        default: recordingEnded()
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

    private func beginRecording() {
        recordingMode = mode
        isRecording = true
        recordingStarted = nil
        cancelBridge()
        UIApplication.shared.isIdleTimerDisabled = true
    }

    private func recordingEnded() {
        isRecording = false
        recordingStarted = nil
        recordingMode = nil
        panoPreview = nil
        UIApplication.shared.isIdleTimerDisabled = false
        // Back to the right lens for the current zoom.
        applyCurrentPlan()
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
            configuredPlan = plan
            if !session.isRunning { session.startRunning() }
            return .fast
        }

        guard let result = configure(plan) else {
            configuredPlan = nil
            return .failed
        }
        configuredPlan = plan
        monitor.reset()
        if !session.isRunning { session.startRunning() }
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

    /// Everything goes into ONE begin/commit block, so the camera pipeline is rebuilt once.
    private func configure(_ plan: CapturePlan) -> Configured? {
        guard let device = devices[plan.lens] else { return nil }

        session.beginConfiguration()
        defer { session.commitConfiguration() }

        if session.sessionPreset != .inputPriority, session.canSetSessionPreset(.inputPriority) {
            session.sessionPreset = .inputPriority
        }

        // Camera input: only swapped when the lens really changes.
        if deviceInput?.device != device {
            if let old = deviceInput {
                session.removeInput(old)
                deviceInput = nil
            }
            guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return nil }
            session.addInput(input)
            deviceInput = input
        }

        // Microphone: only when filming with sound (otherwise iOS shows the orange dot for nothing).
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
        let wantsFrames = plan.monitor || plan.pipeline == .timelapse || plan.pipeline == .pano
        setOutput(photoOutput, attached: plan.stills)
        setOutput(movieOutput, attached: plan.pipeline == .movie)
        if wantsFrames {
            let format = plan.pipeline == .pano ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: format]
        }
        setOutput(videoOutput, attached: wantsFrames)
        router.route(to: plan.monitor ? monitor : nil)

        var applied: VideoSpec?
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            switch plan.pipeline {
            case .movie, .timelapse:
                if let choice = Self.pickVideoFormat(device, plan.video, sharpCrop: plan.sharpCrop) {
                    device.activeFormat = choice.format
                    applied = choice.spec
                }
            case .photo:
                // When the Ultra Wide makes 1×–3× for the missing main lens, give it its
                // full-sensor stream so the zoomed-in view stays sharp.
                let maxPreviewWidth: Int32 = plan.sharpCrop ? 4032 : 2016
                if let format = Self.pickFormat(device, plan.profile.resolution, maxPreviewWidth: maxPreviewWidth) {
                    device.activeFormat = format
                }
            case .pano:
                if let format = Self.pickFormat(device, .max, maxPreviewWidth: 1920) {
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

        if plan.stills {
            configurePhotoOutput(for: plan, device: device, video: applied)
        }

        var stabilization = "off"
        if plan.pipeline == .movie, let connection = movieOutput.connection(with: .video) {
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = plan.mirror
            }
            if connection.isVideoStabilizationSupported {
                // Standard stabilization keeps filming light and lag-free; the heavier
                // "extended" mode is the Enhanced Stabilization setting.
                let format = device.activeFormat
                let wanted: [AVCaptureVideoStabilizationMode] =
                    plan.enhancedStabilization && plan.mode != .slomo ? [.cinematicExtended, .cinematic, .standard] : [.standard]
                let chosen = wanted.first { format.isVideoStabilizationModeSupported($0) } ?? .off
                connection.preferredVideoStabilizationMode = chosen
                stabilization = Self.name(of: chosen)
            }
            if movieOutput.availableVideoCodecTypes.contains(.hevc) {
                movieOutput.setOutputSettings([AVVideoCodecKey: AVVideoCodecType.hevc], for: connection)
            }
        }

        if wantsFrames, let connection = videoOutput.connection(with: .video) {
            // Panorama slices are cut from upright (portrait) frames.
            let angle: CGFloat = plan.pipeline == .pano ? 90 : 0
            if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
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
            info = "\(plan.lens.name) · \(plan.mode.rawValue.lowercased()) \(dims.width)×\(dims.height) @\(fps)fps\(video.hdr ? " HDR" : "") · stabilization \(stabilization)"
        } else if plan.stills {
            let photo = photoOutput.maxPhotoDimensions
            info = "\(plan.lens.name) · \(plan.profile.name) · preview \(dims.width)×\(dims.height) @\(fps)fps · photo \(photo.width)×\(photo.height)"
        } else {
            info = "\(plan.lens.name) · \(plan.mode.rawValue.lowercased()) \(dims.width)×\(dims.height) @\(fps)fps"
        }
        return Configured(
            aspect: aspect,
            flash: plan.stills && photoOutput.supportedFlashModes.contains(.on),
            torch: device.hasTorch && device.isTorchModeSupported(.on),
            video: applied,
            info: info
        )
    }

    /// Photo mode: full quality. While filming: light stills, so the video stays smooth.
    private func configurePhotoOutput(for plan: CapturePlan, device: AVCaptureDevice, video: VideoSpec?) {
        let sizes = device.activeFormat.supportedMaxPhotoDimensions
            .sorted { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }
        guard session.outputs.contains(photoOutput) else { return }

        if plan.pipeline == .photo {
            photoOutput.maxPhotoQualityPrioritization = .quality
            if let largest = sizes.last { photoOutput.maxPhotoDimensions = largest }
            if photoOutput.isZeroShutterLagSupported, !photoOutput.isZeroShutterLagEnabled {
                photoOutput.isZeroShutterLagEnabled = true
            }
            // Faster shutter: the next photo can start while the last one is still processing.
            if photoOutput.isResponsiveCaptureSupported, !photoOutput.isResponsiveCaptureEnabled {
                photoOutput.isResponsiveCaptureEnabled = true
            }
            if photoOutput.isFastCapturePrioritizationSupported, !photoOutput.isFastCapturePrioritizationEnabled {
                photoOutput.isFastCapturePrioritizationEnabled = true
            }
        } else {
            if photoOutput.isFastCapturePrioritizationEnabled { photoOutput.isFastCapturePrioritizationEnabled = false }
            if photoOutput.isResponsiveCaptureEnabled { photoOutput.isResponsiveCaptureEnabled = false }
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

    private static func name(of mode: AVCaptureVideoStabilizationMode) -> String {
        switch mode {
        case .cinematicExtended: return "extended"
        case .cinematic: return "cinematic"
        case .standard: return "standard"
        case .off: return "off"
        default: return "auto"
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
        let rates = [spec.fps] + [240, 120, 60, 30].filter { $0 < spec.fps }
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
            if aeafLocked { aeafLocked = false }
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

        // Second half of a 3× → 1× change: the wide lens is open, now zoom it out smoothly.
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

    // MARK: - Photos (Photo, Portrait, stills while filming)

    func capture() {
        guard activeLens != nil else { return }
        let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture
        let flash: AVCaptureDevice.FlashMode = mode.isVideo ? .off : flashMode
        let quality = mode.isVideo ? AVCapturePhotoOutput.QualityPrioritization.speed : (activeProfile?.quality.av ?? .balanced)
        let crop: CGFloat? = mode.pipeline == .photo ? store.photoAspect.longToShort : nil
        let portrait = mode == .portrait
        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        sessionQueue.async {
            guard self.deviceInput != nil, self.session.outputs.contains(self.photoOutput) else { return }
            let settings: AVCapturePhotoSettings
            if self.photoOutput.availablePhotoCodecTypes.contains(.hevc) {
                settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            } else {
                settings = AVCapturePhotoSettings()
            }
            settings.maxPhotoDimensions = self.photoOutput.maxPhotoDimensions
            let maxQuality = self.photoOutput.maxPhotoQualityPrioritization
            settings.photoQualityPrioritization = quality.rawValue <= maxQuality.rawValue ? quality : maxQuality
            if self.photoOutput.supportedFlashModes.contains(flash) {
                settings.flashMode = flash
            }
            if let connection = self.photoOutput.connection(with: .video), let angle,
               connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }

            let id = settings.uniqueID
            let delegate = PhotoCaptureDelegate(
                willCapture: { DispatchQueue.main.async { self.flashBlink() } },
                completion: { data in
                    self.sessionQueue.async { self.captureDelegates[id] = nil }
                    if let data {
                        self.savePhoto(data, longToShort: crop, portrait: portrait)
                    } else {
                        DispatchQueue.main.async { self.showToast("Photo failed · try again") }
                    }
                }
            )
            self.captureDelegates[id] = delegate
            self.photoOutput.capturePhoto(with: settings, delegate: delegate)
        }
    }

    private func savePhoto(_ data: Data, longToShort: CGFloat?, portrait: Bool) {
        DispatchQueue.global(qos: .userInitiated).async {
            var output = data
            if let ratio = longToShort, let cropped = Self.crop(data, longToShort: ratio) {
                output = cropped
            }
            if portrait {
                if let blurred = PortraitEffect.apply(to: output) {
                    output = blurred
                } else {
                    DispatchQueue.main.async { self.showToast("No person found · saved a normal photo") }
                }
            }
            self.saveStill(output)
        }
    }

    private func saveStill(_ data: Data) {
        if let thumb = Self.thumbnail(from: data) {
            DispatchQueue.main.async { self.thumbnail = thumb }
        }
        addToLibrary { request in
            request.addResource(with: .photo, data: data, options: nil)
        }
    }

    /// Center-crops a photo to 1:1 or 16:9 (keeps its HEIC format and metadata).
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
        properties[kCGImageDestinationLossyCompressionQuality as String] = 0.9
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
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async { self.showToast("Allow Photos access in Settings to save") }
                failed?()
                return
            }
            PHPhotoLibrary.shared().performChanges({
                change(PHAssetCreationRequest.forAsset())
            }) { ok, _ in
                if !ok {
                    DispatchQueue.main.async { self.showToast("Couldn't save to Photos") }
                    failed?()
                }
            }
        }
    }

    // MARK: - Video, Slo-mo, Cinematic

    private func startMovie() {
        guard activeLens != nil else { return }
        let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture
        beginRecording()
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
                        let cinematic = self.recordingMode == .cinematic
                        self.recordingEnded()
                        if !success {
                            try? FileManager.default.removeItem(at: fileURL)
                            self.showToast("Recording failed")
                        } else if cinematic {
                            self.processCinematic(fileURL)
                        } else {
                            self.saveVideo(fileURL)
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

    private func processCinematic(_ url: URL) {
        processing = "Cinematic · 0%"
        CinematicEffect.process(url, progress: { value in
            let text = "Cinematic · \(Int(value * 100))%"
            DispatchQueue.main.async {
                if self.processing != nil, self.processing != text { self.processing = text }
            }
        }, completion: { output in
            DispatchQueue.main.async {
                self.processing = nil
                if let output {
                    try? FileManager.default.removeItem(at: url)
                    self.saveVideo(output)
                } else {
                    self.showToast("Couldn't add the blur · saved the normal video")
                    self.saveVideo(url)
                }
            }
        })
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

    // MARK: - Time-lapse

    private func startTimelapse() {
        let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? 90
        guard let recorder = TimelapseRecorder(rotation: angle) else {
            showToast("Couldn't start the time-lapse")
            return
        }
        beginRecording()
        recordingStarted = Date()
        timelapse = recorder
        router.route(to: recorder)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    private func stopTimelapse() {
        router.route(to: nil)
        let recorder = timelapse
        timelapse = nil
        recordingEnded()
        guard let recorder else { return }
        recorder.finish { url in
            DispatchQueue.main.async {
                if let url {
                    self.saveVideo(url)
                } else {
                    self.showToast("Time-lapse too short · film for a few seconds")
                }
            }
        }
    }

    // MARK: - Panorama

    private func startPano() {
        let stitcher = PanoStitcher()
        stitcher.onPreview = { image in
            DispatchQueue.main.async { self.panoPreview = image }
        }
        stitcher.onFull = {
            DispatchQueue.main.async {
                if self.isRecording, self.recordingMode == .pano { self.stopCapture() }
            }
        }
        beginRecording()
        pano = stitcher
        holdExposure(true)
        router.route(to: stitcher)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    private func stopPano() {
        router.route(to: nil)
        holdExposure(false)
        let stitcher = pano
        pano = nil
        recordingEnded()
        guard let stitcher else { return }
        processing = "Making panorama…"
        stitcher.finish { data in
            DispatchQueue.main.async { self.processing = nil }
            if let data {
                self.saveStill(data)
            } else {
                DispatchQueue.main.async { self.showToast("Move the phone slowly to one side to make a panorama") }
            }
        }
    }

    /// Keeps brightness and colour the same across the whole panorama.
    private func holdExposure(_ hold: Bool) {
        sessionQueue.async {
            guard let device = self.deviceInput?.device, (try? device.lockForConfiguration()) != nil else { return }
            if hold {
                if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
                if device.isWhiteBalanceModeSupported(.locked) { device.whiteBalanceMode = .locked }
            } else {
                if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
                if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
            }
            device.unlockForConfiguration()
        }
    }

    // MARK: - Small UI helpers

    private func flashBlink() {
        blink = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { self.blink = false }
    }

    func showToast(_ text: String) {
        toast = text
        toastWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.toast = nil }
        toastWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }
}

/// Keeps one photo's data until it's finished, then hands it back.
final class PhotoCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    private let willCapture: () -> Void
    private let completion: (Data?) -> Void
    private var data: Data?

    init(willCapture: @escaping () -> Void, completion: @escaping (Data?) -> Void) {
        self.willCapture = willCapture
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        willCapture()
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if error == nil { data = photo.fileDataRepresentation() }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        completion(data)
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
