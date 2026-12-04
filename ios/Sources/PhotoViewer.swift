import AVKit
import Photos
import PhotosUI
import SwiftUI
import UIKit

/// Opens from the thumbnail, laid out like the viewer in Apple's iOS 26 Camera:
/// back · date · library · ⋯ on top, a filmstrip, and share · (♡ ⓘ adjust) · delete at the bottom.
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
    @State private var showInfo = false
    @State private var livePlay = 0
    @State private var locationFor: AssetRef?
    @State private var dateFor: AssetRef?
    @State private var editFor: AssetRef?
    @State private var newAlbumPrompt = false
    @State private var newAlbumTitle = ""
    @State private var toast: String?
    @State private var toastID = 0

    /// How much of the screen the ⓘ panel takes (the photo moves up into the rest).
    static let infoFraction: CGFloat = 0.52

    /// iOS 18+ dismisses with its own swipe-down zoom; older systems use ours.
    private var customDismissDrag: Bool {
        if #available(iOS 18.0, *) { return false }
        return true
    }

    var body: some View {
        GeometryReader { geo in
            let fullHeight = geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom
            let panelHeight = (fullHeight * Self.infoFraction).rounded()
            ZStack(alignment: .bottom) {
                Color.black
                    .opacity(1 - min(0.7, Double(dragOffset / 500)))
                    .ignoresSafeArea()
                content(topInset: geo.safeAreaInsets.top)
                    .scaleEffect(1 - min(0.2, dragOffset / 2000))
                    .offset(y: dragOffset)
                if showInfo, let asset = currentAsset {
                    InfoPanel(asset: asset,
                              adjustDate: { dateFor = AssetRef(asset: asset) },
                              adjustLocation: { locationFor = AssetRef(asset: asset) })
                        .frame(height: max(200, panelHeight - geo.safeAreaInsets.bottom))
                        .transition(.move(edge: .bottom))
                }
                if (chrome || showInfo) && dragOffset == 0 {
                    controls
                        .transition(.opacity)
                }
            }
        }
        .interactiveDismissDisabled(showInfo)
        .statusBarHidden(true)
        .preferredColorScheme(.dark)
        .sheet(item: $share) { item in
            ShareSheet(items: item.items)
                .presentationDetents([.medium, .large])
        }
        .sheet(item: $locationFor) { ref in
            LocationPickerView(asset: ref.asset)
                .environment(library)
                .preferredColorScheme(.dark)
        }
        .sheet(item: $dateFor) { ref in
            AdjustDateView(asset: ref.asset)
                .environment(library)
                .preferredColorScheme(.dark)
        }
        .fullScreenCover(item: $editFor) { ref in
            PhotoEditor(asset: ref.asset)
                .environment(library)
        }
        .alert("New Album", isPresented: $newAlbumPrompt) {
            TextField("Title", text: $newAlbumTitle)
            Button("Cancel", role: .cancel) {}
            Button("Save") { addToNewAlbum() }
        } message: {
            Text("Enter a name for this album.")
        }
        .onAppear {
            openedAt = Date()
            library.refreshStatus()
            library.loadAlbums()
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
    private func content(topInset: CGFloat) -> some View {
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
                            infoOpen: showInfo,
                            topInset: topInset,
                            livePlay: livePlay,
                            onTap: pageTapped,
                            onDrag: customDismissDrag && !showInfo ? { y, ended in handleDrag(y, ended: ended) } : nil,
                            onSwipe: { up in pageSwiped(up: up) }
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
            .scrollDisabled(zoomed || dragOffset > 0 || showInfo)
            .ignoresSafeArea()
        }
    }

    /// Tap: hides the buttons (or closes the ⓘ panel when it's open).
    private func pageTapped() {
        if showInfo {
            setInfo(false)
        } else {
            withAnimation(.easeOut(duration: 0.2)) { chrome.toggle() }
        }
    }

    /// Swipe up shows the ⓘ panel, swipe down closes it (like Photos).
    private func pageSwiped(up: Bool) {
        if up, !showInfo, currentAsset != nil, !zoomed {
            setInfo(true)
        } else if !up, showInfo {
            setInfo(false)
        }
    }

    private func setInfo(_ open: Bool) {
        withAnimation(.snappy(duration: 0.36)) {
            showInfo = open
            if open { chrome = true }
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

    // MARK: Chrome

    private var controls: some View {
        VStack(spacing: 0) {
            if !showInfo {
                topBar
                if let asset = currentAsset, asset.mediaSubtypes.contains(.photoLive) {
                    liveBadge
                }
            }
            if let toast {
                Text(toast)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glassBackground(Capsule())
                    .padding(.top, 12)
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
            }
            Spacer(minLength: 0)
            if !showInfo, library.canRead, !library.assets.isEmpty {
                Filmstrip(current: $current)
                    .padding(.bottom, 16)
            }
            if let asset = currentAsset {
                bottomBar(asset)
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: 0) {
            Button { dismiss() } label: {
                GlassIcon(systemName: "chevron.left", size: 44)
                    .padding(6)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(-6)

            Spacer(minLength: 10)
            if let asset = currentAsset, let date = asset.creationDate {
                VStack(spacing: 0) {
                    Text(Self.day(date))
                        .font(.system(size: 16, weight: .semibold))
                    Text(date.formatted(date: .omitted, time: .shortened))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.white.opacity(0.75))
                }
                .foregroundColor(.white)
                .frame(width: 160, height: 44)
                .glassBackground(Capsule())
            }
            Spacer(minLength: 10)

            Button(action: openPhotosApp) {
                GlassIcon(systemName: "photo.on.rectangle", size: 44)
            }
            .buttonStyle(.plain)
            if let asset = currentAsset {
                moreMenu(asset)
                    .padding(.leading, 12)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
    }

    /// LIVE: tap to play the Live Photo (or touch and hold the photo).
    private var liveBadge: some View {
        HStack {
            Button { livePlay += 1 } label: {
                HStack(spacing: 5) {
                    Image(systemName: "livephoto")
                        .font(.system(size: 14, weight: .semibold))
                    Text("LIVE")
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 11)
                .frame(height: 30)
                .glassBackground(Capsule(), interactive: true)
            }
            .buttonStyle(.plain)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
    }

    private func moreMenu(_ asset: PHAsset) -> some View {
        Menu {
            ControlGroup {
                Button { copy(asset) } label: { Label("Copy", systemImage: "doc.on.doc") }
                Button { duplicate(asset) } label: { Label("Duplicate", systemImage: "plus.square.on.square") }
                Button { hide(asset) } label: { Label("Hide", systemImage: "eye.slash") }
            }
            Button(action: openPhotosApp) {
                Label("Show in Library", systemImage: "photo.on.rectangle")
            }
            Menu {
                ForEach(library.albums) { album in
                    Button(album.title) { add(asset, to: album) }
                }
                Divider()
                Button {
                    newAlbumTitle = ""
                    newAlbumPrompt = true
                } label: {
                    Label("New Album…", systemImage: "plus")
                }
            } label: {
                Label("Add To", systemImage: "rectangle.stack.badge.plus")
            }
            Button { dateFor = AssetRef(asset: asset) } label: {
                Label("Adjust Date & Time", systemImage: "calendar.badge.clock")
            }
        } label: {
            GlassIcon(systemName: "ellipsis", size: 44)
        }
    }

    private func bottomBar(_ asset: PHAsset) -> some View {
        HStack(spacing: 0) {
            Button { shareCurrent(asset) } label: {
                ZStack {
                    if preparingShare {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 20, weight: .medium))
                            .offset(y: -1)
                    }
                }
                .foregroundColor(.white)
                .frame(width: 50, height: 50)
                .glassBackground(Circle(), interactive: true)
            }
            Spacer(minLength: 8)
            HStack(spacing: 0) {
                barButton(library.isFavorite(asset) ? "heart.fill" : "heart") { library.toggleFavorite(asset) }
                barButton(showInfo ? "info.circle.fill" : "info.circle") { setInfo(!showInfo) }
                barButton("slider.horizontal.3", enabled: asset.mediaType == .image) { editFor = AssetRef(asset: asset) }
            }
            .padding(.horizontal, 4)
            .glassBackground(Capsule(), interactive: true)
            Spacer(minLength: 8)
            Button { delete(asset) } label: {
                Image(systemName: "trash")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundColor(.white)
                    .frame(width: 50, height: 50)
                    .glassBackground(Circle(), interactive: true)
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 24)
        .padding(.bottom, 8)
    }

    private func barButton(_ symbol: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .medium))
                .foregroundColor(.white)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 52, height: 50)
                .contentShape(Rectangle())
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }

    // MARK: Actions

    private func openPhotosApp() {
        if let url = URL(string: "photos-redirect://") { UIApplication.shared.open(url) }
    }

    private func shareCurrent(_ asset: PHAsset) {
        guard !preparingShare else { return }
        preparingShare = true
        library.exportFile(for: asset) { url in
            preparingShare = false
            if let url { share = ShareItem(items: [url]) }
        }
    }

    /// After deleting or hiding, show the next older photo (or the newer one if this was the oldest).
    private func neighbor(of asset: PHAsset) -> PHAsset? {
        let list = library.assets
        let index = list.firstIndex { $0.localIdentifier == asset.localIdentifier } ?? 0
        return index > 0 ? list[index - 1] : (index + 1 < list.count ? list[index + 1] : nil)
    }

    private func delete(_ asset: PHAsset) {
        let next = neighbor(of: asset)
        library.delete(asset) { ok in
            if ok { current = next?.localIdentifier }
        }
    }

    private func hide(_ asset: PHAsset) {
        let next = neighbor(of: asset)
        library.hide(asset) { ok in
            if ok {
                current = next?.localIdentifier
                showToast("Hidden · it's in the Hidden album in Photos")
            } else {
                showToast("Couldn't hide it")
            }
        }
    }

    private func copy(_ asset: PHAsset) {
        library.copyToClipboard(asset) { ok in showToast(ok ? "Copied" : "Couldn't copy it") }
    }

    private func duplicate(_ asset: PHAsset) {
        library.duplicate(asset) { ok in showToast(ok ? "Duplicated" : "Couldn't duplicate it") }
    }

    private func add(_ asset: PHAsset, to album: PhotoLibrary.Album) {
        library.add(asset, to: album) { ok in
            showToast(ok ? "Added to \(album.title)" : "Couldn't add it to \(album.title)")
        }
    }

    private func addToNewAlbum() {
        let title = newAlbumTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let asset = currentAsset else { return }
        library.addToNewAlbum(asset, title: title) { ok in
            showToast(ok ? "Added to \(title)" : "Couldn't make the album")
        }
    }

    private func showToast(_ text: String) {
        toastID += 1
        let id = toastID
        withAnimation(.easeOut(duration: 0.2)) { toast = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            if toastID == id { withAnimation(.easeOut(duration: 0.3)) { toast = nil } }
        }
    }

    private static func day(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(.dateTime.day().month(.abbreviated).year())
    }
}

struct AssetRef: Identifiable {
    let asset: PHAsset
    var id: String { asset.localIdentifier }
}

/// The row of small pictures above the buttons: the one on screen is bigger, tap any to jump to it.
struct Filmstrip: View {
    @Environment(PhotoLibrary.self) var library
    @Binding var current: String?

    var body: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 2) {
                        ForEach(library.assets, id: \.localIdentifier) { asset in
                            let selected = asset.localIdentifier == current
                            FilmThumb(asset: asset)
                                .frame(width: selected ? 32 : 21, height: 32)
                                .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                                .padding(.horizontal, selected ? 9 : 0)
                                .id(asset.localIdentifier)
                                .onTapGesture { current = asset.localIdentifier }
                        }
                    }
                    .padding(.horizontal, max(0, geo.size.width / 2 - 25))
                    .animation(.snappy(duration: 0.25), value: current)
                }
                .scrollIndicators(.hidden)
                .defaultScrollAnchor(.trailing)
                .onAppear {
                    if let current { proxy.scrollTo(current, anchor: .center) }
                }
                .onChange(of: current) { _, value in
                    guard let value else { return }
                    withAnimation(.snappy(duration: 0.25)) { proxy.scrollTo(value, anchor: .center) }
                }
            }
        }
        .frame(height: 32)
    }
}

