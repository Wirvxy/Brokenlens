import AVKit
import Photos
import SwiftUI
import UIKit

/// Opens from the thumbnail, like Apple's Camera: your camera roll inside the app,
/// newest first, swipe right for older ones.
struct PhotoViewer: View {
    @Environment(PhotoLibrary.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var current: String?
    @State private var zoomed = false
    @State private var chrome = true
    @State private var dragOffset: CGFloat = 0
    @State private var share: ShareItem?
    @State private var follow = true
    @State private var openedAt = Date()
    @State private var preparingShare = false

    /// iOS 18+ dismisses with its own swipe-down zoom; older systems use ours.
    private var customDismissDrag: Bool {
        if #available(iOS 18.0, *) { return false }
        return true
    }

    var body: some View {
        ZStack {
            Color.black
                .opacity(1 - min(0.7, Double(dragOffset / 500)))
                .ignoresSafeArea()
            content
                .scaleEffect(1 - min(0.2, dragOffset / 2000))
                .offset(y: dragOffset)
            if chrome && dragOffset == 0 {
                controls
                    .transition(.opacity)
            }
        }
        .statusBarHidden(true)
        .preferredColorScheme(.dark)
        .sheet(item: $share) { item in
            ShareSheet(items: item.items)
                .presentationDetents([.medium, .large])
        }
        .onAppear {
            openedAt = Date()
            library.refreshStatus()
            current = library.newestID
        }
        .onChange(of: library.newestID) { _, newest in
            // A photo that was still being saved when the viewer opened: show it.
            if follow, Date().timeIntervalSince(openedAt) < 8, let newest {
                current = newest
            }
        }
        .onChange(of: current) { _, value in
            if value != library.newestID { follow = false }
            zoomed = false
            library.preheat(around: value)
        }
        .onDisappear { library.stopPreheating() }
    }

    private var currentAsset: PHAsset? {
        guard let current else { return library.assets.last }
        return library.assets.last { $0.localIdentifier == current }
    }

    @ViewBuilder
    private var content: some View {
        if !library.canRead {
            AccessNeededView()
        } else if library.assets.isEmpty {
            Text("No photos or videos yet")
                .font(.headline)
                .foregroundColor(.white.opacity(0.7))
        } else {
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(library.assets, id: \.localIdentifier) { asset in
                        AssetPage(
                            asset: asset,
                            isCurrent: asset.localIdentifier == current,
                            zoomed: $zoomed,
                            onTap: { withAnimation(.easeOut(duration: 0.2)) { chrome.toggle() } },
                            onDrag: customDismissDrag ? { y, ended in handleDrag(y, ended: ended) } : nil
                        )
                        .containerRelativeFrame([.horizontal, .vertical])
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $current)
            .defaultScrollAnchor(.trailing)
            .scrollIndicators(.hidden)
            .scrollDisabled(zoomed || dragOffset > 0)
            .ignoresSafeArea()
        }
    }

    private func handleDrag(_ y: CGFloat, ended: Bool) {
        if ended {
            if y > 130 {
                dismiss()
            } else {
                withAnimation(.snappy(duration: 0.25)) { dragOffset = 0 }
            }
        } else {
            dragOffset = max(0, y)
        }
    }

    private var controls: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center) {
                Button { dismiss() } label: {
                    GlassIcon(systemName: "xmark", size: 44)
                        .padding(6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(-6)
                Spacer()
                if let asset = currentAsset, let date = asset.creationDate {
                    VStack(spacing: 1) {
                        Text(Self.day(date)).font(.system(size: 15, weight: .semibold))
                        Text(date.formatted(date: .omitted, time: .shortened))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.white.opacity(0.75))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .glassBackground(Capsule())
                }
                Spacer()
                Button {
                    if let url = URL(string: "photos-redirect://") { UIApplication.shared.open(url) }
                } label: {
                    GlassIcon(systemName: "photo.on.rectangle", size: 42)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)

            Spacer()

            if let asset = currentAsset {
                HStack(spacing: 0) {
                    Button { shareCurrent(asset) } label: {
                        Group {
                            if preparingShare {
                                ProgressView().tint(.white)
                            } else {
                                Image(systemName: "square.and.arrow.up")
                            }
                        }
                        .frame(width: 64, height: 50)
                        .contentShape(Rectangle())
                    }
                    Button { library.toggleFavorite(asset) } label: {
                        Image(systemName: asset.isFavorite ? "heart.fill" : "heart")
                            .frame(width: 64, height: 50)
                            .contentShape(Rectangle())
                    }
                    Button { delete(asset) } label: {
                        Image(systemName: "trash")
                            .frame(width: 64, height: 50)
                            .contentShape(Rectangle())
                    }
                }
                .font(.system(size: 19, weight: .medium))
                .foregroundColor(.white)
                .buttonStyle(.plain)
                .padding(.horizontal, 6)
                .glassBackground(Capsule(), interactive: true)
                .padding(.bottom, 10)
            }
        }
    }

    private func shareCurrent(_ asset: PHAsset) {
        guard !preparingShare else { return }
        preparingShare = true
        library.exportFile(for: asset) { url in
            preparingShare = false
            if let url { share = ShareItem(items: [url]) }
        }
    }

    private func delete(_ asset: PHAsset) {
        let list = library.assets
        let index = list.firstIndex { $0.localIdentifier == asset.localIdentifier } ?? 0
        // After deleting, show the next older photo (or the newer one if this was the oldest).
        let neighbor = index > 0 ? list[index - 1] : (index + 1 < list.count ? list[index + 1] : nil)
        library.delete(asset) { ok in
            if ok { current = neighbor?.localIdentifier }
        }
    }

    private static func day(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(.dateTime.day().month(.abbreviated).year())
    }
}

/// One photo or video in the viewer.
struct AssetPage: View {
    @Environment(PhotoLibrary.self) var library
    @Environment(CameraManager.self) var camera
    let asset: PHAsset
    let isCurrent: Bool
    @Binding var zoomed: Bool
    let onTap: () -> Void
    let onDrag: ((CGFloat, Bool) -> Void)?
    @State var image: UIImage?
    @State var request: PHImageRequestID?
    @State var player: AVPlayer?
    @State var loadingVideo = false

