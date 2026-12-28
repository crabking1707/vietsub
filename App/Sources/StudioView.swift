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
    @State private var showDownloadedPicker = false
    @State private var isDropTargeted = false
    @State private var showThumbPreview = false
    @State private var previewThumbImage: UIImage?
    @State private var isGeneratingPreviewThumb = false
    @State private var thumbAIStatusText: String = ""
    @State private var thumbUsedRealAI: Bool = false
    @State private var thumbFrameSeed: Int = 0
    @State private var customThumbPhoto: UIImage? = nil
    @State private var showThumbPhotoPicker = false
    @State private var showPlayer = false
    @State private var showShare = false
    @State private var showTikTokShare = false
    @State private var copiedTikTokCaption: Bool = false
    @State private var showMusicSheet = false
    @State private var showAudioImporter = false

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
                            .fill(isDropTargeted ? Color.cyan.opacity(0.14) : Color(UIColor.secondarySystemBackground))
                            .overlay(
                                RoundedRectangle(cornerRadius: 20, style: .continuous)
                                    .stroke(
                                        isDropTargeted ? Color.cyan : (selectedVideoURL != nil ? Color.cyan.opacity(0.65) : Color.gray.opacity(0.25)),
                                        style: StrokeStyle(lineWidth: isDropTargeted ? 3 : 1.5, dash: isDropTargeted ? [8, 6] : [])
                                    )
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
                                Text(isDropTargeted ? "Thả video vào đây ngay!" : "Kéo thả video vào đây hoặc chọn bên dưới")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .frame(height: 196)
                        }
                    }
                    .frame(height: 196)
                    .onDrop(of: [UTType.movie, UTType.video, UTType.mpeg4Movie, UTType.quickTimeMovie, UTType.fileURL, UTType.item], isTargeted: $isDropTargeted) { providers in
                        handleDroppedProviders(providers)
                    }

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

                    // Three Crisp Pick Buttons: Từ Ảnh | Từ Tệp | Đã Tải
                    HStack(spacing: 10) {
                        Button {
                            showPhotoPicker = true
                        } label: {
                            HStack(spacing: 6) {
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
                            HStack(spacing: 6) {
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

                        Button {
                            storage.refresh()
                            showDownloadedPicker = true
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.down.circle.fill")
                                Text("Đã Tải")
                                    .fontWeight(.semibold)
                            }
                            .font(.subheadline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(Color.green.opacity(0.18))
                            .foregroundColor(.green)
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
                                Text("Tiêu đề & Thumbnail (YouTube + TikTok)")
                                    .font(.caption.weight(.bold))
                                    .foregroundColor(.secondary)
                                Spacer()
                                Picker("Kiểu ảnh bìa", selection: $settings.thumbnailStyle) {
                                    ForEach(ThumbnailStyle.allCases) { st in
                                        Text(st.shortName).tag(st.rawValue)
                                    }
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
                            HStack(spacing: 8) {
                                Text("Mẫu: Tập \(epPreview) | \(namePreview) | \(brandPreview)")
                                    .font(.caption2)
                                    .foregroundColor(.cyan)
                                    .lineLimit(1)
                                Spacer()
                                if selectedVideoURL != nil {
                                    Button {
                                        generateLiveThumbnailPreview()
                                    } label: {
                                        HStack(spacing: 4) {
                                            if isGeneratingPreviewThumb {
                                                ProgressView().scaleEffect(0.7)
                                            } else {
                                                Image(systemName: "photo.badge.arrow.down")
                                            }
                                            Text(customThumbPhoto != nil || thumbFrameSeed > 0 ? "Đổi bìa" : "Xem / Đổi bìa")
                                        }
                                        .font(.caption2.weight(.bold))
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 5)
                                        .background(Color.cyan.opacity(0.18))
                                        .foregroundColor(.cyan)
                                        .clipShape(Capsule())
                                    }
                                    .disabled(isGeneratingPreviewThumb)
                                }
                            }
                        }
                        .padding(12)
                        .background(Color(UIColor.secondarySystemBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                        // Background Music Embed Card (Multi-Track Ordered + Auto-Loop + Volume Slider)
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 8) {
                                Image(systemName: "music.note.list")
                                    .foregroundColor(.pink)
                                Text("Nhúng Nhạc Nền")
                                    .font(.caption.weight(.bold))
                                    .foregroundColor(.secondary)

                                if settings.enableCustomMusic && !settings.selectedMusicTracks.isEmpty {
                                    Text("\(settings.selectedMusicTracks.count) bài • \(Int(settings.customMusicVolume * 100))%")
                                        .font(.caption2.weight(.bold))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(Color.pink.opacity(0.18))
                                        .foregroundColor(.pink)
                                        .clipShape(Capsule())
                                }

                                Spacer()

                                Button {
                                    showMusicSheet = true
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "plus.circle.fill")
                                        Text(settings.selectedMusicTracks.isEmpty ? "Chọn nhạc" : "Đổi nhạc")
                                    }
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(Color.pink.opacity(0.18))
                                    .foregroundColor(.pink)
                                    .clipShape(Capsule())
                                }

                                Toggle("", isOn: $settings.enableCustomMusic)
                                    .labelsHidden()
                                    .tint(.pink)
                                    .onChange(of: settings.enableCustomMusic) { isOn in
                                        if isOn && settings.selectedMusicTracks.isEmpty {
                                            settings.selectedMusicTracks = BackgroundMusicTrack.bundledPresets
                                        }
                                    }
                            }

                            if settings.enableCustomMusic {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack(spacing: 8) {
                                        Image(systemName: "speaker.fill")
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                        Slider(value: $settings.customMusicVolume, in: 0.0...1.0, step: 0.02)
                                            .tint(.pink)
                                        Image(systemName: "speaker.wave.3.fill")
                                            .font(.caption2)
                                            .foregroundColor(.pink)
                                        Text("\(Int(settings.customMusicVolume * 100))%")
                                            .font(.caption.monospacedDigit().weight(.semibold))
                                            .frame(width: 38, alignment: .trailing)
                                    }

                                    let tracks = settings.selectedMusicTracks
                                    if tracks.isEmpty {
                                        Text("Chưa chọn bài nhạc nào — bấm 'Chọn nhạc' để thêm.")
                                            .font(.caption2)
                                            .foregroundColor(.orange)
                                    } else {
                                        let summary = tracks.enumerated().map { "\($0.offset + 1). \($0.element.title)" }.joined(separator: "  →  ")
                                        Text("Thứ tự phát (tự lặp khi hết): \(summary)")
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                            }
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
                                engine.startProcessing(
                                    videoURL: url,
                                    settings: settings,
                                    customThumbnailImage: customThumbPhoto,
                                    thumbnailFrameSeed: thumbFrameSeed
                                )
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
                            HStack(alignment: .top) {
                                Image(systemName: "checkmark.seal.fill")
                                    .foregroundColor(.green)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Xong rồi! Đã lưu vào Trên iPhone → Cua Vietsub")
                                        .font(.footnote.weight(.semibold))
                                        .foregroundColor(.green)
                                    if !engine.statusDetail.isEmpty {
                                        Text(engine.statusDetail)
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                    }
                                }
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
                            HStack(spacing: 8) {
                                Button {
                                    if !engine.lastSharedCaption.isEmpty {
                                        UIPasteboard.general.string = engine.lastSharedCaption
                                    }
                                    showTikTokShare = true
                                } label: {
                                    Label("Đăng TikTok (Outro)", systemImage: "music.note.tv.fill")
                                        .font(.subheadline.weight(.bold))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 10)
                                        .background(Color.pink.opacity(0.22))
                                        .foregroundColor(.pink)
                                        .clipShape(RoundedRectangle(cornerRadius: 12))
                                }

                                Button {
                                    if !engine.lastSharedCaption.isEmpty {
                                        UIPasteboard.general.string = engine.lastSharedCaption
                                        copiedTikTokCaption = true
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                                            copiedTikTokCaption = false
                                        }
                                    }
                                } label: {
                                    Label(copiedTikTokCaption ? "Đã copy!" : "Copy mô tả", systemImage: copiedTikTokCaption ? "checkmark" : "doc.on.doc")
                                        .font(.caption.weight(.bold))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 10)
                                        .background(copiedTikTokCaption ? Color.green.opacity(0.24) : Color.cyan.opacity(0.20))
                                        .foregroundColor(copiedTikTokCaption ? .green : .cyan)
                                        .clipShape(RoundedRectangle(cornerRadius: 12))
                                }
                            }

                            if TikTokManager.shared.isSignedIn {
                                Button {
                                    engine.retryTikTokAutoUpload(settings: settings)
                                } label: {
                                    HStack(spacing: 6) {
                                        if engine.isRetryingTikTokUpload {
                                            ProgressView().tint(.white)
                                        } else {
                                            Image(systemName: "paperplane.fill")
                                        }
                                        Text(engine.isRetryingTikTokUpload ? "Đang tự gửi lên TikTok..." : "Tự động gửi lên TikTok ngay")
                                            .font(.caption.weight(.bold))
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9)
                                    .background(Color.pink)
                                    .foregroundColor(.white)
                                    .clipShape(RoundedRectangle(cornerRadius: 11))
                                }
                                .disabled(engine.isRetryingTikTokUpload)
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
            .sheet(isPresented: $showFileImporter) {
                VideoDocumentPicker(
                    onPick: { url in handlePickedVideo(url) },
                    onError: { msg in engine.errorMessage = msg }
                )
            }
            .sheet(isPresented: $showDownloadedPicker) {
                downloadedVideoPickerSheet
            }
            .sheet(isPresented: $showMusicSheet) {
                musicPlaylistSheet
            }
            .sheet(isPresented: $showThumbPreview) {
                NavigationView {
                    VStack(spacing: 14) {
                        ZStack {
                            if let img = previewThumbImage {
                                Image(uiImage: img)
                                    .resizable()
                                    .scaledToFit()
                                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    .shadow(radius: 10)
                            } else {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(Color(UIColor.secondarySystemBackground))
                                    .frame(height: 200)
                                    .overlay(ProgressView("Đang dựng ảnh bìa..."))
                            }
                            if isGeneratingPreviewThumb && previewThumbImage != nil {
                                Color.black.opacity(0.45)
                                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                ProgressView(settings.thumbnailStyle == ThumbnailStyle.aiAnimePro.rawValue ? "Gemini AI đang vẽ ảnh 4K 16:9..." : "Đang đổi ảnh bìa...")
                                    .tint(.white)
                                    .foregroundColor(.white)
                                    .font(.caption.weight(.semibold))
                            }
                        }

                        if !thumbAIStatusText.isEmpty {
                            Text(thumbAIStatusText)
                                .font(.caption.weight(.semibold))
                                .foregroundColor(thumbUsedRealAI ? .green : .orange)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity)
                                .background((thumbUsedRealAI ? Color.green : Color.orange).opacity(0.14))
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }

                        // Switch Among All 6 Pro / AI Thumbnail Styles Live
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(ThumbnailStyle.allCases) { st in
                                    let active = (settings.thumbnailStyle == st.rawValue)
                                    Button {
                                        settings.thumbnailStyle = st.rawValue
                                        generateLiveThumbnailPreview(openSheet: false)
                                    } label: {
                                        HStack(spacing: 4) {
                                            if st == .aiAnimePro {
                                                Image(systemName: "sparkles")
                                                    .font(.caption2)
                                            }
                                            Text(st.shortName)
                                                .font(.caption.weight(.bold))
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)
                                        .background(active ? Color.pink : Color(UIColor.tertiarySystemBackground))
                                        .foregroundColor(active ? .white : .primary)
                                        .clipShape(Capsule())
                                    }
                                    .disabled(isGeneratingPreviewThumb)
                                }
                            }
                        }

                        // Gemini AI 4K 16:9 Prompt Editor & 1-Tap AI Generate
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Label("Lệnh tạo ảnh AI (Cloudflare / Gemini 16:9)", systemImage: "sparkles")
                                    .font(.caption.weight(.bold))
                                    .foregroundColor(.pink)
                                Spacer()
                                Button {
                                    settings.aiThumbnailPrompt = "chỉnh ảnh 4k, đổi phông chữ và màu để làm nổi bật và thu hút người xem, tỷ lệ 16:9, mà không đổi cấu trúc ảnh"
                                } label: {
                                    Text("Mặc định")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundColor(.cyan)
                                }
                            }
                            TextField("Nhập lệnh tạo ảnh AI...", text: $settings.aiThumbnailPrompt)
                                .font(.caption)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(Color(UIColor.tertiarySystemBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                            Button {
                                // Keep the user's currently selected layout (e.g. Manga Da Sac / Tu Tien Do) intact and enhance it with AI!
                                generateLiveThumbnailPreview(openSheet: false, forceAIEnhance: true)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "wand.and.stars")
                                    Text(isGeneratingPreviewThumb ? "AI 4K đang nâng cấp ảnh..." : "Tạo ảnh AI 4K 16:9 (giữ nguyên cấu trúc)")
                                        .font(.subheadline.weight(.bold))
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(
                                    LinearGradient(colors: [Color.pink, Color.purple], startPoint: .leading, endPoint: .trailing)
                                )
                                .foregroundColor(.white)
                                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                            }
                            .disabled(isGeneratingPreviewThumb)
                        }
                        .padding(10)
                        .background(Color(UIColor.secondarySystemBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                        // Change Scene / Pick Photo from iPhone Buttons
                        HStack(spacing: 10) {
                            Button {
                                customThumbPhoto = nil
                                thumbFrameSeed += 1
                                generateLiveThumbnailPreview(openSheet: false)
                            } label: {
                                Label("Đổi ảnh khác", systemImage: "arrow.triangle.2.circlepath")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                                    .background(Color.cyan.opacity(0.20))
                                    .foregroundColor(.cyan)
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .disabled(isGeneratingPreviewThumb)

                            Button {
                                showThumbPhotoPicker = true
                            } label: {
                                Label("Chọn từ Ảnh", systemImage: "photo.on.rectangle")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                                    .background(Color.purple.opacity(0.20))
                                    .foregroundColor(.purple)
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .disabled(isGeneratingPreviewThumb)
                        }

                        Button {
                            showThumbPreview = false
                        } label: {
                            Label("Dùng ảnh bìa này", systemImage: "checkmark.circle.fill")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                                .background(Color.green)
                                .foregroundColor(.black)
                                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                        }

                        Text("Ảnh bìa 1280×720 bạn chọn ở đây sẽ được giữ nguyên khi xuất & tự đăng YouTube.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                        Spacer()
                    }
                    .padding(16)
                    .navigationTitle("Xem & Đổi Thumbnail")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .navigationBarTrailing) {
                            Button("Đóng") { showThumbPreview = false }
                        }
                    }
                    .sheet(isPresented: $showThumbPhotoPicker) {
                        ImagePhotoPicker { pickedImg in
                            customThumbPhoto = pickedImg
                            generateLiveThumbnailPreview(openSheet: false)
                        }
                    }
                }
                .navigationViewStyle(.stack)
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
            .sheet(isPresented: $showTikTokShare) {
                if let ttURL = engine.lastTikTokOutputURL ?? engine.lastOutputURL {
                    ShareSheet(items: [ttURL])
                }
            }
        }
        .navigationViewStyle(.stack)
        .onChange(of: storage.pendingStudioVideoURL) { newURL in
            if let u = newURL {
                if let t = storage.pendingStudioTitle, !t.isEmpty {
                    settings.youtubeSeriesTitle = t
                }
                if let ep = storage.pendingStudioEpisode, !ep.isEmpty {
                    settings.youtubeEpisode = ep
                }
                handlePickedVideo(u)
                storage.pendingStudioVideoURL = nil
                storage.pendingStudioTitle = nil
                storage.pendingStudioEpisode = nil
            }
        }
        .onAppear {
            if let u = storage.pendingStudioVideoURL {
                if let t = storage.pendingStudioTitle, !t.isEmpty {
                    settings.youtubeSeriesTitle = t
                }
                if let ep = storage.pendingStudioEpisode, !ep.isEmpty {
                    settings.youtubeEpisode = ep
                }
                handlePickedVideo(u)
                storage.pendingStudioVideoURL = nil
                storage.pendingStudioTitle = nil
                storage.pendingStudioEpisode = nil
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
                Text("Phụ đề tiếng Việt sẽ hiện ở đây")
                    .font(.system(size: 10.5, weight: .black, design: .rounded))
                    .foregroundColor(.black)
                    .shadow(color: .white, radius: 0.7, x: 0.9, y: 0)
                    .shadow(color: .white, radius: 0.7, x: -0.9, y: 0)
                    .shadow(color: .white, radius: 0.7, x: 0, y: 0.9)
                    .shadow(color: .white, radius: 0.7, x: 0, y: -0.9)
                    .shadow(color: Color.white.opacity(0.85), radius: 3.5, x: 0, y: 0)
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
        if let meta = storage.loadDownloadedMeta(fileName: url.lastPathComponent) {
            if !meta.title.isEmpty {
                settings.youtubeSeriesTitle = meta.title
            }
            if !meta.episode.isEmpty {
                settings.youtubeEpisode = meta.episode
            }
        }
        thumbFrameSeed = 0
        customThumbPhoto = nil
        previewThumbImage = nil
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

    private var downloadedVideoPickerSheet: some View {
        NavigationView {
            Group {
                if storage.downloadedVideos.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 46))
                            .foregroundColor(.secondary)
                        Text("Chưa có video nào trong mục Đã Tải")
                            .font(.headline)
                        Text("Vào tab Douyin để tìm và tải video (hoặc ghép nhiều tập), video sẽ hiện ngay ở đây.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                    }
                } else {
                    List {
                        ForEach(storage.downloadedVideos) { item in
                            Button {
                                showDownloadedPicker = false
                                handlePickedVideo(item.url)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "film.fill")
                                        .font(.title3)
                                        .foregroundColor(.green)
                                        .frame(width: 36, height: 36)
                                        .background(Color.green.opacity(0.16))
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.name)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundColor(.primary)
                                            .lineLimit(2)
                                        Text("\(item.formattedDuration) • \(item.formattedSize)")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Video Đã Tải (\(storage.downloadedVideos.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Đóng") { showDownloadedPicker = false }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func handleDroppedProviders(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        let videoTypes = [UTType.movie.identifier, UTType.mpeg4Movie.identifier, UTType.quickTimeMovie.identifier, UTType.video.identifier]
        for typeId in videoTypes where provider.hasItemConformingToTypeIdentifier(typeId) {
            provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, error in
                if let error {
                    DispatchQueue.main.async { self.engine.errorMessage = "Lỗi thả video: \(error.localizedDescription)" }
                    return
                }
                guard let url else { return }
                let dest = FileStorageManager.shared.tempFolderURL
                    .appendingPathComponent("drop_\(UUID().uuidString.prefix(6))_\(url.lastPathComponent)")
                do {
                    if FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.removeItem(at: dest) }
                    try FileManager.default.copyItem(at: url, to: dest)
                    DispatchQueue.main.async { self.handlePickedVideo(dest) }
                } catch {
                    DispatchQueue.main.async { self.engine.errorMessage = "Không thể lưu video thả vào: \(error.localizedDescription)" }
                }
            }
            return true
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    DispatchQueue.main.async { self.copyFileToTemp(url: url) }
                } else if let url = item as? URL {
                    DispatchQueue.main.async { self.copyFileToTemp(url: url) }
                }
            }
            return true
        }
        return false
    }

    private func generateLiveThumbnailPreview(openSheet: Bool = true, forceAIEnhance: Bool = false) {
        guard let url = selectedVideoURL else { return }
        isGeneratingPreviewThumb = true
        let ep = settings.youtubeEpisode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "1" : settings.youtubeEpisode
        let title = settings.youtubeSeriesTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? YouTubeManager.inferSmartSeriesTitle(segments: [], fallbackBaseName: url.deletingPathExtension().lastPathComponent)
            : settings.youtubeSeriesTitle
        let brand = settings.watermarkText.isEmpty ? "Cua vietsub" : settings.watermarkText
        let style = settings.thumbnailStyle
        let seed = thumbFrameSeed
        let customBg = customThumbPhoto
        let aiPrompt = settings.aiThumbnailPrompt

        Task {
            let outURL = FileStorageManager.shared.tempFolderURL.appendingPathComponent("preview_thumb_\(UUID().uuidString.prefix(6)).jpg")
            let res = await YouTubeManager.generateThumbnailDetailed(
                videoURL: url,
                headline: "Tập \(ep) | \(title) | \(brand)",
                episodeText: ep,
                badgeText: brand,
                styleRaw: style,
                outputURL: outURL,
                frameOffsetSeed: seed,
                customBackgroundImage: customBg,
                geminiAPIKey: settings.geminiAPIKey,
                aiPrompt: aiPrompt,
                cloudflareToken: settings.cloudflareAPIToken,
                cloudflareAccountID: settings.cloudflareAccountID,
                forceAIEnhance: forceAIEnhance
            )
            let img = res.url.flatMap { UIImage(contentsOfFile: $0.path) }
            try? FileManager.default.removeItem(at: outURL)
            await MainActor.run {
                self.isGeneratingPreviewThumb = false
                self.thumbUsedRealAI = res.usedAI
                self.thumbAIStatusText = res.statusMessage ?? ""
                if let img {
                    self.previewThumbImage = img
                    if openSheet {
                        self.showThumbPreview = true
                    }
                }
            }
        }
    }

    // MARK: - Multi-Track Background Music Picker & Order Sheet
    private var musicPlaylistSheet: some View {
        NavigationView {
            List {
                Section(header: Text("Âm lượng nhạc nền")) {
                    HStack(spacing: 10) {
                        Image(systemName: "speaker.fill").foregroundColor(.secondary)
                        Slider(value: $settings.customMusicVolume, in: 0.0...1.0, step: 0.02)
                            .tint(.pink)
                        Text("\(Int(settings.customMusicVolume * 100))%")
                            .font(.subheadline.monospacedDigit().weight(.bold))
                            .foregroundColor(.pink)
                            .frame(width: 44, alignment: .trailing)
                    }
                    Text("Khuyên dùng 15%–25% để nhạc nền cuốn mà không át giọng lồng tiếng. Tự động lặp lại danh sách nếu video dài hơn nhạc.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section(header: Text("Nhạc Remix có sẵn (bấm để thêm/bỏ)")) {
                    ForEach(BackgroundMusicTrack.bundledPresets) { preset in
                        let isSelected = settings.selectedMusicTracks.contains(where: { $0.id == preset.id })
                        Button {
                            var list = settings.selectedMusicTracks
                            if let idx = list.firstIndex(where: { $0.id == preset.id }) {
                                list.remove(at: idx)
                            } else {
                                list.append(preset)
                                settings.enableCustomMusic = true
                            }
                            settings.selectedMusicTracks = list
                        } label: {
                            HStack {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "plus.circle")
                                    .foregroundColor(isSelected ? .pink : .secondary)
                                Text(preset.title)
                                    .foregroundColor(.primary)
                                Spacer()
                                if let pos = settings.selectedMusicTracks.firstIndex(where: { $0.id == preset.id }) {
                                    Text("#\(pos + 1)")
                                        .font(.caption.weight(.bold))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Color.pink.opacity(0.18))
                                        .foregroundColor(.pink)
                                        .clipShape(Capsule())
                                }
                            }
                        }
                    }

                    Button {
                        showAudioImporter = true
                    } label: {
                        HStack {
                            Image(systemName: "folder.badge.plus")
                                .foregroundColor(.cyan)
                            Text("Thêm nhạc từ Tệp (.mp3, .m4a, .wav)...")
                                .fontWeight(.semibold)
                                .foregroundColor(.cyan)
                        }
                    }
                }

                Section(
                    header: Text("Thứ tự phát nhạc (\(settings.selectedMusicTracks.count) bài)"),
                    footer: Text("Nhạc phát nối tiếp từ bài #1 → bài cuối rồi tự lặp lại từ #1 cho đến hết video. Dung lượng video xuất ra giữ nguyên gọn nhẹ.")
                ) {
                    let tracks = settings.selectedMusicTracks
                    if tracks.isEmpty {
                        Text("Chưa có bài nào. Chọn nhạc có sẵn ở trên hoặc thêm từ Tệp.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(Array(tracks.enumerated()), id: \.element.id) { idx, item in
                            HStack(spacing: 8) {
                                Text("\(idx + 1)")
                                    .font(.caption.weight(.bold))
                                    .frame(width: 22, height: 22)
                                    .background(Color.pink.opacity(0.2))
                                    .foregroundColor(.pink)
                                    .clipShape(Circle())

                                Text(item.title)
                                    .font(.subheadline)
                                    .lineLimit(1)

                                Spacer()

                                if idx > 0 {
                                    Button {
                                        var list = settings.selectedMusicTracks
                                        list.swapAt(idx, idx - 1)
                                        settings.selectedMusicTracks = list
                                    } label: {
                                        Image(systemName: "arrow.up.circle.fill")
                                            .foregroundColor(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                }

                                if idx < tracks.count - 1 {
                                    Button {
                                        var list = settings.selectedMusicTracks
                                        list.swapAt(idx, idx + 1)
                                        settings.selectedMusicTracks = list
                                    } label: {
                                        Image(systemName: "arrow.down.circle.fill")
                                            .foregroundColor(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                }

                                Button {
                                    var list = settings.selectedMusicTracks
                                    list.remove(at: idx)
                                    settings.selectedMusicTracks = list
                                    if list.isEmpty { settings.enableCustomMusic = false }
                                } label: {
                                    Image(systemName: "trash.circle.fill")
                                        .foregroundColor(.red.opacity(0.85))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Nhúng Nhạc Nền")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showMusicSheet = false
                    } label: {
                        Text("Xong").fontWeight(.bold)
                    }
                }
            }
            .sheet(isPresented: $showAudioImporter) {
                AudioDocumentPicker(
                    onPick: { newTracks in
                        var list = settings.selectedMusicTracks
                        list.append(contentsOf: newTracks)
                        settings.selectedMusicTracks = list
                        settings.enableCustomMusic = true
                    },
                    onError: { msg in
                        engine.errorMessage = msg
                    }
                )
            }
        }
    }
}
