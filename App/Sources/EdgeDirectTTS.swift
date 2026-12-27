import Foundation
import CryptoKit
import AVFoundation

/// Zero-Colab, 100% on-iPhone Vietnamese Review Voice Engine:
/// 0) TikTok / CapCut TTS (BV074_streaming = Cô Gái Hoạt Ngôn, BV075_streaming = Thanh Niên Tự Tin)
/// 1) Microsoft Edge Neural TTS (vi-VN-NamMinhNeural / vi-VN-HoaiMyNeural) directly via WebSocket
/// 2) Automatic fallback: Google Translate TTS MP3 (free, zero API key, always online)
/// 3) Automatic offline fallback: Serialized iOS AVSpeechSynthesizer -> 16-bit PCM WAV
enum EdgeDirectTTS {
    private static let trustedToken = "6A5AA1D4EAFF4E9FB37E23D68491D6F4"
    private static let secMsGecVersion = "1-130.0.2849.68"
    private static let sharedSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 14
        cfg.timeoutIntervalForResource = 18
        cfg.httpMaximumConnectionsPerHost = 12
        return URLSession(configuration: cfg)
    }()

    /// Compute desired speech rate % (+8% .. +45%) so Vietnamese dub fits original video without stretching video.
    static func computeRatePercent(text: String, slotDuration: Double, naturalVoiceSpeed: Bool) -> Int {
        if naturalVoiceSpeed { return 6 }
        let words = max(1, text.split(separator: " ").count)
        let neededWps = Double(words) / max(0.65, slotDuration)
        // Normal Vietnamese Edge Neural speed is ~3.3 words/sec
        if neededWps <= 3.3 { return 10 }
        let ratio = (neededWps / 3.2) - 1.0
        let pct = Int((ratio * 100.0).rounded())
        return min(65, max(12, pct + 10))
    }

    /// Primary entry point: tries Edge Neural WS -> Google Translate MP3 -> Serial iOS WAV.
    static func synthesizeWithFallback(
        text: String,
        mp3URL: URL,
        wavURL: URL,
        neuralVoice: String,
        pitchHz: Int,
        slotDuration: Double,
        naturalVoiceSpeed: Bool,
        iosBaseRate: Float,
        iosVoiceId: String
    ) async -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let ratePct = computeRatePercent(text: trimmed, slotDuration: slotDuration, naturalVoiceSpeed: naturalVoiceSpeed)

        // Layer 0: TikTok / CapCut Native Voices (Cô Gái Hoạt Ngôn = BV074_streaming, Thanh Niên Tự Tin = BV075_streaming)
        var effectiveEdgeVoice = neuralVoice
        var effectivePitchHz = pitchHz
        var effectiveRatePct = ratePct

        if neuralVoice.hasPrefix("tiktok:") {
            let ttVoice = String(neuralVoice.dropFirst("tiktok:".count))
            for attempt in 1...2 {
                if await synthesizeViaTikTokTTS(text: trimmed, outputURL: mp3URL, voice: ttVoice) {
                    return mp3URL.lastPathComponent
                }
                if attempt == 1 {
                    try? await Task.sleep(nanoseconds: 260_000_000)
                }
            }
            // Seamless fallback to closest lively Edge Neural voice if TikTok TTS proxy is busy
            if ttVoice == "BV074_streaming" {
                effectiveEdgeVoice = "vi-VN-HoaiMyNeural"
                effectivePitchHz = max(pitchHz, 6)
                effectiveRatePct = min(65, max(ratePct, 16))
            } else {
                effectiveEdgeVoice = "vi-VN-NamMinhNeural"
                effectivePitchHz = max(pitchHz, 2)
            }
        }

        // Layer 1: Direct Microsoft Edge Neural TTS (Nam Minh / Hoai My) with 1 quick retry for 100% consistent voice!
        for attempt in 1...2 {
            if await synthesizeViaEdgeWebSocket(
                text: trimmed,
                outputURL: mp3URL,
                voice: effectiveEdgeVoice,
                ratePercent: effectiveRatePct,
                pitchHz: effectivePitchHz
            ) {
                return mp3URL.lastPathComponent
            }
            if attempt == 1 {
                try? await Task.sleep(nanoseconds: 280_000_000)
            }
        }

        // Layer 2: Google Translate Vietnamese MP3 fallback (100% free, zero API key)
        if await synthesizeViaGoogleTTS(text: trimmed, outputURL: mp3URL) {
            return mp3URL.lastPathComponent
        }

        // Layer 3: Fixed serialized iOS Offline AVSpeechSynthesizer -> 16-bit PCM WAV
        if await SerialOfflineTTS.shared.synthesizeToWAV(
            text: trimmed,
            outputURL: wavURL,
            baseRate: iosBaseRate,
            slotDuration: slotDuration,
            naturalVoiceSpeed: naturalVoiceSpeed,
            voiceIdentifier: iosVoiceId
        ) {
            return wavURL.lastPathComponent
        }

        return nil
    }

    // MARK: - Layer 1: Direct Microsoft Edge Neural TTS over WebSocket
    static func synthesizeViaEdgeWebSocket(
        text: String,
        outputURL: URL,
        voice: String = "vi-VN-NamMinhNeural",
        ratePercent: Int = 12,
        pitchHz: Int = 0
    ) async -> Bool {
        let connId = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let gec = makeSecMsGec()
        let urlStr = "wss://speech.platform.bing.com/consumer/speech/synthesize/readaloud/edge/v1?TrustedClientToken=\(trustedToken)&Sec-MS-GEC=\(gec)&Sec-MS-GEC-Version=\(secMsGecVersion)&ConnectionId=\(connId)"
        guard let url = URL(string: urlStr) else { return false }

        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36 Edg/130.0.0.0", forHTTPHeaderField: "User-Agent")
        req.setValue("chrome-extension://jdiccldimpdaibmpdkjnbmckianbfold", forHTTPHeaderField: "Origin")
        req.setValue("no-cache", forHTTPHeaderField: "Pragma")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.setValue("muid=\(UUID().uuidString.replacingOccurrences(of: "-", with: "").uppercased())", forHTTPHeaderField: "Cookie")

        let ws = sharedSession.webSocketTask(with: req)
        ws.resume()

        // Hard 9-second watchdog so a silently stalled WebSocket immediately falls back to Google TTS
        let watchdog = DispatchWorkItem {
            ws.cancel(with: .goingAway, reason: nil)
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 9.0, execute: watchdog)

        defer {
            watchdog.cancel()
            ws.cancel(with: .normalClosure, reason: nil)
        }

        let ts = isoTimestamp()
        let speechConfigMsg = "X-Timestamp:\(ts)\r\nContent-Type:application/json; charset=utf-8\r\nPath:speech.config\r\n\r\n{\"context\":{\"synthesis\":{\"audio\":{\"metadataoptions\":{\"sentenceBoundaryEnabled\":\"false\",\"wordBoundaryEnabled\":\"false\"},\"outputFormat\":\"audio-24khz-48kbitrate-mono-mp3\"}}}}\r\n"

        let rateStr = ratePercent >= 0 ? "+\(ratePercent)%" : "\(ratePercent)%"
        let pitchStr = pitchHz >= 0 ? "+\(pitchHz)Hz" : "\(pitchHz)Hz"
        let escaped = xmlEscape(text)
        let reqId = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let ssmlMsg = "X-RequestId:\(reqId)\r\nContent-Type:application/ssml+xml\r\nX-Timestamp:\(ts)Z\r\nPath:ssml\r\n\r\n<speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' xml:lang='vi-VN'><voice name='\(voice)'><prosody pitch='\(pitchStr)' rate='\(rateStr)' volume='+0%'>\(escaped)</prosody></voice></speak>"

        do {
            try await ws.send(.string(speechConfigMsg))
            try await ws.send(.string(ssmlMsg))

            var audioBytes = Data()
            let deadline = Date().addingTimeInterval(14)

            while Date() < deadline {
                let message = try await ws.receive()
                switch message {
                case .string(let str):
                    if str.contains("Path:turn.end") {
                        if audioBytes.count > 400 {
                            try audioBytes.write(to: outputURL, options: .atomic)
                            return true
                        }
                        return false
                    }
                case .data(let data):
                    if data.count >= 2 {
                        let headerLen = Int(data[0]) << 8 | Int(data[1])
                        let bodyStart = 2 + headerLen
                        if bodyStart < data.count {
                            let headerData = data.subdata(in: 2..<bodyStart)
                            if let headerStr = String(data: headerData, encoding: .utf8),
                               headerStr.contains("Path:audio") {
                                audioBytes.append(data.subdata(in: bodyStart..<data.count))
                            }
                        }
                    }
                @unknown default:
                    break
                }
            }
            if audioBytes.count > 400 {
                try audioBytes.write(to: outputURL, options: .atomic)
                return true
            }
        } catch {
            return false
        }
        return false
    }

    // MARK: - Layer 2: Google Translate Vietnamese MP3 Fallback (Free, Always Available)
    static func synthesizeViaGoogleTTS(text: String, outputURL: URL) async -> Bool {
        let chunks = splitTextForTTS(text, maxChars: 175)
        guard !chunks.isEmpty else { return false }

        var combinedMP3 = Data()
        for chunk in chunks {
            guard let encoded = chunk.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                  let url = URL(string: "https://translate.google.com/translate_tts?ie=UTF-8&tl=vi&client=tw-ob&q=\(encoded)") else {
                continue
            }
            var req = URLRequest(url: url)
            req.timeoutInterval = 12
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
            req.setValue("https://translate.google.com/", forHTTPHeaderField: "Referer")

            if let (data, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200...299).contains(http.statusCode),
               data.count > 300 {
                combinedMP3.append(data)
            }
        }

        guard combinedMP3.count > 400 else { return false }
        do {
            try combinedMP3.write(to: outputURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Layer 0: TikTok / CapCut TTS (BV074_streaming = Cô Gái Hoạt Ngôn, BV075_streaming = Thanh Niên Tự Tin)
    static func synthesizeViaTikTokTTS(
        text: String,
        outputURL: URL,
        voice: String = "BV074_streaming"
    ) async -> Bool {
        let chunks = splitTextForTTS(text, maxChars: 210)
        guard !chunks.isEmpty else { return false }

        let endpoints = [
            "https://tiktok-tts.weilnet.workers.dev/api/generation",
            "https://gesserit.co/api/tiktok-tts"
        ]

        var combinedMP3 = Data()
        for chunk in chunks {
            var chunkAudio: Data? = nil
            for ep in endpoints {
                guard let url = URL(string: ep) else { continue }
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.timeoutInterval = 12
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
                let payload: [String: Any] = ["text": chunk, "voice": voice]
                req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

                if let (data, resp) = try? await sharedSession.data(for: req),
                   let http = resp as? HTTPURLResponse,
                   (200...299).contains(http.statusCode),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    let b64 = (json["data"] as? String) ?? (json["base64"] as? String)
                    if let b64 = b64, !b64.isEmpty,
                       let mp3 = Data(base64Encoded: b64, options: .ignoreUnknownCharacters),
                       mp3.count > 400 {
                        chunkAudio = mp3
                        break
                    }
                }
            }
            guard let okData = chunkAudio else { return false }
            combinedMP3.append(okData)
        }

        guard combinedMP3.count > 400 else { return false }
        do {
            try combinedMP3.write(to: outputURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Quick connectivity test + live sample audio for SettingsView
    static func testDirectConnection(voice: String, pitchHz: Int = 0) async -> (Bool, String, URL?) {
        let sample = "Xin chào, mình là Cua Vietsub. Hôm nay cùng cậu xem lão cha bá đạo này ra tay nhé!"
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cua_tts_preview.mp3")
        try? FileManager.default.removeItem(at: tmp)

        if voice.hasPrefix("tiktok:") {
            let ttVoice = String(voice.dropFirst("tiktok:".count))
            if await synthesizeViaTikTokTTS(text: sample, outputURL: tmp, voice: ttVoice) {
                let label = ttVoice == "BV074_streaming" ? "Cô Gái Hoạt Ngôn" : "Thanh Niên Tự Tin"
                return (true, "✅ Giọng \(label) (CapCut/TikTok) hoạt động 100%! Đang phát nghe thử...", tmp)
            }
            let fbVoice = ttVoice == "BV074_streaming" ? "vi-VN-HoaiMyNeural" : "vi-VN-NamMinhNeural"
            let fbPitch = ttVoice == "BV074_streaming" ? max(pitchHz, 6) : max(pitchHz, 2)
            if await synthesizeViaEdgeWebSocket(text: sample, outputURL: tmp, voice: fbVoice, ratePercent: 16, pitchHz: fbPitch) {
                return (true, "⚠️ Server giọng TikTok đang bận — tự chuyển mượt sang giọng Nữ Hoạt Ngôn Neural (Hoài My +6Hz)!", tmp)
            }
        } else {
            if await synthesizeViaEdgeWebSocket(text: sample, outputURL: tmp, voice: voice, ratePercent: 10, pitchHz: pitchHz) {
                return (true, "✅ Giọng Review Neural trực tiếp trên iPhone hoạt động 100%! Đang phát nghe thử...", tmp)
            }
        }
        if await synthesizeViaGoogleTTS(text: sample, outputURL: tmp) {
            return (true, "✅ Đang dùng giọng dự phòng Google TTS trực tiếp (không cần Colab)!", tmp)
        }
        return (false, "⚠️ Không kết nối được mạng — app sẽ tự dùng giọng iPhone Offline.", nil)
    }

    private static func makeSecMsGec() -> String {
        let unixNow = Date().timeIntervalSince1970
        let winSeconds = unixNow + 11_644_473_600.0
        let rounded = winSeconds - winSeconds.truncatingRemainder(dividingBy: 300.0)
        let ticks = Int64(rounded * 10_000_000.0)
        let input = "\(ticks)\(trustedToken)"
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02X", $0) }.joined()
    }

    private static let isoLock = NSLock()
    private static let sharedISOFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "EEE MMM dd yyyy HH:mm:ss 'GMT+0000 (Coordinated Universal Time)'"
        return f
    }()

    private static func isoTimestamp() -> String {
        isoLock.lock()
        defer { isoLock.unlock() }
        return sharedISOFormatter.string(from: Date())
    }

    private static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
         .replacingOccurrences(of: "\"", with: "&quot;")
         .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static func splitTextForTTS(_ text: String, maxChars: Int) -> [String] {
        if text.count <= maxChars { return [text] }
        let words = text.split(separator: " ")
        var res: [String] = []
        var cur = ""
        for w in words {
            let cand = cur.isEmpty ? String(w) : cur + " " + w
            if cand.count > maxChars && !cur.isEmpty {
                res.append(cur)
                cur = String(w)
            } else {
                cur = cand
            }
        }
        if !cur.isEmpty { res.append(cur) }
        return res
    }
}

/// Layer 3: Serialized iOS Offline AVSpeechSynthesizer -> 16-bit PCM WAV (prevents iOS 18 parallel buffer drops!)
actor SerialOfflineTTS {
    static let shared = SerialOfflineTTS()

    func synthesizeToWAV(
        text: String,
        outputURL: URL,
        baseRate: Float,
        slotDuration: Double,
        naturalVoiceSpeed: Bool,
        voiceIdentifier: String
    ) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.mixWithOthers])
        try? AVAudioSession.sharedInstance().setActive(true)

        var adaptiveRate = baseRate
        if !naturalVoiceSpeed {
            let wordCount = max(1, trimmed.split(separator: " ").count)
            let neededWps = Double(wordCount) / max(0.65, slotDuration)
            if neededWps > 3.4 {
                let extra = Float(min(0.12, (neededWps - 3.4) * 0.025))
                adaptiveRate = min(0.65, baseRate + extra)
            }
        }

        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
        }

        return await withCheckedContinuation { cont in
            let synth = AVSpeechSynthesizer()
            let utterance = AVSpeechUtterance(string: trimmed)
            if !voiceIdentifier.isEmpty, let v = AVSpeechSynthesisVoice(identifier: voiceIdentifier) {
                utterance.voice = v
            } else {
                utterance.voice = AVSpeechSynthesisVoice(language: "vi-VN")
            }
            utterance.rate = min(max(adaptiveRate, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
            utterance.pitchMultiplier = 1.02

            let lock = NSLock()
            var audioFile: AVAudioFile?
            var didResume = false
            var retainedSynth: AVSpeechSynthesizer? = synth
            var wroteFrames: AVAudioFrameCount = 0

            func finishOnce() {
                lock.lock()
                defer { lock.unlock() }
                guard !didResume else { return }
                didResume = true
                audioFile = nil
                retainedSynth = nil
                _ = retainedSynth
                let ok = wroteFrames > 0 && FileManager.default.fileExists(atPath: outputURL.path)
                cont.resume(returning: ok)
            }

            synth.write(utterance) { buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                if pcm.frameLength == 0 {
                    finishOnce()
                    return
                }
                lock.lock()
                defer { lock.unlock() }
                guard !didResume else { return }
                do {
                    if audioFile == nil {
                        let wavSettings: [String: Any] = [
                            AVFormatIDKey: kAudioFormatLinearPCM,
                            AVSampleRateKey: pcm.format.sampleRate,
                            AVNumberOfChannelsKey: pcm.format.channelCount,
                            AVLinearPCMBitDepthKey: 16,
                            AVLinearPCMIsFloatKey: false,
                            AVLinearPCMIsBigEndianKey: false,
                            AVLinearPCMIsNonInterleaved: false
                        ]
                        audioFile = try AVAudioFile(
                            forWriting: outputURL,
                            settings: wavSettings,
                            commonFormat: pcm.format.commonFormat,
                            interleaved: pcm.format.isInterleaved
                        )
                    }
                    try audioFile?.write(from: pcm)
                    wroteFrames += pcm.frameLength
                } catch {}
            }

            DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
                finishOnce()
            }
        }
    }
}
