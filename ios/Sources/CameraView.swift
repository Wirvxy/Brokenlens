import AVFoundation
import SwiftUI

/// Main screen, laid out like Apple's iOS 26 Camera (measured from real screenshots):
/// status icons at the top, zoom buttons, shutter with the controls button beside it,
/// and thumbnail · VIDEO/PHOTO · flip along the bottom. The ⋯ button opens the controls card.
struct CameraView: View {
    @Environment(CameraManager.self) private var camera
    @Environment(PhotoLibrary.self) private var library
    @EnvironmentObject private var store: LensStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var panel: Panel?
    @State private var showSettings = false
    @State private var showViewer = false
    @Namespace private var viewerSpace

    enum Panel { case controls, exposure }

    var body: some View {
        GeometryReader { geo in
            let m = Metrics(size: geo.size, insets: geo.safeAreaInsets)
            let preview = m.previewFrame(ratio: viewfinderRatio)
            ZStack(alignment: .topLeading) {
                Color.black

                Viewfinder(grid: store.grid, level: store.showLevel && !showViewer && !showSettings,
                           volumeShutter: !showViewer && !showSettings,
                           openSettings: { showSettings = true })
                    .frame(width: preview.width, height: preview.height)
                    .position(x: preview.midX, y: preview.midY)

                if camera.authorization == .denied || camera.authorization == .restricted {
                    PermissionView()
                        .frame(width: m.width)
                        .position(x: m.width / 2, y: m.height / 2)
                }

                if panel == nil, let code = camera.detectedCode, !camera.isRecording {
                    CodeButton(code: code) { camera.openDetectedCode() }
                        .position(x: m.width / 2, y: m.zoomY - 56)
                        .transition(.scale(scale: 0.85).combined(with: .opacity))
                }

                if panel == nil, !camera.isRecording, camera.macroOffered {
                    MacroButton()
                        .position(x: 40, y: m.zoomY)
                        .transition(.opacity)
                }

                if panel == nil {
                    ZoomBar()
                        .position(x: m.width / 2, y: m.zoomY)
                    ShutterButton(lockDistance: m.width / 2 - 59)
                        .position(x: m.width / 2, y: m.shutterY)
                    ShutterSideButton(openPanel: openPanel)
                        .position(x: m.width - 59, y: m.shutterY)
                    if !camera.isRecording {
                        ThumbnailButton(namespace: viewerSpace, open: openViewer)
                            .position(x: 58, y: m.bottomY)
                        ModeSwitcher()
                            .position(x: m.width / 2, y: m.bottomY)
                        Button { camera.flip() } label: {
                            GlassIcon(systemName: "arrow.triangle.2.circlepath", size: 47, tint: CameraStyle.button)
                        }
                        .buttonStyle(PressStyle())
                        .position(x: m.width - 59, y: m.bottomY)
                    }
                } else {
                    // Tap anywhere outside the card to close it.
                    Color.black.opacity(0.001)
                        .onTapGesture { closePanel() }
                    VStack {
                        Spacer(minLength: 0)
                        ControlPanel(panel: $panel, bottomInset: m.bottom, openSettings: {
                            closePanel()
                            showSettings = true
                        })
                        .padding(.horizontal, 9)
                        .padding(.bottom, 8)
                    }
                    .frame(width: m.width, height: m.height)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                TopIcons()
                    .position(x: m.width / 2, y: m.topY)

                Notices()
                    .frame(width: m.width, height: 220, alignment: .top)
                    .position(x: m.width / 2, y: m.topY + 32 + 110)
            }
            .frame(width: m.width, height: m.height)
            .animation(.snappy(duration: 0.3), value: viewfinderRatio)
            .animation(.snappy(duration: 0.25), value: camera.detectedCode)
            .animation(.easeInOut(duration: 0.2), value: camera.macroOffered)
        }
        .ignoresSafeArea()
        .statusBarHidden(true)
        .preferredColorScheme(.dark)
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active {
                if !showViewer { camera.start() }
            } else if phase == .background {
                camera.stop()
            }
        }
        .modifier(VideoSettingsWatcher())
        .modifier(PhotoSettingsWatcher())
        .onChange(of: library.newestID) { camera.clearThumbnail() }
        .onChange(of: camera.mode) { if panel == .exposure { panel = .controls } }
        .sheet(isPresented: $showSettings) {
            SettingsView()
                .environment(camera)
                .environmentObject(store)
                .preferredColorScheme(.dark)
        }
        .fullScreenCover(isPresented: $showViewer, onDismiss: { camera.start() }) {
            PhotoViewer()
                .environment(library)
                .environment(camera)
                .zoomTransition(id: "thumbnail", in: viewerSpace)
        }
    }

    private var viewfinderRatio: CGFloat {
        camera.mode.isVideo || camera.quickTaking ? 9.0 / 16.0 : store.photoAspect.portraitRatio
    }

