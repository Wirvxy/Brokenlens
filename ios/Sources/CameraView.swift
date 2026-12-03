import AVFoundation
import SwiftUI

/// Main screen, laid out like Apple's Camera app. It is split into small views that each
/// read only the camera state they show, so e.g. a zoom change redraws just the zoom buttons.
struct CameraView: View {
    @Environment(CameraManager.self) private var camera
    @EnvironmentObject private var store: LensStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var panel: Panel = .modes
    @State private var showSettings = false

    enum Panel { case modes, controls, exposure }

    static let topBarHeight: CGFloat = 52
    static let bottomHeight: CGFloat = 178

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
        .sheet(isPresented: $showSettings) {
            SettingsView()
                .environment(camera)
                .environmentObject(store)
                .preferredColorScheme(.dark)
        }
    }

    private var viewfinderRatio: CGFloat {
        camera.mode == .video ? 9.0 / 16.0 : store.photoAspect.portraitRatio
    }

    private var layout: some View {
        GeometryReader { geo in
            let ratio = viewfinderRatio
            let width = geo.size.width
            let height = min(width / ratio, geo.size.height)
            let available = geo.size.height - Self.topBarHeight - Self.bottomHeight
            // 4:3 and 1:1 sit under the top bar; 16:9 and video fill the screen behind the controls.
            let fits = height <= available + 0.5
            let region = min(available, width * 4 / 3)
            let centerY = fits ? Self.topBarHeight + region / 2 : geo.size.height / 2
            let barBackground = fits ? Color.black : Color.black.opacity(0.35)

            ZStack(alignment: .top) {
                Viewfinder(grid: store.grid, openSettings: { showSettings = true })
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
            .animation(.easeInOut(duration: 0.25), value: ratio)
        }
    }
}

// MARK: - Viewfinder

struct Viewfinder: View {
    @Environment(CameraManager.self) var camera
    let grid: Bool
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
                Rectangle()
                    .stroke(Color.yellow, lineWidth: 1.5)
                    .frame(width: 76, height: 76)
                    .position(point)
                    .allowsHitTesting(false)
            }
            SwitchCover()
            BlinkCover()
            CountdownOverlay()
            Notices()
            StatusOverlay(openSettings: openSettings)
        }
        .clipped()
    }

    private func showFocus(at point: CGPoint) {
        focusID += 1
        let id = focusID
        focusPoint = point
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            if focusID == id { focusPoint = nil }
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
        .animation(.easeOut(duration: 0.25), value: camera.switching)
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

/// Toasts, AE/AF LOCK and the optional camera info line, at the top of the viewfinder.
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
                    .font(.footnote.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(Color.black.opacity(0.65)))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .transition(.opacity)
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
        .padding(.top, 70)
        .animation(.easeInOut(duration: 0.2), value: camera.toast)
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
                RecordingTimer(start: camera.recordingStarted)
            } else {
                Button {
                    withAnimation(.easeOut(duration: 0.2)) { panel = panel == .modes ? .controls : .modes }
                } label: {
                    Image(systemName: panel == .modes ? "chevron.up" : "chevron.down")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(panel == .modes ? .white : .yellow)
                        .frame(width: 44, height: 36)
                        .background(Capsule().fill(Color.white.opacity(panel == .modes ? 0.12 : 0.2)))
                }
            }

            HStack(spacing: 8) {
                FlashButton()
                if camera.exposureBias != 0 && !camera.isRecording {
                    Label(String(format: "%+.1f", camera.exposureBias), systemImage: "plusminus.circle")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.yellow)
                }
                Spacer()
                if !camera.isRecording {
                    if camera.mode == .video {
                        VideoFormatPill()
                    } else if store.photoTimer > 0 {
                        Label("\(store.photoTimer)s", systemImage: "timer")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.yellow)
                    }
                    Button(action: openSettings) {
                        Image(systemName: "gearshape")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundColor(.white)
                            .frame(width: 40, height: 40)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
    }
}

struct FlashButton: View {
    @Environment(CameraManager.self) private var camera

    var body: some View {
        let video = camera.mode == .video
        let enabled = video ? camera.torchSupported : camera.flashSupported
        let lit = video ? camera.torchMode == .on : camera.flashMode == .on
        Button { camera.cycleFlash() } label: {
            Image(systemName: symbol(video: video))
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(lit ? .black : .white)
                .frame(width: 38, height: 38)
                .background(Circle().fill(lit ? Color.yellow : Color.white.opacity(0.12)))
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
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
            Text(" · ").foregroundColor(.white.opacity(0.5))
            Button {
                store.videoFPS = store.videoFPS == 24 ? 30 : store.videoFPS == 30 ? 60 : 24
            } label: {
                Text("\(store.videoFPS)")
            }
            if store.hdrVideo {
                Text(" · HDR").foregroundColor(.yellow)
            }
        }
        .font(.system(size: 13, weight: .semibold))
        .foregroundColor(.white)
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(Capsule().fill(Color.white.opacity(0.12)))
    }
}

