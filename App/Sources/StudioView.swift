import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import AVKit

struct StudioView: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var engine: VideoProcessingEngine
    @EnvironmentObject var storage: FileStorageManager

    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var selectedVideoURL: URL?
    @State private var showFileImporter = false
    @State private var showPlayer = false
    @State private var videoInfoText = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    // Header Banner
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Cua Vietsub Studio")
                                .font(.title2.bold())
                            Text("Tự động dịch, làm mờ sub gốc & lồng tiếng AI")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "sparkles.tv.fill")
                            .font(.title)
                            .foregroundStyle(.cyan)
                    }
                    .padding(.horizontal, 4)

                    // Drop / Pick Video Card
                    VStack(spacing: 14) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 20)
                                .fill(Color(.secondarySystemBackground))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 20)
                                        .strokeBorder(
                                            selectedVideoURL != nil ? Color.cyan : Color.gray.opacity(0.35),
                                            style: StrokeStyle(lineWidth: 1.5, dash: selectedVideoURL != nil ? [] : [8])
                                        )
                                )
                                .frame(height: 175)

                            VStack(spacing: 10) {
                                Image(systemName: selectedVideoURL != nil ? "checkmark.circle.fill" : "video.badge.plus")
                                    .font(.system(size: 42))
                                    .foregroundStyle(selectedVideoURL != nil ? .green : .cyan)

                                if let url = selectedVideoURL {
                                    Text(url.lastPathComponent)
                                        .font(.headline)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.center)
                                        .padding(.horizontal)
                                    if !videoInfoText.isEmpty {
                                        Text(videoInfoText)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                } else {
                                    Text("Ném video vào đây để tự động làm hết")
                                        .font(.headline)
                                    Text("Hỗ trợ video dài 1 - 2+ tiếng mượt mà (tự chia đoạn)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }

                        // Pick buttons (Photos & Files)
                        HStack(spacing: 12) {
                            PhotosPicker(selection: $selectedPhotoItem, matching: .videos) {
                                Label("Từ Thư Viện Ảnh", systemImage: "photo.on.rectangle")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                                    .background(Color.cyan.opacity(0.15))
                                    .foregroundStyle(.cyan)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                            }
                            .disabled(engine.isProcessing)

                            Button {
                                showFileImporter = true
                            } label: {
                                Label("Từ Tệp iPhone", systemImage: "folder.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                                    .background(Color.indigo.opacity(0.18))
                                    .foregroundStyle(.indigo)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                            }
                            .disabled(engine.isProcessing)
                        }
                    }

                    // Quick Preview of Style ("Cua vietsub" + Blur Pill)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Xem trước phong cách xuất")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)

                        ZStack {
                            LinearGradient(colors: [Color(white: 0.14), Color(white: 0.22)], startPoint: .topLeading, endPoint: .bottomTrailing)
                                .frame(height: 115)
                                .clipShape(RoundedRectangle(cornerRadius: 14))

                            VStack {
                                HStack {
                                    if settings.showWatermark && !settings.watermarkText.isEmpty {
                                        Text(settings.watermarkText)
                                            .font(.system(size: 14, weight: .bold))
                                            .foregroundStyle(.white)
                                            .shadow(color: .black, radius: 2, x: 1, y: 1)
                                            .padding(.leading, 12)
                                            .padding(.top, 10)
                                    }
                                    Spacer()
                                }
                                Spacer()
                                ZStack {
                                    Capsule()
                                        .fill(.ultraThinMaterial)
                                        .overlay(Capsule().fill(Color.black.opacity(0.28)))
                                        .frame(height: 28)
                                        .padding(.horizontal, 16)
                                    Text("LỜI PHÁT BIỂU CỦA HÀN BỐI THÁP ĐÃ CÓ HIỆU QUẢ")
                                        .font(.system(size: 10.5, weight: .heavy).italic())
                                        .foregroundStyle(.white)
                                        .shadow(color: .black, radius: 1.5)
                                        .lineLimit(1)
                                        .padding(.horizontal, 24)
                                }
                                .padding(.bottom, 10)
                            }
                        }
                    }

                    // Action / Progress Card
                    if engine.isProcessing {
                        VStack(spacing: 12) {
                            HStack {
                                Text(engine.stage.rawValue)
                                    .font(.headline)
                                Spacer()
                                Text("\(Int(engine.progress * 100))%")
                                    .font(.headline.monospacedDigit())
                                    .foregroundStyle(.cyan)
                            }
                            ProgressView(value: engine.progress)
                                .tint(.cyan)
                            if !engine.currentChunkInfo.isEmpty {
                                Text(engine.currentChunkInfo)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.cyan)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            Text(engine.statusDetail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            Button(role: .destructive) {
                                engine.cancel()
                            } label: {
                                Label("Hủy xử lý", systemImage: "xmark.circle.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding()
                        .background(Color(.secondarySystemBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                    } else {
                        Button {
                            if let url = selectedVideoURL {
                                engine.startProcessing(videoURL: url, settings: settings)
                            }
                        } label: {
                            HStack {
                                Image(systemName: "wand.and.stars")
                                Text("Bắt Đầu Tự Động Làm Hết")
                                    .fontWeight(.bold)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                            .background(selectedVideoURL != nil ? Color.cyan : Color.gray.opacity(0.35))
                            .foregroundStyle(selectedVideoURL != nil ? .black : .secondary)
                            .clipShape(RoundedRectangle(cornerRadius: 16))
                        }
                        .disabled(selectedVideoURL == nil)
                    }

                    // Completed Result Banner
                    if let outURL = engine.lastOutputURL, engine.stage == .completed {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("Xong rồi! Đã lưu vào Trên iPhone → Cua Vietsub", systemImage: "checkmark.seal.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.green)

                            HStack(spacing: 10) {
                                Button {
                                    showPlayer = true
                                } label: {
                                    Label("Xem ngay", systemImage: "play.fill")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.green)

                                ShareLink(item: outURL) {
                                    Label("Chia sẻ", systemImage: "square.and.arrow.up")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        .padding()
                        .background(Color.green.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                    }

                    if let err = engine.errorMessage {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .padding()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.red.opacity(0.12))
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                }
                .padding()
            }
            .navigationBarTitleDisplayMode(.inline)
            .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.movie, .mpeg4Movie, .quickTimeMovie]) { result in
                if case .success(let url) = result {
                    copyInputToTemp(url: url)
                }
            }
            .onChange(of: selectedPhotoItem) { newItem in
                guard let newItem else { return }
                Task {
                    if let movie = try? await newItem.loadTransferable(type: VideoTransferable.self) {
                        await MainActor.run {
                            self.selectedVideoURL = movie.url
                            self.loadVideoMeta(url: movie.url)
                        }
                    }
                }
            }
            .sheet(isPresented: $showPlayer) {
                if let outURL = engine.lastOutputURL {
                    VideoPlayer(player: AVPlayer(url: outURL))
                        .ignoresSafeArea()
                }
            }
        }
    }

    private func copyInputToTemp(url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let dest = storage.tempFolderURL.appendingPathComponent("input_\(url.lastPathComponent)")
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.copyItem(at: url, to: dest)
            selectedVideoURL = dest
            loadVideoMeta(url: dest)
        } catch {
            engine.errorMessage = "Không thể đọc file: \(error.localizedDescription)"
        }
    }

    private func loadVideoMeta(url: URL) {
        Task {
            let asset = AVURLAsset(url: url)
            let dur = (try? await asset.load(.duration).seconds) ?? 0
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
            let mins = Int(dur) / 60
            let secs = Int(dur) % 60
            await MainActor.run {
                videoInfoText = "Thời lượng: \(mins)p \(secs)s • Dung lượng: \(sizeStr)"
            }
        }
    }
}

struct VideoTransferable: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let copy = FileStorageManager.shared.tempFolderURL
                .appendingPathComponent("picked_\(UUID().uuidString.prefix(6))_\(received.file.lastPathComponent)")
            try? FileManager.default.removeItem(at: copy)
            try FileManager.default.copyItem(at: received.file, to: copy)
            return Self(url: copy)
        }
    }
}