    private func openPanel() {
        withAnimation(.snappy(duration: 0.32)) { panel = .controls }
    }

    private func closePanel() {
        withAnimation(.snappy(duration: 0.28)) { panel = nil }
    }

    private func openViewer() {
        guard !camera.isRecording else { return }
        // The camera stays live underneath, so closing the viewer is instant.
        // It only pauses if you play a video (so the sound comes out of the speaker).
        camera.cancelCountdown()
        showViewer = true
    }
}

/// Rebuilds the camera when a video or shared setting changes (kept apart so the compiler stays quick).
struct VideoSettingsWatcher: ViewModifier {
    @Environment(CameraManager.self) var camera
    @EnvironmentObject var store: LensStore

    func body(content: Content) -> some View {
        content
            .onChange(of: store.videoResolution) { camera.settingsChanged() }
            .onChange(of: store.videoFPS) { camera.settingsChanged() }
            .onChange(of: store.hdrVideo) { camera.settingsChanged() }
            .onChange(of: store.mirrorFront) { camera.settingsChanged() }
            .onChange(of: store.enhancedStabilization) { camera.settingsChanged() }
    }
}

/// Rebuilds the camera (or updates location / macro) when a photo setting changes.
struct PhotoSettingsWatcher: ViewModifier {
    @Environment(CameraManager.self) var camera
    @EnvironmentObject var store: LensStore

    func body(content: Content) -> some View {
        content
            .onChange(of: store.livePhoto) { camera.settingsChanged() }
            .onChange(of: store.photoFormat) { camera.settingsChanged() }
            .onChange(of: store.lensCorrection) { camera.settingsChanged() }
            .onChange(of: store.fasterShooting) { camera.settingsChanged() }
            .onChange(of: store.scanCodes) { camera.settingsChanged() }
            .onChange(of: store.autoMacro) { camera.macroSettingChanged() }
            .onChange(of: store.saveLocation) { camera.locationSettingChanged() }
    }
}

/// Colors measured from the iOS 26 Camera screenshots.
enum CameraStyle {
    static let button = Color(white: 0.16)
    static let card = Color(white: 0.13)
    static let ring = Color(white: 0.17)
    static let red = Color(red: 1, green: 0.23, blue: 0.25)
}

/// Where everything goes, in full-screen points (iPhone 13 Pro: 390 × 844).
struct Metrics {
    let width: CGFloat
    let height: CGFloat
    let top: CGFloat
    let bottom: CGFloat

    init(size: CGSize, insets: EdgeInsets) {
        width = size.width
        height = size.height
        top = max(insets.top, 20)
        bottom = insets.bottom > 0 ? insets.bottom : 12
    }

    var topY: CGFloat { top + 32 }
    var bottomY: CGFloat { height - bottom - 24 }
    var shutterY: CGFloat { bottomY - 96 }
    var zoomY: CGFloat { shutterY - 92 }

    /// 4:3 and 1:1 sit under the status icons; 16:9 and video are centered on the screen.
    func previewFrame(ratio: CGFloat) -> CGRect {
        let h = width / ratio
        if ratio >= 0.7 {
            let regionTop = top + 53
            let regionHeight = width * 4 / 3
            return CGRect(x: 0, y: regionTop + (regionHeight - h) / 2, width: width, height: h)
        }
        return CGRect(x: 0, y: (height - h) / 2, width: width, height: h)
    }
}

struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(.snappy(duration: 0.12), value: configuration.isPressed)
    }
}

// MARK: - Viewfinder