struct FilmThumb: View {
    @Environment(PhotoLibrary.self) var library
    let asset: PHAsset
    @State var image: UIImage?
    @State var request: PHImageRequestID?

    var body: some View {
        Color(white: 0.16)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .onAppear(perform: load)
            .onDisappear {
                if let request { library.cancel(request) }
                request = nil
            }
            .onChange(of: asset.modificationDate) { _, _ in load() }
    }

    private func load() {
        if let request { library.cancel(request) }
        request = library.requestThumbnail(for: asset) { picture in
            if let picture { image = picture }
        }
    }
}

/// One photo or video in the viewer.
struct AssetPage: View {
    @Environment(PhotoLibrary.self) var library
    @Environment(CameraManager.self) var camera
    let asset: PHAsset
    let isCurrent: Bool
    @Binding var zoomed: Bool
    let infoOpen: Bool
    let topInset: CGFloat
    /// Goes up when the LIVE badge is tapped.
    let livePlay: Int
    let onTap: () -> Void
    let onDrag: ((CGFloat, Bool) -> Void)?
    let onSwipe: (Bool) -> Void
    @State var image: UIImage?
    @State var request: PHImageRequestID?
    @State var player: AVPlayer?
    @State var loadingVideo = false
    @State var live: PHLivePhoto?
    @State var liveRequest: PHImageRequestID?
    @State var liveCommand = LiveCommand()
    @State var livePlaying = false
    @State var hinted = false

