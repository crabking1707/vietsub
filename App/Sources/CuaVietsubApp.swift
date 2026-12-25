import SwiftUI

@main
struct CuaVietsubApp: App {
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
    }
}