struct Viewfinder: View {
    @Environment(CameraManager.self) var camera
    let grid: Bool
    let level: Bool
    let volumeShutter: Bool
    let openSettings: () -> Void
    @State var focusPoint: CGPoint?
    @State var focusTap = 0        // every tap pops in a fresh square
    @State var focusTimer = 0      // cancels older fade-out timers
    @State var focusDim = false
    @State var dragging = false
    @State var dragStart: Float = 0
    @State var zeroTicks = 0

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                // The Lens Lab shows its own preview; only one is on screen at a time.
                if !camera.labActive {
                    CameraPreview(
                        session: camera.session,
                        onLayer: { camera.attach($0) },
                        onTap: { viewPoint, devicePoint in
                            camera.focus(at: devicePoint)
                            showFocus(at: viewPoint)
                        },
                        onLongPress: { viewPoint, devicePoint in
                            camera.lockFocusAndExposure(at: devicePoint)
                            showFocus(at: viewPoint)
                        },
                        onPinch: { scale, state in camera.pinch(scale: scale, state: state) },
                        onSwipe: { camera.swipeMode(towardsRight: $0) },
                        onShutter: { camera.shutterPressed() },
                        volumeShutter: volumeShutter,
                        exposureDrag: focusPoint != nil,
                        onExposureDrag: { dy, state in exposureDrag(dy, state) }
                    )
                }
                if grid { GridOverlay() }
                if level, !camera.labActive { LevelOverlay() }
                if let point = focusPoint {
                    FocusIndicator(bias: camera.tapBias, dragging: dragging,
                                   sunOnLeft: point.x > geo.size.width - 70)
                        .opacity(focusDim && !dragging ? 0.5 : 1)
                        .position(point)
                        .id(focusTap)
                        .allowsHitTesting(false)
                        .transition(.scale(scale: 1.35).combined(with: .opacity))
                }
                SwitchCover()
                BlinkCover()
                CountdownOverlay()
                StatusOverlay(openSettings: openSettings)
            }
        }
        .clipped()
        .onChange(of: camera.focusResets) { hideFocus() }
        .sensoryFeedback(.selection, trigger: zeroTicks)
    }

    /// Apple's tap: a yellow square pops in, then dims; it goes away when the scene changes.
    private func showFocus(at point: CGPoint) {
        withAnimation(.snappy(duration: 0.22)) {
            focusTap += 1
            focusPoint = point
            focusDim = false
        }
        scheduleFade()
    }

    private func scheduleFade() {
        focusTimer += 1
        let id = focusTimer
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            guard focusTimer == id, !dragging else { return }
            withAnimation(.easeOut(duration: 0.4)) { focusDim = true }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            // A square whose sun was moved stays (dimmed) so you can see the exposure is changed.
            guard focusTimer == id, !dragging, !camera.aeafLocked, camera.tapBias == 0 else { return }
            withAnimation(.easeOut(duration: 0.3)) { focusPoint = nil }
        }
    }

    private func hideFocus() {
        guard focusPoint != nil, !dragging, !camera.aeafLocked else { return }
        focusTimer += 1
        withAnimation(.easeOut(duration: 0.25)) { focusPoint = nil }
    }

    /// After a tap, sliding a finger up or down anywhere on the picture moves the sun:
    /// up = brighter, down = darker. It changes the sensor's real exposure, like Apple's Camera.
    private func exposureDrag(_ dy: CGFloat, _ state: UIGestureRecognizer.State) {
        switch state {
        case .began:
            dragStart = camera.tapBias
            focusTimer += 1
            withAnimation(.easeOut(duration: 0.15)) {
                dragging = true
                focusDim = false
            }
        case .changed:
            let before = camera.tapBias
            camera.setTapBias(dragStart - Float(dy / 70))
            let after = camera.tapBias
            if (before > 0 && after <= 0) || (before < 0 && after >= 0) { zeroTicks += 1 }
        default:
            withAnimation(.easeOut(duration: 0.25)) { dragging = false }
            scheduleFade()
        }
    }
}

/// The yellow focus square with the exposure sun beside it (and its line while you slide).
struct FocusIndicator: View {
    let bias: Float
    let dragging: Bool
    let sunOnLeft: Bool

    private let side: CGFloat = 76
    private let track: CGFloat = 75

    var body: some View {
        let sunY = min(max(CGFloat(-bias) * 25, -track), track)
        let topLength = max(0, sunY - 14 + track)
        let bottomLength = max(0, track - sunY - 14)
        ZStack {
            FocusSquare()
                .stroke(Color.yellow, lineWidth: 1.2)
                .frame(width: side, height: side)
            ZStack {
                if dragging {
                    Rectangle()
                        .fill(Color.yellow)
                        .frame(width: 1, height: topLength)
                        .offset(y: -track + topLength / 2)
                    Rectangle()
                        .fill(Color.yellow)
                        .frame(width: 1, height: bottomLength)
                        .offset(y: track - bottomLength / 2)
                    Text(String(format: "%+.1f", bias))
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundColor(.yellow)
                        .fixedSize()
                        .offset(x: sunOnLeft ? -24 : 24, y: sunY)
                }
                Image(systemName: "sun.max.fill")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundColor(.yellow)
                    .offset(y: sunY)
            }
            .frame(width: 24, height: track * 2)
            .offset(x: sunOnLeft ? -(side / 2 + 19) : side / 2 + 19)
        }
        .shadow(color: .black.opacity(0.3), radius: 1)
    }
}

/// A square with small ticks in the middle of each side, like Apple's focus box.
struct FocusSquare: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        let tick: CGFloat = 6
        path.move(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.minY + tick))
        path.move(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY - tick))
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.minX + tick, y: rect.midY))
        path.move(to: CGPoint(x: rect.maxX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX - tick, y: rect.midY))
        return path
    }
}

/// Soft blur while the camera switches lens or mode, instead of a frozen or black frame.
struct SwitchCover: View {
    @Environment(CameraManager.self) private var camera

    var body: some View {
        ZStack {
            if camera.switching {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: camera.switching)
        .allowsHitTesting(false)
    }
}

struct BlinkCover: View {
    @Environment(CameraManager.self) private var camera

    var body: some View {
        Color.black
            .opacity(camera.blink ? 1 : 0)
            .allowsHitTesting(false)
    }
}

struct CountdownOverlay: View {
    @Environment(CameraManager.self) private var camera

