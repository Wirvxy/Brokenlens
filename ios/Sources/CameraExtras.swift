import AVFoundation
import CoreLocation
import CoreMotion
import SwiftUI
import UIKit

// MARK: - Location

/// Where you are, so photos and videos get a place like Apple's Camera gives them.
/// Runs only while the camera is open and Save Location is on.
final class LocationTagger: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private let lock = NSLock()
    private var last: CLLocation?
    private var wanted = false

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        manager.distanceFilter = 5
    }

    /// The latest position, if it's recent enough to describe where the photo was taken.
    var latest: CLLocation? {
        lock.lock()
        defer { lock.unlock() }
        guard let last, -last.timestamp.timeIntervalSinceNow < 120 else { return nil }
        return last
    }

    /// Main thread.
    func start() {
        wanted = true
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            manager.startUpdatingLocation()
        default:
            break
        }
    }

    /// Main thread. `forget` drops the last position too (when Save Location is switched off).
    func stop(forget: Bool = false) {
        wanted = false
        manager.stopUpdatingLocation()
        if forget {
            lock.lock()
            last = nil
            lock.unlock()
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        if wanted, status == .authorizedWhenInUse || status == .authorizedAlways {
            manager.startUpdatingLocation()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last, location.horizontalAccuracy >= 0 else { return }
        lock.lock()
        last = location
        lock.unlock()
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}

// MARK: - QR codes

/// A QR code the camera sees, and what tapping its button does.
struct DetectedCode: Equatable {
    let text: String
    /// Opened when you tap (nil = the text is copied instead).
    let url: URL?
    /// What gets copied when there's nothing to open.
    let copyText: String
    let label: String
    let icon: String

    init(_ raw: String) {
        text = raw
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.uppercased().hasPrefix("WIFI:") {
            // Wi-Fi codes can't be joined by an app without Apple's permission: copy the password.
            let fields = Self.wifiFields(trimmed)
            url = nil
            copyText = fields["P"] ?? trimmed
            label = fields["S"].map { "Wi-Fi “\($0)” · Copy Password" } ?? "Wi-Fi · Copy Password"
            icon = "wifi"
            return
        }

        var link: URL?
        if let candidate = URL(string: trimmed), let scheme = candidate.scheme, !scheme.isEmpty,
           !trimmed.contains(" ") {
            link = candidate
        } else if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue),
                  let match = detector.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
                  match.range.length == (trimmed as NSString).length {
            link = match.url
        }

        copyText = trimmed
        url = link
        guard let link else {
            label = Self.short(trimmed)
            icon = "doc.on.doc"
            return
        }
        switch link.scheme?.lowercased() ?? "" {
        case "http", "https":
            var host = link.host ?? Self.short(trimmed)
            if host.hasPrefix("www.") { host.removeFirst(4) }
            label = host
            icon = "safari"
        case "mailto":
            label = Self.short(link.absoluteString.replacingOccurrences(of: "mailto:", with: ""))
            icon = "envelope"
        case "tel":
            label = Self.short(link.absoluteString.replacingOccurrences(of: "tel:", with: ""))
            icon = "phone"
        case "sms", "smsto":
            label = "Message"
            icon = "message"
        default:
            label = "Open Link"
            icon = "arrow.up.forward.app"
        }
    }

    private static func short(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        return line.count > 34 ? String(line.prefix(32)) + "…" : line
    }

    /// "WIFI:T:WPA;S:name;P:password;;" → ["T": "WPA", "S": "name", "P": "password"]
    private static func wifiFields(_ text: String) -> [String: String] {
        var fields: [String: String] = [:]
        var body = Substring(text.dropFirst(5))
        while !body.isEmpty {
            var field = ""
            var escaped = false
            while let char = body.first {
                body.removeFirst()
                if escaped {
                    field.append(char)
                    escaped = false
                } else if char == "\\" {
                    escaped = true
                } else if char == ";" {
                    break
                } else {
                    field.append(char)
                }
            }
            if let colon = field.firstIndex(of: ":") {
                fields[String(field[..<colon])] = String(field[field.index(after: colon)...])
            }
        }
        return fields
    }
}

/// Gets QR codes from the camera (a few times a second at most).
final class CodeScanner: NSObject, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    private var lastText: String?
    private var lastSent: CFTimeInterval = 0

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard let text = metadataObjects.lazy
            .compactMap({ ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue })
            .first(where: { !$0.isEmpty }) else { return }
        let now = CACurrentMediaTime()
        guard text != lastText || now - lastSent > 0.3 else { return }
        lastText = text
        lastSent = now
        onCode?(text)
    }
}

