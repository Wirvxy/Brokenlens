import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import Observation
import Vision
import Photos
import SwiftUI
import UIKit

/// The adjust button in the viewer, like Apple's Photos editor: Adjust (light and color), Filters and
/// Crop (straighten, rotate, flip, aspect). Saved as a real Photos edit you can revert in Photos.
struct PhotoEditor: View {
    @Environment(PhotoLibrary.self) var library
    @Environment(\.dismiss) var dismiss
    let asset: PHAsset
    @State var session = EditSession()
    @State var tab: EditorTab = .adjust
    @State var selected: Adjustment = .exposure
    @State var cropAspect: CropAspect = .freeform
    @State var showOriginal = false
    @State var saving = false
    @State var failed = false
    @State var hint: String?

    enum EditorTab: String, CaseIterable {
        case adjust = "Adjust"
        case filters = "Filters"
        case crop = "Crop"

        var symbol: String {
            switch self {
            case .adjust: return "slider.horizontal.3"
            case .filters: return "camera.filters"
            case .crop: return "crop.rotate"
            }
        }
    }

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
                    Button {
                        session.reset()
                        cropAspect = .freeform
                    } label: {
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
                picture
                if let hint {
                    Text(hint)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassBackground(Capsule())
                        .transition(.opacity)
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
            .padding(.vertical, 10)

            Group {
                switch tab {
                case .adjust: adjustControls
                case .filters: filterControls
                case .crop: cropControls
                }
            }
            .frame(height: 150)

            tabBar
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
        .onChange(of: tab) { _, value in
            session.setCropping(value == .crop)
            if value == .filters { session.makeLookPreviews() }
        }
    }

    // MARK: Picture

    @ViewBuilder
    private var picture: some View {
        if tab == .crop, let image = session.preview {
            // The whole (straightened) picture with the crop box on top.
            ZStack {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                CropOverlay(rect: Binding(get: { session.values.crop ?? CropOverlay.full },
                                          set: { session.setCrop($0) }),
                            imageSize: session.geometrySize,
                            aspect: cropAspect.ratio(original: session.geometryAspect))
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 8)
        } else if let image = showOriginal ? session.original : session.preview {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                // Touch and hold the picture to see the original.
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in if !showOriginal { showOriginal = true } }
                        .onEnded { _ in showOriginal = false }
                )
        } else {
            ProgressView().tint(.white)
        }
    }

    // MARK: Adjust

    private var adjustControls: some View {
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

    // MARK: Filters

    private var filterControls: some View {
        VStack(spacing: 12) {
            Text(session.values.look.title.uppercased())
                .font(.system(size: 13, weight: .semibold))
                .kerning(1.4)
                .foregroundColor(.white.opacity(0.85))

            ScrollView(.horizontal) {
                HStack(spacing: 10) {
                    ForEach(PhotoLook.allCases) { look in
                        let chosen = session.values.look == look
                        Button { session.setLook(look) } label: {
                            VStack(spacing: 5) {
                                Group {
                                    if let thumb = session.lookPreviews[look] {
                                        Image(uiImage: thumb)
                                            .resizable()
                                            .scaledToFill()
                                    } else {
                                        Color(white: 0.15)
                                    }
                                }
                                .frame(width: 60, height: 60)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(chosen ? Color.yellow : Color.clear, lineWidth: 2)
                                )
                                Text(look.title)
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundColor(chosen ? .yellow : .white.opacity(0.7))
                                    .lineLimit(1)
                            }
                            .frame(width: 66)
                        }
                    }
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 20)
            }
            .scrollIndicators(.hidden)

            if session.values.look != .original {
                Slider(value: Binding(get: { session.values.lookAmount }, set: { session.setLookAmount($0) }), in: 0...1)
                    .tint(.yellow)
                    .padding(.horizontal, 40)
            }
        }
        .sensoryFeedback(.selection, trigger: session.values.look)
    }

    // MARK: Crop

    private var cropControls: some View {
        VStack(spacing: 12) {
            HStack {
                Text("STRAIGHTEN")
                    .font(.system(size: 13, weight: .semibold))
                    .kerning(1.4)
                    .foregroundColor(.white.opacity(0.85))
                Spacer()
                Text(String(format: "%.1f°", session.values.straighten))
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundColor(.yellow)
            }
            .padding(.horizontal, 26)

            Slider(value: Binding(get: { session.values.straighten }, set: { session.setStraighten($0) }), in: -45...45)
                .tint(.yellow)
                .padding(.horizontal, 22)

            HStack(spacing: 0) {
                toolButton("rotate.left", label: "Rotate") {
                    session.rotate()
                    applyAspect(cropAspect)
                }
                toolButton("arrow.left.and.right.righttriangle.left.righttriangle.right", label: "Flip") {
                    session.flip()
                }
                toolButton("level", label: "Auto") {
                    session.autoStraighten { found in
                        if !found { showHint("No horizon found") }
                    }
                }
                Menu {
                    ForEach(CropAspect.allCases) { aspect in
                        Button {
                            cropAspect = aspect
                            applyAspect(aspect)
                        } label: {
                            if aspect == cropAspect {
                                Label(aspect.rawValue, systemImage: "checkmark")
                            } else {
                                Text(aspect.rawValue)
                            }
                        }
                    }
                } label: {
                    toolFace("aspectratio", label: cropAspect == .freeform ? "Aspect" : cropAspect.rawValue,
                             lit: cropAspect != .freeform)
                }
                toolButton("arrow.counterclockwise", label: "Reset") {
                    session.resetGeometry()
                    cropAspect = .freeform
                }
                .disabled(!session.hasGeometry)
                .opacity(session.hasGeometry ? 1 : 0.4)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
        }
    }

    private func toolButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { toolFace(symbol, label: label, lit: false) }
    }

    private func toolFace(_ symbol: String, label: String, lit: Bool) -> some View {
        VStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .medium))
            Text(label)
                .font(.system(size: 10, weight: .medium))
        }
        .foregroundColor(lit ? .yellow : .white)
        .frame(maxWidth: .infinity, minHeight: 50)
        .contentShape(Rectangle())
    }

    /// Puts the biggest centered box of this shape on the picture (Freeform keeps today's box).
    private func applyAspect(_ aspect: CropAspect) {
        guard let ratio = aspect.ratio(original: session.geometryAspect) else { return }
        session.setCrop(CropOverlay.centered(ratio, imageSize: session.geometrySize))
    }

    private func showHint(_ text: String) {
        withAnimation(.easeOut(duration: 0.2)) { hint = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            withAnimation(.easeOut(duration: 0.3)) { hint = nil }
        }
    }

    // MARK: Tabs

    private var tabBar: some View {
        HStack(spacing: 0) {
            ForEach(EditorTab.allCases, id: \.self) { item in
                Button {
                    withAnimation(.snappy(duration: 0.2)) { tab = item }
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: item.symbol)
                            .font(.system(size: 18, weight: .medium))
                        Text(item.rawValue)
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundColor(tab == item ? .yellow : .white.opacity(0.7))
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .contentShape(Rectangle())
                }
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 20)
        .padding(.bottom, 6)
        .sensoryFeedback(.selection, trigger: tab)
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

// MARK: - Crop box

enum CropAspect: String, CaseIterable, Identifiable {
    case freeform = "Freeform"
    case original = "Original"
    case square = "Square"
    case fourThree = "4:3"
    case threeFour = "3:4"
    case sixteenNine = "16:9"
    case nineSixteen = "9:16"

    var id: String { rawValue }

    /// Width ÷ height, or nil for Freeform.
    func ratio(original: CGFloat) -> CGFloat? {
        switch self {
        case .freeform: return nil
        case .original: return original
        case .square: return 1
        case .fourThree: return 4.0 / 3.0
        case .threeFour: return 3.0 / 4.0
        case .sixteenNine: return 16.0 / 9.0
        case .nineSixteen: return 9.0 / 16.0
        }
    }
}

/// The crop box: drag a corner to resize it, drag inside to move it. Values are 0…1 of the picture
/// (top-left origin), so the same box fits the full-size original when saving.
struct CropOverlay: View {
    @Binding var rect: CGRect
    let imageSize: CGSize
    /// Locked width ÷ height in pixels (nil = Freeform).
    let aspect: CGFloat?
    @State var dragStart: CGRect?
    @State var dragCorner: Int?
    @State var dragMoves = false

    static let full = CGRect(x: 0, y: 0, width: 1, height: 1)

    var body: some View {
        GeometryReader { geo in
            let frame = Self.fitted(imageSize, in: geo.size)
            let box = CGRect(x: frame.minX + rect.minX * frame.width, y: frame.minY + rect.minY * frame.height,
                             width: rect.width * frame.width, height: rect.height * frame.height)
            let active = dragStart != nil
            ZStack {
                Path { path in
                    path.addRect(CGRect(origin: .zero, size: geo.size))
                    path.addRect(box)
                }
                .fill(Color.black.opacity(0.6), style: FillStyle(eoFill: true))

                Path { path in
                    for step in 1...2 {
                        let x = box.minX + box.width * CGFloat(step) / 3
                        path.move(to: CGPoint(x: x, y: box.minY))
                        path.addLine(to: CGPoint(x: x, y: box.maxY))
                        let y = box.minY + box.height * CGFloat(step) / 3
                        path.move(to: CGPoint(x: box.minX, y: y))
                        path.addLine(to: CGPoint(x: box.maxX, y: y))
                    }
                }
                .stroke(Color.white.opacity(active ? 0.55 : 0.25), lineWidth: 0.6)

                Path { $0.addRect(box) }
                    .stroke(Color.white, lineWidth: 1.2)

                Path { path in
                    let length: CGFloat = 20
                    for corner in 0..<4 {
                        let point = Self.corner(corner, of: box)
                        let sx: CGFloat = corner % 2 == 0 ? 1 : -1
                        let sy: CGFloat = corner < 2 ? 1 : -1
                        path.move(to: CGPoint(x: point.x + sx * length, y: point.y))
                        path.addLine(to: point)
                        path.addLine(to: CGPoint(x: point.x, y: point.y + sy * length))
                    }
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 3.5, lineCap: .square))
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in drag(value, frame: frame, box: box) }
                    .onEnded { _ in
                        dragStart = nil
                        dragCorner = nil
                        dragMoves = false
                    }
            )
        }
    }

    private func drag(_ value: DragGesture.Value, frame: CGRect, box: CGRect) {
        guard frame.width > 1, frame.height > 1 else { return }
        if dragStart == nil {
            dragStart = rect
            let p = value.startLocation
            let distances = (0..<4).map { Self.distance(Self.corner($0, of: box), p) }
            if let nearest = distances.indices.min(by: { distances[$0] < distances[$1] }), distances[nearest] < 40 {
                dragCorner = nearest
            } else {
                dragMoves = box.insetBy(dx: -8, dy: -8).contains(p)
            }
        }
        guard let start = dragStart else { return }
        let dx = value.translation.width / frame.width
        let dy = value.translation.height / frame.height
        if let corner = dragCorner {
            let normalized = aspect.map { $0 * imageSize.height / max(imageSize.width, 1) }
            rect = Self.resize(start, corner: corner, dx: dx, dy: dy, aspect: normalized)
        } else if dragMoves {
            var moved = start.offsetBy(dx: dx, dy: dy)
            moved.origin.x = min(max(moved.origin.x, 0), 1 - moved.width)
            moved.origin.y = min(max(moved.origin.y, 0), 1 - moved.height)
            rect = moved
        }
    }

    /// 0 top-left, 1 top-right, 2 bottom-left, 3 bottom-right.
    static func corner(_ index: Int, of box: CGRect) -> CGPoint {
        CGPoint(x: index % 2 == 0 ? box.minX : box.maxX, y: index < 2 ? box.minY : box.maxY)
    }

    static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        hypot(a.x - b.x, a.y - b.y)
    }

    /// Where a picture of this size is drawn when fitted into the space.
    static func fitted(_ image: CGSize, in space: CGSize) -> CGRect {
        guard image.width > 0, image.height > 0 else { return CGRect(origin: .zero, size: space) }
        let scale = min(space.width / image.width, space.height / image.height)
        let size = CGSize(width: image.width * scale, height: image.height * scale)
        return CGRect(x: (space.width - size.width) / 2, y: (space.height - size.height) / 2,
                      width: size.width, height: size.height)
    }

    /// Moves one corner; the opposite corner stays put. `aspect` is width ÷ height in 0…1 units.
    static func resize(_ start: CGRect, corner: Int, dx: CGFloat, dy: CGFloat, aspect: CGFloat?) -> CGRect {
        let minSize: CGFloat = 0.1
        var minX = start.minX, maxX = start.maxX, minY = start.minY, maxY = start.maxY
        let left = corner % 2 == 0
        let top = corner < 2
        if left { minX = min(max(0, start.minX + dx), maxX - minSize) } else { maxX = max(min(1, start.maxX + dx), minX + minSize) }
        if top { minY = min(max(0, start.minY + dy), maxY - minSize) } else { maxY = max(min(1, start.maxY + dy), minY + minSize) }
        if let aspect, aspect > 0 {
            var width = maxX - minX
            var height = width / aspect
            let room = top ? maxY : 1 - minY
            if height > room {
                height = room
                width = height * aspect
            }
            if left { minX = maxX - width } else { maxX = minX + width }
            if top { minY = maxY - height } else { maxY = minY + height }
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// The biggest centered box with this width ÷ height on a picture of this size.
    static func centered(_ ratio: CGFloat, imageSize: CGSize) -> CGRect {
        let imageAspect = imageSize.width / max(imageSize.height, 1)
        if imageAspect > ratio {
            let width = ratio / imageAspect
            return CGRect(x: (1 - width) / 2, y: 0, width: width, height: 1)
        }
        let height = imageAspect / ratio
        return CGRect(x: 0, y: (1 - height) / 2, width: 1, height: height)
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
    /// Filters tab.
    var look: PhotoLook = .original
    var lookAmount: Double = 1
    /// Crop tab: quarter turns to the left, mirror, straighten (degrees, + = clockwise) and the
    /// crop box (0…1 of the straightened picture, top-left origin; nil = whole picture).
    var rotation = 0
    var flipped = false
    var straighten: Double = 0
    var crop: CGRect?
}

/// Apple's Photos filters, made with Core Image.
enum PhotoLook: String, CaseIterable, Identifiable, Codable {
    case original, vivid, vividWarm, vividCool, dramatic, dramaticWarm, dramaticCool, mono, silvertone, noir

    var id: String { rawValue }

    var title: String {
        switch self {
        case .original: return "Original"
        case .vivid: return "Vivid"
        case .vividWarm: return "Vivid Warm"
        case .vividCool: return "Vivid Cool"
        case .dramatic: return "Dramatic"
        case .dramaticWarm: return "Dramatic Warm"
        case .dramaticCool: return "Dramatic Cool"
        case .mono: return "Mono"
        case .silvertone: return "Silvertone"
        case .noir: return "Noir"
        }
    }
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
    /// Builds the edited picture with Core Image (runs on the GPU): colors, then the filter,
    /// then rotate / straighten / crop, then sharpness and vignette (so the vignette fits the crop).
    static func render(_ input: CIImage, _ values: EditValues, auto: [CIFilter], applyCrop: Bool = true) -> CIImage {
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
        if values.look != .original, values.lookAmount > 0 {
            let styled = look(values.look, image).cropped(to: input.extent)
            image = values.lookAmount >= 0.999 ? styled : image.applyingFilter("CIDissolveTransition", parameters: [
                kCIInputTargetImageKey: styled,
                kCIInputTimeKey: values.lookAmount,
            ])
        }
        image = geometry(image.cropped(to: input.extent), values, applyCrop: applyCrop)
        let frame = image.extent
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
        return image.cropped(to: frame)
    }

    /// Rotate (quarter turns), flip, straighten (zooms in so there are no empty corners, like Photos)
    /// and crop. The result starts at (0, 0).
    static func geometry(_ input: CIImage, _ values: EditValues, applyCrop: Bool) -> CIImage {
        var image = input
        let turns: [CGImagePropertyOrientation] = [.up, .left, .down, .right]
        let turn = ((values.rotation % 4) + 4) % 4
        if turn != 0 { image = image.oriented(turns[turn]) }
        if values.flipped { image = image.oriented(.upMirrored) }
        image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        if abs(values.straighten) > 0.01 {
            let extent = image.extent
            image = image.applyingFilter("CIStraightenFilter", parameters: [
                kCIInputAngleKey: -values.straighten * .pi / 180,
            ]).cropped(to: extent)
        }
        if applyCrop, let crop = values.crop {
            let extent = image.extent
            let box = CGRect(x: extent.minX + crop.minX * extent.width,
                             y: extent.minY + (1 - crop.maxY) * extent.height,
                             width: crop.width * extent.width,
                             height: crop.height * extent.height).integral.intersection(extent)
            if box.width >= 2, box.height >= 2 {
                image = image.cropped(to: box).transformed(by: CGAffineTransform(translationX: -box.minX, y: -box.minY))
            }
        }
        return image
    }

    /// One of Apple's filter looks.
    static func look(_ look: PhotoLook, _ image: CIImage) -> CIImage {
        switch look {
        case .original:
            return image
        case .vivid, .vividWarm, .vividCool:
            let vivid = image
                .applyingFilter("CIVibrance", parameters: ["inputAmount": 0.6])
                .applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1.08, kCIInputSaturationKey: 1.08])
            return warm(vivid, look == .vividWarm ? 1 : look == .vividCool ? -1 : 0)
        case .dramatic, .dramaticWarm, .dramaticCool:
            let dramatic = image
                .applyingFilter("CIHighlightShadowAdjust", parameters: ["inputHighlightAmount": 0.7, "inputShadowAmount": 0.35])
                .applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1.2, kCIInputSaturationKey: 0.8])
            return warm(dramatic, look == .dramaticWarm ? 1 : look == .dramaticCool ? -1 : 0)
        case .mono:
            return image.applyingFilter("CIPhotoEffectMono")
        case .silvertone:
            return image.applyingFilter("CIPhotoEffectTonal")
                .applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1.12, kCIInputBrightnessKey: 0.02])
        case .noir:
            return image.applyingFilter("CIPhotoEffectNoir")
        }
    }

    private static func warm(_ image: CIImage, _ direction: Double) -> CIImage {
        guard direction != 0 else { return image }
        return image.applyingFilter("CITemperatureAndTint", parameters: [
            "inputNeutral": CIVector(x: 6500 + direction * 1300, y: 0),
            "inputTargetNeutral": CIVector(x: 6500, y: 0),
        ])
    }
}