    var body: some View {
        ZStack {
            if let seconds = camera.countdown {
                Text("\(seconds)")
                    .font(.system(size: 120, weight: .thin))
                    .foregroundColor(.white)
                    .shadow(color: .black.opacity(0.5), radius: 8)
                    .contentTransition(.numericText())
            }
        }
        .animation(.easeOut(duration: 0.2), value: camera.countdown)
        .allowsHitTesting(false)
    }
}

struct StatusOverlay: View {
    @Environment(CameraManager.self) var camera
    let openSettings: () -> Void

    var body: some View {
        if camera.noWorkingCamera {
            VStack(spacing: 12) {
                Text("No working camera selected")
                    .font(.headline)
                    .foregroundColor(.white)
                Button("Open Lens Lab") { openSettings() }
                    .buttonStyle(.borderedProminent)
                    .tint(.yellow)
                    .foregroundColor(.black)
            }
        } else if camera.activeLens == nil && camera.authorization == .authorized {
            ProgressView().tint(.white)
        }
    }
}

struct GridOverlay: View {
    var body: some View {
        GeometryReader { geo in
            Path { path in
                let w = geo.size.width, h = geo.size.height
                for i in 1...2 {
                    let x = w * CGFloat(i) / 3
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: h))
                    let y = h * CGFloat(i) / 3
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: w, y: y))
                }
            }
            .stroke(Color.white.opacity(0.35), lineWidth: 0.6)
        }
        .allowsHitTesting(false)
    }
}

/// Toasts, AE/AF LOCK and the optional camera info line, under the status icons.
struct Notices: View {
    @Environment(CameraManager.self) private var camera
    @EnvironmentObject private var store: LensStore

    var body: some View {
        VStack(spacing: 8) {
            if camera.aeafLocked {
                Text("AE/AF LOCK")
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.yellow))
                    .foregroundColor(.black)
            }
            if let toast = camera.toast {
                Text(toast)
                    .font(.system(size: 14, weight: .semibold))
                    .multilineTextAlignment(.center)
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glassBackground(Capsule(), tint: CameraStyle.button)
                    .padding(.horizontal, 20)
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
            }
            if store.showInfo {
                if !camera.infoLine.isEmpty {
                    Text(camera.infoLine)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.6)))
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                }
                if !camera.focusReadout.isEmpty {
                    Text(camera.focusReadout)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.6)))
                        .foregroundColor(.white)
                }
                if let note = camera.servingNote {
                    Text(note)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.yellow.opacity(0.85)))
                        .foregroundColor(.black)
                }
            }
        }
        .animation(.snappy(duration: 0.25), value: camera.toast)
        .allowsHitTesting(false)
    }
}

// MARK: - Top

/// Flash + Live (photo) or flash + "HD 30" (video), or the red timer while filming.
struct TopIcons: View {
    @Environment(CameraManager.self) private var camera
    @EnvironmentObject private var store: LensStore

    var body: some View {
        if camera.isRecording {
            RecordingTimer(start: camera.recordingStarted)
        } else {
            HStack(spacing: 0) {
                Button { camera.cycleFlash() } label: {
                    Image(systemName: flashSymbol)
                        .font(.system(size: 19, weight: .medium))
                        .foregroundColor(flashLit ? .yellow : .white)
                        .frame(width: 44, height: 44)
                }
                .disabled(!flashEnabled)
                .opacity(flashEnabled ? 1 : 0.4)

                if camera.mode == .photo {
                    Button { camera.toggleLive() } label: {
                        Image(systemName: store.livePhoto ? "livephoto" : "livephoto.slash")
                            .font(.system(size: 19, weight: .medium))
                            .foregroundColor(store.livePhoto ? .yellow : .white)
                            .frame(width: 44, height: 44)
                    }
                } else {
                    // Like Apple's Camera: tap "HD/4K" for the resolution and the number for the frame rate.
                    Button { store.toggleVideoResolution() } label: {
                        Text(store.videoResolution.rawValue)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(store.hdrVideo ? .yellow : .white)
                            .contentTransition(.numericText())
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    Circle()
                        .fill(Color.white.opacity(0.6))
                        .frame(width: 3, height: 3)
                    Button { store.cycleVideoFPS() } label: {
                        Text("\(store.videoFPS)")
                            .font(.system(size: 15, weight: .semibold).monospacedDigit())
                            .foregroundColor(.white)
                            .contentTransition(.numericText())
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                }
            }
            .buttonStyle(.plain)
            .animation(.snappy(duration: 0.2), value: store.videoResolution)
            .animation(.snappy(duration: 0.2), value: store.videoFPS)
        }
    }

    private var flashLit: Bool {
        camera.mode.isVideo ? camera.torchMode == .on : camera.flashMode != .off
    }

    private var flashEnabled: Bool {
        camera.mode.isVideo ? camera.torchSupported : camera.flashSupported
    }

    private var flashSymbol: String {
        if camera.mode.isVideo { return camera.torchMode == .on ? "bolt.fill" : "bolt.slash.fill" }
        switch camera.flashMode {
        case .on: return "bolt.fill"
        case .auto: return "bolt.badge.a.fill"
        default: return "bolt.slash.fill"
        }
    }
}

struct VideoFormatLabel: View {
    let resolution: String
    let fps: Int
    let hdr: Bool
    let big: Bool

    var body: some View {
        VStack(spacing: big ? 0 : -1) {
            Text(resolution)
                .font(.system(size: big ? 20 : 15, weight: .medium))
                .foregroundColor(hdr ? .yellow : .white)
            Text("\(fps)")
                .font(.system(size: big ? 15 : 10, weight: .medium, design: .monospaced))
                .foregroundColor(.white)
        }
    }
}

struct RecordingTimer: View {
    let start: Date?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            let seconds = start.map { max(0, Int(context.date.timeIntervalSince($0))) } ?? 0
            Text(String(format: "%02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60))
                .font(.system(size: 16, weight: .semibold).monospacedDigit())
                .foregroundColor(.white)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(CameraStyle.red))
        }
    }
}

// MARK: - Zoom

struct ZoomBar: View {
    @Environment(CameraManager.self) private var camera

