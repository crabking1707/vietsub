import SwiftUI
import UniformTypeIdentifiers
import AVKit

struct StudioView: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var engine: VideoProcessingEngine
    @EnvironmentObject var storage: FileStorageManager

    @State private var selectedVideoURL: URL?
    @State private var videoThumbnail: UIImage?
    @State private var videoDurationText = ""
    @State private var videoSizeText = ""
    @State private var showPhotoPicker = false
    @State private var showFileImporter = false
    @State private var showPlayer = false
    @State private var showShare = false

    var body: some View {
        NavigationView {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 16) {
                    // Clean Header
                    HStack(alignment: .center) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Cua Vietsub")
                                .font(.system(size: 26, weight: .bold, design: .rounded))
                            Text("Dịch tự động • Làm mờ sub • Lồng tiếng AI")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Text(engine.isProcessing ? "Đang chạy" : "Sẵn sàng")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(engine.isProcessing ? Color.orange.opacity(0.2) : Color.green.opacity(0.18))
                            .foregroundColor(engine.isProcessing ? .orange : .green)
                            .clipShape(Capsule())
                    }

                    // Unified Preview & Drop Card (16:9 Real Thumbnail + Live Watermark & Blur Bar!)
                    ZStack {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(Color(UIColor.secondarySystemBackground))
                            .overlay(
                                RoundedRectangle(cornerRadius: 20, style: .continuous)
                                    .stroke(selectedVideoURL != nil ? Color.cyan.opacity(0.65) : Color.gray.opacity(0.25), lineWidth: 1.5)
                            )

                        if let thumb = videoThumbnail {
                            Image(uiImage: thumb)
                                .resizable()
                                .scaledToFill()
                                .frame(height: 196)
                                .clipped()
                                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                                .overlay(liveStyleOverlay)
                        } else {
                            VStack(spacing: 10) {
                                Image(systemName: "film.circle.fill")
                                    .font(.system(size: 46))
                                    .foregroundColor(.cyan)
                                Text("Chọn video để tự động làm hết")
                                    .font(.headline)
                                Text("Hỗ trợ mượt video dài 1 – 2+ tiếng")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .frame(height: 196)
                        }
                    }
                    .frame(height: 196)

                    // Selected Video Info Pill
                    if let url = selectedVideoURL {
                        HStack(spacing: 10) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.green)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(url.lastPathComponent)
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                Text("\(videoDurationText) • \(videoSizeText)")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if !engine.isProcessing {
                                Button {
                                    selectedVideoURL = nil
                                    videoThumbnail = nil
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color(UIColor.secondarySystemBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }

                    // Two Crisp Pick Buttons
                    HStack(spacing: 12) {
                        Button {
                            showPhotoPicker = true
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "photo.on.rectangle.angled")
                                Text("Từ Ảnh")
                                    .fontWeight(.semibold)
                            }
                            .font(.subheadline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(Color.blue.opacity(0.18))
                            .foregroundColor(.cyan)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .disabled(engine.isProcessing)

                        Button {
                            showFileImporter = true
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "folder.fill")
                                Text("Từ Tệp")
                                    .fontWeight(.semibold)
                            }
                            .font(.subheadline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(Color.purple.opacity(0.20))
                            .foregroundColor(.purple)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .disabled(engine.isProcessing)
                    }

                    // Quick YouTube Title & Thumbnail Card (Tập X | Tên Truyện | Cua vietsub)
                    if !engine.isProcessing {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Image(systemName: "play.rectangle.fill")
                                    .foregroundColor(.red)
                                Text("Tiêu đề & Thumbnail YouTube")
                                    .font(.caption.weight(.bold))
                                    .foregroundColor(.secondary)
                                Spacer()
                                Picker("Kiểu ảnh bìa", selection: $settings.thumbnailStyle) {
                                    Text("Đỏ Hồng").tag(ThumbnailStyle.crimsonPink.rawValue)
                                    Text("Xanh Ngọc").tag(ThumbnailStyle.neonEmerald.rawValue)
                                }
                                .pickerStyle(.menu)
                                .font(.caption.weight(.semibold))
                            }

                            HStack(spacing: 8) {
                                TextField("Số tập (VD: 1-21)", text: $settings.youtubeEpisode)
                                    .font(.subheadline)
                                    .padding(9)
                                    .background(Color(UIColor.tertiarySystemBackground))
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .frame(width: 120)

                                TextField("Tên truyện (để trống = tự tạo)", text: $settings.youtubeSeriesTitle)
                                    .font(.subheadline)
                                    .padding(9)
                                    .background(Color(UIColor.tertiarySystemBackground))
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }

                            let epPreview = settings.youtubeEpisode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "1" : settings.youtubeEpisode.trimmingCharacters(in: .whitespacesAndNewlines)
                            let namePreview = settings.youtubeSeriesTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Tự tạo theo nội dung video" : settings.youtubeSeriesTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                            let brandPreview = settings.watermarkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Cua vietsub" : settings.watermarkText.trimmingCharacters(in: .whitespacesAndNewlines)
                            Text("Mẫu: Tập \(epPreview) | \(namePreview) | \(brandPreview)")
                                .font(.caption2)
                                .foregroundColor(.cyan)
                                .lineLimit(1)
                        }
                        .padding(12)
                        .background(Color(UIColor.secondarySystemBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }

                    // Main Action OR Live Progress Card
                    if engine.isProcessing {
                        VStack(spacing: 12) {
                            HStack {
                                Text(engine.stage.rawValue)
                                    .font(.subheadline.weight(.bold))
                                Spacer()
                                Text("\(Int(engine.progress * 100))%")
                                    .font(.headline.monospacedDigit())
                                    .foregroundColor(.cyan)
                            }

                            ProgressView(value: engine.progress)
                                .tint(.cyan)

                            // 4 Step Indicator Pills
                            HStack(spacing: 6) {
                                stepBadge("1. Thoại", active: engine.stage.stepIndex >= 1)
                                stepBadge("2. Dịch", active: engine.stage.stepIndex >= 2)
                                stepBadge("3. Giọng", active: engine.stage.stepIndex >= 3)
                                stepBadge("4. Xuất", active: engine.stage.stepIndex >= 4)
                            }

                            if !engine.currentChunkInfo.isEmpty {
                                Text(engine.currentChunkInfo)
                                    .font(.caption.weight(.medium))
                                    .foregroundColor(.cyan)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }

                            Text(engine.statusDetail)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            Button {
                                engine.cancel()
                            } label: {
                                Text("Dừng xử lý")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .background(Color.red.opacity(0.18))
                                    .foregroundColor(.red)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                            }
                        }
                        .padding(16)
                        .background(Color(UIColor.secondarySystemBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    } else {
                        Button {
                            if let url = selectedVideoURL {
                                engine.startProcessing(videoURL: url, settings: settings)
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "wand.and.stars")
                                    .font(.headline)
                                Text("Bắt Đầu Dịch & Lồng Tiếng")
                                    .font(.headline)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                            .background(
                                LinearGradient(
                                    colors: selectedVideoURL != nil ? [.cyan, .blue] : [Color.gray.opacity(0.3), Color.gray.opacity(0.3)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .foregroundColor(selectedVideoURL != nil ? .white : .secondary)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                        .disabled(selectedVideoURL == nil)
                    }

                    // Success Result Card
                    if let _ = engine.lastOutputURL, engine.stage == .completed {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Image(systemName: "checkmark.seal.fill")
                                    .foregroundColor(.green)
                                Text("Xong rồi! Đã lưu vào Trên iPhone → Cua Vietsub")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundColor(.green)
                            }
                            HStack(spacing: 10) {
                                Button {
                                    showPlayer = true
                                } label: {
                                    Label("Xem video", systemImage: "play.fill")
                                        .font(.subheadline.weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 10)
                                        .background(Color.green)
                                        .foregroundColor(.black)
                                        .clipShape(RoundedRectangle(cornerRadius: 12))
                                }
                                Button {
                                    showShare = true
                                } label: {
                                    Label("Chia sẻ", systemImage: "square.and.arrow.up")
                                        .font(.subheadline.weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 10)
                                        .background(Color(UIColor.tertiarySystemBackground))
                                        .foregroundColor(.primary)
                                        .clipShape(RoundedRectangle(cornerRadius: 12))
                                }
                            }
                        }
                        .padding(14)
                        .background(Color.green.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }

                    // Error Banner
                    if let err = engine.errorMessage {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.red)
                            Text(err)
                                .font(.caption)
                                .foregroundColor(.red)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 20)
            }
            .navigationBarHidden(true)
            .sheet(isPresented: $showPhotoPicker) {
                VideoPhotoPicker(
                    onPick: { url in handlePickedVideo(url) },
                    onError: { msg in engine.errorMessage = msg }
                )
            }
            .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.movie, .mpeg4Movie, .quickTimeMovie]) { result in
                if case .success(let url) = result {
                    copyFileToTemp(url: url)
                }
            }
            .sheet(isPresented: $showPlayer) {
                if let outURL = engine.lastOutputURL {
                    VideoPlayer(player: AVPlayer(url: outURL))
                        .ignoresSafeArea()
                }
            }
            .sheet(isPresented: $showShare) {
                if let outURL = engine.lastOutputURL {
                    ShareSheet(items: [outURL])
                }
            }
        }
        .navigationViewStyle(.stack)
        .onChange(of: storage.pendingStudioVideoURL) { newURL in
            if let u = newURL {
                handlePickedVideo(u)
                storage.pendingStudioVideoURL = nil
            }
        }
        .onAppear {
            if let u = storage.pendingStudioVideoURL {
                handlePickedVideo(u)
                storage.pendingStudioVideoURL = nil
            }
        }
    }

    private var liveStyleOverlay: some View {
        VStack {
            HStack {
                if settings.showWatermark && !settings.watermarkText.isEmpty {
                    Text(settings.watermarkText)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.white)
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
                    .overlay(Capsule().fill(Color.black.opacity(0.32)))
                    .frame(height: 28)
                    .padding(.horizontal, 18)
                Text("PHỤ ĐỀ TIẾNG VIỆT SẼ HIỆN Ở ĐÂY")
                    .font(.system(size: 10.5, weight: .heavy).italic())
                    .foregroundColor(.white)
                    .shadow(color: .black, radius: 1.5)
                    .lineLimit(1)
                    .padding(.horizontal, 24)
            }
            .padding(.bottom, 10)
        }
    }

    private func stepBadge(_ title: String, active: Bool) -> some View {
        Text(title)
            .font(.caption2.weight(.semibold))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .background(active ? Color.cyan.opacity(0.22) : Color.gray.opacity(0.15))
            .foregroundColor(active ? .cyan : .secondary)
            .clipShape(Capsule())
    }

    private func copyFileToTemp(url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let dest = storage.tempFolderURL.appendingPathComponent("input_\(UUID().uuidString.prefix(6))_\(url.lastPathComponent)")
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.copyItem(at: url, to: dest)
            handlePickedVideo(dest)
        } catch {
            engine.errorMessage = "Không thể đọc tệp: \(error.localizedDescription)"
        }
    }

    private func handlePickedVideo(_ url: URL) {
        engine.errorMessage = nil
        selectedVideoURL = url
        Task {
            let asset = AVURLAsset(url: url)
            let dur = (try? await asset.load(.duration).seconds) ?? 0
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            let thumb = await ThumbnailHelper.generateThumbnail(for: url)
            let h = Int(dur) / 3600
            let m = (Int(dur) % 3600) / 60
            let s = Int(dur) % 60
            let durStr = h > 0 ? "\(h)g \(m)p \(s)s" : "\(m)p \(s)s"
            let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
            await MainActor.run {
                self.videoThumbnail = thumb
                self.videoDurationText = durStr
                self.videoSizeText = sizeStr
            }
        }
    }
}
