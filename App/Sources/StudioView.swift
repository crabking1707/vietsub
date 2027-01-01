import SwiftUI
import UniformTypeIdentifiers
import AVKit
import AVFoundation
import Vision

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
    @State private var isAnalyzingVideoTitle = false
    @State private var titleAnalysisStatus: String = ""
    @State private var thumbAIStatusText: String = ""
    @State private var thumbUsedRealAI: Bool = false
    @State private var thumbFrameSeed: Int = 0
    @State private var customThumbPhoto: UIImage? = nil
    @State private var videoDurationSeconds: Double = 0.0
    @State private var thumbScrubSeconds: Double = 0.0
    @State private var pinnedThumbTime: Double? = nil
    @State private var isScrubbingThumb: Bool = false
    @State private var thumbScrubTask: Task<Void, Never>? = nil
    @State private var showThumbPhotoPicker = false
    @State private var showPlayer = false
    @State private var showShare = false
    @State private var showTikTokShare = false
    @State private var copiedTikTokCaption: Bool = false
    @State private var showMusicSheet = false
    @State private var showSRTPicker = false
    @State private var importedSRTFileName: String = ""
    @State private var importedSRTSegments: [SubtitleSegment] = []
    @State private var importedSRTIsVietnamese: Bool = false
    @State private var showAudioImporter = false
    @State private var showSubtitlePositionEditor = false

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
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if selectedVideoURL != nil && !engine.isProcessing {
                            showSubtitlePositionEditor = true
                        }
                    }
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
                            Text("Mẫu: Tập \(epPreview) | \(namePreview) | \(brandPreview)")
                                .font(.caption2)
                                .foregroundColor(.cyan)
                                .lineLimit(1)

                            if selectedVideoURL != nil {
                                HStack(spacing: 8) {
                                    Button {
                                        if let u = selectedVideoURL {
                                            analyzeVideoAndGenerateTitle(for: u, userTriggered: true)
                                        }
                                    } label: {
                                        HStack(spacing: 4) {
                                            if isAnalyzingVideoTitle {
                                                ProgressView().scaleEffect(0.7).tint(.white)
                                            } else {
                                                Image(systemName: "sparkles")
                                            }
                                            Text(isAnalyzingVideoTitle ? "Đang phân tích..." : "AI Đặt tiêu đề")
                                        }
                                        .font(.caption2.weight(.bold))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(
                                            LinearGradient(colors: [.purple, .pink], startPoint: .leading, endPoint: .trailing)
                                        )
                                        .foregroundColor(.white)
                                        .clipShape(Capsule())
                                    }
                                    .disabled(isAnalyzingVideoTitle)

                                    Spacer()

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
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(Color.cyan.opacity(0.18))
                                        .foregroundColor(.cyan)
                                        .clipShape(Capsule())
                                    }
                                    .disabled(isGeneratingPreviewThumb)
                                }
                            }

                            if !titleAnalysisStatus.isEmpty {
                                Text(titleAnalysisStatus)
                                    .font(.caption2)
                                    .foregroundColor(.green)
                                    .lineLimit(2)
                            }
                        }
                        .padding(12)
                        .background(Color(UIColor.secondarySystemBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                        // Import SRT Subtitle Card (Auto-detect Chinese -> Translate + Dub | Vietnamese -> Dub + Merge only)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Image(systemName: "captions.bubble.fill")
                                    .foregroundColor(.cyan)
                                Text("Nhập Phụ Đề SRT")
                                    .font(.caption.weight(.bold))
                                    .foregroundColor(.secondary)

                                if !importedSRTSegments.isEmpty {
                                    Button {
                                        importedSRTIsVietnamese.toggle()
                                    } label: {
                                        Text(importedSRTIsVietnamese ? "🇻🇳 Việt • \(importedSRTSegments.count) câu" : "🌍 Tự dịch • \(importedSRTSegments.count) câu")
                                            .font(.caption2.weight(.bold))
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background((importedSRTIsVietnamese ? Color.green : Color.orange).opacity(0.18))
                                            .foregroundColor(importedSRTIsVietnamese ? .green : .orange)
                                            .clipShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }

                                Button {
                                    settings.slowDownVideoToMatchVoice.toggle()
                                } label: {
                                    Text(String(format: "%.1f×", settings.slowDownVideoToMatchVoice ? settings.defaultVideoSpeed : 1.0))
                                        .font(.caption2.weight(.bold))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background((settings.slowDownVideoToMatchVoice ? Color.cyan : Color.gray).opacity(0.16))
                                        .foregroundColor(settings.slowDownVideoToMatchVoice ? .cyan : .secondary)
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)

                                Spacer()

                                Button {
                                    showSRTPicker = true
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: importedSRTSegments.isEmpty ? "doc.badge.plus" : "arrow.triangle.2.circlepath")
                                        Text(importedSRTSegments.isEmpty ? "Chọn SRT" : "Đổi SRT")
                                    }
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(Color.cyan.opacity(0.18))
                                    .foregroundColor(.cyan)
                                    .clipShape(Capsule())
                                }

                                if !importedSRTSegments.isEmpty {
                                    Button {
                                        importedSRTSegments = []
                                        importedSRTFileName = ""
                                        importedSRTIsVietnamese = false
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.subheadline)
                                            .foregroundColor(.secondary)
                                    }
                                }
                            }

                            if !importedSRTSegments.isEmpty {
                                HStack(spacing: 6) {
                                    Image(systemName: importedSRTIsVietnamese ? "waveform.circle.fill" : "sparkles")
                                        .font(.caption2)
                                        .foregroundColor(importedSRTIsVietnamese ? .green : .orange)
                                    Text(
                                        importedSRTIsVietnamese
                                        ? "\(importedSRTFileName) — Tiếng Việt: bỏ qua dịch, chỉ lồng tiếng & ghép đoạn"
                                        : "\(importedSRTFileName) — Tiếng Trung: tự động dịch tiếng Việt + lồng tiếng"
                                    )
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                    .lineLimit(2)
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

                            if engine.stage == .rendering {
                                HStack(spacing: 6) {
                                    Image(systemName: "sun.max.fill")
                                        .foregroundColor(.yellow)
                                    Text("Giữ app mở khi đang xuất để iOS không ngắt GPU")
                                        .font(.caption2.weight(.medium))
                                        .foregroundColor(.yellow.opacity(0.95))
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }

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
                                    thumbnailFrameSeed: thumbFrameSeed,
                                    importedSRTSegments: importedSRTSegments.isEmpty ? nil : importedSRTSegments,
                                    importedSRTIsVietnamese: importedSRTIsVietnamese
                                )
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "wand.and.stars")
                                    .font(.headline)
                                Text(
                                    importedSRTSegments.isEmpty
                                    ? "Bắt Đầu Dịch & Lồng Tiếng"
                                    : (importedSRTIsVietnamese ? "Lồng Tiếng & Ghép Đoạn (SRT Việt)" : "Dịch & Lồng Tiếng (SRT Ngoại Ngữ → Việt)")
                                )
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
            .sheet(isPresented: $showSRTPicker) {
                SRTDocumentPicker(
                    onPick: { url, origName in
                        let parsed = VideoProcessingEngine.parseSRTFile(url: url)
                        if parsed.segments.isEmpty {
                            engine.errorMessage = "File SRT không có câu phụ đề hợp lệ."
                        } else {
                            importedSRTSegments = parsed.segments
                            importedSRTIsVietnamese = parsed.isVietnamese
                            importedSRTFileName = origName
                            engine.errorMessage = nil
                        }
                    },
                    onError: { msg in engine.errorMessage = msg }
                )
            }
            .sheet(isPresented: $showSubtitlePositionEditor) {
                if let url = selectedVideoURL {
                    SubtitlePositionEditorSheet(videoURL: url, settings: settings)
                }
            }
            .sheet(isPresented: $showThumbPreview) {
                NavigationView {
                    ScrollView {
                    VStack(spacing: 12) {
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

                        // Interactive Video Timeline Scrubber: drag to any second to capture thumbnail live!
                        if selectedVideoURL != nil {
                            let maxDur = max(1.0, videoDurationSeconds)
                            VStack(spacing: 6) {
                                HStack {
                                    Label("Kéo tiến trình video chọn ảnh bìa", systemImage: "film")
                                        .font(.caption.weight(.bold))
                                        .foregroundColor(.cyan)
                                    Spacer()
                                    Text("\(Self.formatThumbClock(thumbScrubSeconds)) / \(Self.formatThumbClock(maxDur))")
                                        .font(.caption.monospacedDigit().weight(.bold))
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Color.cyan.opacity(0.20))
                                        .clipShape(Capsule())
                                }

                                Slider(
                                    value: $thumbScrubSeconds,
                                    in: 0.0...maxDur,
                                    onEditingChanged: { editing in
                                        isScrubbingThumb = editing
                                        if !editing {
                                            commitScrubbedThumbnail(at: thumbScrubSeconds, rawOnly: false)
                                        }
                                    }
                                )
                                .tint(.cyan)
                                .onChange(of: thumbScrubSeconds) { newSec in
                                    if isScrubbingThumb {
                                        scrubLiveVideoFrame(at: newSec)
                                    }
                                }

                                HStack(spacing: 8) {
                                    Button {
                                        let nextSec = max(0.0, thumbScrubSeconds - 1.0)
                                        thumbScrubSeconds = nextSec
                                        commitScrubbedThumbnail(at: nextSec, rawOnly: false)
                                    } label: {
                                        Text("-1s")
                                            .font(.caption2.weight(.bold))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(Color(UIColor.tertiarySystemBackground))
                                            .foregroundColor(.primary)
                                            .clipShape(Capsule())
                                    }
                                    .disabled(isGeneratingPreviewThumb)

                                    Button {
                                        let nextSec = min(maxDur, thumbScrubSeconds + 1.0)
                                        thumbScrubSeconds = nextSec
                                        commitScrubbedThumbnail(at: nextSec, rawOnly: false)
                                    } label: {
                                        Text("+1s")
                                            .font(.caption2.weight(.bold))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(Color(UIColor.tertiarySystemBackground))
                                            .foregroundColor(.primary)
                                            .clipShape(Capsule())
                                    }
                                    .disabled(isGeneratingPreviewThumb)

                                    Spacer()

                                    Button {
                                        commitScrubbedThumbnail(at: thumbScrubSeconds, rawOnly: true)
                                    } label: {
                                        Label("Lấy khung gốc (không chữ)", systemImage: "photo")
                                            .font(.caption2.weight(.bold))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(Color.orange.opacity(0.20))
                                            .foregroundColor(.orange)
                                            .clipShape(Capsule())
                                    }
                                    .disabled(isGeneratingPreviewThumb)
                                }
                            }
                            .padding(10)
                            .background(Color(UIColor.secondarySystemBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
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
                                        if pinnedThumbTime != nil {
                                            customThumbPhoto = nil
                                        }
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
                                pinnedThumbTime = nil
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
                            if let finalImg = previewThumbImage, (pinnedThumbTime != nil || thumbUsedRealAI) {
                                customThumbPhoto = finalImg
                            }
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
                    }
                    .padding(16)
                    }
                    .navigationTitle("Xem & Đổi Thumbnail")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .navigationBarTrailing) {
                            Button("Đóng") { showThumbPreview = false }
                        }
                    }
                    .onAppear {
                        if videoDurationSeconds <= 0.1, let u = selectedVideoURL {
                            Task {
                                let d = (try? await AVURLAsset(url: u).load(.duration).seconds) ?? 0
                                if d.isFinite && d > 0.5 {
                                    await MainActor.run {
                                        self.videoDurationSeconds = d
                                    }
                                }
                            }
                        }
                    }
                    .sheet(isPresented: $showThumbPhotoPicker) {
                        ImagePhotoPicker { pickedImg in
                            pinnedThumbTime = nil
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
            } else if DouyinBrowserView.containsChineseChars(settings.youtubeSeriesTitle) {
                autoTranslateCurrentChineseTitleIfNeeded()
            }
        }
    }

    private var liveStyleOverlay: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let barH = max(22.0, min(h * 0.40, h * CGFloat(settings.blurHeightRatio)))
            let barTop = max(0.0, min(h - barH, h * CGFloat(settings.blurTopRatio)))

            ZStack(alignment: .topLeading) {
                if settings.showWatermark && !settings.watermarkText.isEmpty {
                    let wmX = max(4.0, min(max(4.0, w - 70.0), w * CGFloat(settings.watermarkXRatio)))
                    let wmY = max(4.0, min(max(4.0, h - 24.0), h * CGFloat(settings.watermarkYRatio)))
                    Text(settings.watermarkText)
                        .font(.system(size: 12, weight: .black, design: .rounded))
                        .foregroundColor(.black)
                        .shadow(color: .white, radius: 0.7, x: 0.9, y: 0)
                        .shadow(color: .white, radius: 0.7, x: -0.9, y: 0)
                        .shadow(color: .white, radius: 0.7, x: 0, y: 0.9)
                        .shadow(color: .white, radius: 0.7, x: 0, y: -0.9)
                        .shadow(color: Color.white.opacity(0.85), radius: 3.5, x: 0, y: 0)
                        .offset(x: wmX, y: wmY)
                }

                HStack {
                    Spacer()
                    if !engine.isProcessing {
                        HStack(spacing: 4) {
                            Image(systemName: "hand.draw.fill")
                                .font(.system(size: 10, weight: .bold))
                            Text("Chỉnh sub & logo")
                                .font(.system(size: 10, weight: .bold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.58))
                        .clipShape(Capsule())
                        .padding(.trailing, 10)
                        .padding(.top, 10)
                    }
                }

                ZStack {
                    Rectangle()
                        .fill(.ultraThinMaterial)
                        .frame(width: w, height: barH)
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
                .position(x: w / 2.0, y: barTop + barH / 2.0)
            }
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
        videoDurationSeconds = 0.0
        thumbScrubSeconds = 0.0
        pinnedThumbTime = nil
        isScrubbingThumb = false
        thumbScrubTask?.cancel()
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
                self.videoDurationSeconds = dur.isFinite ? max(0.0, dur) : 0.0
                self.videoDurationText = durStr
                self.videoSizeText = sizeStr
                let curTitle = self.settings.youtubeSeriesTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                if curTitle.isEmpty || DouyinBrowserView.containsChineseChars(curTitle) {
                    self.analyzeVideoAndGenerateTitle(for: url, userTriggered: false)
                }
            }
        }
    }

    // MARK: - Auto-Translate Chinese Title & AI Video Analysis Title Generator
    private func autoTranslateCurrentChineseTitleIfNeeded() {
        let raw = settings.youtubeSeriesTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard DouyinBrowserView.containsChineseChars(raw), !isAnalyzingVideoTitle else { return }
        isAnalyzingVideoTitle = true
        titleAnalysisStatus = "Đang tự động dịch tiêu đề sang tiếng Việt..."
        let key = settings.geminiAPIKey
        Task {
            let res = await DouyinBrowserView.translateVideoTitleForStudio(rawTitle: raw, geminiAPIKey: key)
            await MainActor.run {
                self.isAnalyzingVideoTitle = false
                if !res.title.isEmpty && !DouyinBrowserView.containsChineseChars(res.title) {
                    self.settings.youtubeSeriesTitle = res.title
                    if !res.episode.isEmpty && (self.settings.youtubeEpisode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || self.settings.youtubeEpisode == "1") {
                        self.settings.youtubeEpisode = res.episode
                    }
                    self.titleAnalysisStatus = "✨ Đã tự dịch tiêu đề sang tiếng Việt"
                    if let u = self.selectedVideoURL {
                        self.storage.saveDownloadedMeta(fileName: u.lastPathComponent, title: res.title, episode: self.settings.youtubeEpisode)
                    }
                } else {
                    self.titleAnalysisStatus = ""
                }
            }
        }
    }

    private func analyzeVideoAndGenerateTitle(for url: URL, userTriggered: Bool) {
        guard !isAnalyzingVideoTitle else { return }
        isAnalyzingVideoTitle = true
        titleAnalysisStatus = userTriggered ? "✨ AI đang xem khung hình & phân tích nội dung video..." : "✨ Đang tự dịch & phân tích đặt tiêu đề tiếng Việt..."

        let currentTitle = settings.youtubeSeriesTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let apiKey = settings.geminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let srtExcerpt = importedSRTSegments.prefix(25).map { seg in
            let v = seg.vietnameseText.trimmingCharacters(in: .whitespacesAndNewlines)
            return v.isEmpty ? seg.sourceText : v
        }.joined(separator: " | ")

        Task {
            // 1. Extract 4 evenly spaced key frames from the video
            let asset = AVURLAsset(url: url)
            let duration = (try? await asset.load(.duration).seconds) ?? 0
            let fractions: [Double] = [0.12, 0.35, 0.62, 0.85]
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 512, height: 288)
            gen.requestedTimeToleranceBefore = CMTime(seconds: 1.0, preferredTimescale: 600)
            gen.requestedTimeToleranceAfter = CMTime(seconds: 1.0, preferredTimescale: 600)

            var frameImages: [UIImage] = []
            for frac in fractions {
                let t = CMTime(seconds: max(0.5, duration * frac), preferredTimescale: 600)
                if let cg = try? gen.copyCGImage(at: t, actualTime: nil) {
                    frameImages.append(UIImage(cgImage: cg))
                }
            }

            // 2. If Gemini API Key is set, send frames + title + SRT to Gemini Vision to analyze & generate viral Vietnamese title!
            if !apiKey.isEmpty && (!frameImages.isEmpty || !currentTitle.isEmpty || !srtExcerpt.isEmpty) {
                var parts: [[String: Any]] = []
                let prompt = """
                Bạn là chuyên gia đặt tiêu đề YouTube & TikTok chuyên kênh hoạt hình/truyện tranh 2D/3D Trung Quốc vietsub.
                Hãy PHÂN TÍCH các khung hình video (nhân vật, bối cảnh, chữ phụ đề trên màn hình) cùng thông tin dưới đây để ĐẶT TIÊU ĐỀ TIẾNG VIỆT cực kỳ cuốn hút, tự nhiên, đúng nội dung phim:
                - Thời lượng video: \(Int(duration / 60)) phút \(Int(duration) % 60) giây
                - Tiêu đề gốc (nếu có): "\(currentTitle)"
                - Trích phụ đề SRT (nếu có): "\(String(srtExcerpt.prefix(700)))"

                Quy tắc BẮT BUỘC:
                - "title": 100% tiếng Việt tự nhiên, tóm đúng cốt truyện/tình huống gay cấn hoặc ngọt ngào trong video (khoảng 10-20 từ, KHÔNG chứa chữ Trung Quốc, KHÔNG có ngoặc 【】, KHÔNG ghi chữ "Tập 1-..." vì app đã có ô số tập riêng).
                - "episode": số tập hoặc khoảng tập nếu nhận ra (VD: "1-10", "Full"), không rõ thì để "".
                - Trả về DUY NHẤT JSON: {"episode": "...", "title": "..."}
                """
                parts.append(["text": prompt])
                for img in frameImages.prefix(4) {
                    if let jpg = img.jpegData(compressionQuality: 0.65) {
                        parts.append([
                            "inline_data": [
                                "mime_type": "image/jpeg",
                                "data": jpg.base64EncodedString()
                            ]
                        ])
                    }
                }

                let body: [String: Any] = [
                    "contents": [["parts": parts]],
                    "generationConfig": [
                        "responseMimeType": "application/json",
                        "temperature": 0.35
                    ]
                ]

                for model in ["gemini-2.5-flash", "gemini-2.0-flash"] {
                    guard let endpoint = GeminiEndpointRouter.generateContentURLs(model: model, apiKey: apiKey).first else { continue }
                    var req = URLRequest(url: endpoint)
                    req.httpMethod = "POST"
                    req.timeoutInterval = 25
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = try? JSONSerialization.data(withJSONObject: body)
                    if let (data, resp) = try? await URLSession.shared.data(for: req),
                       let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let cands = json["candidates"] as? [[String: Any]],
                       let content = cands.first?["content"] as? [String: Any],
                       let respParts = content["parts"] as? [[String: Any]],
                       let text = respParts.first?["text"] as? String {
                        let cleanJSON = text
                            .replacingOccurrences(of: "```json", with: "")
                            .replacingOccurrences(of: "```", with: "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if let d = cleanJSON.data(using: .utf8),
                           let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                            let newTitle = (obj["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                            let newEp = (obj["episode"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                            if !newTitle.isEmpty && !DouyinBrowserView.containsChineseChars(newTitle) {
                                await MainActor.run {
                                    self.settings.youtubeSeriesTitle = newTitle
                                    if !newEp.isEmpty && (self.settings.youtubeEpisode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || self.settings.youtubeEpisode == "1") {
                                        self.settings.youtubeEpisode = newEp
                                    }
                                    self.storage.saveDownloadedMeta(fileName: url.lastPathComponent, title: newTitle, episode: self.settings.youtubeEpisode)
                                    self.isAnalyzingVideoTitle = false
                                    self.titleAnalysisStatus = "✨ AI đã phân tích video & đặt tiêu đề tiếng Việt"
                                }
                                return
                            }
                        }
                    }
                }
            }

            // 3. Fallback without Gemini key (or if Gemini failed):
            //    (a) Translate current Chinese title via 3-tier free translator, OR
            //    (b) Run on-device Apple Vision OCR on extracted frames to read on-screen Chinese text & translate to Vietnamese!
            var fallbackTitle = ""
            var fallbackEp = ""

            if !currentTitle.isEmpty && DouyinBrowserView.containsChineseChars(currentTitle) {
                let translated = await DouyinBrowserView.translateVideoTitleForStudio(rawTitle: currentTitle, geminiAPIKey: "")
                fallbackTitle = translated.title
                fallbackEp = translated.episode
            } else if !srtExcerpt.isEmpty {
                let firstLines = importedSRTSegments.prefix(3).map { $0.vietnameseText.isEmpty ? $0.sourceText : $0.vietnameseText }.joined(separator: ", ")
                if DouyinBrowserView.containsChineseChars(firstLines) {
                    fallbackTitle = await DouyinBrowserView.freeTranslateZhToVi(firstLines)
                } else {
                    fallbackTitle = String(firstLines.prefix(90))
                }
            } else if !frameImages.isEmpty {
                var ocrSnippets: [String] = []
                for img in frameImages.prefix(3) {
                    if let cg = img.cgImage {
                        let req = VNRecognizeTextRequest()
                        req.recognitionLevel = .accurate
                        req.recognitionLanguages = ["zh-Hans", "zh-Hant", "vi", "en"]
                        req.usesLanguageCorrection = true
                        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
                        try? handler.perform([req])
                        if let obs = req.results {
                            let lines = obs.compactMap { $0.topCandidates(1).first?.string }
                                .filter { $0.count >= 4 }
                            if let best = lines.max(by: { $0.count < $1.count }) {
                                ocrSnippets.append(best)
                            }
                        }
                    }
                }
                let combinedOCR = ocrSnippets.joined(separator: "，")
                if !combinedOCR.isEmpty {
                    let translated = await DouyinBrowserView.freeTranslateZhToVi(combinedOCR)
                    if !translated.isEmpty {
                        fallbackTitle = String(translated.prefix(95))
                    }
                }
            }

            await MainActor.run {
                self.isAnalyzingVideoTitle = false
                if !fallbackTitle.isEmpty && !DouyinBrowserView.containsChineseChars(fallbackTitle) {
                    self.settings.youtubeSeriesTitle = fallbackTitle
                    if !fallbackEp.isEmpty && (self.settings.youtubeEpisode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || self.settings.youtubeEpisode == "1") {
                        self.settings.youtubeEpisode = fallbackEp
                    }
                    self.storage.saveDownloadedMeta(fileName: url.lastPathComponent, title: fallbackTitle, episode: self.settings.youtubeEpisode)
                    self.titleAnalysisStatus = "✨ Đã dịch & tự đặt tiêu đề tiếng Việt"
                } else if userTriggered {
                    self.titleAnalysisStatus = "Chưa đặt được tiêu đề mới — thêm Gemini API Key trong Cài Đặt để AI phân tích hình ảnh chuẩn hơn."
                } else {
                    self.titleAnalysisStatus = ""
                }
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
        let tempDir = FileStorageManager.shared.tempFolderURL
        for typeId in videoTypes where provider.hasItemConformingToTypeIdentifier(typeId) {
            provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, error in
                if let error {
                    DispatchQueue.main.async { self.engine.errorMessage = "Lỗi thả video: \(error.localizedDescription)" }
                    return
                }
                guard let url else { return }
                let dest = tempDir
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
        let pinnedTime = pinnedThumbTime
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
                forceAIEnhance: forceAIEnhance,
                pinnedFrameTime: pinnedTime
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

    private static func formatThumbClock(_ sec: Double) -> String {
        let total = max(0, Int(sec.isFinite ? sec : 0))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    private func scrubLiveVideoFrame(at seconds: Double) {
        guard let url = selectedVideoURL else { return }
        thumbScrubTask?.cancel()
        thumbScrubTask = Task {
            try? await Task.sleep(nanoseconds: 55_000_000)
            if Task.isCancelled { return }
            let img: UIImage? = await Task.detached(priority: .userInitiated) {
                let asset = AVURLAsset(url: url)
                let gen = AVAssetImageGenerator(asset: asset)
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: 854, height: 480)
                gen.requestedTimeToleranceBefore = CMTime(seconds: 0.25, preferredTimescale: 600)
                gen.requestedTimeToleranceAfter = CMTime(seconds: 0.25, preferredTimescale: 600)
                let cmTime = CMTime(seconds: max(0.0, seconds), preferredTimescale: 600)
                guard let cg = try? gen.copyCGImage(at: cmTime, actualTime: nil) else { return nil }
                return UIImage(cgImage: cg)
            }.value
            if Task.isCancelled { return }
            if let img {
                await MainActor.run {
                    if self.isScrubbingThumb {
                        self.previewThumbImage = img
                    }
                }
            }
        }
    }

    private func commitScrubbedThumbnail(at seconds: Double, rawOnly: Bool) {
        guard let url = selectedVideoURL else { return }
        thumbScrubTask?.cancel()
        let clampedSec = max(0.0, min(seconds, max(0.0, videoDurationSeconds - 0.05)))
        pinnedThumbTime = clampedSec
        if rawOnly {
            isGeneratingPreviewThumb = true
            Task {
                let img: UIImage? = await Task.detached(priority: .userInitiated) {
                    let asset = AVURLAsset(url: url)
                    let gen = AVAssetImageGenerator(asset: asset)
                    gen.appliesPreferredTrackTransform = true
                    gen.maximumSize = CGSize(width: 1280, height: 720)
                    gen.requestedTimeToleranceBefore = CMTime(seconds: 0.06, preferredTimescale: 600)
                    gen.requestedTimeToleranceAfter = CMTime(seconds: 0.06, preferredTimescale: 600)
                    let cmTime = CMTime(seconds: clampedSec, preferredTimescale: 600)
                    var cg = try? gen.copyCGImage(at: cmTime, actualTime: nil)
                    if cg == nil {
                        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.8, preferredTimescale: 600)
                        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.8, preferredTimescale: 600)
                        cg = try? gen.copyCGImage(at: cmTime, actualTime: nil)
                    }
                    guard let finalCG = cg else { return nil }
                    let fmt = UIGraphicsImageRendererFormat()
                    fmt.scale = 1
                    let target = CGSize(width: 1280, height: 720)
                    let rawImg = UIImage(cgImage: finalCG)
                    let sc = max(target.width / max(1, rawImg.size.width), target.height / max(1, rawImg.size.height))
                    let dw = rawImg.size.width * sc
                    let dh = rawImg.size.height * sc
                    return UIGraphicsImageRenderer(size: target, format: fmt).image { _ in
                        rawImg.draw(in: CGRect(x: (target.width - dw) / 2, y: (target.height - dh) / 2, width: dw, height: dh))
                    }
                }.value
                await MainActor.run {
                    self.isGeneratingPreviewThumb = false
                    if let img {
                        self.customThumbPhoto = img
                        self.previewThumbImage = img
                        self.thumbUsedRealAI = false
                        self.thumbAIStatusText = "Đã lấy khung hình gốc tại \(Self.formatThumbClock(clampedSec)) (1280×720, không chữ)."
                    }
                }
            }
        } else {
            customThumbPhoto = nil
            generateLiveThumbnailPreview(openSheet: false)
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

                Section(header: Text("Nhạc nền có sẵn (bấm để thêm/bỏ)")) {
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


// MARK: - Interactive Video Subtitle Blur Position & Size Editor
private struct InlineVideoLayerView: UIViewRepresentable {
    let player: AVPlayer

    final class PlayerContainerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> PlayerContainerView {
        let v = PlayerContainerView()
        v.backgroundColor = .black
        v.playerLayer.player = player
        v.playerLayer.videoGravity = .resizeAspect
        return v
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
    }
}

private struct SubtitlePositionEditorSheet: View {
    let videoURL: URL
    @ObservedObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss

    @State private var player: AVPlayer = AVPlayer()
    @State private var isPlaying: Bool = false
    @State private var currentTime: Double = 0
    @State private var totalDuration: Double = 1
    @State private var videoAspect: CGFloat = 16.0 / 9.0
    @State private var timeObserver: Any? = nil
    @State private var dragStartTopRatio: Double? = nil
    @State private var isDraggingBar: Bool = false
    @State private var dragStartWMX: Double? = nil
    @State private var dragStartWMY: Double? = nil
    @State private var isDraggingWatermark: Bool = false

    var body: some View {
        NavigationView {
            VStack(spacing: 14) {
                Text("Kéo trực tiếp chữ watermark hoặc thanh phụ đề để đặt đúng vị trí trên video")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)

                // Exact-Aspect Video Canvas + Draggable Subtitle Blur Pill
                GeometryReader { outerGeo in
                    let maxW = outerGeo.size.width
                    let maxH = outerGeo.size.height
                    let fitW = min(maxW, maxH * videoAspect)
                    let fitH = fitW / max(0.2, videoAspect)

                    ZStack {
                        InlineVideoLayerView(player: player)
                            .frame(width: fitW, height: fitH)
                            .clipped()

                        // Interactive Draggable Watermark (X + Y)
                        if settings.showWatermark && !settings.watermarkText.isEmpty {
                            let estWMWidth = min(fitW - 8.0, max(84.0, CGFloat(settings.watermarkText.count) * 7.8 + 18.0))
                            let wmX = max(4.0, min(max(4.0, fitW - estWMWidth), fitW * CGFloat(settings.watermarkXRatio)))
                            let wmY = max(4.0, min(max(4.0, fitH - 26.0), fitH * CGFloat(settings.watermarkYRatio)))
                            ZStack(alignment: .topLeading) {
                                Color.clear
                                Text(settings.watermarkText)
                                    .font(.system(size: 12.5, weight: .black, design: .rounded))
                                    .foregroundColor(.black)
                                    .shadow(color: .white, radius: 0.7, x: 0.9, y: 0)
                                    .shadow(color: .white, radius: 0.7, x: -0.9, y: 0)
                                    .shadow(color: .white, radius: 0.7, x: 0, y: 0.9)
                                    .shadow(color: .white, radius: 0.7, x: 0, y: -0.9)
                                    .shadow(color: Color.white.opacity(0.85), radius: 3.5, x: 0, y: 0)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(isDraggingWatermark ? Color.yellow.opacity(0.22) : Color.black.opacity(0.28))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .stroke(isDraggingWatermark ? Color.yellow : Color.cyan.opacity(0.8), lineWidth: isDraggingWatermark ? 2.0 : 1.2)
                                    )
                                    .offset(x: wmX, y: wmY)
                                    .gesture(
                                        DragGesture(minimumDistance: 0)
                                            .onChanged { val in
                                                isDraggingWatermark = true
                                                if dragStartWMX == nil {
                                                    dragStartWMX = settings.watermarkXRatio
                                                    dragStartWMY = settings.watermarkYRatio
                                                }
                                                let baseX = dragStartWMX ?? settings.watermarkXRatio
                                                let baseY = dragStartWMY ?? settings.watermarkYRatio
                                                let dx = Double(val.translation.width / max(1, fitW))
                                                let dy = Double(val.translation.height / max(1, fitH))
                                                settings.watermarkXRatio = min(0.86, max(0.0, baseX + dx))
                                                settings.watermarkYRatio = min(0.90, max(0.0, baseY + dy))
                                            }
                                            .onEnded { _ in
                                                dragStartWMX = nil
                                                dragStartWMY = nil
                                                isDraggingWatermark = false
                                            }
                                    )
                            }
                            .frame(width: fitW, height: fitH)
                            .zIndex(5)
                        }

                        // Interactive Draggable & Resizable Subtitle Blur Bar
                        let barH = max(24.0, fitH * CGFloat(settings.blurHeightRatio))
                        let barTop = max(0.0, min(fitH - barH, fitH * CGFloat(settings.blurTopRatio)))

                        ZStack {
                            Rectangle()
                                .fill(.ultraThinMaterial)
                                .overlay(
                                    Rectangle()
                                        .stroke(isDraggingBar ? Color.yellow : Color.cyan, lineWidth: isDraggingBar ? 2.5 : 1.5)
                                )
                                .frame(width: fitW, height: barH)

                            Text("Phụ đề tiếng Việt sẽ hiện ở đây")
                                .font(.system(size: max(10, min(15, barH * 0.40)), weight: .black, design: .rounded))
                                .foregroundColor(.black)
                                .shadow(color: .white, radius: 0.7, x: 0.9, y: 0)
                                .shadow(color: .white, radius: 0.7, x: -0.9, y: 0)
                                .shadow(color: .white, radius: 0.7, x: 0, y: 0.9)
                                .shadow(color: .white, radius: 0.7, x: 0, y: -0.9)
                                .shadow(color: Color.white.opacity(0.85), radius: 3.5, x: 0, y: 0)
                                .lineLimit(1)
                                .padding(.horizontal, 24)

                            // Bottom resize grip pill
                            VStack {
                                Spacer()
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(Color.cyan)
                                    .frame(width: 36, height: 4)
                                    .padding(.bottom, 3)
                            }
                            .frame(height: barH)
                        }
                        .frame(width: fitW, height: barH)
                        .position(x: fitW / 2.0, y: barTop + barH / 2.0)
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { val in
                                    isDraggingBar = true
                                    if dragStartTopRatio == nil {
                                        dragStartTopRatio = settings.blurTopRatio
                                    }
                                    let base = dragStartTopRatio ?? settings.blurTopRatio
                                    let deltaRatio = Double(val.translation.height / max(1, fitH))
                                    let maxTop = max(0.05, 1.0 - settings.blurHeightRatio)
                                    settings.blurTopRatio = min(maxTop, max(0.05, base + deltaRatio))
                                }
                                .onEnded { _ in
                                    dragStartTopRatio = nil
                                    isDraggingBar = false
                                }
                        )
                    }
                    .frame(width: fitW, height: fitH)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(Color.white.opacity(0.15), lineWidth: 1)
                    )
                    .frame(width: maxW, height: maxH, alignment: .center)
                }
                .frame(minHeight: 220, maxHeight: 320)
                .padding(.horizontal, 12)

                // Playback & Timeline Scrubber (so user can seek to any Chinese subtitle frame)
                VStack(spacing: 8) {
                    HStack(spacing: 12) {
                        Button {
                            togglePlayPause()
                        } label: {
                            Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 32))
                                .foregroundColor(.cyan)
                        }

                        Slider(
                            value: Binding(
                                get: { currentTime },
                                set: { newSec in
                                    currentTime = newSec
                                    let cm = CMTime(seconds: newSec, preferredTimescale: 600)
                                    player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
                                }
                            ),
                            in: 0...max(1.0, totalDuration)
                        )
                        .tint(.cyan)

                        Text("\(formatClock(currentTime)) / \(formatClock(totalDuration))")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                            .frame(width: 84, alignment: .trailing)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color(UIColor.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal, 14)

                // Fine-tune Position & Height Sliders
                VStack(spacing: 10) {
                    HStack {
                        Text("Vị trí dọc")
                            .font(.caption.weight(.semibold))
                            .frame(width: 88, alignment: .leading)
                        Slider(
                            value: Binding(
                                get: { settings.blurTopRatio },
                                set: { settings.blurTopRatio = min(1.0 - settings.blurHeightRatio, max(0.05, $0)) }
                            ),
                            in: 0.05...0.92
                        )
                        .tint(.cyan)
                        Text("\(Int(settings.blurTopRatio * 100))%")
                            .font(.caption.monospacedDigit().weight(.bold))
                            .frame(width: 40, alignment: .trailing)
                    }

                    HStack {
                        Text("Độ cao khung")
                            .font(.caption.weight(.semibold))
                            .frame(width: 88, alignment: .leading)
                        Slider(
                            value: Binding(
                                get: { settings.blurHeightRatio },
                                set: { newH in
                                    settings.blurHeightRatio = newH
                                    if settings.blurTopRatio + newH > 1.0 {
                                        settings.blurTopRatio = max(0.05, 1.0 - newH)
                                    }
                                }
                            ),
                            in: 0.08...0.30
                        )
                        .tint(.pink)
                        Text("\(Int(settings.blurHeightRatio * 100))%")
                            .font(.caption.monospacedDigit().weight(.bold))
                            .frame(width: 40, alignment: .trailing)
                    }
                }
                .padding(14)
                .background(Color(UIColor.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal, 14)

                Spacer()
            }
            .padding(.top, 10)
            .navigationTitle("Chỉnh vị trí sub & logo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Mặc định") {
                        settings.blurTopRatio = 0.79
                        settings.blurHeightRatio = 0.145
                        settings.watermarkXRatio = 0.024
                        settings.watermarkYRatio = 0.028
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Xong") {
                        dismiss()
                    }
                    .font(.headline)
                }
            }
            .onAppear {
                setupPlayer()
            }
            .onDisappear {
                cleanupPlayer()
            }
        }
        .navigationViewStyle(.stack)
    }

    private func setupPlayer() {
        let asset = AVURLAsset(url: videoURL)
        let item = AVPlayerItem(asset: asset)
        player.replaceCurrentItem(with: item)

        Task {
            let dur = (try? await asset.load(.duration).seconds) ?? 1.0
            // Always preview in 16:9 landscape to match the final exported video canvas
            let aspect: CGFloat = 16.0 / 9.0
            await MainActor.run {
                self.totalDuration = max(1.0, dur)
                self.videoAspect = aspect
                // Seek to ~3s so subtitles are usually visible right away!
                let initSec = min(3.0, max(0.0, dur * 0.1))
                self.currentTime = initSec
                self.player.seek(to: CMTime(seconds: initSec, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            }
        }

        let interval = CMTime(seconds: 0.2, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { cm in
            let sec = cm.seconds
            if sec.isFinite {
                currentTime = sec
            }
        }
    }

    private func cleanupPlayer() {
        player.pause()
        isPlaying = false
        if let obs = timeObserver {
            player.removeTimeObserver(obs)
            timeObserver = nil
        }
        player.replaceCurrentItem(with: nil)
    }

    private func togglePlayPause() {
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            if currentTime >= totalDuration - 0.3 {
                player.seek(to: .zero)
            }
            player.play()
            isPlaying = true
        }
    }

    private func formatClock(_ sec: Double) -> String {
        let total = max(0, Int(sec.rounded()))
        let m = total / 60
        let s = total % 60
        return String(format: "%02d:%02d", m, s)
    }
}
