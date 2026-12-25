import SwiftUI
import AVFoundation

struct SettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var storage: FileStorageManager

    var vietnameseVoices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices().filter { $0.language.lowercased().hasPrefix("vi") }
    }

    var body: some View {
        NavigationView {
            Form {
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

                Section(header: Text("Giọng lồng tiếng & Âm thanh")) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Giọng đọc tiếng Việt")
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
                    footer: Text("Để trống vẫn tự dịch miễn phí. Dán Gemini API Key miễn phí từ Google AI Studio nếu muốn bản dịch mượt hơn nữa.")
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
}
