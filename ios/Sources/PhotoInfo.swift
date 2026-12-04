import CoreLocation
import MapKit
import Photos
import SwiftUI

/// The ⓘ panel under the photo, laid out like Apple's Photos: when (with Adjust) and the file name,
/// the camera card (device · format, lens, size, the five exposure cells) and where it was taken.
struct InfoPanel: View {
    @Environment(PhotoLibrary.self) var library
    let asset: PHAsset
    let adjustDate: () -> Void
    let adjustLocation: () -> Void
    @State var details: PhotoLibrary.Details?
    @State var place: String?

    private static let cardColor = Color(white: 0.11)

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                dateCard
                cameraCard
                locationCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 120)
        }
        .scrollIndicators(.hidden)
        .background(
            UnevenRoundedRectangle(topLeadingRadius: 26, topTrailingRadius: 26, style: .continuous)
                .fill(Color(white: 0.04))
                .ignoresSafeArea(edges: .bottom)
        )
        .task(id: detailsKey) {
            library.loadDetails(for: asset) { details = $0 }
        }
        .task(id: locationKey) {
            place = nil
            guard let location = asset.location else { return }
            let geocoder = CLGeocoder()
            geocoder.reverseGeocodeLocation(location) { marks, _ in
                _ = geocoder // keeps it alive until it answers
                guard let mark = marks?.first else { return }
                let parts = [mark.locality ?? mark.subAdministrativeArea ?? mark.administrativeArea, mark.country]
                    .compactMap { $0 }
                place = parts.isEmpty ? mark.name : parts.joined(separator: ", ")
            }
        }
    }

    private var detailsKey: String {
        "\(asset.localIdentifier)|\(asset.modificationDate?.timeIntervalSince1970 ?? 0)"
    }

    private var locationKey: String {
        guard let c = asset.location?.coordinate else { return "\(asset.localIdentifier)|none" }
        return "\(asset.localIdentifier)|\(c.latitude),\(c.longitude)"
    }

    // MARK: Cards

    private var dateCard: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(dateLine)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 8)
                Button("Adjust", action: adjustDate)
                    .font(.system(size: 15))
                    .foregroundStyle(Color.blue)
                    .buttonStyle(.plain)
            }
            Text(details?.filename ?? " ")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Self.cardColor))
    }

    private var cameraCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let badge {
                    Text(badge)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.white.opacity(0.12)))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)

            VStack(alignment: .leading, spacing: 3) {
                Text(lensLine)
                    .foregroundStyle(details?.focal35 == nil && details?.lens == nil
                                     ? HierarchicalShapeStyle.secondary : HierarchicalShapeStyle.primary)
                Text(sizeLine)
                    .foregroundStyle(.secondary)
            }
            .font(.system(size: 14))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(0.04))

            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(height: 0.5)

            HStack(spacing: 0) {
                ForEach(cells.indices, id: \.self) { index in
                    if index > 0 {
                        Rectangle()
                            .fill(Color.white.opacity(0.12))
                            .frame(width: 0.5, height: 16)
                    }
                    Text(cells[index])
                        .font(.system(size: 13).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(.vertical, 10)
        }
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Self.cardColor))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    @ViewBuilder
    private var locationCard: some View {
        if let location = asset.location {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline) {
                    Text(place ?? "Location")
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Button("Adjust", action: adjustLocation)
                        .font(.system(size: 15))
                        .foregroundStyle(Color.blue)
                        .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                Map(initialPosition: .region(MKCoordinateRegion(center: location.coordinate,
                                                                latitudinalMeters: 1500,
                                                                longitudinalMeters: 1500)),
                    interactionModes: []) {
                    Marker("", coordinate: location.coordinate)
                }
                .id(locationKey)
                .frame(height: 180)
                .contentShape(Rectangle())
                .onTapGesture { openInMaps(location) }
            }
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Self.cardColor))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        } else {
            Button(action: adjustLocation) {
                Text("Add a location…")
                    .font(.system(size: 15))
                    .foregroundStyle(Color.blue)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 13)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Self.cardColor))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func openInMaps(_ location: CLLocation) {
        let c = location.coordinate
        if let url = URL(string: "maps://?ll=\(c.latitude),\(c.longitude)&z=15") {
            UIApplication.shared.open(url)
        }
    }

    // MARK: Text

    /// "Friday • Dec 4, 2026 • 11:02 AM"
    private var dateLine: String {
        guard let date = asset.creationDate else { return asset.mediaType == .video ? "Video" : "Photo" }
        let weekday = date.formatted(.dateTime.weekday(.wide))
        let day = date.formatted(.dateTime.month(.abbreviated).day().year())
        let time = date.formatted(date: .omitted, time: .shortened)
        return "\(weekday) • \(day) • \(time)"
    }

    /// "Apple iPhone 13 Pro", or "Screenshot".
    private var title: String {
        if asset.mediaSubtypes.contains(.photoScreenshot) { return "Screenshot" }
        let make = details?.make?.trimmingCharacters(in: .whitespaces) ?? ""
        let model = details?.model?.trimmingCharacters(in: .whitespaces) ?? ""
        if model.isEmpty { return make.isEmpty ? "No camera information" : make }
        return make.isEmpty || model.hasPrefix(make) ? model : "\(make) \(model)"
    }

    /// HEIF · JPEG · RAW · PNG · HEVC · H.264
    private var badge: String? {
        guard let details else { return nil }
        if asset.mediaType == .video { return details.codec ?? details.format }
        switch details.format?.uppercased() {
        case "HEIC", "HEIF": return "HEIF"
        case "JPG", "JPEG": return "JPEG"
        case "DNG": return "RAW"
        case let other: return other
        }
    }

    /// The lens's own focal length: "1×" on this phone is the Ultra Wide zoomed 2×, so a 26 mm
    /// picture still came from the 13 mm lens (Apple's Photos shows it the same way).
    private var nativeFocal: Int? {
        guard let focal35 = details?.focal35, focal35 > 0 else { return nil }
        let zoom = max(1, details?.digitalZoom ?? 1)
        let raw = Double(focal35) / zoom
        let known: [Double] = [13, 14, 23, 24, 26, 28, 48, 52, 65, 77, 100, 120]
        if let nearest = known.min(by: { abs($0 - raw) < abs($1 - raw) }), abs(nearest - raw) / nearest < 0.12 {
            return Int(nearest)
        }
        return Int(raw.rounded())
    }

    /// "Ultra Wide Camera — 13 mm ƒ1.8"
    private var lensLine: String {
        guard let details, details.lens != nil || details.focal35 != nil else { return "No lens information" }
        let lowered = (details.lens ?? "").lowercased()
        var name = "Camera"
        if lowered.contains("front") {
            name = "Front Camera"
        } else if let mm = nativeFocal {
            if mm < 20 { name = "Ultra Wide Camera" } else if mm < 40 { name = "Main Camera" } else { name = "Telephoto Camera" }
        } else if lowered.contains("back") {
            name = "Back Camera"
        }
        var line = name
        if let mm = nativeFocal { line += " — \(mm) mm" }
        if let f = details.aperture { line += (nativeFocal == nil ? " — " : " ") + "ƒ" + Self.number(f) }
        return line
    }

    /// "12 MP • 3024 × 4032 • 2.1 MB" (videos: "4K • 3840 × 2160 • 30 fps • 0:12 • 85 MB").
    private var sizeLine: String {
        var parts: [String] = []
        let w = asset.pixelWidth, h = asset.pixelHeight
        if asset.mediaType == .video {
            let long = max(w, h)
            if long >= 3840 { parts.append("4K") } else if long >= 1920 { parts.append("HD") } else if long >= 1280 { parts.append("720p") }
        } else if w > 0, h > 0 {
            let megapixels = Double(w * h) / 1_000_000
            parts.append(megapixels >= 1 ? "\(Int(megapixels.rounded())) MP" : String(format: "%.1f MP", megapixels))
        }
        if w > 0, h > 0 { parts.append("\(w) × \(h)") }
        if asset.mediaType == .video {
            if let fps = details?.fps, fps > 0 { parts.append("\(Int(fps.rounded())) fps") }
            let total = Int(asset.duration.rounded())
            parts.append(String(format: "%d:%02d", total / 60, total % 60))
        }
        if let bytes = details?.fileSize {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
        }
        return parts.joined(separator: " • ")
    }

    /// ISO · mm · ev · ƒ · shutter, with a dash when the file doesn't say.
    private var cells: [String] {
        let d = details
        var cells: [String] = []
        cells.append(d?.iso.map { "ISO \($0)" } ?? "-")
        cells.append(d?.focal35.map { "\($0) mm" } ?? "-")
        cells.append(d?.bias.map { abs($0) < 0.05 ? "0 ev" : String(format: "%+.1f ev", $0) } ?? "-")
        cells.append(d?.aperture.map { "ƒ" + Self.number($0) } ?? "-")
        if let shutter = d?.shutter, shutter > 0 {
            cells.append(shutter < 1 ? "1/\(Int((1 / shutter).rounded())) s" : String(format: "%.1f s", shutter))
        } else {
            cells.append("-")
        }
        return cells
    }

    private static func number(_ value: Double) -> String {
        let text = String(format: "%.2f", value)
        var trimmed = text
        while trimmed.hasSuffix("0") { trimmed.removeLast() }
        if trimmed.hasSuffix(".") { trimmed.removeLast() }
        // ƒ1.5, ƒ1.8, ƒ2.8 (one decimal like Apple, unless it's a whole number)
        if let dot = trimmed.firstIndex(of: "."), trimmed.distance(from: dot, to: trimmed.endIndex) > 2 {
            return String(format: "%.1f", value)
        }
        return trimmed
    }
}

