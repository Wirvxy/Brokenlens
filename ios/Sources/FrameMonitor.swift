import AVFoundation
import QuartzCore

/// Watches the live frames to tell whether a lens is really producing a picture
/// (frames keep arriving and are not pure black), and for Auto Macro, how sharp the picture is.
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

    /// A recent sharpness check. `value` is nil when the picture is too plain to judge.
    struct Sharpness {
        let value: Double?
    }

    private var focusWanted = false
    private var focusPoint = CGPoint(x: 0.5, y: 0.5)
    private var focusZoom: CGFloat = 1
    private var sharpness: Double?
    private var sharpnessTime: CFTimeInterval = 0

    func reset() {
        lock.lock()
        frames = 0
        samples = 0
        brightSamples = 0
        lastFrame = 0
        lastBright = 0
        sharpness = nil
        sharpnessTime = 0
        lock.unlock()
    }

    /// Auto Macro: measure sharpness on the live frames (a few times a second).
    func setFocusCheck(_ on: Bool) {
        lock.lock()
        focusWanted = on
        if !on {
            sharpness = nil
            sharpnessTime = 0
        }
        lock.unlock()
    }

    /// Where the camera is focusing (device coordinates) and the digital zoom, so the check looks there.
    func setFocusRegion(point: CGPoint, zoom: CGFloat) {
        lock.lock()
        focusPoint = point
        focusZoom = zoom
        lock.unlock()
    }

    /// The latest sharpness, or nil if there's none from the last half second.
    func latestSharpness() -> Sharpness? {
        lock.lock()
        defer { lock.unlock() }
        guard focusWanted, sharpnessTime > 0, CACurrentMediaTime() - sharpnessTime < 0.5 else { return nil }
        return Sharpness(value: sharpness)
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
        if counter % 6 == 3, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
            lock.lock()
            let wanted = focusWanted
            let point = focusPoint
            let zoom = focusZoom
            lock.unlock()
            if wanted {
                let value = Self.sharpness(pixelBuffer, point: point, zoom: zoom)
                lock.lock()
                if focusWanted {
                    sharpness = value
                    sharpnessTime = now
                }
                lock.unlock()
            }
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

    /// How sharp the picture is around the focus point (Auto Macro).
    /// Compares detail between neighbouring spots (4 px apart) with detail 32 px apart, in the busiest
    /// quarter of the area. Sharp edges or texture: about 0.06 or more. Badly out of focus (only soft,
    /// smooth shapes left): about 0.02-0.03. nil = too plain to judge (a blank wall, darkness), where noise
    /// would look like detail.
    private static func sharpness(_ buffer: CVPixelBuffer, point: CGPoint, zoom: CGFloat) -> Double? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard CVPixelBufferGetPlaneCount(buffer) > 0,
              let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let pixels = base.assumingMemoryBound(to: UInt8.self)

        let lag = 8, blockSize = 16, blocks = 8
        let positions = blockSize * blocks // 128 × 128 measuring spots
        let n = positions + lag            // cells per side
        // A cell is about 4 sensor pixels (more picture pixels when zoomed in digitally),
        // averaged from up to 4×4 samples so noise doesn't count as detail.
        let cell = min(max(4, Int((4 * zoom).rounded())), min(width, height) / n)
        guard cell >= 1 else { return nil }
        let k = min(4, cell)
        let step = cell / k
        let side = n * cell
        let x0 = min(max(0, Int(point.x * CGFloat(width)) - side / 2), width - side)
        let y0 = min(max(0, Int(point.y * CGFloat(height)) - side / 2), height - side)

        var grid = [Float](repeating: 0, count: n * n)
        let scale = 1 / Float(k * k)
        for j in 0..<n {
            let py = y0 + j * cell
            for i in 0..<n {
                let px = x0 + i * cell
                var sum = 0
                for dy in 0..<k {
                    let row = pixels + (py + dy * step) * rowBytes + px
                    for dx in 0..<k { sum += Int(row[dx * step]) }
                }
                grid[j * n + i] = Float(sum) * scale
            }
        }

        var fine = [Float](repeating: 0, count: blocks * blocks)
        var coarse = [Float](repeating: 0, count: blocks * blocks)
        for j in 0..<positions {
            let blockRow = (j / blockSize) * blocks
            for i in 0..<positions {
                let index = j * n + i
                let v = grid[index]
                let a = grid[index + 1] - v
                let b = grid[index + n] - v
                let c = grid[index + lag] - v
                let d = grid[index + lag * n] - v
                let block = blockRow + i / blockSize
                fine[block] += a * a + b * b
                coarse[block] += c * c + d * d
            }
        }

        // Plain areas only carry noise: the busiest quarter decides.
        let busiest = coarse.indices.sorted { coarse[$0] > coarse[$1] }.prefix(blocks * blocks / 4)
        var fineSum: Float = 0
        var coarseSum: Float = 0
        for b in busiest {
            fineSum += fine[b]
            coarseSum += coarse[b]
        }
        guard coarseSum / Float(busiest.count * blockSize * blockSize) >= 100 else { return nil }
        return Double(fineSum / coarseSum)
    }
}