    var body: some View {
        let presets = camera.zoomPresets
        if !presets.isEmpty {
            ZoomControl(presets: presets, zoom: camera.zoom) { camera.setZoom($0, animated: true) }
        }
    }
}

/// .5 · 1× · 3 as separate glass circles; the active one is bigger and shows the exact zoom.
struct ZoomControl: View {
    let presets: [CGFloat]
    let zoom: CGFloat
    let onSelect: (CGFloat) -> Void

    private var activePreset: CGFloat? {
        presets.last { $0 <= zoom + 0.01 } ?? presets.first
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(presets, id: \.self) { preset in
                let active = preset == activePreset
                Button { onSelect(preset) } label: {
                    Text(active ? Self.label(zoom, suffix: true) : Self.label(preset, suffix: false))
                        .font(.system(size: active ? 15 : 13, weight: active ? .medium : .semibold).monospacedDigit())
                        .foregroundColor(.white)
                        .contentTransition(.numericText())
                        .frame(width: active ? 38 : 30, height: active ? 38 : 30)
                        .glassBackground(Circle(), tint: CameraStyle.button, interactive: true)
                        // A finger-sized tap area around each small circle.
                        .padding(.horizontal, 4)
                        .frame(height: 46)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressStyle())
            }
        }
        .animation(.snappy(duration: 0.25), value: activePreset)
        .animation(.snappy(duration: 0.25), value: zoom)
    }

    static func label(_ value: CGFloat, suffix: Bool) -> String {
        let rounded = (value * 10).rounded() / 10
        var text = rounded == rounded.rounded() ? String(Int(rounded)) : String(format: "%.1f", Double(rounded))
        if text.hasPrefix("0.") { text.removeFirst() }
        return suffix ? text + "×" : text
    }
}

// MARK: - Shutter row

struct ShutterButton: View {
    @Environment(CameraManager.self) private var camera
    /// How far to slide right to lock QuickTake (to the button beside the shutter).
    let lockDistance: CGFloat
    @State private var pressing = false
    @State private var action = PressAction.none
    @State private var holdWork: DispatchWorkItem?
    @State private var dragX: CGFloat = 0

    private enum PressAction { case none, quickTake, burst }

