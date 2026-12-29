import Foundation
import CryptoKit
import AVFoundation

/// Zero-Colab, 100% on-iPhone Vietnamese Review Voice Engine (v2.8.2):
/// 0) TikTok / CapCut Direct TTS (BV074_streaming = Cô Gái Hoạt Ngôn, BV075_streaming = Thanh Niên Tự Tin)
///    - Direct official TikTok endpoints (Asia/Singapore `alisg` first) using auto-captured `sessionid`
///    - Plus public proxy fallback if user hasn't signed into TikTok yet
/// 1) Microsoft Edge Neural TTS v2 (Sec-MS-GEC v2 CS64+SHA256, `2-155.0.4283.45` — zero HTTP 403!)
///    - vi-VN-HoaiMyNeural / vi-VN-NamMinhNeural directly via WebSocket
/// 2) Automatic fallback: Google Translate TTS MP3 (free, zero API key, always online)
/// 3) Automatic offline fallback: Serialized iOS AVSpeechSynthesizer -> 16-bit PCM WAV
enum EdgeDirectTTS {
    private static let trustedToken = "6A5AA1D4EAFF4E9FB37E23D68491D6F4"
    private static let edgeVersion = "155.0.4283.45"
    private static let secMsGecVersion = "2-155.0.4283.45"
    private static let copyrightPrefix = Data("Copyright (C) Microsoft Corporation. All rights reserved.".utf8)

    private static let tiktokDirectHosts: [String] = [
        "https://api22-normal-c-alisg.tiktokv.com/media/api/text/speech/invoke/",
        "https://api16-normal-c-alisg.tiktokv.com/media/api/text/speech/invoke/",
        "https://api22-core-c-alisg.tiktokv.com/media/api/text/speech/invoke/",
        "https://api16-core-c-alisg.tiktokv.com/media/api/text/speech/invoke/",
        "https://api16-normal-v6.tiktokv.com/media/api/text/speech/invoke/",
        "https://api16-normal-c-useast1a.tiktokv.com/media/api/text/speech/invoke/",
        "https://api16-normal-useast5.us.tiktokv.com/media/api/text/speech/invoke/",
        "https://api22-normal-c-useast2a.tiktokv.com/media/api/text/speech/invoke/"
    ]

    private static let tiktokHostLock = NSLock()
    private static var cachedWorkingTikTokHost: String? = nil

