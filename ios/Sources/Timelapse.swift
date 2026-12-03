import AVFoundation
import CoreGraphics

/// Records a time-lapse: keeps one camera frame out of every 15 (2 per second)
/// and plays them back at 30 fps, so the video runs 15× faster than real life.
final class TimelapseRecorder: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let url: URL
    private let writer: AVAssetWriter
    private let rotation: CGFloat
    private let every = 15
    private let lock = NSLock()
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var seen = 0
    private var written: Int64 = 0
    private var finishing = false

    /// `rotation`: the capture angle in degrees (90 when the phone is upright).
    init?(rotation: CGFloat) {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mov")
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return nil }
        self.writer = writer
        self.rotation = rotation
        super.init()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        lock.lock()
        defer { lock.unlock() }
        guard !finishing else { return }
        seen += 1
        guard (seen - 1) % every == 0, let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        if input == nil {
            let settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: CVPixelBufferGetWidth(pixels),
                AVVideoHeightKey: CVPixelBufferGetHeight(pixels),
            ]
            let newInput = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            newInput.expectsMediaDataInRealTime = true
            newInput.transform = CGAffineTransform(rotationAngle: rotation * .pi / 180)
            guard writer.canAdd(newInput) else {
                finishing = true
                return
            }
            writer.add(newInput)
            adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: newInput, sourcePixelBufferAttributes: nil)
            guard writer.startWriting() else {
                finishing = true
                return
            }
            writer.startSession(atSourceTime: .zero)
            input = newInput
        }

        guard let input, let adaptor, input.isReadyForMoreMediaData else { return }
        if adaptor.append(pixels, withPresentationTime: CMTime(value: written, timescale: 30)) {
            written += 1
        }
    }

    /// Ends the file. Hands back its URL, or nil if nothing usable was recorded.
    func finish(completion: @escaping (URL?) -> Void) {
        lock.lock()
        finishing = true
        let input = self.input
        let count = written
        lock.unlock()

        guard let input, count >= 2, writer.status == .writing else {
            if writer.status == .writing { writer.cancelWriting() }
            try? FileManager.default.removeItem(at: url)
            completion(nil)
            return
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: count, timescale: 30))
        writer.finishWriting {
            completion(self.writer.status == .completed ? self.url : nil)
        }
    }
}
