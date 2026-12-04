import MapKit
import Photos
import SwiftUI

/// The ⓘ panel: when, which camera and lens, the exposure settings and where, like Apple's Photos.
struct PhotoInfoView: View {
    @Environment(PhotoLibrary.self) var library
    @Environment(\.dismiss) var dismiss
    let asset: PHAsset
    @State var details: PhotoLibrary.Details?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(dayTitle)
                            .font(.title3.weight(.semibold))
                        Text(timeLine)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    cameraCard

                    if let location = asset.location {
                        Map(initialPosition: .region(MKCoordinateRegion(center: location.coordinate,
                                                                        latitudinalMeters: 1200,
                                                                        longitudinalMeters: 1200)),
                            interactionModes: []) {
                            Marker("", coordinate: location.coordinate)
                        }
                        .frame(height: 190)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                }
                .padding(20)
            }
            .navigationTitle("Info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear {
            library.loadDetails(for: asset) { details = $0 }
        }
    }

    private var cameraCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(deviceName)
                    .font(.headline)
                Spacer()
                if let format = details?.format, !format.isEmpty {
                    Text(format)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.15)))
                }
            }
            .padding(14)

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                if let lens = lensLine {
                    Text(lens)
                }
                Text(sizeLine)
                    .foregroundStyle(.secondary)
            }
            .font(.subheadline)
            .padding(14)

            let cells = exposureCells
            if !cells.isEmpty {
                Divider()
                HStack(spacing: 0) {
                    ForEach(cells.indices, id: \.self) { index in
                        if index > 0 {
                            Divider().frame(height: 18)
                        }
                        Text(cells[index])
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .frame(maxWidth: .infinity)
                    }
                }
                .padding(.vertical, 10)
            }
        }
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.white.opacity(0.08)))
    }

    // MARK: Text

    private var dayTitle: String {
        guard let date = asset.creationDate else { return asset.mediaType == .video ? "Video" : "Photo" }
        return date.formatted(.dateTime.weekday(.wide).day().month(.wide).year())
    }

    private var timeLine: String {
        var parts: [String] = []
        if let date = asset.creationDate { parts.append(date.formatted(date: .omitted, time: .shortened)) }
        if asset.mediaType == .video { parts.append(Self.duration(asset.duration)) }
        return parts.joined(separator: " · ")
    }

    private var deviceName: String {
        let make = details?.make ?? ""
        let model = details?.model ?? ""
        if model.isEmpty { return asset.mediaType == .video ? "Video" : "Camera unknown" }
        return model.hasPrefix(make) || make.isEmpty ? model : "\(make) \(model)"
    }

    /// "Ultra Wide Camera — 13 mm ƒ1.8", from the lens name and the 35 mm focal length.
    private var lensLine: String? {
        guard let details, details.lens != nil || details.focal35 != nil else { return nil }
        let lowered = (details.lens ?? "").lowercased()
        var name = "Camera"
        if lowered.contains("front") {
            name = "Front Camera"
        } else if let mm = details.focal35 {
            if mm < 20 { name = "Ultra Wide Camera" } else if mm < 45 { name = "Wide Camera" } else { name = "Telephoto Camera" }
        }
        var line = name
        if let mm = details.focal35 { line += " — \(mm) mm" }
        if let f = details.aperture { line += " ƒ" + String(format: "%.1f", f) }
        return line
    }

    private var sizeLine: String {
        var parts: [String] = []
        let w = asset.pixelWidth, h = asset.pixelHeight
        if asset.mediaType == .video {
            if max(w, h) >= 3840 { parts.append("4K") } else if max(w, h) >= 1920 { parts.append("HD") }
            if let fps = details?.fps, fps > 0 { parts.append("\(Int(fps.rounded())) fps") }
        } else {
            let megapixels = Double(w * h) / 1_000_000
            if megapixels >= 1 { parts.append("\(Int(megapixels.rounded())) MP") }
        }
        if w > 0, h > 0 { parts.append("\(w) × \(h)") }
        if let bytes = details?.fileSize {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
        }
        return parts.joined(separator: " • ")
    }

    private var exposureCells: [String] {
        guard let details, asset.mediaType == .image else { return [] }
        var cells: [String] = []
        if let iso = details.iso { cells.append("ISO \(iso)") }
        if let mm = details.focal35 { cells.append("\(mm) mm") }
        if let bias = details.bias { cells.append(abs(bias) < 0.05 ? "0 ev" : String(format: "%+.1f ev", bias)) }
        if let f = details.aperture { cells.append("ƒ" + String(format: "%.1f", f)) }
        if let shutter = details.shutter, shutter > 0 {
            cells.append(shutter < 1 ? "1/\(Int((1 / shutter).rounded())) s" : String(format: "%.1f s", shutter))
        }
        return cells
    }

    private static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// "Adjust Date & Time" from the ⋯ menu (and removing the location).
struct AdjustDateView: View {
    @Environment(PhotoLibrary.self) var library
    @Environment(\.dismiss) var dismiss
    let asset: PHAsset
    @State var date = Date()
    @State var working = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    DatePicker("Date & Time", selection: $date)
                        .datePickerStyle(.graphical)
                }
                if asset.location != nil {
                    Section {
                        Button("Remove Location", role: .destructive) {
                            working = true
                            library.removeLocation(of: asset) { _ in
                                working = false
                                dismiss()
                            }
                        }
                    }
                }
            }
            .navigationTitle("Adjust Date & Time")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Adjust") {
                        working = true
                        library.setDate(date, for: asset) { _ in
                            working = false
                            dismiss()
                        }
                    }
                    .disabled(working)
                }
            }
        }
        .onAppear { date = asset.creationDate ?? Date() }
    }
}