struct RecordingTimer: View {
    let start: Date?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            let seconds = start.map { max(0, Int(context.date.timeIntervalSince($0))) } ?? 0
            Text(String(format: "%02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60))
                .font(.system(size: 17, weight: .medium).monospacedDigit())
                .foregroundColor(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.red))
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

/// The .5 / 1 / 3 buttons.
struct ZoomControl: View {
    let presets: [CGFloat]
    let zoom: CGFloat
    let onSelect: (CGFloat) -> Void

    private var activePreset: CGFloat? {
        presets.last { $0 <= zoom + 0.01 } ?? presets.first
    }

    var body: some View {
        HStack(spacing: 4) {
            ForEach(presets, id: \.self) { preset in
                let active = preset == activePreset
                Button { onSelect(preset) } label: {
                    Text(active ? Self.label(zoom, suffix: true) : Self.label(preset, suffix: false))
                        .font(.system(size: active ? 13 : 12, weight: .bold))
                        .foregroundColor(active ? .yellow : .white)
                        .frame(width: active ? 40 : 32, height: active ? 40 : 32)
                        .background(Circle().fill(Color.black.opacity(0.55)))
                }
            }
        }
        .padding(5)
        .background(Capsule().fill(Color.black.opacity(0.25)))
        .animation(.easeOut(duration: 0.15), value: activePreset)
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
        VStack(spacing: 14) {
            ZStack {
                if !camera.isRecording {
                    switch panel {
                    case .modes: ModePicker()
                    case .controls: ControlsRow(panel: $panel)
                    case .exposure: ExposureSlider(panel: $panel)
                    }
                }
            }
            .frame(height: 40)

            HStack {
                LeftSlot()
                Spacer()
                ShutterButton()
                Spacer()
                RightSlot()
            }
            .padding(.horizontal, 28)
            Spacer(minLength: 0)
        }
        .padding(.top, 12)
    }
}

struct ModePicker: View {
    @Environment(CameraManager.self) private var camera
    private let itemWidth: CGFloat = 76

    var body: some View {
        let modes = CaptureMode.allCases
        let index = modes.firstIndex(of: camera.mode) ?? 0
        HStack(spacing: 0) {
            ForEach(modes) { mode in
                Button { camera.setMode(mode) } label: {
                    Text(mode.rawValue)
                        .font(.system(size: 14, weight: .semibold))
                        .kerning(1)
                        .foregroundColor(mode == camera.mode ? .yellow : .white)
                        .frame(width: itemWidth, height: 34)
                }
            }
        }
        .offset(x: (CGFloat(modes.count - 1) / 2 - CGFloat(index)) * itemWidth)
        .animation(.easeOut(duration: 0.2), value: camera.mode)
        .frame(maxWidth: .infinity)
    }
}

/// The row under the chevron: flash, aspect ratio, exposure, timer.
struct ControlsRow: View {
    @Environment(CameraManager.self) var camera
    @EnvironmentObject var store: LensStore
    @Binding var panel: CameraView.Panel

    var body: some View {
        HStack(spacing: 0) {
            FlashButton().frame(maxWidth: .infinity)
            if camera.mode == .photo {
                Button {
                    store.photoAspect = store.photoAspect.next
                } label: {
                    Text(store.photoAspect.rawValue)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(store.photoAspect == .fourThree ? .white : .yellow)
                        .frame(width: 46, height: 30)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                }
                .frame(maxWidth: .infinity)
            }
            Button {
                withAnimation(.easeOut(duration: 0.2)) { panel = .exposure }
            } label: {
                Image(systemName: "plusminus.circle")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundColor(camera.exposureBias != 0 ? .yellow : .white)
                    .frame(width: 40, height: 40)
            }
            .frame(maxWidth: .infinity)
            if camera.mode == .photo {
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
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 12)
    }
}

struct ExposureSlider: View {
    @Environment(CameraManager.self) var camera
    @Binding var panel: CameraView.Panel

    var body: some View {
        HStack(spacing: 10) {
            Button {
                withAnimation(.easeOut(duration: 0.2)) { panel = .controls }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 32, height: 32)
            }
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
            Button("0") { camera.setExposureBias(0) }
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(.white)
                .frame(width: 32, height: 32)
                .background(Circle().fill(Color.white.opacity(0.12)))
        }
        .padding(.horizontal, 18)
    }
}

struct ShutterButton: View {
    @Environment(CameraManager.self) private var camera

    var body: some View {
        let video = camera.mode == .video
        let recording = camera.isRecording
        Button { camera.shutterPressed() } label: {
            ZStack {
                Circle().stroke(Color.white, lineWidth: 4).frame(width: 78, height: 78)
                if video {
                    RoundedRectangle(cornerRadius: recording ? 6 : 32)
                        .fill(Color.red)
                        .frame(width: recording ? 30 : 64, height: recording ? 30 : 64)
                } else {
                    Circle().fill(Color.white).frame(width: 64, height: 64)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: recording)
        }
        .buttonStyle(ShutterButtonStyle())
        .disabled(camera.activeLens == nil)
    }
}

struct ShutterButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

/// Last photo / video. Hidden while filming.
struct LeftSlot: View {
    @Environment(CameraManager.self) private var camera

    var body: some View {
        if camera.isRecording {
            Color.clear.frame(width: 52, height: 52)
        } else {
            Button {
                if let url = URL(string: "photos-redirect://") { UIApplication.shared.open(url) }
            } label: {
                Group {
                    if let thumb = camera.thumbnail {
                        Image(uiImage: thumb).resizable().scaledToFill()
                    } else {
                        Color.white.opacity(0.08)
                    }
                }
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.3), lineWidth: 1))
            }
        }
    }
}

/// Flip camera — or, while filming, a small shutter for a still photo.
struct RightSlot: View {
    @Environment(CameraManager.self) private var camera

    var body: some View {
        if camera.isRecording {
            Button { camera.capture() } label: {
                ZStack {
                    Circle().stroke(Color.white, lineWidth: 2).frame(width: 52, height: 52)
                    Circle().fill(Color.white).frame(width: 42, height: 42)
                }
            }
            .buttonStyle(ShutterButtonStyle())
        } else {
            Button { camera.flip() } label: {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundColor(.white)
                    .frame(width: 52, height: 52)
                    .background(Circle().fill(Color.white.opacity(0.12)))
            }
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