    var body: some View {
        ZStack {
            if let player {
                VideoPlayer(player: player)
            } else {
                ZoomableImage(image: image, zoomed: $zoomed, active: isCurrent, zoomEnabled: asset.mediaType == .image,
                              onTap: onTap, onDrag: onDrag)
                if asset.mediaType == .video {
                    Button { play() } label: {
                        Group {
                            if loadingVideo {
                                ProgressView().tint(.white)
                            } else {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 28, weight: .semibold))
                                    .foregroundColor(.white)
                            }
                        }
                        .frame(width: 74, height: 74)
                        .glassBackground(Circle(), interactive: true)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .onAppear(perform: load)
        .onDisappear {
            if let request { library.cancel(request) }
            request = nil
            image = nil
            player?.pause()
            player = nil
        }
        .onChange(of: isCurrent) { _, value in
            if !value { player?.pause() }
        }
    }

    private func load() {
        guard image == nil, request == nil else { return }
        request = library.requestImage(for: asset) { picture in
            if let picture { image = picture }
        }
    }

    private func play() {
        guard !loadingVideo else { return }
        loadingVideo = true
        camera.stop() // frees the speaker; the camera restarts when the viewer closes
        library.requestPlayerItem(for: asset) { item in
            loadingVideo = false
            guard let item else { return }
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            let newPlayer = AVPlayer(playerItem: item)
            player = newPlayer
            newPlayer.play()
        }
    }
}

/// Pinch and double-tap zoom, done with UIKit's scroll view (the smoothest way on iPhone).
struct ZoomableImage: UIViewRepresentable {
    let image: UIImage?
    @Binding var zoomed: Bool
    let active: Bool
    let zoomEnabled: Bool
    let onTap: () -> Void
    let onDrag: ((CGFloat, Bool) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> ZoomScrollView {
        let view = ZoomScrollView()
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.view = view
        view.delegate = coordinator

        let doubleTap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        let tap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.tapped))
        tap.require(toFail: doubleTap)
        let pan = UIPanGestureRecognizer(target: coordinator, action: #selector(Coordinator.panned(_:)))
        pan.delegate = coordinator
        view.addGestureRecognizer(doubleTap)
        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(pan)
        return view
    }

    func updateUIView(_ view: ZoomScrollView, context: Context) {
        context.coordinator.parent = self
        if view.imageView.image !== image { view.imageView.image = image }
        view.maximumZoomScale = zoomEnabled ? 6 : 1
        // A page you swiped away from goes back to normal size.
        if !active, view.zoomScale > 1.01 { view.setZoomScale(1, animated: false) }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        var parent: ZoomableImage?
        weak var view: ZoomScrollView?

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            (scrollView as? ZoomScrollView)?.imageView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            let isZoomed = scrollView.zoomScale > 1.01
            if parent?.zoomed != isZoomed {
                DispatchQueue.main.async { self.parent?.zoomed = isZoomed }
            }
        }

        @objc func tapped() {
            parent?.onTap()
        }

        @objc func doubleTapped(_ gesture: UITapGestureRecognizer) {
            guard let view, parent?.zoomEnabled == true else { return }
            if view.zoomScale > 1.01 {
                view.setZoomScale(1, animated: true)
            } else {
                let point = gesture.location(in: view.imageView)
                let scale: CGFloat = 3
                let size = CGSize(width: view.bounds.width / scale, height: view.bounds.height / scale)
                view.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                     width: size.width, height: size.height), animated: true)
            }
        }

