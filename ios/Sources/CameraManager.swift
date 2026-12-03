import AVFoundation
import Photos
import UIKit

/// What the camera should be doing right now.
struct CapturePlan: Equatable {
    let lens: LensKind
    let profile: CaptureProfile
    let deviceZoom: CGFloat
    let mirror: Bool
}

final class CameraManager: NSObject, ObservableObject {
    // MARK: Published UI state (main thread only)
    @Published private(set) var authorization: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @Published private(set) var activeLens: LensKind?
    @Published private(set) var activeProfile: CaptureProfile?
    @Published private(set) var zoom: CGFloat = 1
    @Published private(set) var isFront = false
    @Published private(set) var flashSupported = false
    @Published private(set) var previewAspect: CGFloat = 3.0 / 4.0
    @Published private(set) var thumbnail: UIImage?
    @Published private(set) var toast: String?
    @Published private(set) var blink = false
    @Published private(set) var isLive = false
    @Published private(set) var noWorkingCamera = false
    @Published var flashMode: AVCaptureDevice.FlashMode = .auto
    @Published var statusLine = ""
    @Published private(set) var infoLine = ""

    let session = AVCaptureSession()
    let store: LensStore
    @Published private(set) var hardwareLenses: [LensKind] = []
    @Published private(set) var ready = false
    private(set) var bases: [LensKind: CGFloat] = [.ultraWide: 0.5, .wide: 1, .telephoto: 3, .front: 1]
    private var devices: [LensKind: AVCaptureDevice] = [:]
    private var wantsStart = false

    /// True when iOS doesn't offer the main (1×) lens to apps at all.
    var mainLensMissing: Bool { ready && !hardwareLenses.contains(.wide) }

    // MARK: Session-queue state
    private let sessionQueue = DispatchQueue(label: "brokenlens.session")
    private let frameQueue = DispatchQueue(label: "brokenlens.frames")
    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let monitor = FrameMonitor()
    private var deviceInput: AVCaptureDeviceInput?
    private var configuredPlan: CapturePlan?
    private var outputsReady = false
    private var captureDelegates: [Int64: PhotoCaptureDelegate] = [:]

    private let generationLock = NSLock()
    private var generation = 0

    // MARK: Main-thread state
    private var autoFallback = true
    private var labActive = false
    private var configuredAt: Date?
    private var lastShotAt = Date.distantPast
    private var interrupted = false
    private var pinchBase: CGFloat = 1
    private var pinching = false
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var previewObservation: NSKeyValueObservation?
    private var watchdog: Timer?
    private var toastWork: DispatchWorkItem?
    private weak var previewLayer: AVCaptureVideoPreviewLayer?

    private enum Outcome {
        case skipped
        case zoomOnly
        case restarted
        case configured(ok: Bool, aspect: CGFloat, flash: Bool, info: String)
    }