/// Keeps the preview live while you drag (renders off the main thread, skipping stale frames).
@Observable
final class EditSession {
    private(set) var values = EditValues()
    private(set) var preview: UIImage?
    private(set) var original: UIImage?
    /// Small previews of each filter look (Filters tab).
    private(set) var lookPreviews: [PhotoLook: UIImage] = [:]
    /// Crop tab open: the preview shows the whole picture so the box can be moved.
    private(set) var cropping = false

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

    // MARK: Filters

    func setLook(_ look: PhotoLook) {
        if values.look != look { values.lookAmount = 1 }
        values.look = look
        render()
    }

    func setLookAmount(_ amount: Double) {
        values.lookAmount = (min(max(amount, 0), 1) * 100).rounded() / 100
        render()
    }

    func makeLookPreviews() {
        guard let base else { return }
        var values = self.values
        values.look = .original
        let filters = autoFilters
        queue.async {
            let scale = 160 / max(base.extent.width, base.extent.height, 1)
            let small = base.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let shown = PhotoFilters.render(small, values, auto: filters)
            var result: [PhotoLook: UIImage] = [:]
            for look in PhotoLook.allCases {
                let styled = PhotoFilters.look(look, shown).cropped(to: shown.extent)
                if let cg = self.context.createCGImage(styled, from: shown.extent) {
                    result[look] = UIImage(cgImage: cg)
                }
            }
            DispatchQueue.main.async { self.lookPreviews = result }
        }
    }