/// The yellow button that appears over the camera when it sees a QR code.
struct CodeButton: View {
    let code: DetectedCode
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: code.icon)
                    .font(.system(size: 14, weight: .semibold))
                Text(code.label)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(.black)
            .padding(.horizontal, 16)
            .frame(height: 38)
            .background(Capsule().fill(Color.yellow))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 300)
    }
}

// MARK: - Level

/// Reads how the phone is tilted, for the level line.
@Observable
final class LevelMonitor {
    /// How far the phone is turned from upright, in radians (clockwise is positive).
    private(set) var roll: Double = 0
    /// The nearest straight way of holding it: 0, ±π/2 or π.
    private(set) var base: Double = 0
    /// Shown only when the phone is close to straight and not lying flat.
    private(set) var visible = false
    private(set) var level = false

    private let motion = CMMotionManager()
    private let haptic = UIImpactFeedbackGenerator(style: .light)
    @ObservationIgnored private var filtered: Double = 0
    @ObservationIgnored private var primed = false

    func start() {
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 30
        motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let self, let gravity = data?.gravity else { return }
            self.update(gravity)
        }
    }

    func stop() {
        motion.stopDeviceMotionUpdates()
        primed = false
        if visible { visible = false }
        if level { level = false }
    }

    private func update(_ g: CMAcceleration) {
        let raw = atan2(g.x, -g.y)
        // Calm the jitter (but never across the ±180° jump).
        if primed, abs(raw - filtered) < 0.5 {
            filtered += (raw - filtered) * 0.35
        } else {
            filtered = raw
            primed = true
        }
        let quarter = Double.pi / 2
        let nearest = (filtered / quarter).rounded() * quarter
        let delta = filtered - nearest
        let show = abs(g.z) < 0.8 && abs(delta) < 0.17
        let straight = level ? abs(delta) < 0.026 : abs(delta) < 0.0175

        if show || visible {
            roll = filtered
            if base != nearest { base = nearest }
        }
        if show != visible { visible = show }
        if straight != level {
            level = straight
            if straight, show { haptic.impactOccurred(intensity: 0.7) }
        }
    }
}

/// Apple-style level: the middle line tilts with the phone and turns yellow when it's straight.
struct LevelOverlay: View {
    @State var monitor = LevelMonitor()

    var body: some View {
        let delta = monitor.roll - monitor.base
        ZStack {
            segment(width: 30).offset(x: -60)
            segment(width: 30).offset(x: 60)
            segment(width: monitor.level ? 92 : 80)
                .rotationEffect(.radians(monitor.level ? 0 : -delta))
        }
        .foregroundStyle(monitor.level ? Color.yellow : Color.white)
        .shadow(color: .black.opacity(0.4), radius: 1)
        .rotationEffect(.radians(-monitor.base))
        .opacity(monitor.visible ? 1 : 0)
        .animation(.easeOut(duration: 0.15), value: monitor.level)
        .animation(.easeInOut(duration: 0.25), value: monitor.visible)
        .allowsHitTesting(false)
        .onAppear { monitor.start() }
        .onDisappear { monitor.stop() }
    }

    private func segment(width: CGFloat) -> some View {
        Capsule().frame(width: width, height: 1.5)
    }
}