    private static let sharedSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 14
        cfg.timeoutIntervalForResource = 18
        cfg.httpMaximumConnectionsPerHost = 12
        return URLSession(configuration: cfg)
    }()

    /// Compute desired speech rate % (+8% .. +65%) so Vietnamese dub fits original video without stretching video.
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

    static func savedTikTokSessionID() -> String {
        (UserDefaults.standard.string(forKey: "tiktokTTSSessionID") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Primary entry point: tries TikTok Direct/Proxy -> Edge Neural WS v2 -> Google Translate MP3 -> Serial iOS WAV.
    static func synthesizeWithFallback(
        text: String,
        mp3URL: URL,
        wavURL: URL,
        neuralVoice: String,
        pitchHz: Int,
        slotDuration: Double,
        naturalVoiceSpeed: Bool,
        iosBaseRate: Float,
        iosVoiceId: String,
        tiktokSessionId: String? = nil
    ) async -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let ratePct = computeRatePercent(text: trimmed, slotDuration: slotDuration, naturalVoiceSpeed: naturalVoiceSpeed)
        let sessionId = (tiktokSessionId ?? savedTikTokSessionID()).trimmingCharacters(in: .whitespacesAndNewlines)

        // Layer 0: TikTok / CapCut Native Voices (Cô Gái Hoạt Ngôn = BV074_streaming, Thanh Niên Tự Tin = BV075_streaming)
        var effectiveEdgeVoice = neuralVoice
        var effectivePitchHz = pitchHz
        var effectiveRatePct = ratePct

        // Strip any stray Hanzi characters so Vietnamese Neural/TikTok voices never choke and drop to Google TTS!
        let spokenText = trimmed
            .replacingOccurrences(of: #"\p{Han}+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let safeText = spokenText.isEmpty ? trimmed : spokenText

        if neuralVoice.hasPrefix("tiktok:") {
            let ttVoice = String(neuralVoice.dropFirst("tiktok:".count))
            for attempt in 1...3 {
                if await synthesizeViaTikTokTTS(text: safeText, outputURL: mp3URL, voice: ttVoice, sessionId: sessionId) {
                    return mp3URL.lastPathComponent
                }
                if attempt < 3 {
                    try? await Task.sleep(nanoseconds: UInt64(attempt) * 350_000_000)
                }
            }
            // Seamless fallback to lively Edge Neural v2 voice (NOT Google!) if TikTok session is missing/expired
            if ttVoice == "BV074_streaming" {
                effectiveEdgeVoice = "vi-VN-HoaiMyNeural"
                effectivePitchHz = max(pitchHz, 6)
                effectiveRatePct = min(65, max(ratePct, 16))
            } else {
                effectiveEdgeVoice = "vi-VN-NamMinhNeural"
                effectivePitchHz = max(pitchHz, 2)
            }
        }

        // Layer 1: Direct Microsoft Edge Neural TTS v2 (Nam Minh / Hoai My) with 4 retries + backoff so voice NEVER randomly drops to Google!
        for attempt in 1...4 {
            if await synthesizeViaEdgeWebSocket(
                text: safeText,
                outputURL: mp3URL,
                voice: effectiveEdgeVoice,
                ratePercent: effectiveRatePct,
                pitchHz: effectivePitchHz
            ) {
                return mp3URL.lastPathComponent
            }
            if attempt < 4 {
                try? await Task.sleep(nanoseconds: UInt64(attempt) * 400_000_000)
            }
        }

        // Layer 2: Google Translate Vietnamese MP3 fallback (last online resort)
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

    // MARK: - Layer 0: TikTok / CapCut TTS (BV074_streaming = Cô Gái Hoạt Ngôn, BV075_streaming = Thanh Niên Tự Tin)
    static func synthesizeViaTikTokTTS(
        text: String,
        outputURL: URL,
        voice: String = "BV074_streaming",
        sessionId: String = ""
    ) async -> Bool {
        let chunks = splitTextForTTS(text, maxChars: 200)
        guard !chunks.isEmpty else { return false }

        // 0A: Direct Official TikTok TTS API when user has linked TikTok SessionID (100% real BV074_streaming!)
        let cleanSid = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanSid.isEmpty {
            if await synthesizeViaTikTokDirectAPI(chunks: chunks, outputURL: outputURL, voice: voice, sessionId: cleanSid) {
                return true
            }
        }

        // 0B: Public free proxy fallback (when no sessionid is provided yet)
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
                req.timeoutInterval = 8
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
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

    private static func orderedTikTokHosts() -> [String] {
        tiktokHostLock.lock()
        let cached = cachedWorkingTikTokHost
        tiktokHostLock.unlock()
        if let cached = cached {
            return [cached] + tiktokDirectHosts.filter { $0 != cached }
        }
        return tiktokDirectHosts
    }

    private static func rememberWorkingTikTokHost(_ host: String) {
        tiktokHostLock.lock()
        cachedWorkingTikTokHost = host
        tiktokHostLock.unlock()
    }

    private static func synthesizeViaTikTokDirectAPI(
        chunks: [String],
        outputURL: URL,
        voice: String,
        sessionId: String
    ) async -> Bool {
        let ua = "com.zhiliaoapp.musically/2022600030 (Linux; U; Android 7.1.2; es_ES; SM-G988N; Build/NRD90M;tt-ok/3.12.13.1)"
        var combinedMP3 = Data()

        for chunk in chunks {
            let sanitized = chunk
                .replacingOccurrences(of: "+", with: " cộng ")
                .replacingOccurrences(of: "&", with: " và ")
            var allowed = CharacterSet.urlQueryAllowed
            allowed.remove(charactersIn: "+&=?/#")
            guard let encodedText = sanitized.addingPercentEncoding(withAllowedCharacters: allowed) else {
                return false
            }

            var chunkAudio: Data? = nil
            for host in orderedTikTokHosts() {
                let urlStr = "\(host)?text_speaker=\(voice)&req_text=\(encodedText)&speaker_map_type=0&aid=1233"
                guard let url = URL(string: urlStr) else { continue }
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.timeoutInterval = 10
                req.setValue(ua, forHTTPHeaderField: "User-Agent")
                req.setValue("sessionid=\(sessionId)", forHTTPHeaderField: "Cookie")

                if let (data, resp) = try? await sharedSession.data(for: req),
                   let http = resp as? HTTPURLResponse,
                   (200...299).contains(http.statusCode),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let dataObj = json["data"] as? [String: Any],
                   let vStr = dataObj["v_str"] as? String,
                   !vStr.isEmpty,
                   let mp3 = Data(base64Encoded: vStr, options: .ignoreUnknownCharacters),
                   mp3.count > 400 {
                    rememberWorkingTikTokHost(host)
                    chunkAudio = mp3
                    break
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

    // MARK: - Layer 1: Direct Microsoft Edge Neural TTS over WebSocket (Sec-MS-GEC v2)
    static func synthesizeViaEdgeWebSocket(
        text: String,
        outputURL: URL,
        voice: String = "vi-VN-HoaiMyNeural",
        ratePercent: Int = 12,
        pitchHz: Int = 0
    ) async -> Bool {
        let connId = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let gec = makeSecMsGecV2()
        let urlStr = "wss://speech.platform.bing.com/consumer/speech/synthesize/readaloud/edge/v1?TrustedClientToken=\(trustedToken)&Sec-MS-GEC=\(gec)&Sec-MS-GEC-Version=\(secMsGecVersion)&ConnectionId=\(connId)"
        guard let url = URL(string: urlStr) else { return false }

        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/155.0.0.0 Safari/537.36 Edg/\(edgeVersion)", forHTTPHeaderField: "User-Agent")
        req.setValue("chrome-extension://jdiccldimpdaibmpdkjnbmckianbfold", forHTTPHeaderField: "Origin")
        req.setValue("no-cache", forHTTPHeaderField: "Pragma")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.setValue("muid=\(UUID().uuidString.replacingOccurrences(of: "-", with: "").uppercased())", forHTTPHeaderField: "Cookie")

        let ws = sharedSession.webSocketTask(with: req)
        ws.resume()

        // Hard 9-second watchdog so a silently stalled WebSocket immediately falls back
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

    // MARK: - Layer 2: Google Translate Vietnamese MP3 Fallback (Last Online Resort)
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

    /// Quick connectivity test + live sample audio for SettingsView (transparently reports exact active engine!)
    static func testDirectConnection(voice: String, pitchHz: Int = 0, sessionId: String? = nil) async -> (Bool, String, URL?) {
        let sample = "Xin chào, mình là Cua Vietsub. Hôm nay cùng cậu xem lão cha bá đạo này ra tay nhé!"
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cua_tts_preview.mp3")
        try? FileManager.default.removeItem(at: tmp)

        let sid = (sessionId ?? savedTikTokSessionID()).trimmingCharacters(in: .whitespacesAndNewlines)

        if voice.hasPrefix("tiktok:") {
            let ttVoice = String(voice.dropFirst("tiktok:".count))
            let label = ttVoice == "BV074_streaming" ? "Cô Gái Hoạt Ngôn" : "Thanh Niên Tự Tin"
            if await synthesizeViaTikTokTTS(text: sample, outputURL: tmp, voice: ttVoice, sessionId: sid) {
                return (true, "✅ Đang phát chuẩn 100% giọng \(label) (CapCut/TikTok gốc)!", tmp)
            }
            let fbVoice = ttVoice == "BV074_streaming" ? "vi-VN-HoaiMyNeural" : "vi-VN-NamMinhNeural"
            let fbPitch = ttVoice == "BV074_streaming" ? max(pitchHz, 6) : max(pitchHz, 2)
            if await synthesizeViaEdgeWebSocket(text: sample, outputURL: tmp, voice: fbVoice, ratePercent: 16, pitchHz: fbPitch) {
                let hint = sid.isEmpty
                    ? "Bấm nút \"Đăng nhập TikTok 1 chạm\" ở trên để kích hoạt giọng \(label) gốc!"
                    : "Session TikTok đã hết hạn — bấm \"Đăng nhập TikTok 1 chạm\" để làm mới!"
                return (true, "⚡ Đang phát giọng Hoài My Neural (Edge v2 +6Hz). \(hint)", tmp)
            }
        } else {
            if await synthesizeViaEdgeWebSocket(text: sample, outputURL: tmp, voice: voice, ratePercent: 10, pitchHz: pitchHz) {
                let label = voice.contains("HoaiMy") ? "Hoài My Neural" : "Nam Minh Neural"
                return (true, "✅ Giọng \(label) (Edge v2) hoạt động 100%! Đang phát nghe thử...", tmp)
            }
        }
        if await synthesizeViaGoogleTTS(text: sample, outputURL: tmp) {
            return (false, "⚠️ Mạng đang chặn Edge/TikTok nên tạm phát giọng Google dự phòng. Hãy thử đổi Wi‑Fi/4G hoặc bấm Đăng nhập TikTok!", tmp)
        }
        return (false, "⚠️ Không kết nối được mạng — app sẽ tự dùng giọng iPhone Offline.", nil)
    }

    // MARK: - Microsoft Edge Sec-MS-GEC v2 (CS64 + SHA-256, Edge 155+)
    static func makeSecMsGecV2(unixMicroseconds: Int64? = nil) -> String {
        let unixUs = unixMicroseconds ?? Int64(Date().timeIntervalSince1970 * 1_000_000.0)
        let unixToFiletimeUs: Int64 = 11_644_473_600 * 1_000_000
        let windowUs: Int64 = 300_000_000
        let chromiumUs = unixUs + unixToFiletimeUs
        let ticks = (chromiumUs / windowUs) * windowUs * 10

        var payload = copyrightPrefix
        payload.append(Data("\(ticks)\(trustedToken)".utf8))

        let digestBytes = Data(SHA256.hash(data: payload))
        let dataWords = wordsLE4Even(payload)
        let digestWords = wordsLE4Even(digestBytes)

        let (x0, y0) = cs64WordSwap(words: dataWords, keyWords: digestWords)
        let (x1, y1) = cs64Reversible(words: dataWords, keyWords: digestWords)

        var cs64Bytes = Data(capacity: 8)
        var le0 = (x0 ^ x1).littleEndian
        var le1 = (y0 ^ y1).littleEndian
        withUnsafeBytes(of: &le0) { cs64Bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: &le1) { cs64Bytes.append(contentsOf: $0) }

        let cs64Hex = cs64Bytes.map { String(format: "%02X", $0) }.joined()
        let shaHex = digestBytes.map { String(format: "%02X", $0) }.joined()
        return "\(cs64Hex)-\(shaHex)"
    }

    private static func rol16(_ value: UInt32) -> UInt32 {
        (value << 16) | (value >> 16)
    }

    private static func wordsLE4Even(_ data: Data) -> [UInt32] {
        guard !data.isEmpty else { return [] }
        var bytes = [UInt8](data)
        let rem = bytes.count % 4
        if rem != 0 {
            bytes.append(contentsOf: repeatElement(UInt8(0), count: 4 - rem))
        }
        var words: [UInt32] = []
        words.reserveCapacity((bytes.count / 4) + 1)
        var i = 0
        while i < bytes.count {
            let w = UInt32(bytes[i])
                | (UInt32(bytes[i + 1]) << 8)
                | (UInt32(bytes[i + 2]) << 16)
                | (UInt32(bytes[i + 3]) << 24)
            words.append(w)
            i += 4
        }
        if words.count % 2 != 0 {
            words.append(0)
        }
        return words
    }

    private static func cs64WordSwap(words: [UInt32], keyWords: [UInt32]) -> (UInt32, UInt32) {
        guard keyWords.count >= 2 else { return (0, 0) }
        let a = keyWords[0] | 1
        let b = keyWords[1] | 1
        var acc: UInt32 = 0
        var last: UInt32 = 0
        var i = 0
        while i + 1 < words.count {
            let x = words[i]
            let y = words[i + 1]

            var t = (rol16(x) &* 0xEF0569FB) &+ (x &* a)
            t = rol16(t)
            var q = t &* 0x76F50F34
            q = (rol16(q) &* 0xC3EFEA97) &+ q
            acc = acc &+ q

            t = (rol16(y) &* 0xC31713DB) &+ (y &* b)
            t = rol16(t)
            q = t &* 0x1881CE3C
            last = (rol16(q) &* 0x35BD1EC9) &+ q
            acc = acc &+ last

            i += 2
        }
        return (last, acc)
    }

    private static func cs64Reversible(words: [UInt32], keyWords: [UInt32]) -> (UInt32, UInt32) {
        guard keyWords.count >= 2 else { return (0, 0) }
        let a = keyWords[0] | 1
        let b = keyWords[1] | 1
        let constants: [UInt32] = [0xCF98B111, 0x87085B9F, 0x12CEB96D, 0x257E1D83]
        var state: UInt32 = 0
        var acc: UInt32 = 0
        var i = 0
        while i + 1 < words.count {
            let x = words[i]
            let y = words[i + 1]

            state = (state &+ x) &* a
            for c in constants {
                state = rol16(state) &* c
            }
            var t = (y &+ state) &* b
            t = rol16(t) &* 0xA27416F5
            t = rol16(t) &* 0xD38396FF
            t = rol16(t)
            acc = acc &+ state
            state = rol16(t &* 0x7C932B89) &* 0xBFA49F69
            acc = acc &+ state

            i += 2
        }
        return (state, acc)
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