    // MARK: Crop

    /// Size of the rotated picture (before cropping), in pixels.
    var geometrySize: CGSize {
        guard let base else { return CGSize(width: 1, height: 1) }
        let size = base.extent.size
        return values.rotation % 2 == 0 ? size : CGSize(width: size.height, height: size.width)
    }

    var geometryAspect: CGFloat {
        geometrySize.width / max(geometrySize.height, 1)
    }

    var hasGeometry: Bool {
        values.rotation % 4 != 0 || values.flipped || abs(values.straighten) > 0.01 || values.crop != nil
    }

    func setCropping(_ on: Bool) {
        guard cropping != on else { return }
        cropping = on
        render()
    }

    func setCrop(_ rect: CGRect) {
        let full = rect.minX < 0.001 && rect.minY < 0.001 && rect.maxX > 0.999 && rect.maxY > 0.999
        values.crop = full ? nil : rect
        if !cropping { render() }
    }

    /// 90° to the left, like Photos' rotate button (the crop box starts over).
    func rotate() {
        values.rotation = (values.rotation + 1) % 4
        values.crop = nil
        render()
    }

    func flip() {
        values.flipped.toggle()
        if let crop = values.crop {
            values.crop = CGRect(x: 1 - crop.maxX, y: crop.minY, width: crop.width, height: crop.height)
        }
        render()
    }

    func setStraighten(_ degrees: Double) {
        values.straighten = (min(max(degrees, -45), 45) * 10).rounded() / 10
        render()
    }

    func resetGeometry() {
        values.rotation = 0
        values.flipped = false
        values.straighten = 0
        values.crop = nil
        render()
    }

    /// Finds the horizon (Vision) and levels it.
    func autoStraighten(_ done: @escaping (Bool) -> Void) {
        guard let base else { return done(false) }
        var level = values
        level.straighten = 0
        level.crop = nil
        let picture = PhotoFilters.geometry(base, level, applyCrop: false)
        queue.async {
            let request = VNDetectHorizonRequest()
            let handler = VNImageRequestHandler(ciImage: picture, options: [:])
            try? handler.perform([request])
            let angle = request.results?.first.map { Double($0.angle) }
            DispatchQueue.main.async {
                guard let angle, abs(angle) > 0.001, abs(angle) < .pi / 4 else { return done(false) }
                self.setStraighten(angle * 180 / .pi)
                done(true)
            }
        }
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
        let applyCrop = !cropping
        queue.async {
            let output = PhotoFilters.render(base, values, auto: filters, applyCrop: applyCrop)
            let cg = self.context.createCGImage(output, from: output.extent)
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
