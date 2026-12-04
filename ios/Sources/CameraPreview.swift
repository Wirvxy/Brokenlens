import AVFoundation
import AVKit
import SwiftUI
import UIKit

/// The live camera picture plus all viewfinder gestures, in plain UIKit (fastest path).
final class PreviewUIView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

    var onTap: ((CGPoint, CGPoint) -> Void)?        // (point in view, point for the camera)
    var onLongPress: ((CGPoint, CGPoint) -> Void)?
    var onPinch: ((CGFloat, UIGestureRecognizer.State) -> Void)?
    var onSwipe: ((Bool) -> Void)?                  // true = finger moved to the right
    var onShutter: (() -> Void)?                    // volume buttons
    private var volumeInteraction: UIInteraction?

    /// Volume buttons only take pictures while the camera is on screen (not in the viewer or Settings).
    var volumeShutterEnabled = true {
        didSet {
            guard volumeShutterEnabled != oldValue else { return }
            if #available(iOS 17.2, *), let interaction = volumeInteraction as? AVCaptureEventInteraction {
                interaction.isEnabled = volumeShutterEnabled
            }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black

        let hold = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        hold.minimumPressDuration = 0.6
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.require(toFail: hold)
        addGestureRecognizer(tap)
        addGestureRecognizer(hold)
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:))))
        for direction in [UISwipeGestureRecognizer.Direction.left, .right] {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipe(_:)))
            swipe.direction = direction
            addGestureRecognizer(swipe)
        }

        // Volume buttons take the photo / start and stop video, like Apple's Camera.
        if #available(iOS 17.2, *) {
            let interaction = AVCaptureEventInteraction { [weak self] event in
                if event.phase == .ended { self?.onShutter?() }
            }
            addInteraction(interaction)
            volumeInteraction = interaction
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: self)
        onTap?(point, previewLayer.captureDevicePointConverted(fromLayerPoint: point))
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        let point = gesture.location(in: self)
        onLongPress?(point, previewLayer.captureDevicePointConverted(fromLayerPoint: point))
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began, .changed, .ended, .cancelled, .failed:
            onPinch?(gesture.scale, gesture.state)
        default:
            break
        }
    }

    @objc private func handleSwipe(_ gesture: UISwipeGestureRecognizer) {
        onSwipe?(gesture.direction == .right)
    }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    var onLayer: (AVCaptureVideoPreviewLayer) -> Void
    var onTap: ((CGPoint, CGPoint) -> Void)? = nil
    var onLongPress: ((CGPoint, CGPoint) -> Void)? = nil
    var onPinch: ((CGFloat, UIGestureRecognizer.State) -> Void)? = nil
    var onSwipe: ((Bool) -> Void)? = nil
    var onShutter: (() -> Void)? = nil
    var volumeShutter = true

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        update(view)
        onLayer(view.previewLayer)
        return view
    }

    func updateUIView(_ view: PreviewUIView, context: Context) {
        update(view)
    }

    private func update(_ view: PreviewUIView) {
        view.onTap = onTap
        view.onLongPress = onLongPress
        view.onPinch = onPinch
        view.onSwipe = onSwipe
        view.onShutter = onShutter
        view.volumeShutterEnabled = volumeShutter
    }
}
