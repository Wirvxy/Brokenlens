import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import Observation
import Photos
import SwiftUI
import UIKit

/// The adjust button in the viewer: light and color sliders like Apple's Photos, saved as a real
/// Photos edit (you can still "Revert" it in the Photos app).
struct PhotoEditor: View {
    @Environment(PhotoLibrary.self) var library
    @Environment(\.dismiss) var dismiss
    let asset: PHAsset
    @State var session = EditSession()
    @State var selected: Adjustment = .exposure
    @State var showOriginal = false
    @State var saving = false
    @State var failed = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { dismiss() } label: {
                    Text("Cancel")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .frame(height: 40)
                        .glassBackground(Capsule(), interactive: true)
                }
                Spacer()
                if session.values != EditValues() {
                    Button { session.reset() } label: {
                        Text("Revert")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.white.opacity(0.85))
                            .padding(.horizontal, 12)
                            .frame(height: 34)
                            .contentShape(Rectangle())
                    }
                }
                Spacer()
                Button(action: save) {
                    Text("Done")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 18)
                        .frame(height: 40)
                        .background(Capsule().fill(Color.yellow))
                        .contentShape(Capsule())
                }
                .disabled(saving || session.preview == nil)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .padding(.top, 8)

            ZStack {
                if let image = showOriginal ? session.original : session.preview {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                } else {
                    ProgressView().tint(.white)
                }
                if saving {
                    ProgressView("Saving…")
                        .tint(.white)
                        .foregroundColor(.white)
                        .padding(18)
                        .glassBackground(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            // Touch and hold the picture to see the original.
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in if !showOriginal { showOriginal = true } }
                    .onEnded { _ in showOriginal = false }
            )
            .padding(.vertical, 10)

            controls
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .alert("Couldn't save the edit", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        }
        .onAppear {
            library.requestEditImage(for: asset) { image in
                if let image { session.load(image) }
            }
        }
    }

    private var controls: some View {
        VStack(spacing: 14) {
            HStack {
                Text(selected.title)
                    .font(.system(size: 13, weight: .semibold))
                    .kerning(1.4)
                    .foregroundColor(.white.opacity(0.85))
                Spacer()
                Text(valueText)
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundColor(.yellow)
            }
            .padding(.horizontal, 26)

            Slider(value: Binding(
                get: { session.values[keyPath: selected.keyPath] },
                set: { session.set(selected, $0) }
            ), in: selected.range)
            .tint(.yellow)
            .padding(.horizontal, 22)

            ScrollView(.horizontal) {
                HStack(spacing: 12) {
                    Button { session.toggleAuto() } label: {
                        adjustmentFace(symbol: "wand.and.stars", fraction: session.values.auto ? 1 : 0,
                                       highlighted: session.values.auto)
                    }
                    ForEach(Adjustment.allCases) { adjustment in
                        Button {
                            if selected == adjustment {
                                session.set(adjustment, 0) // tap again: back to zero
                            } else {
                                selected = adjustment
                            }
                        } label: {
                            adjustmentFace(symbol: adjustment.symbol,
                                           fraction: abs(session.values[keyPath: adjustment.keyPath]) / adjustment.range.upperBound,
                                           highlighted: selected == adjustment)
                        }
                    }
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 20)
            }
            .scrollIndicators(.hidden)
        }
        .padding(.bottom, 12)
        .sensoryFeedback(.selection, trigger: selected)
    }

    private func adjustmentFace(symbol: String, fraction: Double, highlighted: Bool) -> some View {
        ZStack {
            Circle()
                .stroke(Color.white.opacity(highlighted ? 0.5 : 0.2), lineWidth: 1.5)
            Circle()
                .trim(from: 0, to: min(1, max(0, fraction)))
                .stroke(Color.yellow, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .medium))
                .foregroundColor(highlighted ? .white : .white.opacity(0.65))
        }
        .frame(width: 50, height: 50)
        .contentShape(Circle())
    }

    private var valueText: String {
        let value = Int((session.values[keyPath: selected.keyPath] * 100).rounded())
        return value > 0 ? "+\(value)" : "\(value)"
    }

    private func save() {
        guard session.values != EditValues() else { return dismiss() }
        saving = true
        session.save(asset) { ok in
            saving = false
            if ok { dismiss() } else { failed = true }
        }
    }
}

