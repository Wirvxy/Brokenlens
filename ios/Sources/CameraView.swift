import AVFoundation
import SwiftUI

/// Main screen, laid out like Apple's iOS 26 Camera with Liquid Glass controls. It is split
/// into small views that each read only the camera state they show, so e.g. a zoom change
/// redraws just the zoom buttons.
struct CameraView: View {
    @Environment(CameraManager.self) private var camera
    @EnvironmentObject private var store: LensStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var panel: Panel = .modes
    @State private var showSettings = false

    enum Panel { case modes, controls, exposure }

    static let topBarHeight: CGFloat = 56
    static let bottomHeight: CGFloat = 186

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if camera.authorization == .denied || camera.authorization == .restricted {
                PermissionView()
            } else {
                layout
            }
        }
        .statusBarHidden(true)
        .preferredColorScheme(.dark)
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active {
                camera.start()
            } else if phase == .background {
                camera.stop()
            }
        }
        .onChange(of: store.videoResolution) { camera.settingsChanged() }
        .onChange(of: store.videoFPS) { camera.settingsChanged() }
        .onChange(of: store.hdrVideo) { camera.settingsChanged() }
        .onChange(of: store.mirrorFront) { camera.settingsChanged() }
        .onChange(of: store.sloMoFPS) { camera.settingsChanged() }
        .onChange(of: store.enhancedStabilization) { camera.settingsChanged() }
        .onChange(of: camera.mode) { _, mode in
            if let hint = mode.hint { camera.showToast(hint) }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
                .environment(camera)
                .environmentObject(store)
                .preferredColorScheme(.dark)
        }
    }

    private var viewfinderRatio: CGFloat {
        switch camera.mode {
        case .photo: return store.photoAspect.portraitRatio
        case .portrait, .pano: return 3.0 / 4.0
        default: return 9.0 / 16.0
        }
    }

    private var layout: some View {
        GeometryReader { geo in
            let ratio = viewfinderRatio
            let width = geo.size.width
            let height = min(width / ratio, geo.size.height)
            let available = geo.size.height - Self.topBarHeight - Self.bottomHeight
            // 4:3 and 1:1 sit under the top bar; 16:9 and video fill the screen behind the glass controls.
            let fits = height <= available + 0.5
            let region = min(available, width * 4 / 3)
            let centerY = fits ? Self.topBarHeight + region / 2 : geo.size.height / 2
            let top = centerY - height / 2
            let noticesTop = max(14, Self.topBarHeight - top + 14)
            let barBackground = fits ? Color.black : Color.black.opacity(0.18)

            ZStack(alignment: .top) {
                Viewfinder(grid: store.grid, noticesTop: noticesTop, openSettings: { showSettings = true })
                    .frame(width: width, height: height)
                    .position(x: width / 2, y: centerY)

                VStack(spacing: 0) {
                    TopBar(panel: $panel, openSettings: { showSettings = true })
                        .frame(height: Self.topBarHeight)
                        .background(barBackground)
                    Spacer(minLength: 0)
                    ZoomBar()
                        .padding(.bottom, 12)
                    BottomArea(panel: $panel)
                        .frame(height: Self.bottomHeight)
                        .background(barBackground)
                }
            }
            .animation(.snappy(duration: 0.3), value: ratio)
        }
    }
}

extension CaptureMode {
    /// Shown once when the mode is picked.
    var hint: String? {
        switch self {
        case .portrait: return "Portrait blurs the background behind people"
        case .cinematic: return "Cinematic blurs the background behind people · added after you stop"
        case .timelapse: return "Time-lapse plays 15× faster · keep the phone still"
        case .slomo: return "Slo-mo · films at high speed for slow motion"
        default: return nil
        }
    }
}

// MARK: - Viewfinder

struct Viewfinder: View {
    @Environment(CameraManager.self) var camera
    let grid: Bool
    let noticesTop: CGFloat
    let openSettings: () -> Void
    @State var focusPoint: CGPoint?
    @State var focusID = 0

