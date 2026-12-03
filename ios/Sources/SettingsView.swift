import SwiftUI

/// Camera settings (Apple keeps these in the Settings app; here they're one tap away).
struct SettingsView: View {
    @EnvironmentObject private var store: LensStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Photo") {
                    Toggle("Grid", isOn: $store.grid)
                    Toggle("Mirror Front Camera", isOn: $store.mirrorFront)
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
                    Text("HDR records 10-bit HDR (HLG) video. Enhanced Stabilization is steadier but crops in and needs more power. If a lens can't do what you picked, the closest setting is used and the camera tells you.")
                }

                Section {
                    Picker("Slo-mo", selection: $store.sloMoFPS) {
                        Text("1080p at 120 fps").tag(120)
                        Text("1080p at 240 fps").tag(240)
                    }
                } header: {
                    Text("Slo-mo")
                } footer: {
                    Text("If a lens can't film that fast, the fastest speed it can do is used.")
                }

                Section {
                    NavigationLink {
                        LensLabView()
                    } label: {
                        Label("Lens Lab", systemImage: "camera.aperture")
                    }
                } footer: {
                    Text("Test each lens and choose how it runs. Use it if a lens shows a black or frozen picture.")
                }

                Section {
                    Toggle("Show camera info on screen", isOn: $store.showInfo)
                } footer: {
                    Text("Shows which lens and sensor mode are in use.")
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
    }
}
