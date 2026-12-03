import AVFoundation
import CoreImage
import ImageIO
import UIKit
import UniformTypeIdentifiers
import Vision

/// Builds a panorama while the phone pans. Each new frame is matched to the previous one
/// (Vision image registration), and the thin slice that came into view at the center of the
/// frame is added to a growing canvas — so only the sharp middle of the lens is used.
/// Frames must arrive upright (portrait), in BGRA.
final class PanoStitcher: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    /// Small live picture of the panorama so far. Called on a background queue.
    var onPreview: ((UIImage) -> Void)?
    /// The panorama reached its maximum width. Called on a background queue.
    var onFull: (() -> Void)?

    private let lock = NSLock()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let maxWidth = 7200
    private let margin = 240
    private let previewScale: CGFloat = 0.08
    private let matchScale: CGFloat = 0.25

    private var stopped = false
    private var counter = 0
    private var reference: CVPixelBuffer?
    private var position = CGPoint.zero      // where the current frame sits in the scene
    private var frameWidth: CGFloat = 0
    private var frameHeight: CGFloat = 0
    private var firstImage: CGImage?
    private var direction: CGFloat = 0       // +1 panning right, -1 panning left
    private var originX: CGFloat = 0         // canvas x of scene x = 0
    private var drawnCenter: CGFloat = 0     // scene x up to which the panorama is filled
    private var canvas: CGContext?
    private var preview: CGContext?
    private var minX = CGFloat.greatestFiniteMagnitude
    private var maxX: CGFloat = 0
    private var lowY: CGFloat = 0
    private var highY = CGFloat.greatestFiniteMagnitude
    private var slices = 0

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        counter += 1
        guard counter % 2 == 0, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let frame = CIImage(cvPixelBuffer: buffer)
        guard let small = makeSmall(frame) else { return }

        guard let reference else {
            frameWidth = frame.extent.width
            frameHeight = frame.extent.height
            firstImage = context.createCGImage(frame, from: frame.extent)
            self.reference = small
            return
        }

        // How far did the picture move since the last frame?
        let request = VNTranslationalImageRegistrationRequest(targetedCVPixelBuffer: reference, options: [:])
        let handler = VNImageRequestHandler(cvPixelBuffer: small, options: [:])
        guard (try? handler.perform([request])) != nil,
              let match = request.results?.first as? VNImageTranslationAlignmentObservation else { return }
        let shift = match.alignmentTransform
        position.x -= shift.tx / matchScale
        position.y -= shift.ty / matchScale
        position.y = min(max(position.y, -CGFloat(margin)), CGFloat(margin))
        self.reference = small

        if direction == 0 {
            guard abs(position.x) > 24 else { return }
            direction = position.x > 0 ? 1 : -1
            guard startCanvas() else {
                stopped = true
                return
            }
        }
        addSlice(from: frame)
    }

    private func makeSmall(_ frame: CIImage) -> CVPixelBuffer? {
        let width = Int(frame.extent.width * matchScale)
        let height = Int(frame.extent.height * matchScale)
        guard width > 16, height > 16 else { return nil }
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes, &buffer)
        guard let buffer else { return nil }
        context.render(frame.transformed(by: CGAffineTransform(scaleX: matchScale, y: matchScale)), to: buffer)
        return buffer
    }

    private func makeContext(width: Int, height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    }

    private func startCanvas() -> Bool {
        let height = Int(frameHeight) + 2 * margin
        guard let full = makeContext(width: maxWidth, height: height),
              let small = makeContext(width: Int(CGFloat(maxWidth) * previewScale), height: Int(CGFloat(height) * previewScale))
        else { return false }
        full.interpolationQuality = .high
        small.interpolationQuality = .low
        small.scaleBy(x: previewScale, y: previewScale)
        canvas = full
        preview = small
        originX = direction > 0 ? 0 : CGFloat(maxWidth) - frameWidth

        // The outer half of the first frame starts the panorama.
        if let first = firstImage {
            let half = (frameWidth / 2).rounded()
            let sliceX: CGFloat = direction > 0 ? 0 : frameWidth - half
            if let slice = first.cropping(to: CGRect(x: sliceX, y: 0, width: half, height: frameHeight)) {
                draw(slice, sceneX: sliceX, sceneY: 0)
            }
        }
        firstImage = nil
        drawnCenter = frameWidth / 2
        return true
    }

    private func addSlice(from frame: CIImage) {
        let center = position.x + frameWidth / 2
        let maxSlice = frameWidth / 2
        if direction > 0 {
            guard center > drawnCenter + 1 else { return }
            let width = min(center - drawnCenter, maxSlice).rounded()
            guard width >= 1,
                  let slice = context.createCGImage(frame, from: CGRect(x: frameWidth / 2 - width, y: 0, width: width, height: frameHeight))
            else { return }
            draw(slice, sceneX: center - width, sceneY: position.y)
            drawnCenter = center
            if originX + center + frameWidth / 2 >= CGFloat(maxWidth) { reachedEnd() }
        } else {
            guard center < drawnCenter - 1 else { return }
            let width = min(drawnCenter - center, maxSlice).rounded()
            guard width >= 1,
                  let slice = context.createCGImage(frame, from: CGRect(x: frameWidth / 2, y: 0, width: width, height: frameHeight))
            else { return }
            draw(slice, sceneX: center, sceneY: position.y)
            drawnCenter = center
            if originX + center - frameWidth / 2 <= 0 { reachedEnd() }
        }
    }

    private func draw(_ slice: CGImage, sceneX: CGFloat, sceneY: CGFloat) {
        let rect = CGRect(x: originX + sceneX, y: CGFloat(margin) + sceneY,
                          width: CGFloat(slice.width), height: CGFloat(slice.height))
        canvas?.draw(slice, in: rect)
        preview?.draw(slice, in: rect)
        minX = min(minX, rect.minX)
        maxX = max(maxX, rect.maxX)
        lowY = max(lowY, rect.minY)
        highY = min(highY, rect.maxY)
        slices += 1
        if slices % 5 == 0, let image = preview?.makeImage() {
            onPreview?(UIImage(cgImage: image))
        }
    }

    private func reachedEnd() {
        stopped = true
        onFull?()
    }

    /// Stops and builds the final picture (HEIC data), or nil if the phone didn't move enough.
    func finish(completion: @escaping (Data?) -> Void) {
        lock.lock()
        stopped = true
        let canvas = self.canvas
        let bounds = CGRect(x: minX, y: lowY, width: maxX - minX, height: highY - lowY)
        let enough = slices > 3 && bounds.width > frameWidth * 0.8 && bounds.height > 100
        lock.unlock()

        DispatchQueue.global(qos: .userInitiated).async {
            guard enough, let canvas, let image = canvas.makeImage() else {
                completion(nil)
                return
            }
            // CGImage cropping counts y from the top.
            let crop = CGRect(x: bounds.minX, y: CGFloat(image.height) - bounds.maxY,
                              width: bounds.width, height: bounds.height).integral
            guard let cropped = image.cropping(to: crop) else {
                completion(nil)
                return
            }
            completion(Self.encode(cropped))
        }
    }

    static func encode(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.heic.identifier as CFString, 1, nil)
        else { return nil }
        let options = [kCGImageDestinationLossyCompressionQuality as String: 0.9] as CFDictionary
        CGImageDestinationAddImage(destination, image, options)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
