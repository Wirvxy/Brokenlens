import AVFoundation
import SwiftUI

/// Main screen, laid out like Apple's Camera app.
struct CameraView: View {
    @EnvironmentObject private var camera: CameraManager
    @EnvironmentObject private var store: LensStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var showLab = false
    @State private var focusPoint: CGPoint?
    @State private var focusID = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if camera.authorization == .denied || camera.authorization == .restricted {
                permissionView
            } else {
                VStack(spacing: 0) {
                    topBar
                    previewArea
                    bottomBar
                }
            }
        }
        .statusBarHidden(true)
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active {
                camera.start()
                if !store.setupDone { showLab = true }
            } else if phase == .background {
                camera.stop()
            }
        }
        .fullScreenCover(isPresented: $showLab, onDismiss: { camera.labClosed() }) {
            LensLabView()
                .environmentObject(camera)
                .environmentObject(store)
                .preferredColorScheme(.dark)
        }
    }

    // MARK: Top

    private var topBar: some View {
        HStack {
            Button { camera.cycleFlash() } label: {
                Image(systemName: flashSymbol)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundColor(camera.flashMode == .on ? .yellow : .white)
                    .frame(width: 44, height: 44)
            }
            .disabled(!camera.flashSupported)
            .opacity(camera.flashSupported ? 1 : 0.35)

            Spacer()

            Button { showLab = true } label: {
                Image(systemName: "camera.aperture")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundColor(.white)
                    .frame(width: 44, height: 44)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 52)
    }

    private var flashSymbol: String {
        switch camera.flashMode {
        case .on: return "bolt.fill"
        case .off: return "bolt.slash.fill"
        default: return "bolt.badge.a.fill"
        }
    }

    // MARK: Preview

    private var previewArea: some View {
        ZStack {
            if !showLab {
                CameraPreview(
                    session: camera.session,
                    onLayer: { camera.attach($0) },
                    onTap: { viewPoint, devicePoint in
                        camera.focus(at: devicePoint)
                        showFocus(at: viewPoint)
                    },
                    onPinch: { scale, state in camera.pinch(scale: scale, state: state) }
                )
                .aspectRatio(camera.previewAspect, contentMode: .fit)
                .overlay(alignment: .topLeading) {
                    if let point = focusPoint {
                        Rectangle()
                            .stroke(Color.yellow, lineWidth: 1.5)
                            .frame(width: 76, height: 76)
                            .position(point)
                            .allowsHitTesting(false)
                    }
                }
                .overlay(Color.black.opacity(camera.blink ? 1 : 0).allowsHitTesting(false))
            }

            VStack(spacing: 8) {
                if let toast = camera.toast {
                    Text(toast)
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(Color.black.opacity(0.65)))
                        .foregroundColor(.white)
                        .transition(.opacity)
                }
                if store.showInfo, !camera.infoLine.isEmpty {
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
                Spacer()
                if !camera.zoomPresets.isEmpty {
                    ZoomControl(presets: camera.zoomPresets, zoom: camera.zoom) { camera.setZoom($0) }
                        .padding(.bottom, 14)
                }
            }
            .padding(.top, 10)
            .animation(.easeInOut(duration: 0.2), value: camera.toast)

            if camera.activeLens == nil && !camera.noWorkingCamera {
                VStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text("Starting camera…").font(.footnote).foregroundColor(.secondary)
                }
            }

            if camera.noWorkingCamera {
                VStack(spacing: 12) {
                    Text("No working camera selected")
                        .font(.headline)
                    Button("Open Lens Lab") { showLab = true }
                        .buttonStyle(.borderedProminent)
                        .tint(.yellow)
                        .foregroundColor(.black)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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

    // MARK: Bottom

    private var bottomBar: some View {
        VStack(spacing: 18) {
            Text("PHOTO")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.yellow)

            HStack {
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

                Spacer()

                Button { camera.capture() } label: {
                    ZStack {
                        Circle().stroke(Color.white, lineWidth: 4).frame(width: 78, height: 78)
                        Circle().fill(Color.white).frame(width: 64, height: 64)
                    }
                }
                .buttonStyle(ShutterButtonStyle())
                .disabled(camera.activeLens == nil)

                Spacer()

                Button { camera.flip() } label: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 22, weight: .medium))
                        .foregroundColor(.white)
                        .frame(width: 52, height: 52)
                        .background(Circle().fill(Color.white.opacity(0.12)))
                }
            }
            .padding(.horizontal, 30)
        }
        .padding(.top, 14)
        .padding(.bottom, 24)
    }

    private var permissionView: some View {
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
        .padding()
    }
}

struct ShutterButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

/// The .5 / 1 / 3 buttons over the preview.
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