// MARK: - Adjustments

struct EditValues: Codable, Equatable {
    var auto = false
    var exposure: Double = 0
    var highlights: Double = 0
    var shadows: Double = 0
    var contrast: Double = 0
    var brightness: Double = 0
    var saturation: Double = 0
    var warmth: Double = 0
    var tint: Double = 0
    var sharpness: Double = 0
    var vignette: Double = 0
}

enum Adjustment: String, CaseIterable, Identifiable {
    case exposure, highlights, shadows, contrast, brightness, saturation, warmth, tint, sharpness, vignette

    var id: String { rawValue }
    var title: String { rawValue.uppercased() }

    var symbol: String {
        switch self {
        case .exposure: return "plusminus.circle"
        case .highlights: return "circle.lefthalf.filled"
        case .shadows: return "circle.righthalf.filled"
        case .contrast: return "circle.lefthalf.striped.horizontal"
        case .brightness: return "sun.max"
        case .saturation: return "drop"
        case .warmth: return "thermometer.medium"
        case .tint: return "eyedropper"
        case .sharpness: return "triangle"
        case .vignette: return "circle.dashed"
        }
    }

    var range: ClosedRange<Double> {
        switch self {
        case .sharpness, .vignette: return 0...1
        default: return -1...1
        }
    }

    var keyPath: WritableKeyPath<EditValues, Double> {
        switch self {
        case .exposure: return \.exposure
        case .highlights: return \.highlights
        case .shadows: return \.shadows
        case .contrast: return \.contrast
        case .brightness: return \.brightness
        case .saturation: return \.saturation
        case .warmth: return \.warmth
        case .tint: return \.tint
        case .sharpness: return \.sharpness
        case .vignette: return \.vignette
        }
    }
}

enum PhotoFilters {
    /// Builds the edited picture with Core Image (runs on the GPU).
    static func render(_ input: CIImage, _ values: EditValues, auto: [CIFilter]) -> CIImage {
        var image = input
        if values.auto {
            for filter in auto {
                filter.setValue(image, forKey: kCIInputImageKey)
                if let output = filter.outputImage { image = output }
            }
        }
        if values.exposure != 0 {
            let filter = CIFilter.exposureAdjust()
            filter.inputImage = image
            filter.ev = Float(values.exposure * 2)
            image = filter.outputImage ?? image
        }
        if values.highlights != 0 || values.shadows != 0 {
            let filter = CIFilter.toneCurve()
            filter.inputImage = image
            filter.point0 = CGPoint(x: 0, y: 0)
            filter.point1 = CGPoint(x: 0.25, y: 0.25 + values.shadows * 0.12)
            filter.point2 = CGPoint(x: 0.5, y: 0.5 + (values.shadows + values.highlights) * 0.03)
            filter.point3 = CGPoint(x: 0.75, y: 0.75 + values.highlights * 0.12)
            filter.point4 = CGPoint(x: 1, y: 1)
            image = filter.outputImage ?? image
        }
        if values.contrast != 0 || values.brightness != 0 || values.saturation != 0 {
            let filter = CIFilter.colorControls()
            filter.inputImage = image
            filter.contrast = Float(1 + values.contrast * 0.4)
            filter.brightness = Float(values.brightness * 0.2)
            filter.saturation = Float(1 + values.saturation)
            image = filter.outputImage ?? image
        }
        if values.warmth != 0 || values.tint != 0 {
            let filter = CIFilter.temperatureAndTint()
            filter.inputImage = image
            filter.neutral = CIVector(x: 6500 + values.warmth * 2500, y: values.tint * 60)
            filter.targetNeutral = CIVector(x: 6500, y: 0)
            image = filter.outputImage ?? image
        }
        if values.sharpness > 0 {
            let filter = CIFilter.sharpenLuminance()
            filter.inputImage = image
            filter.sharpness = Float(values.sharpness)
            image = filter.outputImage ?? image
        }
        if values.vignette > 0 {
            let filter = CIFilter.vignette()
            filter.inputImage = image
            filter.intensity = Float(values.vignette * 1.2)
            filter.radius = 2
            image = filter.outputImage ?? image
        }
        return image.cropped(to: input.extent)
    }
}

