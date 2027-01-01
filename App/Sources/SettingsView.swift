import SwiftUI
import AVFoundation
import WebKit

struct SettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var storage: FileStorageManager
    @ObservedObject private var yt = YouTubeManager.shared
    @ObservedObject private var tt = TikTokManager.shared

    @State private var serverCheckStatus: String = ""
    @State private var serverCheckSuccess: Bool = false
    @State private var isCheckingServer: Bool = false
    @State private var previewPlayer: AVAudioPlayer? = nil
    @State private var showTikTokVoiceLogin: Bool = false
    @State private var geminiKeyDraft: String = ""
    @State private var backupKeyDraft: String = ""
    @State private var backupKeyStatus: String = "" 
    @State private var showGeminiKey: Bool = false
    @State private var isVerifyingGeminiKey: Bool = false
    @State private var isCheckingCloudGPU: Bool = false
    @State private var cloudGPUStatus: String = ""
    @State private var cloudGPUOnline: Bool = false
    @State private var isCheckingLaptop: Bool = false
    @State private var laptopCheckStatus: String = ""
    @State private var laptopOnline: Bool = false
    @State private var geminiKeyStatus: String = ""
    @State private var geminiKeyValid: Bool = false
    @State private var cfTokenDraft: String = ""
    @State private var cfAccountDraft: String = ""
    @State private var showCFToken: Bool = false
    @State private var isVerifyingCFToken: Bool = false
    @State private var cfTokenStatus: String = ""
    @State private var cfTokenValid: Bool = false

    var vietnameseVoices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices().filter { $0.language.lowercased().hasPrefix("vi") }
    }

    var body: some View {
        NavigationView {
            Form {
                Group {
                    laptopRenderSection
                    cloudTurboSection
                    aiTranslationStyleSection
                    cloudflareAISection
                    Section(
                        header: Text("Giọng Lồng Tiếng Chuẩn Review Truyện"),
                    footer: Text("Hỗ trợ giọng Cô Gái Hoạt Ngôn (CapCut/TikTok gốc như Linh Meow Vietsub) qua đăng nhập TikTok 1 chạm, cộng thêm Edge Neural v2 (Hoài My / Nam Minh) đã sửa lỗi 403 nên không còn rơi về giọng Google.")
                ) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Nguồn giọng lồng tiếng")
                            .font(.subheadline)
                        Picker("Nguồn giọng", selection: $settings.voiceEngineMode) {
                            ForEach(VoiceEngineMode.allCases) { mode in
                                Text(mode.rawValue).tag(mode.rawValue)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }

                    if settings.voiceEngineMode == VoiceEngineMode.edgeDirect.rawValue {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Chọn giọng Review Truyện (Trực tiếp trên iPhone)")
                                .font(.subheadline)
                            Picker("Giọng Review", selection: $settings.reviewNeuralVoice) {
                                Text("Cô Gái Hoạt Ngôn — Nữ CapCut/TikTok gốc (Hot)").tag("tiktok:BV074_streaming")
                                Text("Thanh Niên Tự Tin — Nam CapCut/TikTok gốc").tag("tiktok:BV075_streaming")
                                Text("Hoài My — Nữ truyền cảm (Edge Neural v2)").tag("vi-VN-HoaiMyNeural")
                                Text("Nam Minh — Nam trầm ấm (Edge Neural v2)").tag("vi-VN-NamMinhNeural")
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                        }

                        if settings.reviewNeuralVoice.hasPrefix("tiktok:") {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Image(systemName: settings.tiktokTTSSessionID.isEmpty ? "exclamationmark.triangle.fill" : "checkmark.seal.fill")
                                        .foregroundColor(settings.tiktokTTSSessionID.isEmpty ? .orange : .green)
                                    Text(settings.tiktokTTSSessionID.isEmpty
                                         ? "Chưa kích hoạt giọng Cô Gái Hoạt Ngôn gốc"
                                         : "Đã kết nối giọng TikTok gốc (\(settings.tiktokTTSSessionID.prefix(6))•••)")
                                        .font(.caption.weight(.semibold))
                                        .foregroundColor(settings.tiktokTTSSessionID.isEmpty ? .orange : .green)
                                    Spacer()
                                    if !settings.tiktokTTSSessionID.isEmpty {
                                        Button("Xóa") {
                                            settings.tiktokTTSSessionID = ""
                                            serverCheckStatus = "Đã xóa phiên giọng TikTok."
                                            serverCheckSuccess = false
                                        }
                                        .font(.caption)
                                        .foregroundColor(.red)
                                    }
                                }

                                Button {
                                    showTikTokVoiceLogin = true
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "person.badge.key.fill")
                                        Text(settings.tiktokTTSSessionID.isEmpty
                                             ? "Đăng nhập TikTok 1 chạm lấy giọng gốc"
                                             : "Làm mới phiên giọng Cô Gái Hoạt Ngôn")
                                            .fontWeight(.bold)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9)
                                    .background(Color.pink.opacity(0.22))
                                    .foregroundColor(.pink)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                                .buttonStyle(.plain)

                                HStack(spacing: 6) {
                                    SecureField("Hoặc dán sessionid TikTok thủ công...", text: $settings.tiktokTTSSessionID)
                                        .autocapitalization(.none)
                                        .disableAutocorrection(true)
                                        .textFieldStyle(.roundedBorder)
                                        .font(.caption)
                                    Button {
                                        if let clip = UIPasteboard.general.string {
                                            settings.tiktokTTSSessionID = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                                        }
                                    } label: {
                                        Text("Dán")
                                            .font(.caption.weight(.bold))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                            .background(Color.pink.opacity(0.18))
                                            .foregroundColor(.pink)
                                            .clipShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 4)
                        }

                        Stepper("Chỉnh trầm/bổng: \(settings.reviewPitchHz > 0 ? "+" : "")\(settings.reviewPitchHz) Hz", value: $settings.reviewPitchHz, in: -10...10)

                        Button {
                            testDirectEdgeVoice()
                        } label: {
                            HStack {
                                if isCheckingServer {
                                    ProgressView().padding(.trailing, 4)
                                } else {
                                    Image(systemName: "waveform.circle.fill")
                                }
                                Text(isCheckingServer ? "Đang tạo giọng nghe thử..." : "Nghe thử & Kiểm tra giọng trực tiếp")
                            }
                            .foregroundColor(.cyan)
                        }
                        .disabled(isCheckingServer)

                        if !serverCheckStatus.isEmpty {
                            Text(serverCheckStatus)
                                .font(.caption)
                                .foregroundColor(serverCheckSuccess ? .green : .orange)
                        }
                    } else if settings.voiceEngineMode == VoiceEngineMode.reviewServer.rawValue {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Chọn giọng Review Truyện")
                                .font(.subheadline)
                            Picker("Giọng Review", selection: $settings.reviewNeuralVoice) {
                                Text("Nam Minh — Nam trầm ấm (Giống Vanh Vietsub)").tag("vi-VN-NamMinhNeural")
                                Text("Hoài My — Nữ truyền cảm").tag("vi-VN-HoaiMyNeural")
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                        }

                        Stepper("Chỉnh trầm/bổng: \(settings.reviewPitchHz > 0 ? "+" : "")\(settings.reviewPitchHz) Hz", value: $settings.reviewPitchHz, in: -10...10)

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Link Server Colab (VanhVietsub_Voice_Server)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            TextField("https://xxxx.trycloudflare.com", text: $settings.reviewVoiceServerURL)
                                .keyboardType(.URL)
                                .autocapitalization(.none)
                                .disableAutocorrection(true)
                                .textFieldStyle(.roundedBorder)
                        }

                        Button {
                            testVoiceServer()
                        } label: {
                            HStack {
                                if isCheckingServer {
                                    ProgressView().padding(.trailing, 4)
                                } else {
                                    Image(systemName: "waveform.circle.fill")
                                }
                                Text(isCheckingServer ? "Đang kiểm tra..." : "Kiểm tra kết nối giọng Review")
                            }
                            .foregroundColor(.cyan)
                        }
                        .disabled(isCheckingServer || settings.reviewVoiceServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        if !serverCheckStatus.isEmpty {
                            Text(serverCheckStatus)
                                .font(.caption)
                                .foregroundColor(serverCheckSuccess ? .green : .orange)
                        }
                    } else if settings.voiceEngineMode == VoiceEngineMode.geminiDirect.rawValue {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Giọng kể chuyện AI (trực tiếp trên iPhone)")
                                .font(.subheadline)
                            Picker("Giọng AI", selection: $settings.geminiTTSVoice) {
                                Text("Charon — Nam trầm ấm (Chuẩn review truyện)").tag("Charon")
                                Text("Puck — Nam trẻ trung, sôi nổi").tag("Puck")
                                Text("Fenrir — Nam mạnh mẽ, kịch tính").tag("Fenrir")
                                Text("Kore — Nữ trong trẻo, tự nhiên").tag("Kore")
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                        }
                        Text("Chế độ này dùng Gemini API Key ở mục bên dưới — không cần mở Google Colab.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                }
                Section(
                    header: Text("Đồng bộ Giọng nói & Video"),
                    footer: Text("Mặc định BẬT (0.8×): Làm chậm nhẹ video để giọng thuyết minh tiếng Việt tự nhiên, không bị dồn chữ. Tắt để giữ nguyên 100% tốc độ gốc.")
                ) {
                    Toggle("Giảm tốc độ video mặc định (mặc định 0.8×)", isOn: $settings.slowDownVideoToMatchVoice)
                        .tint(.cyan)
                    if settings.slowDownVideoToMatchVoice {
                        Picker("Tốc độ video", selection: $settings.defaultVideoSpeed) {
                            Text("0.6×").tag(0.6)
                            Text("0.8× (MĐ)").tag(0.8)
                            Text("0.9×").tag(0.9)
                            Text("1.0× (Gốc)").tag(1.0)
                        }
                        .pickerStyle(.segmented)
                    }
                }

                Section(
                    header: Text("Tự động đăng YouTube (Công khai + Thumbnail)"),
                    footer: Text("Dùng đăng nhập Google OAuth chính chủ (không lưu mật khẩu). Tự tạo ảnh bìa 1280x720, tiêu đề, mô tả và đăng công khai ngay khi xử lý xong.")
                ) {
                    Toggle("Tự tạo Thumbnail & đăng YouTube khi xong", isOn: $settings.autoUploadYouTube)
                        .tint(.red)

                    Toggle("Tự cắt đoạn hay nhất 30s & đăng YouTube Shorts", isOn: $settings.autoUploadYouTubeShorts)
                        .tint(.pink)
                    if settings.autoUploadYouTubeShorts {
                        Text("Tự chọn 30 giây cao trào nhất (tỉ lệ 5.8 inch chuẩn CapCut • giữ full 16:9), tự viết tiêu đề + mô tả + #shorts, đăng theo chế độ xuất bản YouTube và vẫn gắn thẻ nội dung AI.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Google OAuth iOS Client ID")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextField("123456-xxxx.apps.googleusercontent.com", text: $settings.youtubeOAuthClientID)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                            .textFieldStyle(.roundedBorder)
                    }

                    if !yt.accounts.isEmpty {
                        ForEach(yt.accounts) { acc in
                            HStack(spacing: 10) {
                                Image(systemName: acc.isEnabled ? "checkmark.seal.fill" : "pause.circle.fill")
                                    .foregroundColor(acc.isEnabled ? .green : .gray)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(acc.channelTitle)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundColor(acc.isEnabled ? .primary : .secondary)
                                        .lineLimit(1)
                                    Text(acc.channelHandle.isEmpty ? (acc.isEnabled ? "Đang bật tự đăng" : "Đang tắt") : "\(acc.channelHandle) • \(acc.isEnabled ? "Đang bật" : "Đang tắt")")
                                        .font(.caption2)
                                        .foregroundColor(acc.isEnabled ? .green : .secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { acc.isEnabled },
                                    set: { yt.setAccountEnabled(id: acc.id, enabled: $0) }
                                ))
                                .labelsHidden()
                                .tint(.red)

                                Button("Ngắt", role: .destructive) {
                                    yt.removeAccount(id: acc.id)
                                }
                                .font(.caption)
                                .buttonStyle(.borderless)
                            }
                        }

                        Text("Đang bật \(yt.enabledAccounts.count)/\(yt.accounts.count) kênh tự động đăng khi xuất xong.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }

                    Button {
                        yt.signIn(clientID: settings.youtubeOAuthClientID)
                    } label: {
                        HStack {
                            Image(systemName: yt.accounts.isEmpty ? "play.rectangle.fill" : "plus.circle.fill")
                                .foregroundColor(.red)
                            Text(yt.isBusy ? "Đang kết nối Google..." : (yt.accounts.isEmpty ? "Đăng nhập YouTube bằng Google" : "Thêm tài khoản / kênh YouTube"))
                                .font(.subheadline.weight(.semibold))
                        }
                    }
                    .disabled(yt.isBusy || settings.youtubeOAuthClientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if !yt.statusText.isEmpty {
                        Text(yt.statusText)
                            .font(.caption)
                            .foregroundColor(yt.isSignedIn ? .green : .orange)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Chế độ xuất bản")
                            .font(.subheadline)
                        Picker("Chế độ xuất bản", selection: $settings.youtubePrivacyStatus) {
                            Text("Công khai (Public)").tag("public")
                            Text("Không công khai (Unlisted)").tag("unlisted")
                            Text("Riêng tư (Private)").tag("private")
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }
                }

                Section(
                    header: Text("Tự động cắt ghép Outro & Đăng TikTok (Công khai)"),
                    footer: Text("Dùng chung Thumbnail & Tiêu đề với YouTube. Video ≤ 10 phút đăng FULL; > 10 phút tự cắt từ đầu tới đoạn cao trào hay nhất (video 2-3 tiếng cắt tối đa 20-30 phút) rồi tự ghép Outro @CRABKING-001 ở cuối tất cả video. Nếu chưa nhập Client Key, app vẫn tự cắt ghép Outro + copy tiêu đề để đăng 1 chạm.")
                ) {
                    Toggle("Tự cắt highlight, ghép Outro & đăng TikTok", isOn: $settings.autoUploadTikTok)
                        .tint(.pink)

                    HStack {
                        Text("Gmail TikTok")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        TextField("hieumc.17072009@gmail.com", text: $settings.tiktokAccountEmail)
                            .keyboardType(.emailAddress)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                            .multilineTextAlignment(.trailing)
                            .font(.subheadline)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("TikTok Client Key (từ developers.tiktok.com)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        TextField("Nhập Client Key để tự đăng thẳng lên TikTok", text: $settings.tiktokClientKey)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                            .textFieldStyle(.roundedBorder)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("TikTok Client Secret")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        SecureField("Client Secret", text: $settings.tiktokClientSecret)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                            .textFieldStyle(.roundedBorder)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Redirect URI (khớp 100% ô Web Redirect URI trên TikTok)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        TextField("https://<tên-github>.github.io/vietsub/tiktok-callback.html", text: $settings.tiktokRedirectURI)
                            .keyboardType(.URL)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                            .textFieldStyle(.roundedBorder)
                    }

                    if !tt.accounts.isEmpty {
                        ForEach(tt.accounts) { acc in
                            HStack(spacing: 10) {
                                Image(systemName: acc.isEnabled ? "checkmark.seal.fill" : "circle.dashed")
                                    .foregroundColor(acc.isEnabled ? .green : .secondary)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(acc.displayName)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                    Text(acc.isEnabled ? "Đang bật tự đăng" : "Đang tắt")
                                        .font(.caption2)
                                        .foregroundColor(acc.isEnabled ? .green : .secondary)
                                }

                                Spacer()

                                Toggle("", isOn: Binding(
                                    get: { acc.isEnabled },
                                    set: { tt.setAccountEnabled(id: acc.id, enabled: $0) }
                                ))
                                .labelsHidden()
                                .tint(.pink)

                                Button("Ngắt", role: .destructive) {
                                    tt.removeAccount(id: acc.id)
                                }
                                .font(.caption)
                                .buttonStyle(.borderless)
                            }
                        }

                        Text("Đang bật \(tt.enabledAccounts.count)/\(tt.accounts.count) tài khoản TikTok tự động đăng khi xuất xong.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }

                    Button {
                        tt.signIn(
                            clientKey: settings.tiktokClientKey,
                            clientSecret: settings.tiktokClientSecret,
                            accountEmail: settings.tiktokAccountEmail,
                            redirectURI: settings.tiktokRedirectURI
                        )
                    } label: {
                        HStack {
                            Image(systemName: tt.accounts.isEmpty ? "music.note.tv.fill" : "plus.circle.fill")
                                .foregroundColor(.pink)
                            Text(tt.isBusy ? "Đang mở đăng nhập TikTok..." : (tt.accounts.isEmpty ? "Kết nối TikTok (\(settings.tiktokAccountEmail))" : "Thêm tài khoản TikTok"))
                                .font(.subheadline.weight(.semibold))
                        }
                    }
                    .disabled(tt.isBusy)

                    if !tt.statusText.isEmpty {
                        Text(tt.statusText)
                            .font(.caption)
                            .foregroundColor(tt.isSignedIn ? .green : .orange)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Chế độ đăng TikTok")
                            .font(.subheadline)
                        Picker("Chế độ đăng TikTok", selection: $settings.tiktokPrivacyLevel) {
                            Text("Công khai (Mọi người)").tag("PUBLIC_TO_EVERYONE")
                            Text("Bạn bè (Friends)").tag("MUTUAL_FOLLOW_FRIENDS")
                            Text("Chỉ mình tôi (Private)").tag("SELF_ONLY")
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }

                    HStack(spacing: 8) {
                        Image(systemName: "film.stack")
                            .foregroundColor(.pink)
                        Text("Outro mặc định: @CRABKING-001 (đã tích hợp sẵn, tự ghép cuối mọi video TikTok)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }


                Section(
                    header: Text("Tự động cắt Highlight & Ghép Outro 5s Facebook"),
                    footer: Text("Bật để tự động lấy đúng đoạn highlight giống TikTok rồi ghép Outro 5 giây (\"Xem full trên kênh YouTube @kênh hoặc link ở phần mô tả\"), lưu sẵn vào Thư Viện → Facebook và copy mô tả kèm link YouTube.")
                ) {
                    Toggle("Tự cắt highlight & ghép Outro 5s cho Facebook", isOn: $settings.autoUploadFacebook)
                        .tint(.blue)
                }
                Section(header: Text("Chữ góc video (Watermark)")) {
                    Toggle("Hiện chữ góc trên bên trái", isOn: $settings.showWatermark)
                    HStack {
                        Text("Nội dung")
                            .foregroundColor(.secondary)
                        Spacer()
                        TextField("Cua vietsub", text: $settings.watermarkText)
                            .multilineTextAlignment(.trailing)
                    }
                }

                Section(header: Text("Âm thanh & Giọng iPhone dự phòng")) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Âm lượng nhạc nền / SFX gốc")
                            Spacer()
                            Text("\(Int(settings.bgmVolume * 100))%")
                                .foregroundColor(.cyan)
                                .font(.subheadline.weight(.semibold))
                        }
                        Slider(value: $settings.bgmVolume, in: 0.0...0.5)
                            .tint(.cyan)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Giọng iPhone dự phòng (khi offline)")
                            .font(.subheadline)
                        Picker("Giọng đọc", selection: $settings.voiceIdentifier) {
                            Text("Mặc định iPhone (vi-VN)").tag("")
                            ForEach(vietnameseVoices, id: \.identifier) { voice in
                                Text("\(voice.name) — \(voice.quality == .enhanced ? "Nâng cao" : "Tiêu chuẩn")")
                                    .tag(voice.identifier)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Tốc độ giọng iPhone")
                            Spacer()
                            Text(String(format: "%.2fx", settings.speechRate / 0.5))
                                .foregroundColor(.cyan)
                                .font(.subheadline.weight(.semibold))
                        }
                        Slider(value: $settings.speechRate, in: 0.42...0.65)
                            .tint(.cyan)
                    }
                }

                Section(header: Text("Chế độ nhận diện & Tối ưu video dài")) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Cách lấy lời thoại gốc")
                            .font(.subheadline)
                        Picker("Chế độ", selection: $settings.recognitionMode) {
                            ForEach(RecognitionMode.allCases) { m in
                                Text(m.rawValue).tag(m.rawValue)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Độ phân giải xuất")
                            .font(.subheadline)
                        Picker("Độ phân giải", selection: $settings.exportQuality) {
                            ForEach(ExportResolution.allCases) { res in
                                Text(res.rawValue).tag(res.rawValue)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }

                    Stepper("Chia đoạn: \(settings.chunkMinutes) phút / đoạn", value: $settings.chunkMinutes, in: 4...15)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Ngôn ngữ video gốc")
                            .font(.subheadline)
                        Picker("Ngôn ngữ gốc", selection: $settings.sourceLanguage) {
                            Text("Tiếng Trung (Phổ thông)").tag("zh-CN")
                            Text("Tiếng Anh").tag("en-US")
                            Text("Tiếng Nhật").tag("ja-JP")
                            Text("Tiếng Hàn").tag("ko-KR")
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }
                }

                Section(
                    header: Text("Gemini API Key (Dịch mượt & Giọng AI trực tiếp)"),
                    footer: Text("Lấy miễn phí tại Google AI Studio (bắt đầu bằng AIza...). Dán xong bấm Xác nhận & Lưu Key để kích hoạt dịch mượt, tạo tên truyện và giọng AI trực tiếp.")
                ) {
                    HStack(spacing: 8) {
                        Group {
                            if showGeminiKey {
                                TextField("AIzaSy...", text: $geminiKeyDraft)
                            } else {
                                SecureField("AIzaSy... (dán key vào đây)", text: $geminiKeyDraft)
                            }
                        }
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .textFieldStyle(.roundedBorder)

                        Button {
                            showGeminiKey.toggle()
                        } label: {
                            Image(systemName: showGeminiKey ? "eye.slash.fill" : "eye.fill")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)

                        Button {
                            if let clip = UIPasteboard.general.string {
                                geminiKeyDraft = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        } label: {
                            Text("Dán")
                                .font(.caption.weight(.bold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.cyan.opacity(0.18))
                                .foregroundColor(.cyan)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    HStack(spacing: 10) {
                        Button {
                            confirmAndVerifyGeminiKey()
                        } label: {
                            HStack(spacing: 6) {
                                if isVerifyingGeminiKey {
                                    ProgressView().scaleEffect(0.85)
                                } else {
                                    Image(systemName: "checkmark.seal.fill")
                                }
                                Text(isVerifyingGeminiKey ? "Đang kiểm tra Key..." : "Xác nhận & Lưu Key")
                                    .fontWeight(.bold)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(Color.cyan)
                            .foregroundColor(.black)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(isVerifyingGeminiKey)

                        if !geminiKeyDraft.isEmpty || !settings.geminiAPIKey.isEmpty {
                            Button(role: .destructive) {
                                geminiKeyDraft = ""
                                settings.geminiAPIKey = ""
                                geminiKeyValid = false
                                geminiKeyStatus = "Đã xóa Gemini API Key."
                            } label: {
                                Image(systemName: "trash.fill")
                                    .padding(10)
                                    .background(Color.red.opacity(0.16))
                                    .foregroundColor(.red)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    if !geminiKeyStatus.isEmpty {
                        Text(geminiKeyStatus)
                            .font(.caption.weight(.semibold))
                            .foregroundColor(geminiKeyValid ? .green : .orange)
                    } else if !settings.geminiAPIKey.isEmpty {
                        Text("✅ Đã lưu Key chính (\(settings.geminiAPIKey.prefix(8))•••)")
                            .font(.caption)
                            .foregroundColor(.green)
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Key dự phòng (tự chuyển khi Key chính hết lượt 429)")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.secondary)
                            Spacer()
                            let totalKeys = GeminiEndpointRouter.splitKeys(settings.allGeminiAPIKeys).count
                            if totalKeys > 1 {
                                Text("\(totalKeys) Key")
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .background(Color.green.opacity(0.18))
                                    .foregroundColor(.green)
                                    .clipShape(Capsule())
                            }
                        }

                        ForEach(Array(settings.backupGeminiKeyList.enumerated()), id: \.offset) { idx, bKey in
                            HStack(spacing: 8) {
                                Image(systemName: "key.fill")
                                    .font(.caption)
                                    .foregroundColor(.cyan)
                                Text("Key #\(idx + 2): \(String(bKey.prefix(10)))•••\(String(bKey.suffix(4)))")
                                    .font(.caption.monospaced())
                                    .lineLimit(1)
                                Spacer()
                                Button(role: .destructive) {
                                    var list = settings.backupGeminiKeyList
                                    if idx < list.count {
                                        list.remove(at: idx)
                                        settings.geminiBackupAPIKeys = list.joined(separator: "\n")
                                        backupKeyStatus = "Đã xóa Key dự phòng #\(idx + 2)."
                                    }
                                } label: {
                                    Image(systemName: "minus.circle.fill")
                                        .foregroundColor(.red)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.vertical, 4)
                            .padding(.horizontal, 8)
                            .background(Color.white.opacity(0.05))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }

                        HStack(spacing: 8) {
                            TextField("Dán thêm API Key dự phòng (AIza... / AQ...)", text: $backupKeyDraft)
                                .autocapitalization(.none)
                                .disableAutocorrection(true)
                                .textFieldStyle(.roundedBorder)

                            Button {
                                if let clip = UIPasteboard.general.string {
                                    backupKeyDraft = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                                }
                            } label: {
                                Text("Dán")
                                    .font(.caption.weight(.bold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                                    .background(Color.cyan.opacity(0.18))
                                    .foregroundColor(.cyan)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)

                            Button {
                                let newKeys = GeminiEndpointRouter.splitKeys(backupKeyDraft)
                                guard !newKeys.isEmpty else {
                                    backupKeyStatus = "⚠️ Bạn chưa dán Key dự phòng."
                                    return
                                }
                                let existing = Set(GeminiEndpointRouter.splitKeys(settings.allGeminiAPIKeys))
                                let toAdd = newKeys.filter { !existing.contains($0) }
                                if toAdd.isEmpty {
                                    backupKeyStatus = "Key này đã tồn tại trong danh sách."
                                } else {
                                    let updated = settings.backupGeminiKeyList + toAdd
                                    settings.geminiBackupAPIKeys = updated.joined(separator: "\n")
                                    backupKeyDraft = ""
                                    backupKeyStatus = "✅ Đã thêm \(toAdd.count) Key dự phòng (tổng \(GeminiEndpointRouter.splitKeys(settings.allGeminiAPIKeys).count) Key xoay vòng)."
                                }
                            } label: {
                                Text("+ Thêm")
                                    .font(.caption.weight(.bold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Color.green.opacity(0.22))
                                    .foregroundColor(.green)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }

                        if !backupKeyStatus.isEmpty {
                            Text(backupKeyStatus)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                }

                Section(header: Text("Bộ nhớ trên iPhone")) {
                    Text("Tệp (Files) → Trên iPhone → Cua Vietsub → Video Đã Xong")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Button("Dọn bộ nhớ tạm ngay", role: .destructive) {
                        storage.clearTempCache()
                    }
                }
            }
            .navigationTitle("Cài Đặt")
            .onAppear {
                if geminiKeyDraft.isEmpty && !settings.geminiAPIKey.isEmpty {
                    geminiKeyDraft = settings.geminiAPIKey
                }
                if cfTokenDraft.isEmpty && !settings.cloudflareAPIToken.isEmpty {
                    cfTokenDraft = settings.cloudflareAPIToken
                }
                if cfAccountDraft.isEmpty && !settings.cloudflareAccountID.isEmpty {
                    cfAccountDraft = settings.cloudflareAccountID
                }
            }
            .sheet(isPresented: $showTikTokVoiceLogin) {
                TikTokTTSLoginSheet { capturedSession in
                    settings.tiktokTTSSessionID = capturedSession
                    showTikTokVoiceLogin = false
                    testDirectEdgeVoice()
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private var cloudflareAISection: some View {
        Section(
            header: Text("Cloudflare Workers AI (Tạo ảnh bìa AI 16:9)"),
            footer: Text("Miễn phí 10.000 Neurons/ngày (~75–80 ảnh FLUX.2 Klein 4B/ngày, tự nạp lại 07:00 sáng). Dán API Token (cfut_...) rồi bấm Xác nhận — app sẽ tự nhận Account ID hoặc bạn có thể dán Account ID thủ công.")
        ) {
            HStack(spacing: 8) {
                Group {
                    if showCFToken {
                        TextField("cfut_...", text: $cfTokenDraft)
                    } else {
                        SecureField("cfut_... (dán API Token Cloudflare)", text: $cfTokenDraft)
                    }
                }
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .textFieldStyle(.roundedBorder)

                Button {
                    showCFToken.toggle()
                } label: {
                    Image(systemName: showCFToken ? "eye.slash.fill" : "eye.fill")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)

                Button {
                    if let clip = UIPasteboard.general.string {
                        cfTokenDraft = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                } label: {
                    Text("Dán")
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.orange.opacity(0.18))
                        .foregroundColor(.orange)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 8) {
                TextField("Account ID (để trống = tự nhận từ Token)", text: $cfAccountDraft)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .textFieldStyle(.roundedBorder)

                Button {
                    if let clip = UIPasteboard.general.string {
                        cfAccountDraft = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                } label: {
                    Text("Dán")
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.orange.opacity(0.18))
                        .foregroundColor(.orange)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 10) {
                Button {
                    confirmAndVerifyCloudflareToken()
                } label: {
                    HStack(spacing: 6) {
                        if isVerifyingCFToken {
                            ProgressView().scaleEffect(0.85)
                        } else {
                            Image(systemName: "cloud.fill")
                        }
                        Text(isVerifyingCFToken ? "Đang kiểm tra Cloudflare..." : "Xác nhận & Lưu Cloudflare")
                            .fontWeight(.bold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Color.orange)
                    .foregroundColor(.black)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isVerifyingCFToken)

                if !cfTokenDraft.isEmpty || !settings.cloudflareAPIToken.isEmpty {
                    Button(role: .destructive) {
                        cfTokenDraft = ""
                        cfAccountDraft = ""
                        settings.cloudflareAPIToken = ""
                        settings.cloudflareAccountID = ""
                        UserDefaults.standard.removeObject(forKey: "cf_cached_account_id_v1")
                        cfTokenValid = false
                        cfTokenStatus = "Đã xóa Cloudflare API Token."
                    } label: {
                        Image(systemName: "trash.fill")
                            .padding(10)
                            .background(Color.red.opacity(0.16))
                            .foregroundColor(.red)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }

            if !cfTokenStatus.isEmpty {
                Text(cfTokenStatus)
                    .font(.caption)
                    .foregroundColor(cfTokenValid ? .green : .orange)
            } else if !settings.cloudflareAPIToken.isEmpty {
                Text("✅ Đã lưu Cloudflare API Token (\(settings.cloudflareAPIToken.prefix(8))•••)")
                    .font(.caption)
                    .foregroundColor(.green)
            }
        }
    }

    private func confirmAndVerifyCloudflareToken() {
        let cleanedToken = cfTokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedAccount = cfAccountDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        guard !cleanedToken.isEmpty else {
            cfTokenValid = false
            cfTokenStatus = "⚠️ Vui lòng dán Cloudflare API Token (cfut_...) trước."
            return
        }
        settings.cloudflareAPIToken = cleanedToken
        settings.cloudflareAccountID = cleanedAccount
        cfTokenDraft = cleanedToken
        cfAccountDraft = cleanedAccount
        isVerifyingCFToken = true
        cfTokenStatus = "Đang kiểm tra kết nối Cloudflare Workers AI..."

        Task {
            let res = await YouTubeManager.verifyCloudflareToken(token: cleanedToken, manualAccountID: cleanedAccount)
            await MainActor.run {
                self.isVerifyingCFToken = false
                self.cfTokenValid = res.ok
                self.cfTokenStatus = res.message
                if let foundID = res.accountID, !foundID.isEmpty {
                    self.settings.cloudflareAccountID = foundID
                    self.cfAccountDraft = foundID
                }
            }
        }
    }

    private func confirmAndVerifyGeminiKey() {
        let cleaned = geminiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        guard !cleaned.isEmpty else {
            settings.geminiAPIKey = ""
            geminiKeyValid = false
            geminiKeyStatus = "⚠️ Bạn chưa dán Gemini API Key."
            return
        }
        settings.geminiAPIKey = cleaned
        geminiKeyDraft = cleaned
        isVerifyingGeminiKey = true
        geminiKeyStatus = ""

        Task {
            let checkURLs = GeminiEndpointRouter.generateContentURLs(model: GeminiEndpointRouter.primaryTextModel, apiKey: cleaned)
            guard !checkURLs.isEmpty else {
                await MainActor.run {
                    self.isVerifyingGeminiKey = false
                    self.geminiKeyValid = false
                    self.geminiKeyStatus = "⚠️ Key chứa ký tự không hợp lệ."
                }
                return
            }
            let pingBody: [String: Any] = [
                "contents": [["role": "user", "parts": [["text": "OK"]]]],
                "generationConfig": ["maxOutputTokens": 4]
            ]
            let pingData = try? JSONSerialization.data(withJSONObject: pingBody)
            let res = await GeminiEndpointRouter.postGenerateContent(
                models: GeminiEndpointRouter.preferredTextModels,
                apiKey: cleaned,
                bodyData: pingData,
                timeoutInterval: 14
            )

            await MainActor.run {
                self.isVerifyingGeminiKey = false
                if let surface = res.surface, let model = res.modelUsed {
                    self.geminiKeyValid = true
                    self.geminiKeyStatus = "✅ Đã lưu & xác nhận Key (\(surface) • \(model)) hoạt động tốt!"
                } else if res.statusCode == -1 {
                    self.geminiKeyValid = true
                    self.geminiKeyStatus = "✅ Đã lưu Key (chưa kiểm tra được mạng lúc này)."
                } else {
                    self.geminiKeyValid = false
                    let detail = res.errorMessage.map { " — " + String($0.prefix(110)) } ?? ""
                    self.geminiKeyStatus = "⚠️ Đã lưu nhưng Key lỗi (HTTP \(res.statusCode))\(detail)"
                }
            }
        }
    }

    private func testDirectEdgeVoice() {
        isCheckingServer = true
        serverCheckStatus = ""
        previewPlayer?.stop()
        let voice = settings.reviewNeuralVoice
        let pitch = settings.reviewPitchHz
        let sid = settings.tiktokTTSSessionID
        Task {
            let (ok, msg, audioURL) = await EdgeDirectTTS.testDirectConnection(voice: voice, pitchHz: pitch, sessionId: sid)
            await MainActor.run {
                self.isCheckingServer = false
                self.serverCheckSuccess = ok
                self.serverCheckStatus = msg
                if let url = audioURL {
                    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
                    try? AVAudioSession.sharedInstance().setActive(true)
                    if let player = try? AVAudioPlayer(contentsOf: url) {
                        self.previewPlayer = player
                        player.play()
                    }
                }
            }
        }
    }

    private var aiTranslationStyleSection: some View {
        Section(
            header: Text("✨ AI Dịch Tiếng Việt Tự Nhiên (Chuẩn CapCut)"),
            footer: Text("Dịch theo lô 25 câu kèm ngữ cảnh trượt 4 câu trước, gửi kèm thời lượng từng câu để siết độ dài (~15–20 ký tự/giây) và chống lặp từ đệm dịch máy.")
        ) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Phong cách dịch")
                    .font(.subheadline)
                Picker("Phong cách dịch", selection: $settings.aiTranslateStyle) {
                    ForEach(AITranslationStyle.allCases) { st in
                        Text(st.rawValue).tag(st.rawValue)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Xưng hô & bối cảnh (tùy chọn)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                TextField("VD: Mình - các bạn, Ta - ngươi, Anh - em...", text: $settings.aiTranslatePronouns)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(["Mình - các bạn", "Tui - mấy bà", "Anh - em", "Ta - ngươi", "Tự động"], id: \.self) { chip in
                            Button {
                                settings.aiTranslatePronouns = (chip == "Tự động") ? "" : chip
                            } label: {
                                Text(chip)
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(Color.indigo.opacity(0.18))
                                    .foregroundColor(.indigo)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            Toggle("Siết độ dài theo thời lượng gốc (~15–20 kt/s)", isOn: $settings.aiTightDuration)
                .tint(.indigo)
            Toggle("Chống lặp từ & câu cực mạnh (ngữ cảnh 4 câu)", isOn: $settings.aiAntiRepeat)
                .tint(.indigo)
        }
    }

    private var laptopRenderSection: some View {
        Section(
            header: Text("💻 Render Bước 4 bằng Laptop (Wi-Fi LAN)"),
            footer: Text("Khi bật, hỗ trợ CẢ 2 CHẾ ĐỘ (nhập SRT sẵn lẫn tự quét/dịch không cần SRT): iPhone đẩy toàn bộ bước lồng tiếng 16 luồng & xuất FFmpeg CPU/GPU sang laptop qua Wi-Fi nội bộ. Nếu laptop tắt hoặc mất kết nối, app tự động quay lại xuất trên iPhone.")
        ) {
            Toggle("Dùng CPU/GPU Laptop xuất video", isOn: $settings.useLaptopRenderServer)
                .tint(.cyan)

            if settings.useLaptopRenderServer {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Địa chỉ LAN của Laptop (hiện trên cửa sổ start_server.bat)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    HStack(spacing: 6) {
                        TextField("http://192.168.1.100:8765", text: $settings.laptopRenderServerURL)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                            .keyboardType(.URL)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                        Button {
                            if let clip = UIPasteboard.general.string {
                                settings.laptopRenderServerURL = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        } label: {
                            Text("Dán")
                                .font(.caption.weight(.bold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.cyan.opacity(0.2))
                                .foregroundColor(.cyan)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        scanLaptopViaLocalSend()
                    } label: {
                        HStack {
                            Image(systemName: isCheckingLaptop ? "dot.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right")
                                .foregroundColor(.green)
                            Text(isCheckingLaptop ? "Đang dò tìm Laptop trong Wi-Fi..." : "Tự tìm Laptop qua Wi-Fi (kiểu LocalSend)")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(.green)
                        }
                    }
                    .disabled(isCheckingLaptop)

                    Button {
                        checkLaptopRenderServer()
                    } label: {
                        HStack {
                            Image(systemName: isCheckingLaptop ? "hourglass" : "laptopcomputer")
                                .foregroundColor(.cyan)
                            Text(isCheckingLaptop ? "Đang kiểm tra Laptop..." : "Kiểm tra kết nối Laptop")
                                .font(.subheadline.weight(.semibold))
                        }
                    }
                    .disabled(isCheckingLaptop || settings.laptopRenderServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if !laptopCheckStatus.isEmpty {
                        Text(laptopCheckStatus)
                            .font(.caption)
                            .foregroundColor(laptopOnline ? .green : .orange)
                    }
                }
            }
        }
    }

    private func scanLaptopViaLocalSend() {
        isCheckingLaptop = true
        laptopCheckStatus = "🔍 Đang quét Laptop trong mạng Wi-Fi (kiểu LocalSend)..."
        laptopOnline = false
        Task {
            if let found = await VideoProcessingEngine.discoverLaptopViaLocalSendUDP(timeoutSeconds: 2.8) {
                await MainActor.run {
                    settings.laptopRenderServerURL = found.url
                    isCheckingLaptop = false
                    laptopOnline = true
                    laptopCheckStatus = "✅ Đã tự tìm thấy \(found.hostname) (\(found.url)) • \(found.cpuThreads)/\(found.cpuTotal) luồng!"
                }
            } else {
                await MainActor.run {
                    isCheckingLaptop = false
                    laptopOnline = false
                    laptopCheckStatus = "⚠️ Chưa thấy tín hiệu Laptop. Hãy chắc chắn đã mở start_server.bat (v13) và cùng Wi-Fi."
                }
            }
        }
    }

    private func checkLaptopRenderServer() {
        var raw = settings.laptopRenderServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while raw.hasSuffix("/") { raw.removeLast() }
        if !raw.hasPrefix("http://") && !raw.hasPrefix("https://") {
            raw = "http://" + raw
            settings.laptopRenderServerURL = raw
        }
        guard let url = URL(string: raw + "/health") else {
            laptopCheckStatus = "Địa chỉ không hợp lệ. Ví dụ: http://192.168.1.100:8765"
            laptopOnline = false
            return
        }
        isCheckingLaptop = true
        laptopCheckStatus = ""
        Task {
            do {
                var req = URLRequest(url: url)
                req.timeoutInterval = 6
                let (data, resp) = try await URLSession.shared.data(for: req)
                guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    await MainActor.run {
                        laptopCheckStatus = "Chưa kết nối được Laptop (kiểm tra start_server.bat & cùng Wi-Fi)."
                        laptopOnline = false
                        isCheckingLaptop = false
                    }
                    return
                }
                let host = (obj["hostname"] as? String) ?? "Laptop"
                let cpus = (obj["cpu_count"] as? Int) ?? 0
                let enc = (obj["encoder"] as? String) ?? "libx264"
                await MainActor.run {
                    laptopCheckStatus = "✅ Đã kết nối \(host) • \(cpus) luồng CPU • \(enc)"
                    laptopOnline = true
                    isCheckingLaptop = false
                }
            } catch {
                await MainActor.run {
                    laptopCheckStatus = "Không thể kết nối: \(error.localizedDescription)"
                    laptopOnline = false
                    isCheckingLaptop = false
                }
            }
        }
    }

    private var cloudTurboSection: some View {
        Section(
            header: Text("⚡ Tăng Tốc Siêu Tốc (Hyper-Turbo & Cloud GPU)"),
            footer: Text("Mặc định iPhone chạy Hyper-Turbo nhanh gấp 5–8× (quét Neural nhanh, 16 luồng giọng, dựng 2 luồng H.264 720p 30fps song song ngay trên iPhone, không cần mở web). Hoặc dán link Hugging Face Spaces 24/7 (dán 1 lần dùng mãi, không cần Colab) để tăng tốc mạnh hơn nữa.")
        ) {
            Toggle("Hyper-Turbo trên iPhone (Nhanh gấp 5–8×)", isOn: $settings.turboRenderMode)
                .tint(.orange)

            VStack(alignment: .leading, spacing: 6) {
                Text("Chế độ kết hợp Máy + Cloud GPU")
                    .font(.subheadline)
                Picker("Chế độ Cloud GPU", selection: $settings.cloudTurboMode) {
                    ForEach(CloudTurboMode.allCases) { m in
                        Text(m.rawValue).tag(m.rawValue)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }

            if settings.cloudTurboMode != CloudTurboMode.off.rawValue {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Link Server 24/7 (Hugging Face Spaces / Colab)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    HStack(spacing: 6) {
                        TextField("https://ten-cua-ban-cuavietsub-turbo.hf.space", text: $settings.cloudTurboServerURL)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                            .keyboardType(.URL)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                        Button {
                            if let clip = UIPasteboard.general.string {
                                settings.cloudTurboServerURL = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        } label: {
                            Text("Dán")
                                .font(.caption.weight(.bold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.orange.opacity(0.2))
                                .foregroundColor(.orange)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        checkCloudGPUServer()
                    } label: {
                        HStack {
                            Image(systemName: isCheckingCloudGPU ? "hourglass" : "bolt.horizontal.icloud.fill")
                                .foregroundColor(.orange)
                            Text(isCheckingCloudGPU ? "Đang kiểm tra Cloud GPU..." : "Kiểm tra kết nối Cloud GPU")
                                .font(.subheadline.weight(.semibold))
                        }
                    }
                    .disabled(isCheckingCloudGPU || settings.cloudTurboServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if !cloudGPUStatus.isEmpty {
                        Text(cloudGPUStatus)
                            .font(.caption)
                            .foregroundColor(cloudGPUOnline ? .green : .orange)
                    }
                }
            }
        }
    }

    private func checkCloudGPUServer() {
        var raw = settings.cloudTurboServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while raw.hasSuffix("/") { raw.removeLast() }
        guard let url = URL(string: raw + "/health") else {
            cloudGPUStatus = "Link không hợp lệ. Ví dụ: https://xxxx.trycloudflare.com"
            cloudGPUOnline = false
            return
        }
        isCheckingCloudGPU = true
        cloudGPUStatus = ""
        Task {
            do {
                var req = URLRequest(url: url)
                req.timeoutInterval = 12
                let (data, resp) = try await URLSession.shared.data(for: req)
                guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    await MainActor.run {
                        cloudGPUStatus = "Server chưa phản hồi (kiểm tra lại Colab đang chạy chưa)."
                        cloudGPUOnline = false
                        isCheckingCloudGPU = false
                    }
                    return
                }
                let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
                let gpu = (json["gpu"] as? String) ?? (json["device"] as? String) ?? "Cloud GPU"
                let nvenc = (json["nvenc"] as? Bool) ?? false
                await MainActor.run {
                    cloudGPUStatus = nvenc
                        ? "✅ Kết nối thành công: \(gpu) + NVENC sẵn sàng (Nhanh gấp 15–20×!)"
                        : "✅ Kết nối thành công: \(gpu) sẵn sàng tăng tốc!"
                    cloudGPUOnline = true
                    isCheckingCloudGPU = false
                }
            } catch {
                await MainActor.run {
                    cloudGPUStatus = "⚠️ Không kết nối được: \(error.localizedDescription)"
                    cloudGPUOnline = false
                    isCheckingCloudGPU = false
                }
            }
        }
    }

    private func testVoiceServer() {
        var raw = settings.reviewVoiceServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while raw.hasSuffix("/") { raw.removeLast() }
        guard let url = URL(string: raw + "/health") else {
            serverCheckSuccess = false
            serverCheckStatus = "Link không hợp lệ. Hãy dán đúng link https://...trycloudflare.com"
            return
        }
        isCheckingServer = true
        serverCheckStatus = ""
        Task {
            do {
                var req = URLRequest(url: url)
                req.timeoutInterval = 12
                let (data, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if code == 200,
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   (obj["status"] as? String) == "ok" {
                    let modelName = (obj["model"] as? String) ?? "Giọng Review Neural"
                    await MainActor.run {
                        self.serverCheckSuccess = true
                        self.serverCheckStatus = "✅ Đã kết nối \(modelName)!"
                        self.isCheckingServer = false
                    }
                } else {
                    await MainActor.run {
                        self.serverCheckSuccess = false
                        self.serverCheckStatus = "Server chưa phản hồi đúng (HTTP \(code)). Hãy kiểm tra tab Colab."
                        self.isCheckingServer = false
                    }
                }
            } catch {
                await MainActor.run {
                    self.serverCheckSuccess = false
                    self.serverCheckStatus = "Không kết nối được server: \(error.localizedDescription)"
                    self.isCheckingServer = false
                }
            }
        }
    }
}

// MARK: - 1-Tap TikTok WebView Login Sheet (Auto-captures `sessionid` for BV074_streaming)
struct TikTokTTSLoginSheet: View {
    let onCaptured: (String) -> Void
    @Environment(\.presentationMode) private var presentationMode
    @State private var statusHint: String = "Đăng nhập tài khoản TikTok — app tự lấy giọng Cô Gái Hoạt Ngôn ngay khi vào trang chủ!"
    @State private var manualScanTrigger: Int = 0
    @State private var resetTrigger: Int = 0

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "waveform.and.mic")
                        .foregroundColor(.pink)
                    Text(statusHint)
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color(UIColor.secondarySystemBackground))

                TikTokCookieWebView(
                    manualScanTrigger: manualScanTrigger,
                    resetTrigger: resetTrigger,
                    onStatus: { msg in
                        statusHint = msg
                    },
                    onSessionFound: { sid in
                        onCaptured(sid)
                    }
                )
            }
            .navigationTitle("Lấy giọng Cô Gái Hoạt Ngôn")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Đóng") {
                        presentationMode.wrappedValue.dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        manualScanTrigger += 1
                    } label: {
                        Text("Lấy ngay")
                            .fontWeight(.bold)
                    }
                }
                ToolbarItem(placement: .bottomBar) {
                    Button("Xóa phiên cũ & Đăng nhập lại") {
                        resetTrigger += 1
                    }
                    .font(.caption)
                    .foregroundColor(.orange)
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}

private struct TikTokCookieWebView: UIViewRepresentable {
    let manualScanTrigger: Int
    let resetTrigger: Int
    let onStatus: (String) -> Void
    let onSessionFound: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onStatus: onStatus, onSessionFound: onSessionFound)
    }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        cfg.allowsInlineMediaPlayback = true
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = context.coordinator
        wv.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Mobile/15E148 Safari/604.1"
        context.coordinator.attach(webView: wv)
        if let url = URL(string: "https://www.tiktok.com/login") {
            wv.load(URLRequest(url: url))
        }
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        if context.coordinator.lastScanTrigger != manualScanTrigger {
            context.coordinator.lastScanTrigger = manualScanTrigger
            context.coordinator.scanCookiesNow(userInitiated: true)
        }
        if context.coordinator.lastResetTrigger != resetTrigger {
            context.coordinator.lastResetTrigger = resetTrigger
            context.coordinator.clearTikTokCookiesAndReload()
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let onStatus: (String) -> Void
        let onSessionFound: (String) -> Void
        weak var webView: WKWebView?
        var lastScanTrigger: Int = 0
        var lastResetTrigger: Int = 0
        private var timer: Timer?
        private var didCapture: Bool = false

        init(onStatus: @escaping (String) -> Void, onSessionFound: @escaping (String) -> Void) {
            self.onStatus = onStatus
            self.onSessionFound = onSessionFound
        }

        deinit {
            timer?.invalidate()
        }

        func attach(webView: WKWebView) {
            self.webView = webView
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                self?.scanCookiesNow(userInitiated: false)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            scanCookiesNow(userInitiated: false)
        }

        func clearTikTokCookiesAndReload() {
            didCapture = false
            let store = WKWebsiteDataStore.default()
            store.fetchDataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes()) { [weak self] records in
                let tiktokRecords = records.filter { $0.displayName.lowercased().contains("tiktok") }
                store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: tiktokRecords) {
                    DispatchQueue.main.async {
                        self?.onStatus("Đã xóa phiên cũ — hãy đăng nhập lại TikTok.")
                        if let url = URL(string: "https://www.tiktok.com/login") {
                            self?.webView?.load(URLRequest(url: url))
                        }
                    }
                }
            }
        }

        func scanCookiesNow(userInitiated: Bool) {
            guard !didCapture, let wv = webView else { return }
            wv.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                guard let self = self, !self.didCapture else { return }
                let match = cookies.first(where: { c in
                    let dom = c.domain.lowercased()
                    let name = c.name.lowercased()
                    return dom.contains("tiktok") && (name == "sessionid" || name == "sessionid_ss") && c.value.count >= 16
                })
                DispatchQueue.main.async {
                    if let sid = match?.value {
                        self.didCapture = true
                        self.timer?.invalidate()
                        self.onStatus("✅ Đã lấy xong phiên giọng Cô Gái Hoạt Ngôn!")
                        self.onSessionFound(sid)
                    } else if userInitiated {
                        self.onStatus("⚠️ Chưa thấy phiên đăng nhập — hãy đăng nhập xong tài khoản TikTok trước rồi bấm Lấy ngay.")
                    }
                }
            }
        }
    }
}
