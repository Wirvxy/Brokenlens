import SwiftUI

@main
struct BrokenLensApp: App {
    @StateObject private var store: LensStore
    @StateObject private var camera: CameraManager

    init() {
        let store = LensStore()
        _store = StateObject(wrappedValue: store)
        _camera = StateObject(wrappedValue: CameraManager(store: store))
    }

    var body: some Scene {
        WindowGroup {
            CameraView()
                .environmentObject(store)
                .environmentObject(camera)
                .preferredColorScheme(.dark)
        }
    }
}