    init(store: LensStore) {
        self.store = store
        super.init()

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
        center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: .main) { [weak self] _ in
            self?.interrupted = true
        }
        center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: .main) { [weak self] _ in
            self?.interrupted = false
            self?.monitor.reset()
            self?.configuredAt = Date()
        }
        center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: .main) { [weak self] _ in
            guard let self else { return }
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
        return low...max(low, top)
    }

    /// The round buttons (.5, 1, 3) — shown even if a lens is broken, as long as
    /// another lens can cover that zoom.
    var zoomPresets: [CGFloat] {
        guard !isFront else { return [] }
        let range = zoomRange
        var presets = Set(hardwareLenses.filter(\.isBack).map(base))
        presets.insert(1) // 1× is always offered, even if another lens has to cover it
        return presets.filter { range.contains($0) }.sorted()
    }

    /// e.g. "1× via Ultra Wide" when the main lens is off.
    var servingNote: String? {
        guard !isFront, let active = activeLens else { return nil }
        let natural = hardwareLenses.filter(\.isBack).sorted { base($0) < base($1) }.last { base($0) <= zoom + 0.01 }
        guard let natural, natural != active else { return nil }
        return "using \(active.name)"
    }

    private func backLens(for zoom: CGFloat) -> LensKind? {
        let usable = usableBackLenses
        return usable.last { base($0) <= zoom + 0.01 } ?? usable.first
    }

    private func currentPlan() -> CapturePlan? {
        if isFront {
            guard hardwareLenses.contains(.front), let profile = store.profile(for: .front) else { return nil }
            return CapturePlan(lens: .front, profile: profile, deviceZoom: zoom, mirror: store.mirrorFront)
        }
        guard var lens = backLens(for: zoom) else { return nil }
        // While pinching in, keep the current lens (digital zoom) so the preview
        // doesn't freeze mid-gesture; the lens switch happens when the fingers lift.
        if pinching, let active = activeLens, active.isBack,
           usableBackLenses.contains(active), zoom >= base(active) - 0.01 {
            lens = active
        }
        guard let profile = store.profile(for: lens) else { return nil }
        return CapturePlan(lens: lens, profile: profile, deviceZoom: zoom / base(lens), mirror: false)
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
            startWatchdog()
            if labActive {
                sessionQueue.async { if !self.session.isRunning { self.session.startRunning() } }
            } else {
                applyCurrentPlan()
            }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { _ in
                DispatchQueue.main.async { self.start() }
            }
        default:
            break
        }
    }

    func stop() {
        watchdog?.invalidate()
        watchdog = nil
        configuredAt = nil
        sessionQueue.async {
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    func setZoom(_ value: CGFloat) {
        let range = zoomRange
        zoom = min(max(value, range.lowerBound), range.upperBound)
        applyCurrentPlan()
    }

    func pinch(scale: CGFloat, state: UIGestureRecognizer.State) {
        switch state {
        case .began:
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
        if !isFront {
            guard hardwareLenses.contains(.front), store.profile(for: .front) != nil else {
                showToast("Front camera is off · turn it on in Lens Lab")
                return
            }
        }
        isFront.toggle()
        zoom = 1
        applyCurrentPlan()
    }

    func cycleFlash() {
        switch flashMode {
        case .auto: flashMode = .on
        case .on: flashMode = .off
        default: flashMode = .auto
        }
        showToast(flashMode == .auto ? "Flash Auto" : flashMode == .on ? "Flash On" : "Flash Off")
    }

    func attach(_ layer: AVCaptureVideoPreviewLayer) {
        previewLayer = layer
        if let lens = activeLens {
            refreshRotation(for: lens)
            applyPreviewStabilization()
        }
    }

    func focus(at devicePoint: CGPoint) {
        let lockedFocus = activeProfile?.focus == .locked
        sessionQueue.async {
            guard let device = self.deviceInput?.device, (try? device.lockForConfiguration()) != nil else { return }
            if !lockedFocus, device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.autoFocus) {
                device.focusPointOfInterest = devicePoint
                device.focusMode = .autoFocus
            }
            if device.isExposurePointOfInterestSupported, device.isExposureModeSupported(.autoExpose) {
                device.exposurePointOfInterest = devicePoint
                device.exposureMode = .autoExpose
            }
            device.isSubjectAreaChangeMonitoringEnabled = true
            device.unlockForConfiguration()
        }
    }

    private func resetFocusToContinuous() {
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

    // MARK: - Lens Lab hooks

    func labOpened() {
        labActive = true
        autoFallback = false
        configuredAt = nil
        statusLine = ""
    }

    func labClosed() {
        labActive = false
        autoFallback = true
        isFront = false
        zoom = 1
        applyCurrentPlan()
    }

    /// Opens one lens in one mode and checks that a real picture comes out.
    @MainActor
    func test(lens: LensKind, profile: CaptureProfile) async -> Bool {
        let plan = CapturePlan(lens: lens, profile: profile, deviceZoom: 1,
                               mirror: lens == .front && store.mirrorFront)
        statusLine = "Opening \(lens.name) · \(profile.name)…"
        let gen = nextGeneration()
        let outcome: Outcome = await withCheckedContinuation { continuation in
            sessionQueue.async {
                continuation.resume(returning: self.execute(plan, generation: gen))
            }
        }
        didExecute(plan, outcome)
        if case .configured(let ok, _, _, _) = outcome, !ok {
            statusLine = "✗ \(lens.name) · \(profile.name): couldn't open"
            return false
        }
        monitor.reset()
        let started = Date()
        while Date().timeIntervalSince(started) < 5 {
            try? await Task.sleep(nanoseconds: 250_000_000)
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

    func applyCurrentPlan() {
        guard ready else { return }
        let range = zoomRange
        zoom = min(max(zoom, range.lowerBound), range.upperBound)
        guard let plan = currentPlan() else {
            noWorkingCamera = true
            return
        }
        noWorkingCamera = false
        let gen = nextGeneration()
        sessionQueue.async {
            let outcome = self.execute(plan, generation: gen)
            DispatchQueue.main.async { self.didExecute(plan, outcome) }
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
    private func execute(_ plan: CapturePlan, generation gen: Int) -> Outcome {
        guard gen == currentGeneration() else { return .skipped }
        setupOutputsIfNeeded()

        if let current = configuredPlan, let device = deviceInput?.device,
           current.lens == plan.lens, current.profile == plan.profile, current.mirror == plan.mirror {
            if (try? device.lockForConfiguration()) != nil {
                device.videoZoomFactor = clampZoom(device, plan.deviceZoom)
                device.unlockForConfiguration()
            }
            configuredPlan = plan
            if !session.isRunning {
                monitor.reset()
                session.startRunning()
                return .restarted
            }
            return .zoomOnly
        }

        let ok = configure(plan)
        configuredPlan = ok ? plan : nil
        monitor.reset()
        if ok && !session.isRunning { session.startRunning() }

        var aspect: CGFloat = 3.0 / 4.0
        var flash = false
        var info = ""
        if ok, let device = deviceInput?.device {
            let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
            let w = CGFloat(dims.width), h = CGFloat(dims.height)
            if w > 0, h > 0 { aspect = min(w, h) / max(w, h) }
            flash = photoOutput.supportedFlashModes.contains(.on)
            let frame = device.activeVideoMinFrameDuration.seconds
            let fps = frame > 0 ? Int((1 / frame).rounded()) : 0
            let photo = photoOutput.maxPhotoDimensions
            info = "\(plan.lens.name) · \(plan.profile.name) · preview \(dims.width)×\(dims.height) @\(fps)fps · photo \(photo.width)×\(photo.height)"
        }
        return .configured(ok: ok, aspect: aspect, flash: flash, info: info)
    }

    private func setupOutputsIfNeeded() {
        guard !outputsReady else { return }
        session.beginConfiguration()
        if session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(monitor, queue: frameQueue)
        if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
        session.commitConfiguration()
        outputsReady = true
    }

    private func configure(_ plan: CapturePlan) -> Bool {
        guard let device = devices[plan.lens] else { return false }

        session.beginConfiguration()
        if session.canSetSessionPreset(.inputPriority) { session.sessionPreset = .inputPriority }
        if let old = deviceInput {
            session.removeInput(old)
            deviceInput = nil
        }
        guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
            session.commitConfiguration()
            return false
        }
        session.addInput(input)
        deviceInput = input

        do {
            try device.lockForConfiguration()
            // When the Ultra Wide has to stand in for the missing main lens (1×–3×),
            // give it a full-sensor preview stream so the zoomed-in view stays sharp.
            let maxPreviewWidth: Int32 = plan.lens == .ultraWide && devices[.wide] == nil ? 4032 : 2016
            if let format = Self.pickFormat(device, plan.profile.resolution, maxPreviewWidth: maxPreviewWidth) {
                device.activeFormat = format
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
            device.videoZoomFactor = clampZoom(device, plan.deviceZoom)
            // Steady preview: 30 fps, never dropping below 24 fps in dim light.
            let ranges = device.activeFormat.videoSupportedFrameRateRanges
            if ranges.contains(where: { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }) {
                device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
            }
            if ranges.contains(where: { $0.minFrameRate <= 24 && $0.maxFrameRate >= 24 }) {
                device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 24)
            }
            device.unlockForConfiguration()
        } catch {
            session.commitConfiguration()
            return false
        }
        session.commitConfiguration()

        // Photo output settings must match the format that is now active.
        photoOutput.maxPhotoQualityPrioritization = .quality
        let photoSizes = device.activeFormat.supportedMaxPhotoDimensions
        if let largest = photoSizes.max(by: { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }) {
            photoOutput.maxPhotoDimensions = largest
        }
        if let connection = photoOutput.connection(with: .video), connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = plan.mirror
        }
        // Faster shutter: lets the next photo start while the last one is still processing.
        if photoOutput.isResponsiveCaptureSupported, !photoOutput.isResponsiveCaptureEnabled {
            photoOutput.isResponsiveCaptureEnabled = true
        }
        if photoOutput.isFastCapturePrioritizationSupported, !photoOutput.isFastCapturePrioritizationEnabled {
            photoOutput.isFastCapturePrioritizationEnabled = true
        }
        return true
    }

    private func clampZoom(_ device: AVCaptureDevice, _ value: CGFloat) -> CGFloat {
        min(max(value, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
    }

    /// Picks the sensor mode for a profile: biggest photos for "max",
    /// or a light 1080p/720p mode for the safer profiles.
    static func pickFormat(_ device: AVCaptureDevice, _ resolution: CaptureProfile.Resolution,
                           maxPreviewWidth: Int32 = 2016) -> AVCaptureDevice.Format? {
        let candidates = device.formats.filter { format in
            CMFormatDescriptionGetMediaSubType(format.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                && format.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 29 }
        }
        func dims(_ f: AVCaptureDevice.Format) -> CMVideoDimensions { CMVideoFormatDescriptionGetDimensions(f.formatDescription) }
        func photoArea(_ f: AVCaptureDevice.Format) -> Int {
            f.supportedMaxPhotoDimensions.map { Int($0.width) * Int($0.height) }.max() ?? 0
        }
        func videoArea(_ f: AVCaptureDevice.Format) -> Int { Int(dims(f).width) * Int(dims(f).height) }

        switch resolution {
        case .max:
            let fourByThree = candidates.filter {
                let d = dims($0)
                return d.height > 0 && abs(Double(d.width) / Double(d.height) - 4.0 / 3.0) < 0.01
            }
            let all = fourByThree.isEmpty ? candidates : fourByThree
            // Same photo quality, but a lighter live preview stream (≤ ~2K wide) when possible.
            let bestPhoto = all.map(photoArea).max() ?? 0
            let light = all.filter { dims($0).width <= maxPreviewWidth && Double(photoArea($0)) >= Double(bestPhoto) * 0.95 }
            let pool = light.isEmpty ? all : light
            return pool.max { a, b in
                if photoArea(a) != photoArea(b) { return photoArea(a) < photoArea(b) }
                // Same photo size: prefer the sharpest preview stream within the ≤2K pool
                // (picking the smallest one gave a tiny, blurry 640×480-style preview).
                return videoArea(a) < videoArea(b)
            }
        case .p1080, .p720:
            let width: Int32 = resolution == .p1080 ? 1920 : 1280
            let height: Int32 = resolution == .p1080 ? 1080 : 720
            return candidates
                .filter { dims($0).width == width && dims($0).height == height }
                .max { photoArea($0) < photoArea($1) }
        }
    }

    private func didExecute(_ plan: CapturePlan, _ outcome: Outcome) {
        switch outcome {
        case .skipped, .zoomOnly:
            break
        case .restarted:
            configuredAt = Date()
        case .configured(let ok, let aspect, let flash, let info):
            if ok {
                configuredAt = Date()
                infoLine = info
                activeLens = plan.lens
                activeProfile = plan.profile
                previewAspect = aspect
                flashSupported = flash
                refreshRotation(for: plan.lens)
                applyPreviewStabilization()
            } else if autoFallback {
                handleFailure(lens: plan.lens, profile: plan.profile)
            }
        }
    }

    /// Smooths hand shake in the live view, like Apple's Camera app does.
    private func applyPreviewStabilization() {
        guard let lens = activeLens, let device = devices[lens],
              let connection = previewLayer?.connection, connection.isVideoStabilizationSupported,
              device.activeFormat.isVideoStabilizationModeSupported(.previewOptimized) else { return }
        connection.preferredVideoStabilizationMode = .previewOptimized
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

    // MARK: - Auto-fallback

    private func startWatchdog() {
        guard watchdog == nil else { return }
        watchdog = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    private func tick() {
        let s = monitor.snapshot()
        let live = s.sinceLastFrame < 1.0 && s.sinceLastBright < 2.0
        if live != isLive { isLive = live }

        guard autoFallback, !interrupted,
              let since = configuredAt, let lens = activeLens, let profile = activeProfile else { return }
        guard Date().timeIntervalSince(lastShotAt) > 3 else { return }
        let age = Date().timeIntervalSince(since)
        guard age > 4 else { return }

        let stalled = s.frames == 0 || s.sinceLastFrame > 3
        let blackFromStart = age < 9 && s.samples >= 12 && s.brightSamples == 0
        if stalled || blackFromStart {
            handleFailure(lens: lens, profile: profile)
        }
    }

    /// A lens stopped giving a picture: step down to its next safer mode, or turn it off.
    private func handleFailure(lens: LensKind, profile: CaptureProfile) {
        configuredAt = nil
        let all = CaptureProfile.all
        let index = all.firstIndex(of: profile) ?? 0
        let next = index + 1 < all.count ? all[index + 1] : nil
        store.setProfile(next, for: lens)
        if let next {
            showToast("\(lens.name): no picture · switched to \(next.name)")
        } else {
            showToast("\(lens.name) isn't working · turned off (retry in Lens Lab)")
            if lens == .front { isFront = false; zoom = 1 }
        }
        applyCurrentPlan()
    }

    // MARK: - Taking photos

    func capture() {
        guard activeLens != nil else { return }
        lastShotAt = Date()
        let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture
        let flash = flashMode
        let quality = activeProfile?.quality.av ?? .balanced
        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        sessionQueue.async {
            guard self.deviceInput != nil else { return }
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
                        self.save(data)
                    } else {
                        DispatchQueue.main.async { self.showToast("Photo failed · try again") }
                    }
                }
            )
            self.captureDelegates[id] = delegate
            self.photoOutput.capturePhoto(with: settings, delegate: delegate)
        }
    }

    private func save(_ data: Data) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard let image = UIImage(data: data) else { return }
            let scale = 200 / max(image.size.width, image.size.height)
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            let thumb = image.preparingThumbnail(of: size)
            DispatchQueue.main.async { self.thumbnail = thumb }
        }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async { self.showToast("Allow Photos access in Settings to save") }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
            }) { ok, _ in
                if !ok { DispatchQueue.main.async { self.showToast("Couldn't save photo") } }
            }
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
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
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