/// Keeps the preview live while you drag (renders off the main thread, skipping stale frames).
@Observable
final class EditSession {
    private(set) var values = EditValues()
    private(set) var preview: UIImage?
    private(set) var original: UIImage?

    @ObservationIgnored private var base: CIImage?
    @ObservationIgnored private var autoFilters: [CIFilter] = []
    @ObservationIgnored private let context = CIContext(options: [.cacheIntermediates: false])
    @ObservationIgnored private let queue = DispatchQueue(label: "brokenlens.edit", qos: .userInteractive)
    @ObservationIgnored private var rendering = false
    @ObservationIgnored private var dirty = false

    func load(_ image: UIImage) {
        original = image
        preview = image
        guard let cg = image.cgImage else { return }
        let ci = CIImage(cgImage: cg).oriented(Self.orientation(image.imageOrientation))
        base = ci
        queue.async {
            let filters = ci.autoAdjustmentFilters(options: [.redEye: false])
            DispatchQueue.main.async {
                self.autoFilters = filters
                self.render()
            }
        }
    }

    func set(_ adjustment: Adjustment, _ value: Double) {
        let clamped = min(max(value, adjustment.range.lowerBound), adjustment.range.upperBound)
        values[keyPath: adjustment.keyPath] = (clamped * 100).rounded() / 100
        render()
    }

    func toggleAuto() {
        values.auto.toggle()
        render()
    }

    func reset() {
        values = EditValues()
        render()
    }

    private func render() {
        guard let base else { return }
        if rendering {
            dirty = true
            return
        }
        rendering = true
        let values = self.values
        let filters = autoFilters
        queue.async {
            let output = PhotoFilters.render(base, values, auto: filters)
            let cg = self.context.createCGImage(output, from: base.extent)
            DispatchQueue.main.async {
                if let cg { self.preview = UIImage(cgImage: cg) }
                self.rendering = false
                if self.dirty {
                    self.dirty = false
                    self.render()
                }
            }
        }
    }

    /// Applies the same adjustments to the full-size original and saves it as a Photos edit.
    func save(_ asset: PHAsset, completion: @escaping (Bool) -> Void) {
        let values = self.values
        let filters = autoFilters
        let finish: (Bool) -> Void = { ok in DispatchQueue.main.async { completion(ok) } }
        let options = PHContentEditingInputRequestOptions()
        options.isNetworkAccessAllowed = true
        options.canHandleAdjustmentData = { _ in false }
        asset.requestContentEditingInput(with: options) { input, _ in
            guard let input, let url = input.fullSizeImageURL else { return finish(false) }
            self.queue.async {
                guard let source = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else {
                    return finish(false)
                }
                let output = PhotoFilters.render(source, values, auto: filters)
                let editing = PHContentEditingOutput(contentEditingInput: input)
                let data = (try? JSONEncoder().encode(values)) ?? Data()
                editing.adjustmentData = PHAdjustmentData(formatIdentifier: "com.brokenlens.camera.adjust",
                                                          formatVersion: "1.0", data: data)
                let space = source.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
                let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
                do {
                    try self.context.writeJPEGRepresentation(of: output, to: editing.renderedContentURL,
                                                             colorSpace: space, options: [quality: 0.94])
                } catch {
                    return finish(false)
                }
                PHPhotoLibrary.shared().performChanges({
                    PHAssetChangeRequest(for: asset).contentEditingOutput = editing
                }) { ok, _ in finish(ok) }
            }
        }
    }

    private static func orientation(_ value: UIImage.Orientation) -> CGImagePropertyOrientation {
        switch value {
        case .up: return .up
        case .upMirrored: return .upMirrored
        case .down: return .down
        case .downMirrored: return .downMirrored
        case .left: return .left
        case .leftMirrored: return .leftMirrored
        case .right: return .right
        case .rightMirrored: return .rightMirrored
        @unknown default: return .up
        }
    }
}