    var body: some View {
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
                    onShutter: { camera.shutterPressed() }
                )
            }
            if grid { GridOverlay() }
            if let point = focusPoint {
                RoundedRectangle(cornerRadius: 4)
                    .stroke(Color.yellow, lineWidth: 1.5)
                    .frame(width: 76, height: 76)
                    .position(point)
                    .allowsHitTesting(false)
                    .transition(.scale(scale: 1.3).combined(with: .opacity))
            }
            SwitchCover()
            BlinkCover()
            PanoOverlay()
            CountdownOverlay()
            Notices(top: noticesTop)
            StatusOverlay(openSettings: openSettings)
        }
        .clipped()
    }

    private func showFocus(at point: CGPoint) {
        focusID += 1
        let id = focusID
        withAnimation(.snappy(duration: 0.2)) { focusPoint = point }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            if focusID == id { withAnimation(.easeOut(duration: 0.2)) { focusPoint = nil } }
        }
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

/// Panorama guide: a glass band that fills with the panorama while the phone moves.
struct PanoOverlay: View {
    @Environment(CameraManager.self) private var camera

    var body: some View {
        if camera.mode == .pano && !camera.labActive {
            GeometryReader { geo in
                let width = max(120, geo.size.width - 36)
                let height = width / 3
                VStack(spacing: 10) {
                    Text(camera.isRecording ? "Keep moving slowly · tap to finish"
                                            : "Tap the shutter, then move slowly to one side")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .glassBackground(Capsule())
                    ZStack {
                        if let image = camera.panoPreview {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFit()
                        } else {
                            HStack {
                                Image(systemName: "chevron.left.2")
                                Spacer()
                                Rectangle().fill(Color.yellow).frame(width: 2, height: height * 0.7)
                                Spacer()
                                Image(systemName: "chevron.right.2")
                            }
                            .font(.title3.weight(.bold))
                            .foregroundColor(.yellow)
                            .padding(.horizontal, 18)
                        }
                    }
                    .frame(width: width, height: height)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .glassBackground(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .allowsHitTesting(false)
        }
    }
}

/// Toasts, AE/AF LOCK, progress and the optional camera info line, at the top of the viewfinder.
struct Notices: View {
    @Environment(CameraManager.self) var camera
    @EnvironmentObject var store: LensStore
    let top: CGFloat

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
            if let progress = camera.processing {
                HStack(spacing: 8) {
                    ProgressView().tint(.white).controlSize(.small)
                    Text(progress).monospacedDigit()
                }
                .font(.footnote.weight(.semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassBackground(Capsule())
                .transition(.opacity)
            }
            if let toast = camera.toast {
                Text(toast)
                    .font(.footnote.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glassBackground(Capsule(), tint: Color.black.opacity(0.25))
                    .padding(.horizontal, 16)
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
                if let note = camera.servingNote {
                    Text(note)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.yellow.opacity(0.85)))
                        .foregroundColor(.black)
                }
            }
            Spacer()
        }
        .padding(.top, top)
        .animation(.snappy(duration: 0.25), value: camera.toast)
        .animation(.snappy(duration: 0.25), value: camera.processing)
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

// MARK: - Top bar

struct TopBar: View {
    @Environment(CameraManager.self) var camera
    @EnvironmentObject var store: LensStore
    @Binding var panel: CameraView.Panel
    let openSettings: () -> Void

    var body: some View {
        ZStack {
            if camera.isRecording {
                if camera.mode != .pano {
                    RecordingTimer(start: camera.recordingStarted)
                }
            } else {
                Button {
                    withAnimation(.snappy(duration: 0.25)) { panel = panel == .modes ? .controls : .modes }
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 14, weight: .bold))
                        .rotationEffect(.degrees(panel == .modes ? 0 : 180))
                        .foregroundColor(panel == .modes ? .white : .yellow)
                        .frame(width: 54, height: 34)
                        .glassBackground(Capsule(), interactive: true)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 8) {
                if camera.mode != .pano {
                    FlashButton()
                }
                if camera.exposureBias != 0 && !camera.isRecording {
                    Label(String(format: "%+.1f", camera.exposureBias), systemImage: "plusminus.circle")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.yellow)
                }
                Spacer()
                if !camera.isRecording {
                    ModePill()
                    Button(action: openSettings) {
                        GlassIcon(systemName: "gearshape", size: 38)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 14)
    }
}

/// The small format pill at the top right, different for each mode.
struct ModePill: View {
    @Environment(CameraManager.self) private var camera
    @EnvironmentObject private var store: LensStore

    var body: some View {
        switch camera.mode {
        case .video:
            VideoFormatPill()
        case .slomo:
            Button {
                store.sloMoFPS = store.sloMoFPS == 240 ? 120 : 240
            } label: {
                pill("HD · \(store.sloMoFPS)")
            }
            .buttonStyle(.plain)
        case .cinematic, .timelapse:
            pill("HD · 30")
        case .photo, .portrait:
            if store.photoTimer > 0 {
                Label("\(store.photoTimer)s", systemImage: "timer")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.yellow)
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .glassBackground(Capsule())
            }
        case .pano:
            EmptyView()
        }
    }

    private func pill(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13, weight: .semibold))
            .foregroundColor(.white)
            .padding(.horizontal, 12)
            .frame(height: 32)
            .glassBackground(Capsule(), interactive: true)
    }
}

struct FlashButton: View {
    @Environment(CameraManager.self) var camera
    var glass = true

    var body: some View {
        let video = camera.mode.isVideo
        let enabled = video ? camera.torchSupported : camera.flashSupported
        let lit = video ? camera.torchMode == .on : camera.flashMode == .on
        Button { camera.cycleFlash() } label: {
            if glass {
                GlassIcon(systemName: symbol(video: video), size: 38,
                          tint: lit ? Color.yellow : nil, foreground: lit ? Color.black : Color.white)
            } else {
                Image(systemName: symbol(video: video))
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(lit ? .yellow : .white)
                    .frame(width: 40, height: 40)
            }
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
    }

    private func symbol(video: Bool) -> String {
        if video { return camera.torchMode == .on ? "bolt.fill" : "bolt.slash.fill" }
        switch camera.flashMode {
        case .on: return "bolt.fill"
        case .off: return "bolt.slash.fill"
        default: return "bolt.badge.a.fill"
        }
    }
}

/// "HD · 30" in video mode: tap the resolution or the frame rate to change it.
struct VideoFormatPill: View {
    @EnvironmentObject private var store: LensStore

    var body: some View {
        HStack(spacing: 0) {
            Button {
                store.videoResolution = store.videoResolution == .hd ? .uhd : .hd
            } label: {
                Text(store.videoResolution.rawValue)
            }
            .buttonStyle(.plain)
            Text(" · ").foregroundColor(.white.opacity(0.5))
            Button {
                store.videoFPS = store.videoFPS == 24 ? 30 : store.videoFPS == 30 ? 60 : 24
            } label: {
                Text("\(store.videoFPS)")
            }
            .buttonStyle(.plain)
            if store.hdrVideo {
                Text(" · HDR").foregroundColor(.yellow)
            }
        }
        .font(.system(size: 13, weight: .semibold))
        .foregroundColor(.white)
        .padding(.horizontal, 12)
        .frame(height: 32)
        .glassBackground(Capsule(), interactive: true)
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
                .padding(.horizontal, 12)
                .frame(height: 32)
                .glassBackground(Capsule(), tint: Color.red.opacity(0.85))
        }
    }
}

// MARK: - Zoom

struct ZoomBar: View {
    @Environment(CameraManager.self) private var camera

    var body: some View {
        let presets = camera.zoomPresets
        if !presets.isEmpty && !(camera.mode == .pano && camera.isRecording) {
            ZoomControl(presets: presets, zoom: camera.zoom) { camera.setZoom($0, animated: true) }
        }
    }
}

/// The .5 / 1 / 3 buttons in a glass capsule.
struct ZoomControl: View {
    let presets: [CGFloat]
    let zoom: CGFloat
    let onSelect: (CGFloat) -> Void

    private var activePreset: CGFloat? {
        presets.last { $0 <= zoom + 0.01 } ?? presets.first
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(presets, id: \.self) { preset in
                let active = preset == activePreset
                Button { onSelect(preset) } label: {
                    Text(active ? Self.label(zoom, suffix: true) : Self.label(preset, suffix: false))
                        .font(.system(size: active ? 13 : 12, weight: .bold).monospacedDigit())
                        .foregroundColor(active ? .yellow : .white)
                        .contentTransition(.numericText())
                        .frame(width: active ? 42 : 34, height: active ? 42 : 34)
                        .background(Circle().fill(Color.black.opacity(active ? 0.35 : 0.18)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .glassBackground(Capsule())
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

// MARK: - Bottom

struct BottomArea: View {
    @Environment(CameraManager.self) var camera
    @Binding var panel: CameraView.Panel

    var body: some View {
        VStack(spacing: 16) {
            ZStack {
                if !camera.isRecording {
                    switch panel {
                    case .modes: ModePicker().transition(.opacity)
                    case .controls: ControlsRow(panel: $panel).transition(.opacity)
                    case .exposure: ExposureSlider(panel: $panel).transition(.opacity)
                    }
                }
            }
            .frame(height: 42)

            HStack {
                LeftSlot()
                Spacer()
                ShutterButton()
                Spacer()
                RightSlot()
            }
            .padding(.horizontal, 30)
            Spacer(minLength: 0)
        }
        .padding(.top, 10)
    }
}

/// TIME-LAPSE · SLO-MO · CINEMATIC · VIDEO · PHOTO · PORTRAIT · PANO — tap or swipe.
struct ModePicker: View {
    @Environment(CameraManager.self) private var camera
    @GestureState(resetTransaction: Transaction(animation: .snappy(duration: 0.3))) private var drag: CGFloat = 0

    static func width(_ mode: CaptureMode) -> CGFloat {
        CGFloat(mode.rawValue.count) * 9.6 + 28
    }

    var body: some View {
        let modes = CaptureMode.allCases
        let index = modes.firstIndex(of: camera.mode) ?? 0
        let widths = modes.map(Self.width)
        let total = widths.reduce(0, +)
        let selectedCenter = widths[..<index].reduce(0, +) + widths[index] / 2
        let offset = total / 2 - selectedCenter

        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: 42)
            .overlay {
                HStack(spacing: 0) {
                    ForEach(modes) { mode in
                        ModeLabel(mode: mode, selected: mode == camera.mode)
                            .frame(width: Self.width(mode), height: 42)
                            .contentShape(Rectangle())
                            .onTapGesture { camera.setMode(mode) }
                    }
                }
                .fixedSize()
                .offset(x: offset + drag * 0.7)
            }
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black, location: 0.14),
                        .init(color: .black, location: 0.86),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .leading, endPoint: .trailing
                )
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 10)
                    .updating($drag) { value, state, _ in state = value.translation.width }
                    .onEnded { value in
                        var step = Int((-value.predictedEndTranslation.width / 110).rounded())
                        if step == 0 && abs(value.translation.width) > 30 {
                            step = value.translation.width < 0 ? 1 : -1
                        }
                        step = max(-3, min(3, step))
                        let target = min(max(index + step, 0), modes.count - 1)
                        if target != index { camera.setMode(modes[target]) }
                    }
            )
            .animation(.snappy(duration: 0.3), value: camera.mode)
            .sensoryFeedback(.selection, trigger: camera.mode)
    }
}

struct ModeLabel: View {
    let mode: CaptureMode
    let selected: Bool

    var body: some View {
        Text(mode.rawValue)
            .font(.system(size: 13, weight: selected ? .bold : .semibold))
            .kerning(0.8)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .foregroundColor(selected ? .yellow : .white.opacity(0.85))
            .shadow(color: .black.opacity(0.35), radius: 2)
            .padding(.horizontal, 11)
            .frame(height: 30)
            .background {
                if selected {
                    Capsule()
                        .fill(Color.white.opacity(0.06))
                        .glassBackground(Capsule())
                }
            }
    }
}

/// The glass row under the chevron: flash, aspect ratio, exposure, timer.
struct ControlsRow: View {
    @Environment(CameraManager.self) var camera
    @EnvironmentObject var store: LensStore
    @Binding var panel: CameraView.Panel

    var body: some View {
        HStack(spacing: 0) {
            if camera.mode != .pano {
                FlashButton(glass: false).frame(maxWidth: .infinity)
            }
            if camera.mode == .photo {
                Button {
                    store.photoAspect = store.photoAspect.next
                } label: {
                    Text(store.photoAspect.rawValue)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(store.photoAspect == .fourThree ? .white : .yellow)
                        .frame(width: 48, height: 30)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
            }
            Button {
                withAnimation(.snappy(duration: 0.25)) { panel = .exposure }
            } label: {
                Image(systemName: "plusminus.circle")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundColor(camera.exposureBias != 0 ? .yellow : .white)
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)
            if camera.mode.hasSelfTimer {
                Button {
                    store.photoTimer = store.photoTimer == 0 ? 3 : store.photoTimer == 3 ? 10 : 0
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "timer")
                        if store.photoTimer > 0 { Text("\(store.photoTimer)s") }
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(store.photoTimer > 0 ? .yellow : .white)
                    .frame(height: 40)
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
            }
            if camera.mode == .video {
                Button {
                    store.hdrVideo.toggle()
                } label: {
                    Text("HDR")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(store.hdrVideo ? .yellow : .white)
                        .strikethrough(!store.hdrVideo)
                        .frame(height: 40)
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 44)
        .glassBackground(Capsule())
        .padding(.horizontal, 22)
    }
}

struct ExposureSlider: View {
    @Environment(CameraManager.self) var camera
    @Binding var panel: CameraView.Panel

    var body: some View {
        HStack(spacing: 10) {
            Button {
                withAnimation(.snappy(duration: 0.25)) { panel = .controls }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            Text(String(format: "%+.1f", camera.exposureBias))
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .foregroundColor(.yellow)
                .frame(width: 40)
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
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .glassBackground(Capsule())
        .padding(.horizontal, 18)
    }
}

struct ShutterButton: View {
    @Environment(CameraManager.self) private var camera

    var body: some View {
        let video = camera.mode.isVideo
        let recording = camera.isRecording
        let square = recording
        Button { camera.shutterPressed() } label: {
            ZStack {
                Circle()
                    .stroke(Color.white, lineWidth: 4)
                    .frame(width: 80, height: 80)
                if video || recording {
                    RoundedRectangle(cornerRadius: square ? 7 : 33, style: .continuous)
                        .fill(Color.red)
                        .frame(width: square ? 32 : 66, height: square ? 32 : 66)
                } else {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 66, height: 66)
                }
            }
            .animation(.snappy(duration: 0.22), value: recording)
            .animation(.snappy(duration: 0.22), value: video)
        }
        .buttonStyle(ShutterButtonStyle())
        .disabled(camera.activeLens == nil)
        .sensoryFeedback(.impact(weight: .medium), trigger: recording)
    }
}

struct ShutterButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(.snappy(duration: 0.12), value: configuration.isPressed)
    }
}

/// Last photo / video. Hidden while filming.
struct LeftSlot: View {
    @Environment(CameraManager.self) private var camera

    var body: some View {
        if camera.isRecording {
            Color.clear.frame(width: 54, height: 54)
        } else {
            Button {
                if let url = URL(string: "photos-redirect://") { UIApplication.shared.open(url) }
            } label: {
                Group {
                    if let thumb = camera.thumbnail {
                        Image(uiImage: thumb).resizable().scaledToFill()
                    } else {
                        Color.white.opacity(0.06)
                    }
                }
                .frame(width: 50, height: 50)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(2)
                .glassBackground(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }
}

/// Flip camera — or, while filming, a small shutter for a still photo.
struct RightSlot: View {
    @Environment(CameraManager.self) private var camera

    var body: some View {
        if camera.isRecording {
            if camera.mode == .video || camera.mode == .cinematic {
                Button { camera.capture() } label: {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 40, height: 40)
                        .frame(width: 54, height: 54)
                        .glassBackground(Circle())
                }
                .buttonStyle(ShutterButtonStyle())
            } else {
                Color.clear.frame(width: 54, height: 54)
            }
        } else if camera.mode == .pano {
            Color.clear.frame(width: 54, height: 54)
        } else {
            Button { camera.flip() } label: {
                GlassIcon(systemName: "arrow.triangle.2.circlepath", size: 54)
            }
            .buttonStyle(.plain)
        }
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
