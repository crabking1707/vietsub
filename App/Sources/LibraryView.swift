import SwiftUI
import AVKit

struct LibraryView: View {
    @EnvironmentObject var storage: FileStorageManager

    @State private var selectedFolder: LibraryFolder = .completed
    @State private var searchText = ""
    @State private var isSelecting = false
    @State private var selectedIDs: Set<UUID> = []
    @State private var playingItem: SavedMediaItem?
    @State private var sharingItem: SavedMediaItem?
    @State private var showDeleteAllConfirm = false
    @State private var toastMessage: String?

    var filteredItems: [SavedMediaItem] {
        let base: [SavedMediaItem]
        switch selectedFolder {
        case .completed: base = storage.completedVideos
        case .tiktok: base = storage.tiktokVideos
        case .facebook: base = storage.facebookVideos
        case .downloaded: base = storage.downloadedVideos
        case .subtitles: base = storage.subtitleFiles
        }
        if searchText.isEmpty { return base }
        return base.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                // Clean Storage Info Card
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12)
                            .fill(Color.cyan.opacity(0.18))
                            .frame(width: 42, height: 42)
                        Image(systemName: "folder.fill")
                            .font(.title3)
                            .foregroundColor(.cyan)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Trên iPhone → Cua Vietsub")
                            .font(.subheadline.weight(.bold))
                        Text("Tổng: \(ByteCountFormatter.string(fromByteCount: storage.totalUsedBytes, countStyle: .file)) • Tạm: \(ByteCountFormatter.string(fromByteCount: storage.tempCacheBytes, countStyle: .file))")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    if storage.tempCacheBytes > 0 {
                        Button("Dọn tạm") {
                            storage.clearTempCache()
                            showToast("Đã dọn sạch bộ nhớ tạm!")
                        }
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.orange.opacity(0.2))
                        .foregroundColor(.orange)
                        .clipShape(Capsule())
                    }
                }
                .padding(14)
                .background(Color(UIColor.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .padding(.horizontal, 16)
                .padding(.top, 8)

                // Folder Switcher
                Picker("Thư mục", selection: $selectedFolder) {
                    ForEach(LibraryFolder.allCases) { folder in
                        Text(folder.rawValue).tag(folder)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .onChange(of: selectedFolder) { _ in
                    selectedIDs.removeAll()
                }

                // Multi-select Delete Bar
                if isSelecting {
                    HStack {
                        Button(selectedIDs.count == filteredItems.count ? "Bỏ chọn hết" : "Chọn tất cả") {
                            if selectedIDs.count == filteredItems.count {
                                selectedIDs.removeAll()
                            } else {
                                selectedIDs = Set(filteredItems.map(\.id))
                            }
                        }
                        .font(.subheadline.weight(.semibold))

                        Spacer()

                        Button {
                            let targets = filteredItems.filter { selectedIDs.contains($0.id) }
                            storage.deleteItems(targets)
                            selectedIDs.removeAll()
                            isSelecting = false
                            showToast("Đã xoá \(targets.count) mục!")
                        } label: {
                            Label("Xoá (\(selectedIDs.count))", systemImage: "trash.fill")
                                .font(.subheadline.weight(.bold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(selectedIDs.isEmpty ? Color.gray.opacity(0.2) : Color.red.opacity(0.2))
                                .foregroundColor(selectedIDs.isEmpty ? .secondary : .red)
                                .clipShape(Capsule())
                        }
                        .disabled(selectedIDs.isEmpty)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                }

                // File List
                if filteredItems.isEmpty {
                    VStack(spacing: 12) {
                        Spacer()
                        Image(systemName: selectedFolder.icon)
                            .font(.system(size: 46))
                            .foregroundColor(.secondary.opacity(0.5))
                        Text("Chưa có file trong \(selectedFolder.rawValue)")
                            .font(.headline)
                            .foregroundColor(.secondary)
                        Text("Video đã xử lý tự động lưu tại đây và hiện ngay trong app Tệp trên iPhone.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 36)
                        Spacer()
                    }
                } else {
                    List {
                        ForEach(filteredItems) { item in
                            MediaRowCard(
                                item: item,
                                isSelecting: isSelecting,
                                isSelected: selectedIDs.contains(item.id),
                                onPlay: { playingItem = item },
                                onShare: { sharingItem = item },
                                onSavePhotos: {
                                    Task {
                                        do {
                                            try await storage.saveToPhotos(videoURL: item.url)
                                            showToast("Đã lưu vào Thư viện Ảnh!")
                                        } catch {
                                            showToast(error.localizedDescription)
                                        }
                                    }
                                },
                                onSendToStudio: {
                                    storage.pendingStudioVideoURL = item.url
                                    storage.selectedTab = 0
                                },
                                onDelete: {
                                    storage.deleteItem(item)
                                    showToast("Đã xoá!")
                                }
                            )
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if isSelecting {
                                    if selectedIDs.contains(item.id) { selectedIDs.remove(item.id) }
                                    else { selectedIDs.insert(item.id) }
                                } else if item.folder == .completed || item.folder == .downloaded || item.folder == .tiktok || item.folder == .facebook {
                                    playingItem = item
                                }
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    storage.deleteItem(item)
                                    showToast("Đã xoá!")
                                } label: {
                                    Label("Xoá", systemImage: "trash.fill")
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Thư Viện")
            .searchable(text: $searchText, prompt: "Tìm video đã làm...")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if !filteredItems.isEmpty {
                        Button(isSelecting ? "Xong" : "Chọn xoá") {
                            isSelecting.toggle()
                            selectedIDs.removeAll()
                        }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if !filteredItems.isEmpty && !isSelecting {
                        Button {
                            showDeleteAllConfirm = true
                        } label: {
                            Image(systemName: "trash")
                                .foregroundColor(.red)
                        }
                    }
                }
            }
            .confirmationDialog("Xoá toàn bộ \(selectedFolder.rawValue)?", isPresented: $showDeleteAllConfirm, titleVisibility: .visible) {
                Button("Xoá tất cả (\(filteredItems.count) mục)", role: .destructive) {
                    storage.deleteAll(in: selectedFolder)
                    showToast("Đã dọn sạch thư mục!")
                }
                Button("Hủy", role: .cancel) {}
            }
            .sheet(item: $playingItem) { item in
                VideoPlayer(player: AVPlayer(url: item.url))
                    .ignoresSafeArea()
            }
            .sheet(item: $sharingItem) { item in
                ShareSheet(items: [item.url])
            }
            .overlay(alignment: .bottom) {
                if let toast = toastMessage {
                    Text(toast)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial)
                        .clipShape(Capsule())
                        .padding(.bottom, 18)
                }
            }
            .onAppear { storage.refresh() }
        }
        .navigationViewStyle(.stack)
    }

    private func showToast(_ msg: String) {
        toastMessage = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            if toastMessage == msg { toastMessage = nil }
        }
    }
}

struct MediaRowCard: View {
    let item: SavedMediaItem
    let isSelecting: Bool
    let isSelected: Bool
    let onPlay: () -> Void
    let onShare: () -> Void
    let onSavePhotos: () -> Void
    let onSendToStudio: () -> Void
    let onDelete: () -> Void

    @State private var thumb: UIImage?

    var body: some View {
        HStack(spacing: 12) {
            if isSelecting {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundColor(isSelected ? .red : .secondary)
            }

            ZStack {
                if let thumb {
                    Image(uiImage: thumb)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 68, height: 46)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    let isVideo = (item.folder == .completed || item.folder == .downloaded || item.folder == .tiktok || item.folder == .facebook)
                    let tint: Color = item.folder == .completed ? .cyan : (item.folder == .tiktok ? .pink : (item.folder == .facebook ? .blue : (item.folder == .downloaded ? .green : .purple)))
                    RoundedRectangle(cornerRadius: 8)
                        .fill(tint.opacity(0.16))
                        .frame(width: 68, height: 46)
                    Image(systemName: item.folder == .tiktok ? "music.note.tv.fill" : (item.folder == .facebook ? "globe" : (isVideo ? "play.rectangle.fill" : "doc.text.fill")))
                        .foregroundColor(tint)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(item.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                HStack(spacing: 6) {
                    Text(item.formattedSize)
                    if !item.formattedDuration.isEmpty {
                        Text("• \(item.formattedDuration)")
                    }
                }
                .font(.caption)
                .foregroundColor(.secondary)
            }

            Spacer()

            if !isSelecting {
                HStack(spacing: 10) {
                    Button(action: onShare) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.subheadline)
                            .foregroundColor(.cyan)
                    }
                    .buttonStyle(.plain)

                    Button(action: onDelete) {
                        Image(systemName: "trash")
                            .font(.subheadline)
                            .foregroundColor(.red)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.vertical, 4)
        .contextMenu {
            if item.folder == .completed || item.folder == .downloaded || item.folder == .tiktok || item.folder == .facebook {
                Button(action: onPlay) { Label("Xem video", systemImage: "play.fill") }
                if item.folder == .downloaded {
                    Button(action: onSendToStudio) { Label("Đưa vào Tạo Video", systemImage: "wand.and.stars") }
                }
                Button(action: onSavePhotos) { Label("Lưu vào Ảnh", systemImage: "square.and.arrow.down") }
            }
            Button(action: onShare) { Label("Chia sẻ", systemImage: "square.and.arrow.up") }
            Button(role: .destructive, action: onDelete) { Label("Xoá ngay", systemImage: "trash") }
        }
        .task {
            if (item.folder == .completed || item.folder == .downloaded || item.folder == .tiktok || item.folder == .facebook) && thumb == nil {
                thumb = await ThumbnailHelper.generateThumbnail(for: item.url)
            }
        }
    }
}