    var body: some View {
        let video = camera.mode.isVideo
        let recording = camera.isRecording
        let quick = camera.quickTaking
        let red = video || recording || quick
        ZStack {
            Circle()
                .strokeBorder(CameraStyle.ring, lineWidth: 5)
                .frame(width: 80, height: 80)
            if red {
                RoundedRectangle(cornerRadius: recording && (video || camera.quickLocked) ? 8 : 34, style: .continuous)
                    .fill(CameraStyle.red)
                    .frame(width: recording && (video || camera.quickLocked) ? 30 : 67,
                           height: recording && (video || camera.quickLocked) ? 30 : 67)
            } else {
                Circle()
                    .fill(Color.white)
                    .frame(width: 67, height: 67)
                if camera.burstCount > 0 {
                    Text("\(camera.burstCount)")
                        .font(.system(size: 22, weight: .semibold).monospacedDigit())
                        .foregroundColor(.black)
                        .contentTransition(.numericText())
                }
            }
        }
        .frame(width: 84, height: 84)
        .scaleEffect(pressing && action == .none && !red ? 0.92 : 1)
        .offset(x: dragX)
        .contentShape(Circle())
        .animation(.snappy(duration: 0.22), value: recording)
        .animation(.snappy(duration: 0.22), value: video)
        .animation(.snappy(duration: 0.22), value: quick)
        .animation(.snappy(duration: 0.22), value: camera.quickLocked)
        .animation(.snappy(duration: 0.12), value: pressing)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged(changed)
                .onEnded(ended)
        )
        .allowsHitTesting(camera.activeLens != nil)
        .sensoryFeedback(.impact(weight: .medium), trigger: recording)
        .sensoryFeedback(.selection, trigger: camera.burstCount)
    }

    /// Photo mode, like Apple's Camera: tap = photo, hold = QuickTake video,
    /// slide right while filming = lock, slide left = burst.
    private func changed(_ value: DragGesture.Value) {
        let photoGestures = camera.mode == .photo && !camera.isRecording && camera.countdown == nil
        if !pressing {
            pressing = true
            action = .none
            if photoGestures {
                let work = DispatchWorkItem {
                    guard pressing, action == .none else { return }
                    action = .quickTake
                    camera.startQuickTake()
                }
                holdWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
            }
        }
        let dx = value.translation.width
        switch action {
        case .none:
            if photoGestures, dx < -28 {
                holdWork?.cancel()
                action = .burst
                camera.startBurst()
            }
        case .burst:
            dragX = max(min(dx, 0), -90)
        case .quickTake:
            guard !camera.quickLocked else { return }
            dragX = min(max(dx, 0), lockDistance)
            if dx >= lockDistance - 6 {
                camera.lockQuickTake()
                withAnimation(.snappy(duration: 0.25)) { dragX = 0 }
            }
        }
    }

    private func ended(_ value: DragGesture.Value) {
        holdWork?.cancel()
        holdWork = nil
        switch action {
        case .none:
            let moved = abs(value.translation.width) > 60 || abs(value.translation.height) > 60
            if !moved { camera.shutterPressed() }
        case .quickTake:
            if !camera.quickLocked { camera.stopQuickTake() }
        case .burst:
            camera.stopBurst()
        }
        pressing = false
        action = .none
        withAnimation(.snappy(duration: 0.25)) { dragX = 0 }
    }
}

/// Right of the shutter: the ⋯ controls button — or, while filming, a button for a still photo.
struct ShutterSideButton: View {
    @Environment(CameraManager.self) var camera
    let openPanel: () -> Void

    var body: some View {
        if camera.quickTaking && !camera.quickLocked {
            // Slide the shutter here to keep filming without holding.
            Image(systemName: "lock.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 47, height: 47)
                .glassBackground(Circle(), tint: CameraStyle.button)
                .allowsHitTesting(false)
        } else if camera.isRecording {
            Button { camera.capture() } label: {
                Circle()
                    .fill(Color.white)
                    .frame(width: 33, height: 33)
                    .frame(width: 47, height: 47)
                    .glassBackground(Circle(), tint: CameraStyle.button, interactive: true)
            }
            .buttonStyle(PressStyle())
        } else {
            Button(action: openPanel) {
                DotsIcon()
                    .frame(width: 47, height: 47)
                    .glassBackground(Circle(), tint: CameraStyle.button, interactive: true)
            }
            .buttonStyle(PressStyle())
        }
    }
}

/// The flower: yellow when the Ultra Wide is taking close-ups at 3× (tap to go back to the telephoto).
struct MacroButton: View {
    @Environment(CameraManager.self) private var camera

    var body: some View {
        Button { camera.toggleMacro() } label: {
            Image(systemName: "camera.macro")
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(camera.macroActive ? .yellow : .white)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 40, height: 40)
                .glassBackground(Circle(), tint: CameraStyle.button, interactive: true)
        }
        .buttonStyle(PressStyle())
    }
}

/// Six dots, like Apple's controls button.
struct DotsIcon: View {
    var body: some View {
        VStack(spacing: 3.5) {
            ForEach(0..<2, id: \.self) { _ in
                HStack(spacing: 3.5) {
                    ForEach(0..<3, id: \.self) { _ in
                        Circle().fill(Color.white).frame(width: 5.5, height: 5.5)
                    }
                }
            }
        }
    }
}

// MARK: - Bottom row

struct ThumbnailButton: View {
    @Environment(CameraManager.self) var camera
    @Environment(PhotoLibrary.self) var library
    let namespace: Namespace.ID
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            Group {
                if let thumb = camera.thumbnail ?? library.latestThumbnail {
                    Image(uiImage: thumb)
                        .resizable()
                        .scaledToFill()
                } else {
                    CameraStyle.button
                }
            }
            .frame(width: 46, height: 46)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8)
            )
            .zoomSource(id: "thumbnail", in: namespace)
        }
        .buttonStyle(PressStyle())
    }
}

/// VIDEO | PHOTO in a glass capsule; the chosen mode sits in a lighter glass pill. Tap or swipe.
struct ModeSwitcher: View {
    @Environment(CameraManager.self) private var camera
    @Namespace private var pill

