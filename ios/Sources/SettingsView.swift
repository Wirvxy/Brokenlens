import SwiftUI

/// Camera settings (Apple keeps these in the Settings app; here they're one tap away).
struct SettingsView: View {
    @EnvironmentObject private var store: LensStore
    @Environment(CameraManager.self) private var camera
    @Environment(\.dismiss) private var dismiss

    private var photoFooter: String {
        var text = "Maximum gives the most detail (Deep Fusion and Smart HDR). Faster Shooting lightens the processing only while you press the shutter quickly. ProRAW keeps all the detail for editing (big files, no aspect crop)"
        text += camera.rawSupported ? "." : "; this lens can't do it, so HEIF is used."
        text += " Lens Correction straightens the Ultra Wide's curved edges."
        text += " Sharper Zoom merges a quick burst into one cleaner photo at 1×–3× (when the Ultra Wide makes them)."
        text += " Auto Macro works like Apple's Camera: when you're too close for the 3× lens to focus, the Ultra Wide takes over with the same 3× framing and the flower turns yellow; when you move away, the 3× lens comes back. Tap the yellow flower to go back to the 3× lens yourself."
        return text
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Quality", selection: $store.photoQuality) {
                        ForEach(PhotoQuality.allCases, id: \.self) { quality in
                            Text(quality.title).tag(quality)
                        }
                    }
                    Toggle("Prioritize Faster Shooting", isOn: $store.fasterShooting)
                    Picker("Format", selection: $store.photoFormat) {
                        ForEach(PhotoFormat.allCases, id: \.self) { format in
                            Text(format.title).tag(format)
                        }
                    }
                    Toggle("Live Photo", isOn: $store.livePhoto)
                    Toggle("Lens Correction", isOn: $store.lensCorrection)
                    Toggle("Sharper Zoom", isOn: $store.sharperZoom)
                    Toggle("Auto Macro", isOn: $store.autoMacro)
                } header: {
                    Text("Photo")
                } footer: {
                    Text(photoFooter)
                }

                Section {
                    Picker("Resolution", selection: $store.videoResolution) {
                        Text("HD (1080p)").tag(VideoResolution.hd)
                        Text("4K").tag(VideoResolution.uhd)
                    }
                    Picker("Frame Rate", selection: $store.videoFPS) {
                        Text("24 fps").tag(24)
                        Text("30 fps").tag(30)
                        Text("60 fps").tag(60)
                    }
                    Toggle("HDR Video", isOn: $store.hdrVideo)
                    Toggle("Enhanced Stabilization", isOn: $store.enhancedStabilization)
                } header: {
                    Text("Video")
                } footer: {
                    Text("HDR records 10-bit HDR (HLG) video. Enhanced Stabilization is steadier but crops in. If a lens can't do what you picked, the closest setting is used and the camera tells you.")
                }

                Section {
                    Toggle("Grid", isOn: $store.grid)
                    Toggle("Level", isOn: $store.showLevel)
                    Toggle("Mirror Front Camera", isOn: $store.mirrorFront)
                    Toggle("Scan QR Codes", isOn: $store.scanCodes)
                } header: {
                    Text("Composition")
                } footer: {
                    Text("The level turns yellow when the phone is straight. Point at a QR code to get a button that opens it.")
                }

                Section {
                    Toggle("Save Location", isOn: $store.saveLocation)
                } footer: {
                    Text("Adds where a photo or video was taken, so Photos can show it on the map. iOS asks once for permission.")
                }

                Section {
                    NavigationLink {
                        LensLabView()
                    } label: {
                        Label("Lens Lab", systemImage: "camera.aperture")
                    }
                    Toggle("Show camera info on screen", isOn: $store.showInfo)
                } footer: {
                    Text("Lens Lab tests each lens and chooses how it runs. Use it if a lens shows a black or frozen picture.")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onChange(of: store.photoFormat) { _, format in
            if format == .raw, store.livePhoto { store.livePhoto = false }
        }
        .onChange(of: store.livePhoto) { _, live in
            if live, store.photoFormat == .raw { store.photoFormat = .heif }
        }
    }
}
