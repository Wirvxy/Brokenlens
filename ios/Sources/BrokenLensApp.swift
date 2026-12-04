import SwiftUI

@main
struct BrokenLensApp: App {
    @StateObject private var store: LensStore
    @State private var library: PhotoLibrary
    @State private var camera: CameraManager

    init() {
        let store = LensStore()
        let library = PhotoLibrary()
        _store = StateObject(wrappedValue: store)
        _library = State(initialValue: library)
        _camera = State(initialValue: CameraManager(store: store, library: library))
    }

    var body: some Scene {
        WindowGroup {
            CameraView()
                .environment(camera)
                .environment(library)
                .environmentObject(store)
                .preferredColorScheme(.dark)
        }
    }
}
