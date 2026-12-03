import AVFoundation
import QuartzCore

/// The session has one live-frame output; this hands its frames to whoever needs them right now
/// (Lens Lab checker, time-lapse recorder or panorama builder) and drops them otherwise.
final class FrameRouter: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let lock = NSLock()
    private var target: AVCaptureVideoDataOutputSampleBufferDelegate?

    func route(to target: AVCaptureVideoDataOutputSampleBufferDelegate?) {
        lock.lock()
        self.target = target
        lock.unlock()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        lock.lock()
        let target = self.target
        lock.unlock()
        target?.captureOutput?(output, didOutput: sampleBuffer, from: connection)
    }
}

/// Watches the live frames to tell whether a lens is really producing a picture
/// (frames keep arriving and are not pure black).
final class FrameMonitor: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    struct Snapshot {
        let frames: Int
        let samples: Int
        let brightSamples: Int
        let sinceLastFrame: TimeInterval
        let sinceLastBright: TimeInterval
    }

    private let lock = NSLock()
    private var frames = 0
    private var samples = 0
    private var brightSamples = 0
    private var lastFrame: CFTimeInterval = 0
    private var lastBright: CFTimeInterval = 0
    private var counter = 0 // only touched on the frame queue

    func reset() {
        lock.lock()
        frames = 0
        samples = 0
        brightSamples = 0
        lastFrame = 0
        lastBright = 0
        lock.unlock()
    }

    func snapshot() -> Snapshot {
        let now = CACurrentMediaTime()
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(
            frames: frames,
            samples: samples,
            brightSamples: brightSamples,
            sinceLastFrame: lastFrame == 0 ? .infinity : now - lastFrame,
            sinceLastBright: lastBright == 0 ? .infinity : now - lastBright
        )
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        counter += 1
        let now = CACurrentMediaTime()
        var stats: (mean: Double, max: Int)?
        if counter % 6 == 0, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
            stats = Self.lumaStats(pixelBuffer)
        }
        lock.lock()
        frames += 1
        lastFrame = now
        if let stats {
            samples += 1
            if stats.mean > 6 || stats.max > 24 {
                brightSamples += 1
                lastBright = now
            }
        }
        lock.unlock()
    }

    /// Samples a sparse grid of the luma (brightness) plane.
    private static func lumaStats(_ buffer: CVPixelBuffer) -> (mean: Double, max: Int) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard CVPixelBufferGetPlaneCount(buffer) > 0,
              let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return (0, 0) }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        guard width > 16, height > 16 else { return (0, 0) }
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        var sum = 0, maxValue = 0, count = 0
        let stepX = max(1, width / 20), stepY = max(1, height / 20)
        for y in stride(from: height / 10, to: height - height / 10, by: stepY) {
            for x in stride(from: width / 10, to: width - width / 10, by: stepX) {
                let value = Int(pixels[y * rowBytes + x])
                sum += value
                if value > maxValue { maxValue = value }
                count += 1
            }
        }
        return (count > 0 ? Double(sum) / Double(count) : 0, maxValue)
    }
}