/// "Adjust Date & Time" from the ⋯ menu or the info panel.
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

/// "Add a location…" / Adjust: search for a place, use where you are now, or remove it.
struct LocationPickerView: View {
    @Environment(PhotoLibrary.self) var library
    @Environment(\.dismiss) var dismiss
    let asset: PHAsset
    @StateObject var search = PlaceSearch()
    @StateObject var here = OneShotLocation()
    @State var query = ""
    @State var working = false
    @State var failed = false

    var body: some View {
        NavigationStack {
            List {
                if query.isEmpty {
                    Section {
                        Button { useCurrentLocation() } label: {
                            Label("Current Location", systemImage: "location.fill")
                        }
                        if asset.location != nil {
                            Button(role: .destructive) { save(nil) } label: {
                                Label("No Location", systemImage: "location.slash")
                            }
                        }
                    } footer: {
                        if failed {
                            Text("Couldn't find that place. Check that Location Services are on for BrokenLens.")
                        }
                    }
                }
                Section {
                    ForEach(search.results, id: \.self) { result in
                        Button { choose(result) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(result.title)
                                    .foregroundStyle(.primary)
                                if !result.subtitle.isEmpty {
                                    Text(result.subtitle)
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search for a place")
            .onChange(of: query) { _, text in search.update(text) }
            .disabled(working)
            .overlay {
                if working { ProgressView() }
            }
            .navigationTitle(asset.location == nil ? "Add Location" : "Adjust Location")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private func choose(_ result: MKLocalSearchCompletion) {
        working = true
        failed = false
        MKLocalSearch(request: MKLocalSearch.Request(completion: result)).start { response, _ in
            guard let item = response?.mapItems.first else {
                working = false
                failed = true
                return
            }
            let coordinate = item.placemark.coordinate
            save(CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
        }
    }

    private func useCurrentLocation() {
        working = true
        failed = false
        here.request { location in
            guard let location else {
                working = false
                failed = true
                return
            }
            save(location)
        }
    }

    private func save(_ location: CLLocation?) {
        working = true
        library.setLocation(location, for: asset) { ok in
            working = false
            if ok { dismiss() } else { failed = true }
        }
    }
}

/// Place suggestions while you type, from Apple Maps.
final class PlaceSearch: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published var results: [MKLocalSearchCompletion] = []
    private let completer = MKLocalSearchCompleter()

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
    }

    func update(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            results = []
        } else {
            completer.queryFragment = trimmed
        }
    }

    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        results = completer.results
    }

    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {}
}

/// Asks once for where you are right now (for "Current Location").
final class OneShotLocation: NSObject, ObservableObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var completion: ((CLLocation?) -> Void)?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
    }

    func request(_ done: @escaping (CLLocation?) -> Void) {
        completion = done
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            manager.requestLocation()
        default:
            finish(nil)
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard completion != nil else { return }
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            manager.requestLocation()
        case .notDetermined:
            break
        default:
            finish(nil)
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        finish(locations.last)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        finish(nil)
    }

    private func finish(_ location: CLLocation?) {
        let done = completion
        completion = nil
        DispatchQueue.main.async { done?(location) }
    }
}
