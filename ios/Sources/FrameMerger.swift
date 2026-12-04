import AVFoundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import Vision

/// Sharper Zoom: several photos of the same moment are lined up and averaged.
/// Noise drops (√n), so fine detail can be sharpened without the grain that the Ultra Wide's
/// 2× crop normally shows. Anything that moved between frames is taken from the first one only.
enum FrameMerger {
    private static let context = CIContext(options: [
        .cacheIntermediates: false,
        .workingFormat: CIFormat.RGBAh,
    ])

    /// Returns the merged photo (HEIF or JPEG, with the first frame's metadata), or nil if it can't be done.
    static func merge(_ frames: [Data], jpeg: Bool) -> Data? {
        guard frames.count >= 2,
              let source = CGImageSourceCreateWithData(frames[0] as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let reference = CIImage(data: frames[0]) else { return nil }
        let extent = reference.extent
        guard extent.width > 16, extent.height > 16 else { return nil }

        // Lining up is done on a half-size copy: much faster, and accurate enough.
        let half = CGAffineTransform(scaleX: 0.5, y: 0.5)
        let referenceSmall = reference.transformed(by: half)

        var merged = reference
        var count = 1
        for data in frames.dropFirst() {
            guard let frame = CIImage(data: data), frame.extent.size == extent.size else { continue }
            let request = VNTranslationalImageRegistrationRequest(targetedCIImage: frame.transformed(by: half))
            let handler = VNImageRequestHandler(ciImage: referenceSmall, options: [:])
            guard (try? handler.perform([request])) != nil,
                  let observation = request.results?.first as? VNImageTranslationAlignmentObservation else { continue }
            var shift = observation.alignmentTransform
            shift.tx *= 2
            shift.ty *= 2
            // The phone moved a lot between frames: that frame would only blur the result.
            guard abs(shift.tx) < extent.width * 0.04, abs(shift.ty) < extent.height * 0.04 else { continue }

            let aligned = frame.transformed(by: shift).clampedToExtent().cropped(to: extent)
            let layer = keepStill(aligned, reference: reference, extent: extent)
            count += 1
            // Running average: mean = mean + (frame − mean) / n
            merged = merged.applyingFilter("CIDissolveTransition", parameters: [
                kCIInputTargetImageKey: layer,
                kCIInputTimeKey: 1.0 / Double(count),
            ]).cropped(to: extent)
        }
        guard count >= 2 else { return nil }

        // Less noise, so the detail can be brought out a little.
        let sharpened = merged
            .applyingFilter("CIUnsharpMask", parameters: [kCIInputRadiusKey: 2.0, kCIInputIntensityKey: 0.35])
            .cropped(to: extent)

        let space = reference.colorSpace ?? CGColorSpace(name: CGColorSpace.displayP3)!
        guard let image = context.createCGImage(sharpened, from: extent, format: .RGBA8, colorSpace: space) else { return nil }

        let output = NSMutableData()
        let type = (jpeg ? UTType.jpeg : UTType.heic).identifier as CFString
        guard let destination = CGImageDestinationCreateWithData(output, type, 1, nil) else { return nil }
        var metadata = properties
        metadata[kCGImageDestinationLossyCompressionQuality] = 0.92
        CGImageDestinationAddImage(destination, image, metadata as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    /// Where the frame differs from the first one (something moved), use the first one instead,
    /// so moving things stay crisp instead of turning into see-through ghosts.
    private static func keepStill(_ frame: CIImage, reference: CIImage, extent: CGRect) -> CIImage {
        let difference = frame
            .applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: reference])
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 4.0])
            .cropped(to: extent)
        // 1 where the frames agree, falling to 0 as they differ.
        let k: CGFloat = 14
        let threshold: CGFloat = 0.05
        let row = CIVector(x: -k * 0.3, y: -k * 0.59, z: -k * 0.11, w: 0)
        let mask = difference
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": row,
                "inputGVector": row,
                "inputBVector": row,
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: 1 + k * threshold, y: 1 + k * threshold, z: 1 + k * threshold, w: 0),
            ])
            .applyingFilter("CIColorClamp")
        return frame.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: reference,
            kCIInputMaskImageKey: mask,
        ]).cropped(to: extent)
    }
}

/// Collects every photo of a bracket (Sharper Zoom), then hands them over together.
final class BracketCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    private let willCapture: () -> Void
    private let completion: ([Data]) -> Void
    private var frames: [Data] = []

    init(willCapture: @escaping () -> Void, completion: @escaping ([Data]) -> Void) {
        self.willCapture = willCapture
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        willCapture()
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if error == nil, let data = photo.fileDataRepresentation() {
            frames.append(data)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        completion(frames)
    }
}
