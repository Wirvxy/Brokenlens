import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import Vision

/// Apple's Portrait and Cinematic modes get depth from the main lens, which this phone can't
/// use. These versions find people with Vision instead and blur everything behind them.
enum PortraitEffect {
    static let context = CIContext(options: [.cacheIntermediates: false])

    /// Blurs the background behind the people in a photo (keeps its format and metadata).
    /// Returns nil when no person is found.
    static func apply(to data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        var properties = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]) ?? [:]
        let raw = (properties[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value ?? 1
        let orientation = CGImagePropertyOrientation(rawValue: raw) ?? .up
        var upright = CIImage(cgImage: cgImage).oriented(orientation)
        upright = upright.transformed(by: CGAffineTransform(translationX: -upright.extent.minX, y: -upright.extent.minY))

        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .accurate
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let handler = VNImageRequestHandler(ciImage: upright, options: [:])
        guard (try? handler.perform([request])) != nil,
              let mask = request.results?.first?.pixelBuffer,
              coverage(of: mask) > 0.03 else { return nil }

        let blur = Double(max(upright.extent.width, upright.extent.height)) * 0.006
        let output = blend(upright, mask: mask, blur: blur)
        guard let rendered = context.createCGImage(output, from: upright.extent) else { return nil }

        // The new picture is already upright.
        properties[kCGImagePropertyOrientation as String] = 1
        if var tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            properties[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        properties[kCGImageDestinationLossyCompressionQuality as String] = 0.9
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out as CFMutableData, type, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, rendered, properties as CFDictionary)
        return CGImageDestinationFinalize(destination) ? out as Data : nil
    }

    /// Sharp people over a blurred copy of the picture.
    static func blend(_ image: CIImage, mask: CVPixelBuffer, blur: Double) -> CIImage {
        var maskImage = CIImage(cvPixelBuffer: mask)
        let scaleX = image.extent.width / maskImage.extent.width
        let scaleY = image.extent.height / maskImage.extent.height
        maskImage = maskImage
            .transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
            .transformed(by: CGAffineTransform(translationX: image.extent.minX, y: image.extent.minY))
        let background = image.clampedToExtent().applyingGaussianBlur(sigma: blur).cropped(to: image.extent)
        let filter = CIFilter.blendWithMask()
        filter.inputImage = image
        filter.backgroundImage = background
        filter.maskImage = maskImage
        return filter.outputImage?.cropped(to: image.extent) ?? image
    }

    /// Share (0…1) of the mask that is a person, from a sparse sample.
    static func coverage(of mask: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(mask) else { return 0 }
        let width = CVPixelBufferGetWidth(mask)
        let height = CVPixelBufferGetHeight(mask)
        let rowBytes = CVPixelBufferGetBytesPerRow(mask)
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        var hits = 0, total = 0
        for y in stride(from: 0, to: height, by: 4) {
            for x in stride(from: 0, to: width, by: 4) {
                if pixels[y * rowBytes + x] > 127 { hits += 1 }
                total += 1
            }
        }
        return total > 0 ? Double(hits) / Double(total) : 0
    }
}

enum CinematicEffect {
    private final class Flag { var done = false }

    /// Re-renders a recorded video with the background blurred behind people.
    /// `progress` (0…1) and `completion` are called on background queues.
    static func process(_ input: URL, progress: @escaping (Double) -> Void, completion: @escaping (URL?) -> Void) {
        Task.detached(priority: .userInitiated) {
            let result = try? await Self.render(input, progress: progress)
            completion(result ?? nil)
        }
    }

    private static func render(_ input: URL, progress: @escaping (Double) -> Void) async throws -> URL? {
        let asset = AVURLAsset(url: input)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else { return nil }
        let audioTrack = try await asset.loadTracks(withMediaType: .audio).first
        let (size, transform) = try await videoTrack.load(.naturalSize, .preferredTransform)
        let duration = try await asset.load(.duration).seconds
        let orientation = Self.orientation(for: transform)
        let turned = orientation == .left || orientation == .right
        let width = Int(turned ? size.height : size.width)
        let height = Int(turned ? size.width : size.height)

        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mov")
        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)

        let videoOut = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        videoOut.alwaysCopiesSampleData = false
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        videoIn.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        guard reader.canAdd(videoOut), writer.canAdd(videoIn) else { return nil }
        reader.add(videoOut)
        writer.add(videoIn)

        var audioOut: AVAssetReaderTrackOutput?
        var audioIn: AVAssetWriterInput?
        if let audioTrack {
            let hint = try await audioTrack.load(.formatDescriptions).first
            let trackOut = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
            let trackIn = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: hint)
            trackIn.expectsMediaDataInRealTime = false
            if reader.canAdd(trackOut), writer.canAdd(trackIn) {
                reader.add(trackOut)
                writer.add(trackIn)
                audioOut = trackOut
                audioIn = trackIn
            }
        }

        guard reader.startReading(), writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)

        let group = DispatchGroup()
        let segmentation = VNGeneratePersonSegmentationRequest()
        segmentation.qualityLevel = .balanced
        segmentation.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let sequence = VNSequenceRequestHandler()
        let context = PortraitEffect.context
        let videoFlag = Flag()

        group.enter()
        videoIn.requestMediaDataWhenReady(on: DispatchQueue(label: "brokenlens.cinematic.video")) {
            while videoIn.isReadyForMoreMediaData && !videoFlag.done {
                guard let sample = videoOut.copyNextSampleBuffer() else {
                    videoFlag.done = true
                    videoIn.markAsFinished()
                    group.leave()
                    break
                }
                guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
                let time = CMSampleBufferGetPresentationTimeStamp(sample)
                var frame = CIImage(cvPixelBuffer: pixels).oriented(orientation)
                frame = frame.transformed(by: CGAffineTransform(translationX: -frame.extent.minX, y: -frame.extent.minY))
                var result = frame
                if (try? sequence.perform([segmentation], on: frame)) != nil,
                   let mask = segmentation.results?.first?.pixelBuffer {
                    result = PortraitEffect.blend(frame, mask: mask, blur: 14)
                }
                var outBuffer: CVPixelBuffer?
                if let pool = adaptor.pixelBufferPool {
                    CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &outBuffer)
                }
                guard let outBuffer else { continue }
                context.render(result, to: outBuffer)
                adaptor.append(outBuffer, withPresentationTime: time)
                if duration > 0 { progress(min(1, time.seconds / duration)) }
            }
        }

        if let audioIn, let audioOut {
            let audioFlag = Flag()
            group.enter()
            audioIn.requestMediaDataWhenReady(on: DispatchQueue(label: "brokenlens.cinematic.audio")) {
                while audioIn.isReadyForMoreMediaData && !audioFlag.done {
                    guard let sample = audioOut.copyNextSampleBuffer() else {
                        audioFlag.done = true
                        audioIn.markAsFinished()
                        group.leave()
                        break
                    }
                    audioIn.append(sample)
                }
            }
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            group.notify(queue: .global()) { continuation.resume() }
        }
        guard reader.status != .failed else {
            writer.cancelWriting()
            return nil
        }
        await writer.finishWriting()
        return writer.status == .completed ? outputURL : nil
    }

    /// Which way the stored frames must turn to stand upright.
    private static func orientation(for transform: CGAffineTransform) -> CGImagePropertyOrientation {
        let angle = Int((atan2(transform.b, transform.a) * 180 / .pi).rounded())
        switch angle {
        case 90: return .right
        case -90, 270: return .left
        case 180, -180: return .down
        default: return .up
        }
    }
}
