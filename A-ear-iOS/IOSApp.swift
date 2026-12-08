import SwiftUI

@main
struct AearIOSApp: App {
    @StateObject private var controller = IOSController()

    var body: some Scene {
        WindowGroup {
            IOSRootView(controller: controller)
        }
    }
}
