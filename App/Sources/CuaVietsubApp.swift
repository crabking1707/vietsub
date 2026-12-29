import SwiftUI

@main
struct CuaVietsubApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var settings = AppSettings()
    @StateObject private var engine = VideoProcessingEngine()
    @StateObject private var storage = FileStorageManager.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(settings)
                .environmentObject(engine)
                .environmentObject(storage)
                .preferredColorScheme(.dark)
        }
        .onChange(of: scenePhase) { newPhase in
            switch newPhase {
            case .background:
                engine.handleAppDidEnterBackground()
            case .active:
                engine.handleAppDidBecomeActive()
            default:
                break
            }
        }
    }
}
