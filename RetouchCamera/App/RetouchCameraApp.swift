import SwiftUI

@main
internal struct RetouchCameraApp: App {
    @State private var store: NegativeStore = NegativeStore()
    @State private var camera: CameraController?

    internal init() {}

    internal var body: some Scene {
        WindowGroup {
            Group {
                if let camera {
                    CameraRootView(camera: camera, store: store)
                } else {
                    Color.black.ignoresSafeArea()
                }
            }
            .preferredColorScheme(.dark)
            .statusBarHidden(true)
            .onAppear {
                if camera == nil {
                    let ctrl = CameraController(store: store)
                    camera = ctrl
                    ctrl.start()
                }
            }
        }
    }
}
