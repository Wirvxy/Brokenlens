import SwiftUI

/// Tests every lens in every mode and remembers the best one that shows a picture.
struct LensLabView: View {
    @EnvironmentObject private var camera: CameraManager
    @EnvironmentObject private var store: LensStore
    @Environment(\.dismiss) private var dismiss
    @State private var expanded: LensKind?
    @State private var busy = false
    @State private var results: [String: Bool] = [:]
    @State private var diagnostics: [String] = LensKind.diagnostics()

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                preview
                List {
                    Section {
                        Button {
                            Task { await autoTest() }
                        } label: {
                            Label(busy ? "Testing…" : "Test all lenses automatically", systemImage: "wand.and.stars")
                        }
                        .disabled(busy)
                    } footer: {
                        Text("Point your phone at something bright. Each lens is tried from best quality down to the safest mode, and the best mode that shows a picture is kept. If the preview looks wrong for a mode the test passed, pick another mode by hand.")
                    }

                    if camera.mainLensMissing {
                        Section {
                            Label {
                                Text("iOS isn't giving apps access to the main (1×) lens on this phone, so it can't be tested. In the camera, 1× and up to 3× are made by zooming the Ultra Wide.")
                                    .font(.footnote)
                            } icon: {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.yellow)
                            }
                        }
                    }

                    Section("Lenses") {
                        ForEach(camera.hardwareLenses) { lens in
                            Button {
                                withAnimation { expanded = expanded == lens ? nil : lens }
                            } label: {
                                lensRow(lens)
                            }
                            if expanded == lens {
                                ForEach(CaptureProfile.all) { profile in
                                    profileRow(lens, profile)
                                }
                                Button(role: .destructive) {
                                    store.setProfile(nil, for: lens)
                                } label: {
                                    HStack {
                                        Text("Turn this lens off")
                                        Spacer()
                                        if store.profile(for: lens) == nil { Image(systemName: "checkmark") }
                                    }
                                }
                                .padding(.leading, 28)
                                .disabled(busy)
                            }
                        }
                    }

                    Section {
                        Toggle("Mirror front camera", isOn: $store.mirrorFront)
                    } footer: {
                        Text("On: front photos look like a mirror, the same as the preview.")
                    }

                    Section {
                        Toggle("Show camera info on screen", isOn: $store.showInfo)
                        if !camera.infoLine.isEmpty {
                            Text("Now: " + camera.infoLine).font(.caption)
                        }
                        Text("Lenses the app can open: " + camera.hardwareLenses.map(\.name).joined(separator: ", "))
                            .font(.caption)
                        ForEach(diagnostics, id: \.self) { line in
                            Text(line).font(.caption).foregroundColor(.secondary)
                        }
                    } header: {
                        Text("Camera info")
                    } footer: {
                        Text("Take a screenshot of this section if something looks wrong.")
                    }
                }
            }
            .navigationTitle("Lens Lab")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        store.setupDone = true
                        dismiss()
                    }
                    .disabled(busy)
                }
            }
        }
        .onAppear { camera.labOpened() }
    }

    private var preview: some View {
        ZStack(alignment: .bottom) {
            Color.black
            CameraPreview(session: camera.session, onLayer: { camera.attach($0) })
                .aspectRatio(camera.previewAspect, contentMode: .fit)
            HStack(spacing: 8) {
                Circle()
                    .fill(camera.isLive ? Color.green : Color.red)
                    .frame(width: 8, height: 8)
                Text(camera.statusLine.isEmpty ? "Tap a lens, then a mode to preview it" : camera.statusLine)
                    .font(.footnote.weight(.medium))
                    .lineLimit(2)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.black.opacity(0.6)))
            .padding(10)
        }
        .frame(height: 300)
        .clipped()
    }

    private func lensRow(_ lens: LensKind) -> some View {
        let profile = store.profile(for: lens)
        let zoomText = lens == .front ? "" : " · " + ZoomControl.label(camera.base(lens), suffix: true)
        return HStack {
            Image(systemName: lens == .front ? "person.crop.square" : "camera.aperture")
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(lens.name + zoomText)
                Text(profile?.name ?? "Off")
                    .font(.caption)
                    .foregroundColor(profile == nil ? .red : .secondary)
            }
            Spacer()
            Image(systemName: expanded == lens ? "chevron.up" : "chevron.down")
                .foregroundColor(.secondary)
        }
        .foregroundColor(.primary)
    }

    private func profileRow(_ lens: LensKind, _ profile: CaptureProfile) -> some View {
        let key = resultKey(lens, profile)
        let inUse = store.profile(for: lens) == profile
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(profile.name)
                Text(profile.detail).font(.caption).foregroundColor(.secondary)
            }
            Spacer()
            if let ok = results[key] {
                Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundColor(ok ? .green : .red)
            }
            Button(inUse ? "In use" : "Use") {
                store.setProfile(profile, for: lens)
            }
            .buttonStyle(.bordered)
            .tint(inUse ? .yellow : .gray)
            .disabled(busy)
        }
        .padding(.leading, 28)
        .contentShape(Rectangle())
        .onTapGesture {
            guard !busy else { return }
            Task {
                busy = true
                results[key] = await camera.test(lens: lens, profile: profile)
                busy = false
            }
        }
    }

    private func resultKey(_ lens: LensKind, _ profile: CaptureProfile) -> String {
        "\(lens.rawValue)/\(profile.id)"
    }

    @MainActor
    private func autoTest() async {
        busy = true
        for lens in camera.hardwareLenses {
            var chosen: CaptureProfile?
            for profile in CaptureProfile.all {
                let ok = await camera.test(lens: lens, profile: profile)
                results[resultKey(lens, profile)] = ok
                if ok {
                    chosen = profile
                    break
                }
            }
            store.setProfile(chosen, for: lens)
        }
        store.setupDone = true
        camera.statusLine = "Done · tap Done to start shooting"
        busy = false
    }
}