        @objc func panned(_ gesture: UIPanGestureRecognizer) {
            let y = gesture.translation(in: gesture.view).y
            switch gesture.state {
            case .changed: parent?.onDrag?(y, false)
            case .ended, .cancelled, .failed: parent?.onDrag?(y, true)
            default: break
            }
        }

        /// The swipe-down-to-close pan only starts on a downward swipe of an un-zoomed picture.
        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let pan = gesture as? UIPanGestureRecognizer, pan.view === view, pan !== view?.panGestureRecognizer else { return true }
            guard parent?.onDrag != nil, let view, view.zoomScale <= 1.01 else { return false }
            let velocity = pan.velocity(in: view)
            return velocity.y > abs(velocity.x) * 1.2
        }
    }
}

final class ZoomScrollView: UIScrollView {
    let imageView = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        imageView.contentMode = .scaleAspectFit
        addSubview(imageView)
        minimumZoomScale = 1
        maximumZoomScale = 6
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        decelerationRate = .fast
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        if zoomScale <= minimumZoomScale + 0.001 {
            imageView.frame = CGRect(origin: .zero, size: bounds.size)
            contentSize = bounds.size
        }
    }
}

struct AccessNeededView: View {
    @Environment(PhotoLibrary.self) private var library

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 40))
            Text("See your photos here")
                .font(.title3.weight(.semibold))
            Text("Allow BrokenLens to access your photos to view them without leaving the camera.")
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundColor(.white.opacity(0.7))
            Button(library.status == .notDetermined ? "Allow Access" : "Open Settings") {
                if library.status == .notDetermined {
                    library.requestAccess { _ in }
                } else if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.yellow)
            .foregroundColor(.black)
        }
        .foregroundColor(.white)
        .padding(32)
    }
}

struct ShareItem: Identifiable {
    let id = UUID()
    let items: [Any]
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

extension View {
    /// iOS 18+: the viewer grows out of the thumbnail (Apple's zoom transition).
    @ViewBuilder
    func zoomSource(id: String, in namespace: Namespace.ID) -> some View {
        if #available(iOS 18.0, *) {
            self.matchedTransitionSource(id: id, in: namespace)
        } else {
            self
        }
    }

    @ViewBuilder
    func zoomTransition(id: String, in namespace: Namespace.ID) -> some View {
        if #available(iOS 18.0, *) {
            self.navigationTransition(.zoom(sourceID: id, in: namespace))
        } else {
            self
        }
    }
}