    var body: some View {
        HStack(spacing: 0) {
            ForEach(CaptureMode.allCases) { mode in
                let selected = camera.mode == mode
                Text(mode.rawValue)
                    .font(.system(size: 15, weight: .medium))
                    .kerning(1.3)
                    .foregroundColor(selected ? .yellow : .white.opacity(0.9))
                    .padding(.horizontal, 18)
                    .frame(height: 39)
                    .background {
                        if selected {
                            Capsule()
                                .fill(Color.white.opacity(0.05))
                                .glassBackground(Capsule(), tint: Color(white: 0.24))
                                .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8))
                                .matchedGeometryEffect(id: "pill", in: pill)
                        }
                    }
                    .frame(width: 100)
                    .contentShape(Rectangle())
                    .onTapGesture { camera.setMode(mode) }
            }
        }
        .padding(4)
        .glassBackground(Capsule(), tint: CameraStyle.button)
        .animation(.snappy(duration: 0.3), value: camera.mode)
        .gesture(
            DragGesture(minimumDistance: 12).onEnded { value in
                if value.translation.width < -25 {
                    camera.swipeMode(towardsRight: false)
                } else if value.translation.width > 25 {
                    camera.swipeMode(towardsRight: true)
                }
            }
        )
        .sensoryFeedback(.selection, trigger: camera.mode)
    }
}

// MARK: - Controls card

/// The card from the ⋯ button: a 3-column grid of round controls (photo: 3 rows, video: 2 rows).
struct ControlPanel: View {
    @Environment(CameraManager.self) var camera
    @EnvironmentObject var store: LensStore
    @Binding var panel: CameraView.Panel?
    let bottomInset: CGFloat
    let openSettings: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Capsule()
                .fill(Color.white.opacity(0.3))
                .frame(width: 38, height: 5)
                .padding(.top, 12)
            Group {
                if panel == .exposure {
                    ExposureControl(back: {
                        withAnimation(.snappy(duration: 0.25)) { panel = .controls }
                    })
                } else {
                    grid
                }
            }
            .padding(.top, 33)
            .padding(.bottom, bottomInset + 14)
        }
        .frame(maxWidth: .infinity)
        .glassBackground(RoundedRectangle(cornerRadius: 36, style: .continuous), tint: CameraStyle.card)
        .overlay(
            RoundedRectangle(cornerRadius: 36, style: .continuous)
                .strokeBorder(Color.white.opacity(0.1), lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 36, style: .continuous))
        .gesture(
            DragGesture(minimumDistance: 15).onEnded { value in
                if value.translation.height > 50 {
                    withAnimation(.snappy(duration: 0.28)) { panel = nil }
                }
            }
        )
    }

    private var grid: some View {
        let list = items
        let rows = stride(from: 0, to: list.count, by: 3).map { Array(list[$0..<min($0 + 3, list.count)]) }
        return VStack(spacing: 31) {
            ForEach(rows.indices, id: \.self) { row in
                HStack(spacing: 0) {
                    ForEach(rows[row]) { item in
                        PanelButton(item: item)
                            .frame(maxWidth: .infinity)
                    }
                    ForEach(rows[row].count..<3, id: \.self) { _ in
                        Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
                    }
                }
            }
        }
        .padding(.horizontal, 18)
    }

    private var items: [PanelItem] {
        let video = camera.mode.isVideo
        var list: [PanelItem] = []
        let flashOn = video ? camera.torchMode == .on : camera.flashMode != .off
        let flashSymbol: String = {
            if video { return camera.torchMode == .on ? "bolt.fill" : "bolt.slash.fill" }
            switch camera.flashMode {
            case .on: return "bolt.fill"
            case .auto: return "bolt.badge.a.fill"
            default: return "bolt.slash.fill"
            }
        }()
        list.append(PanelItem(id: "FLASH", icon: .symbol(flashSymbol), active: flashOn,
                              enabled: video ? camera.torchSupported : camera.flashSupported) { camera.cycleFlash() })
        if video {
            list.append(exposureItem)
            list.append(PanelItem(id: "QUALITY", icon: .text(store.videoResolution.rawValue),
                                  active: store.videoResolution == .uhd) { store.toggleVideoResolution() })
            list.append(PanelItem(id: "FPS", icon: .text("\(store.videoFPS)"),
                                  active: store.videoFPS == 60) { store.cycleVideoFPS() })
            list.append(PanelItem(id: "HDR", icon: .text("HDR"), active: store.hdrVideo, strike: !store.hdrVideo) {
                store.hdrVideo.toggle()
                camera.showToast(store.hdrVideo ? "HDR Video On" : "HDR Video Off")
            })
            list.append(PanelItem(id: "STABILIZE", icon: .symbol("figure.run"), active: store.enhancedStabilization) {
                store.enhancedStabilization.toggle()
                camera.showToast(store.enhancedStabilization ? "Enhanced Stabilization On" : "Standard Stabilization")
            })
        } else {
            list.append(PanelItem(id: "LIVE", icon: .symbol(store.livePhoto ? "livephoto" : "livephoto.slash"),
                                  active: store.livePhoto) { camera.toggleLive() })
            list.append(PanelItem(id: "ASPECT", icon: .aspect(store.photoAspect.rawValue),
                                  active: store.photoAspect != .fourThree) {
                store.photoAspect = store.photoAspect.next
            })
            list.append(PanelItem(id: "TIMER", icon: store.photoTimer > 0 ? .text("\(store.photoTimer)s") : .symbol("timer"),
                                  active: store.photoTimer > 0) {
                store.photoTimer = store.photoTimer == 0 ? 3 : store.photoTimer == 3 ? 10 : 0
            })
            list.append(exposureItem)
            list.append(PanelItem(id: "GRID", icon: .symbol("squareshape.split.3x3"), active: store.grid) {
                store.grid.toggle()
            })
            list.append(PanelItem(id: "QUALITY", icon: .text(store.photoQuality.rawValue),
                                  active: store.photoQuality != .max) { camera.cycleQuality() })
            list.append(PanelItem(id: "FORMAT", icon: .text(store.photoFormat.rawValue),
                                  active: store.photoFormat == .raw) { camera.cycleFormat() })
        }
        list.append(PanelItem(id: "SETTINGS", icon: .symbol("gearshape"), active: false, action: openSettings))
        return list
    }

    private var exposureItem: PanelItem {
        PanelItem(id: "EXPOSURE", icon: camera.exposureBias == 0 ? .symbol("plusminus") : .text(String(format: "%+.1f", camera.exposureBias)),
                  active: camera.exposureBias != 0) {
            withAnimation(.snappy(duration: 0.25)) { panel = .exposure }
        }
    }
}

