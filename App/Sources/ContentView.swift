import SwiftUI

struct ContentView: View {
    var body: some View {
        TabView {
            StudioView()
                .tabItem {
                    Label("Tạo Video", systemImage: "wand.and.stars")
                }

            LibraryView()
                .tabItem {
                    Label("Thư Viện", systemImage: "folder.fill")
                }

            SettingsView()
                .tabItem {
                    Label("Cài Đặt", systemImage: "slider.horizontal.3")
                }
        }
        .tint(.cyan)
    }
}
