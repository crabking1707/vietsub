import SwiftUI
import AVFoundation

struct SettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var storage: FileStorageManager
    @ObservedObject private var yt = YouTubeManager.shared
    @ObservedObject private var tt = TikTokManager.shared

    @State private var serverCheckStatus: String = ""
    @State private var serverCheckSuccess: Bool = false
    @State private var isCheckingServer: Bool = false
    @State private var previewPlayer: AVAudioPlayer? = nil
    @State private var geminiKeyDraft: String = ""
    @State private var showGeminiKey: Bool = false
    @State private var isVerifyingGeminiKey: Bool = false
    @State private var geminiKeyStatus: String = ""
    @State private var geminiKeyValid: Bool = false

    var vietnameseVoices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices().filter { $0.language.lowercased().hasPrefix("vi") }
    }

    var body: some View {
        NavigationView {
            Form {
                Section(
                    header: Text("Giọng Lồng Tiếng Chuẩn Review Truyện (Vanh Vietsub)"),
                    footer: Text("Hỗ trợ trực tiếp giọng Cô Gái Hoạt Ngôn (CapCut/TikTok), Thanh Niên Tự Tin và Nam Minh / Hoài My Neural ngay trên iPhone — KHÔNG CẦN Colab. Nếu server TikTok bận, app tự chuyển mượt sang Hoài My Neural +6Hz.")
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
                                Text("Cô Gái Hoạt Ngôn — Nữ CapCut/TikTok (Hot)").tag("tiktok:BV074_streaming")
                                Text("Thanh Niên Tự Tin — Nam CapCut/TikTok").tag("tiktok:BV075_streaming")
                                Text("Nam Minh — Nam trầm ấm (Giống Vanh Vietsub)").tag("vi-VN-NamMinhNeural")
                                Text("Hoài My — Nữ truyền cảm (Edge Neural)").tag("vi-VN-HoaiMyNeural")
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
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

                Section(
                    header: Text("Đồng bộ Giọng nói & Video"),
                    footer: Text("Mặc định TẮT: Giữ nguyên 100% tốc độ & thời lượng video gốc, tự tăng tốc nhẹ giọng đọc ở các câu dài để khớp thoại mượt mà.")
                ) {
                    Toggle("Giảm tốc độ video thay vì tăng tốc giọng", isOn: $settings.slowDownVideoToMatchVoice)
                        .tint(.cyan)
                }

                Section(
                    header: Text("Tự động đăng YouTube (Công khai + Thumbnail)"),
                    footer: Text("Dùng đăng nhập Google OAuth chính chủ (không lưu mật khẩu). Tự tạo ảnh bìa 1280x720, tiêu đề, mô tả và đăng công khai ngay khi xử lý xong.")
                ) {
                    Toggle("Tự tạo Thumbnail & đăng YouTube khi xong", isOn: $settings.autoUploadYouTube)
                        .tint(.red)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Google OAuth iOS Client ID")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextField("123456-xxxx.apps.googleusercontent.com", text: $settings.youtubeOAuthClientID)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                            .textFieldStyle(.roundedBorder)
                    }

                    if yt.isSignedIn {
                        HStack {
                            Image(systemName: "checkmark.seal.fill")
                                .foregroundColor(.green)
                            Text(yt.channelTitle.isEmpty ? "Đã kết nối YouTube" : "Kênh: \(yt.channelTitle)")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Button("Ngắt", role: .destructive) {
                                yt.signOut()
                            }
                            .font(.caption)
                        }
                    } else {
                        Button {
                            yt.signIn(clientID: settings.youtubeOAuthClientID)
                        } label: {
                            HStack {
                                Image(systemName: "play.rectangle.fill")
                                    .foregroundColor(.red)
                                Text(yt.isBusy ? "Đang kết nối Google..." : "Đăng nhập YouTube bằng Google")
                            }
                        }
                        .disabled(yt.isBusy || settings.youtubeOAuthClientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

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
                    footer: Text("Dùng chung Thumbnail & Tiêu đề với YouTube. Video ≤ 10 phút đăng FULL; > 10 phút tự cắt từ đầu tới đoạn cao trào hay nhất (video 2-3 tiếng cắt tối đa 20-30 phút) rồi tự ghép Outro @CUAVIETSUB-1707 ở cuối tất cả video. Nếu chưa nhập Client Key, app vẫn tự cắt ghép Outro + copy tiêu đề để đăng 1 chạm.")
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

                    if tt.isSignedIn {
                        HStack {
                            Image(systemName: "checkmark.seal.fill")
                                .foregroundColor(.green)
                            Text(tt.displayName.isEmpty ? "Đã kết nối TikTok (\(settings.tiktokAccountEmail))" : "TikTok: \(tt.displayName)")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Button("Ngắt", role: .destructive) {
                                tt.signOut()
                            }
                            .font(.caption)
                        }
                    } else {
                        Button {
                            tt.signIn(
                                clientKey: settings.tiktokClientKey,
                                clientSecret: settings.tiktokClientSecret,
                                accountEmail: settings.tiktokAccountEmail,
                                redirectURI: settings.tiktokRedirectURI
                            )
                        } label: {
                            HStack {
                                Image(systemName: "music.note.tv.fill")
                                    .foregroundColor(.pink)
                                Text(tt.isBusy ? "Đang mở đăng nhập TikTok..." : "Kết nối TikTok (\(settings.tiktokAccountEmail))")
                            }
                        }
                        .disabled(tt.isBusy)
                    }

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
                        Text("Outro mặc định: @CUAVIETSUB-1707 (đã tích hợp sẵn, tự ghép cuối mọi video TikTok)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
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
                        Text("✅ Đã lưu Key (\(settings.geminiAPIKey.prefix(8))•••)")
                            .font(.caption)
                            .foregroundColor(.green)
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
            }
        }
        .navigationViewStyle(.stack)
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
            guard let encoded = cleaned.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                  let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models?key=\(encoded)") else {
                await MainActor.run {
                    self.isVerifyingGeminiKey = false
                    self.geminiKeyValid = false
                    self.geminiKeyStatus = "⚠️ Key chứa ký tự không hợp lệ."
                }
                return
            }
            var req = URLRequest(url: url)
            req.timeoutInterval = 12
            do {
                let (_, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                await MainActor.run {
                    self.isVerifyingGeminiKey = false
                    if code == 200 {
                        self.geminiKeyValid = true
                        self.geminiKeyStatus = "✅ Đã lưu & xác nhận Gemini API Key hoạt động tốt!"
                    } else {
                        self.geminiKeyValid = false
                        self.geminiKeyStatus = "⚠️ Đã lưu nhưng Key chưa đúng hoặc bị giới hạn (HTTP \(code)). Hãy kiểm tra lại trên Google AI Studio."
                    }
                }
            } catch {
                await MainActor.run {
                    self.isVerifyingGeminiKey = false
                    self.geminiKeyValid = true
                    self.geminiKeyStatus = "✅ Đã lưu Key (chưa kiểm tra được mạng lúc này)."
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
        Task {
            let (ok, msg, audioURL) = await EdgeDirectTTS.testDirectConnection(voice: voice, pitchHz: pitch)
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
