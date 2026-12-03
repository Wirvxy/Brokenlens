import SwiftUI

@main
struct BrokenLensApp: App {
    @StateObject private var store: LensStore
    @State private var camera: CameraManager

    init() {
        let store = LensStore()
        _store = StateObject(wrappedValue: store)
        _camera = State(initialValue: CameraManager(store: store))
    }

    var body: some Scene {
        WindowGroup {
            CameraView()
                .environment(camera)
                .environmentObject(store)
                .preferredColorScheme(.dark)
        }
    }
}
