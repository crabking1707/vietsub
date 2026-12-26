import SwiftUI
import AVFoundation

struct SettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var storage: FileStorageManager

    @State private var rvcCheckStatus: String = ""
    @State private var rvcCheckSuccess: Bool = false
    @State private var isCheckingRVC: Bool = false

    var vietnameseVoices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices().filter { $0.language.lowercased().hasPrefix("vi") }
    }

    var body: some View {
        NavigationView {
            Form {
                Section(
                    header: Text("Giọng AI Tendou Alice (Blue Archive — RVC)"),
                    footer: Text("Mở file TendouAlice_RVC_Server.ipynb trên Google Colab (T4 GPU miễn phí) → Chạy tất cả → dán link trycloudflare.com vào đây. Nếu tắt server, app tự dùng giọng iPhone offline không bị lỗi.")
                ) {
                    Toggle("Bật lồng tiếng giọng Tendou Alice", isOn: $settings.useTendouAliceRVC)
                        .tint(.cyan)

                    if settings.useTendouAliceRVC {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Link Server Colab (HTTPS)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            TextField("https://xxxx.trycloudflare.com", text: $settings.rvcServerURL)
                                .keyboardType(.URL)
                                .autocapitalization(.none)
                                .disableAutocorrection(true)
                                .textFieldStyle(.roundedBorder)
                        }

                        Button {
                            testRVCServer()
                        } label: {
                            HStack {
                                if isCheckingRVC {
                                    ProgressView()
                                        .padding(.trailing, 4)
                                } else {
                                    Image(systemName: "antenna.radiowaves.left.and.right")
                                }
                                Text(isCheckingRVC ? "Đang kiểm tra kết nối..." : "Kiểm tra kết nối Tendou Alice")
                            }
                            .foregroundColor(.cyan)
                        }
                        .disabled(isCheckingRVC || settings.rvcServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        if !rvcCheckStatus.isEmpty {
                            Text(rvcCheckStatus)
                                .font(.caption)
                                .foregroundColor(rvcCheckSuccess ? .green : .orange)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Giọng đọc tiếng Việt gốc (trước khi đổi sang Alice)")
                                .font(.subheadline)
                            Picker("Giọng nền", selection: $settings.rvcBaseVoice) {
                                Text("Hoài My — Nữ (Khuyên dùng)").tag("vi-VN-HoaiMyNeural")
                                Text("Nam Minh — Nam").tag("vi-VN-NamMinhNeural")
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                        }

                        Stepper("Cao độ (Pitch): \(settings.rvcPitch > 0 ? "+" : "")\(settings.rvcPitch)", value: $settings.rvcPitch, in: -12...12)

                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Độ giống giọng Tendou Alice (Index)")
                                Spacer()
                                Text("\(Int(settings.rvcIndexRate * 100))%")
                                    .foregroundColor(.cyan)
                                    .font(.subheadline.weight(.semibold))
                            }
                            Slider(value: $settings.rvcIndexRate, in: 0.0...1.0)
                                .tint(.cyan)
                        }
                    }
                }

                Section(header: Text("Chế độ nhận diện (Siêu Tốc)")) {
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
                    Text("Mặc định dùng Neural Engine quét trực tiếp phụ đề Trung trên video (nhanh gấp 10 lần, không bao giờ sót chữ), tự động chuyển sang giọng nói nếu video không có sub.")
                        .font(.caption)
                        .foregroundColor(.secondary)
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

                Section(header: Text("Giọng iPhone Offline & Âm thanh")) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Giọng đọc iPhone (dùng khi tắt RVC)")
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
                            Text("Tốc độ đọc")
                            Spacer()
                            Text(String(format: "%.2fx", settings.speechRate / 0.5))
                                .foregroundColor(.cyan)
                                .font(.subheadline.weight(.semibold))
                        }
                        Slider(value: $settings.speechRate, in: 0.42...0.65)
                            .tint(.cyan)
                    }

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
                }

                Section(header: Text("Tối ưu video dài (1 – 2+ tiếng)")) {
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
                    header: Text("Dịch mượt chuẩn Review Truyện (Tuỳ chọn)"),
                    footer: Text("Để trống vẫn tự dịch siêu tốc miễn phí. Dán Gemini API Key miễn phí từ Google AI Studio nếu muốn văn phong review truyện mượt hơn nữa.")
                ) {
                    SecureField("Dán Gemini API Key (tuỳ chọn)", text: $settings.geminiAPIKey)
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
        }
        .navigationViewStyle(.stack)
    }

    private func testRVCServer() {
        var raw = settings.rvcServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while raw.hasSuffix("/") { raw.removeLast() }
        guard let url = URL(string: raw + "/health") else {
            rvcCheckSuccess = false
            rvcCheckStatus = "Link không hợp lệ. Hãy dán đúng link https://...trycloudflare.com"
            return
        }
        isCheckingRVC = true
        rvcCheckStatus = ""
        Task {
            do {
                var req = URLRequest(url: url)
                req.timeoutInterval = 12
                let (data, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if code == 200,
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   (obj["status"] as? String) == "ok" {
                    let modelName = (obj["model"] as? String) ?? "Tendou Alice"
                    let dev = (obj["device"] as? String) ?? "GPU"
                    await MainActor.run {
                        self.rvcCheckSuccess = true
                        self.rvcCheckStatus = "✅ Đã kết nối \(modelName) (\(dev))!"
                        self.isCheckingRVC = false
                    }
                } else {
                    await MainActor.run {
                        self.rvcCheckSuccess = false
                        self.rvcCheckStatus = "Server chưa phản hồi đúng (HTTP \(code)). Hãy kiểm tra tab Google Colab."
                        self.isCheckingRVC = false
                    }
                }
            } catch {
                await MainActor.run {
                    self.rvcCheckSuccess = false
                    self.rvcCheckStatus = "Không kết nối được server: \(error.localizedDescription)"
                    self.isCheckingRVC = false
                }
            }
        }
    }
}