    private var isLive: Bool { asset.mediaSubtypes.contains(.photoLive) }

    var body: some View {
        GeometryReader { geo in
            let move = infoTransform(in: geo.size)
            page
                .frame(width: geo.size.width, height: geo.size.height)
                .scaleEffect(move.scale)
                .offset(y: move.offset)
        }
        .onAppear(perform: load)
        .onDisappear {
            if let request { library.cancel(request) }
            request = nil
            image = nil
            player?.pause()
            player = nil
            if let liveRequest { library.cancel(liveRequest) }
            liveRequest = nil
            live = nil
            livePlaying = false
        }
        .onChange(of: isCurrent) { _, value in
            if value {
                loadLive()
            } else {
                player?.pause()
                stopLive()
            }
        }
        .onChange(of: livePlay) { _, _ in
            if isCurrent { playLive(.full) }
        }
        .onChange(of: asset.modificationDate) { _, _ in
            // Edited (or finished processing): show the new version.
            if let request { library.cancel(request) }
            request = nil
            loadImage(force: true)
        }
    }

    @ViewBuilder
    private var page: some View {
        ZStack {
            if let player {
                VideoPlayer(player: player)
            } else {
                ZoomableImage(image: image, zoomed: $zoomed, active: isCurrent,
                              zoomEnabled: asset.mediaType == .image && !infoOpen,
                              onTap: onTap, onDrag: onDrag, onSwipe: onSwipe,
                              onLongPress: isLive ? { pressing in hold(pressing) } : nil)
                if let live {
                    LivePhotoPlayer(livePhoto: live, command: liveCommand) {
                        withAnimation(.easeOut(duration: 0.2)) { livePlaying = false }
                    }
                    .opacity(livePlaying ? 1 : 0)
                    .allowsHitTesting(false)
                }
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
    }

    /// With the ⓘ panel open, the picture shrinks into the space above it (like Photos).
    private func infoTransform(in size: CGSize) -> (scale: CGFloat, offset: CGFloat) {
        guard infoOpen, size.width > 0, size.height > 0 else { return (1, 0) }
        let pixelWidth = CGFloat(max(asset.pixelWidth, 1)), pixelHeight = CGFloat(max(asset.pixelHeight, 1))
        let fit = min(size.width / pixelWidth, size.height / pixelHeight)
        let shown = CGSize(width: pixelWidth * fit, height: pixelHeight * fit)
        let top = topInset + 8
        let bottom = size.height * (1 - PhotoViewer.infoFraction) - 8
        let region = max(80, bottom - top)
        let scale = min(1, region / shown.height, size.width / shown.width)
        return (scale, (top + bottom) / 2 - size.height / 2)
    }

    private func load() {
        loadImage(force: false)
        loadLive()
    }

    // MARK: Live Photo

    private func loadLive() {
        guard isLive, isCurrent, live == nil, liveRequest == nil else { return }
        liveRequest = library.requestLivePhoto(for: asset) { photo in
            guard let photo else { return }
            live = photo
            // Like Photos: a Live Photo you swipe to moves for a moment.
            if !hinted, isCurrent, !zoomed {
                hinted = true
                playLive(.hint)
            }
        }
    }

    private func hold(_ pressing: Bool) {
        if pressing { playLive(.full) } else { stopLive() }
    }

    private func playLive(_ style: PHLivePhotoViewPlaybackStyle) {
        guard live != nil else {
            loadLive()
            return
        }
        guard !zoomed else { return }
        if style == .full {
            // Its sound plays from the speaker (the camera, which holds the audio, pauses until you close).
            camera.stop()
            try? AVAudioSession.sharedInstance().setCategory(.ambient)
        }
        livePlaying = true
        liveCommand = LiveCommand(id: liveCommand.id + 1, style: style, stop: false)
    }

    private func stopLive() {
        guard livePlaying else { return }
        let command = LiveCommand(id: liveCommand.id + 1, style: .full, stop: true)
        liveCommand = command
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            if liveCommand.id == command.id, livePlaying {
                withAnimation(.easeOut(duration: 0.2)) { livePlaying = false }
            }
        }
    }

    private func loadImage(force: Bool) {
        guard force || (image == nil && request == nil) else { return }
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
    /// Vertical swipe: true = up.
    var onSwipe: ((Bool) -> Void)? = nil
    /// Touch and hold (Live Photos): true when it starts, false when you let go.
    var onLongPress: ((Bool) -> Void)? = nil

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
        let swipeUp = UISwipeGestureRecognizer(target: coordinator, action: #selector(Coordinator.swiped(_:)))
        swipeUp.direction = .up
        swipeUp.delegate = coordinator
        let swipeDown = UISwipeGestureRecognizer(target: coordinator, action: #selector(Coordinator.swiped(_:)))
        swipeDown.direction = .down
        swipeDown.delegate = coordinator
        let hold = UILongPressGestureRecognizer(target: coordinator, action: #selector(Coordinator.held(_:)))
        hold.minimumPressDuration = 0.25
        hold.delegate = coordinator
        view.addGestureRecognizer(doubleTap)
        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(pan)
        view.addGestureRecognizer(swipeUp)
        view.addGestureRecognizer(swipeDown)
        view.addGestureRecognizer(hold)
        return view
    }

    func updateUIView(_ view: ZoomScrollView, context: Context) {
        context.coordinator.parent = self
        if view.imageView.image !== image { view.imageView.image = image }
        view.maximumZoomScale = zoomEnabled ? 6 : 1
        // A page you swiped away from (or opened ⓘ on) goes back to normal size.
        if !active || !zoomEnabled, view.zoomScale > 1.01 { view.setZoomScale(1, animated: active) }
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

        @objc func swiped(_ gesture: UISwipeGestureRecognizer) {
            parent?.onSwipe?(gesture.direction == .up)
        }

        @objc func held(_ gesture: UILongPressGestureRecognizer) {
            switch gesture.state {
            case .began: parent?.onLongPress?(true)
            case .ended, .cancelled, .failed: parent?.onLongPress?(false)
            default: break
            }
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            gesture is UISwipeGestureRecognizer || other is UISwipeGestureRecognizer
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
            let unzoomed = (view?.zoomScale ?? 1) <= 1.01
            if gesture is UISwipeGestureRecognizer { return parent?.onSwipe != nil && unzoomed }
            if gesture is UILongPressGestureRecognizer { return parent?.onLongPress != nil && unzoomed }
            guard let pan = gesture as? UIPanGestureRecognizer, pan.view === view, pan !== view?.panGestureRecognizer else { return true }
            guard parent?.onDrag != nil, let view, view.zoomScale <= 1.01 else { return false }
            let velocity = pan.velocity(in: view)
            return velocity.y > abs(velocity.x) * 1.2
        }
    }
}

/// What the Live Photo view should do next (a new id = a new command).
struct LiveCommand: Equatable {
    var id = 0
    var style: PHLivePhotoViewPlaybackStyle = .full
    var stop = false
}

/// Plays a Live Photo over the still picture (touches go to the picture underneath).
struct LivePhotoPlayer: UIViewRepresentable {
    let livePhoto: PHLivePhoto
    let command: LiveCommand
    let onEnd: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PHLivePhotoView {
        let view = PHLivePhotoView()
        view.contentMode = .scaleAspectFit
        view.isUserInteractionEnabled = false
        view.delegate = context.coordinator
        view.livePhoto = livePhoto
        return view
    }

    func updateUIView(_ view: PHLivePhotoView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onEnd = onEnd
        if view.livePhoto !== livePhoto { view.livePhoto = livePhoto }
        guard command.id != coordinator.lastCommand else { return }
        coordinator.lastCommand = command.id
        if command.stop {
            view.stopPlayback()
        } else {
            view.startPlayback(with: command.style)
        }
    }

    final class Coordinator: NSObject, PHLivePhotoViewDelegate {
        var lastCommand = 0
        var onEnd: (() -> Void)?

        func livePhotoView(_ livePhotoView: PHLivePhotoView, didEndPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
            onEnd?()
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
