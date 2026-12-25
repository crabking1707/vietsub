import SwiftUI
import AVKit

struct LibraryView: View {
    @EnvironmentObject var storage: FileStorageManager

    @State private var selectedFolder: LibraryFolder = .completed
    @State private var searchText = ""
    @State private var isSelecting = false
    @State private var selectedIDs: Set<UUID> = []
    @State private var playingItem: SavedMediaItem?
    @State private var showDeleteAllConfirm = false
    @State private var toastMessage: String?

    var filteredItems: [SavedMediaItem] {
        let base = selectedFolder == .completed ? storage.completedVideos : storage.subtitleFiles
        if searchText.isEmpty { return base }
        return base.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Storage Header Card
                HStack(spacing: 12) {
                    Image(systemName: "iphone")
                        .font(.title2)
                        .foregroundStyle(.cyan)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Trên iPhone → Cua Vietsub")
                            .font(.subheadline.weight(.semibold))
                        Text("Đang dùng: \(ByteCountFormatter.string(fromByteCount: storage.totalUsedBytes, countStyle: .file)) • File tạm: \(ByteCountFormatter.string(fromByteCount: storage.tempCacheBytes, countStyle: .file))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if storage.tempCacheBytes > 0 {
                        Button("Dọn tạm") {
                            storage.clearTempCache()
                            showToast("Đã dọn sạch bộ nhớ tạm!")
                        }
                        .font(.caption.weight(.bold))
                        .buttonStyle(.bordered)
                        .tint(.orange)
                    }
                }
                .padding()
                .background(Color(.secondarySystemBackground))

                // Folder Picker
                Picker("Thư mục", selection: $selectedFolder) {
                    ForEach(LibraryFolder.allCases) { folder in
                        Label(folder.rawValue, systemImage: folder.icon).tag(folder)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 10)
                .onChange(of: selectedFolder) { _ in
                    selectedIDs.removeAll()
                }

                // Multi-select Bulk Delete Bar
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

                        Button(role: .destructive) {
                            let targets = filteredItems.filter { selectedIDs.contains($0.id) }
                            storage.deleteItems(targets)
                            selectedIDs.removeAll()
                            isSelecting = false
                            showToast("Đã xoá \(targets.count) mục!")
                        } label: {
                            Label("Xoá (\(selectedIDs.count))", systemImage: "trash.fill")
                                .font(.subheadline.weight(.bold))
                        }
                        .disabled(selectedIDs.isEmpty)
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                }

                // File List
                if filteredItems.isEmpty {
                    VStack(spacing: 12) {
                        Spacer()
                        Image(systemName: selectedFolder.icon)
                            .font(.system(size: 46))
                            .foregroundStyle(.secondary.opacity(0.6))
                        Text("Chưa có file trong \(selectedFolder.rawValue)")
                            .font(.headline)
                            .foregroundStyle(.secondary)
                        Text("Video sau khi xử lý sẽ tự lưu ở đây và hiện ngay trong app Tệp → Trên iPhone → Cua Vietsub.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 36)
                        Spacer()
                    }
                } else {
                    List {
                        ForEach(filteredItems) { item in
                            HStack(spacing: 12) {
                                if isSelecting {
                                    Image(systemName: selectedIDs.contains(item.id) ? "checkmark.circle.fill" : "circle")
                                        .font(.title3)
                                        .foregroundStyle(selectedIDs.contains(item.id) ? .red : .secondary)
                                }

                                ZStack {
                                    RoundedRectangle(cornerRadius: 10)
                                        .fill(selectedFolder == .completed ? Color.cyan.opacity(0.16) : Color.purple.opacity(0.16))
                                        .frame(width: 46, height: 46)
                                    Image(systemName: selectedFolder == .completed ? "play.rectangle.fill" : "doc.text.fill")
                                        .foregroundStyle(selectedFolder == .completed ? .cyan : .purple)
                                }

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.name)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(2)
                                    HStack(spacing: 8) {
                                        Text(item.formattedSize)
                                        if !item.formattedDuration.isEmpty {
                                            Text("• \(item.formattedDuration)")
                                        }
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }

                                Spacer()

                                if !isSelecting {
                                    Menu {
                                        if selectedFolder == .completed {
                                            Button {
                                                playingItem = item
                                            } label: {
                                                Label("Xem video", systemImage: "play.fill")
                                            }
                                            Button {
                                                Task {
                                                    do {
                                                        try await storage.saveToPhotos(videoURL: item.url)
                                                        showToast("Đã lưu vào Thư viện Ảnh!")
                                                    } catch {
                                                        showToast(error.localizedDescription)
                                                    }
                                                }
                                            } label: {
                                                Label("Lưu vào Ảnh", systemImage: "square.and.arrow.down")
                                            }
                                        }
                                        ShareLink(item: item.url) {
                                            Label("Chia sẻ / Gửi đi", systemImage: "square.and.arrow.up")
                                        }
                                        Button(role: .destructive) {
                                            storage.deleteItem(item)
                                            showToast("Đã xoá \(item.name)")
                                        } label: {
                                            Label("Xoá ngay", systemImage: "trash")
                                        }
                                    } label: {
                                        Image(systemName: "ellipsis.circle")
                                            .font(.title3)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if isSelecting {
                                    if selectedIDs.contains(item.id) {
                                        selectedIDs.remove(item.id)
                                    } else {
                                        selectedIDs.insert(item.id)
                                    }
                                } else if selectedFolder == .completed {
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
            .navigationTitle("Thư Viện iPhone")
            .searchable(text: $searchText, prompt: "Tìm video đã làm...")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !filteredItems.isEmpty {
                        Button(isSelecting ? "Xong" : "Chọn xoá") {
                            isSelecting.toggle()
                            selectedIDs.removeAll()
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if !filteredItems.isEmpty && !isSelecting {
                        Button(role: .destructive) {
                            showDeleteAllConfirm = true
                        } label: {
                            Image(systemName: "trash")
                                .foregroundStyle(.red)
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
    }

    private func showToast(_ msg: String) {
        toastMessage = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            if toastMessage == msg { toastMessage = nil }
        }
    }
}