struct PanelItem: Identifiable {
    enum Icon {
        case symbol(String)
        case text(String)
        case twoLines(String, String)
        case aspect(String)
    }

    let id: String
    let icon: Icon
    let active: Bool
    var enabled = true
    var strike = false
    let action: () -> Void
}

struct PanelButton: View {
    let item: PanelItem

    var body: some View {
        Button(action: item.action) {
            VStack(spacing: 9) {
                icon
                    .foregroundColor(item.active ? .yellow : .white)
                    .frame(width: 68, height: 68)
                    .background(Circle().fill(Color.black.opacity(0.42)))
                Text(item.id)
                    .font(.system(size: 13, weight: .regular))
                    .kerning(1.6)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .foregroundColor(.white)
                    .frame(height: 16)
            }
        }
        .buttonStyle(PressStyle())
        .disabled(!item.enabled)
        .opacity(item.enabled ? 1 : 0.4)
    }

    @ViewBuilder
    private var icon: some View {
        switch item.icon {
        case .symbol(let name):
            Image(systemName: name)
                .font(.system(size: 25, weight: .regular))
        case .text(let text):
            Text(text)
                .font(.system(size: text.count > 4 ? 16 : 20, weight: .medium))
                .strikethrough(item.strike)
        case .twoLines(let top, let bottom):
            VideoFormatLabel(resolution: top, fps: Int(bottom) ?? 30, hdr: false, big: true)
        case .aspect(let text):
            ZStack {
                Image(systemName: "viewfinder")
                    .font(.system(size: 32, weight: .light))
                Text(text)
                    .font(.system(size: 11, weight: .semibold))
            }
        }
    }
}

/// Exposure slider, shown inside the controls card.
struct ExposureControl: View {
    @Environment(CameraManager.self) var camera
    let back: () -> Void

    var body: some View {
        VStack(spacing: 22) {
            HStack {
                Button(action: back) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 40, height: 40)
                        .background(Circle().fill(Color.black.opacity(0.42)))
                }
                .buttonStyle(PressStyle())
                Spacer()
                Text("EXPOSURE")
                    .font(.system(size: 13, weight: .regular))
                    .kerning(1.6)
                    .foregroundColor(.white)
                Spacer()
                Text(String(format: "%+.1f", camera.exposureBias))
                    .font(.system(size: 15, weight: .semibold).monospacedDigit())
                    .foregroundColor(.yellow)
                    .frame(width: 40)
            }
            HStack(spacing: 14) {
                Slider(
                    value: Binding(
                        get: { Double(camera.exposureBias) },
                        set: { camera.setExposureBias(Float(($0 * 10).rounded() / 10)) }
                    ),
                    in: -2...2
                )
                .tint(.yellow)
                Button { camera.setExposureBias(0) } label: {
                    Text("0")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 40, height: 40)
                        .background(Circle().fill(Color.black.opacity(0.42)))
                }
                .buttonStyle(PressStyle())
            }
        }
        .padding(.horizontal, 22)
    }
}

struct PermissionView: View {
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.fill").font(.system(size: 40))
            Text("Camera access is off").font(.title3.weight(.semibold))
            Text("Allow camera access for BrokenLens in Settings.")
                .foregroundColor(.secondary)
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            .buttonStyle(.borderedProminent)
        }
        .foregroundColor(.white)
        .padding()
    }
}
