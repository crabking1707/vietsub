import SwiftUI

struct ContentView: View {
    @EnvironmentObject var storage: FileStorageManager

    var body: some View {
        TabView(selection: $storage.selectedTab) {
            StudioView()
                .tabItem {
                    Label("Tạo Video", systemImage: "wand.and.stars")
                }
                .tag(0)

            DouyinBrowserView()
                .tabItem {
                    Label("Douyin • Bili", systemImage: "play.tv.fill")
                }
                .tag(1)

            LibraryView()
                .tabItem {
                    Label("Thư Viện", systemImage: "folder.fill")
                }
                .tag(2)

            SettingsView()
                .tabItem {
                    Label("Cài Đặt", systemImage: "slider.horizontal.3")
                }
                .tag(3)
        }
        .tint(.cyan)
    }
}
