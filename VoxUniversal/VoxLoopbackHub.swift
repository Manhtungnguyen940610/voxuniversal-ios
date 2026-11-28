import Foundation
import Network

@MainActor
final class VoxLoopbackHub {
    static let shared = VoxLoopbackHub()

    private let listenerQueue = DispatchQueue(label: "xyz.tonytk.vox.host.loopback", qos: .userInteractive)
    private var listener: NWListener?
    private var activeClient: NWConnection?
    private var watchdogTimer: Timer?
    private var lastExtensionPacketAt: TimeInterval = 0
    private var lastConfirmedVisualSubAt: TimeInterval = 0
    private var lastVisualSubText: String = ""
    private var inFlightVideoReq = false
    private var inFlightAudioReq = false
    private var pendingAudioQueue: [Data] = []

    private init() {
        VoxAppState.shared.onControlModeChanged = { [weak self] in
            self?.pushCurrentControlModeToExtension()
        }
        VoxAudioDuckingPlayer.shared.onSpeakingStateChanged = { [weak self] _ in
            self?.pushCurrentControlModeToExtension()
        }
    }

    func startServer() {
        VoxAudioDuckingPlayer.shared.startBackgroundKeepAlive()
        guard listener == nil else { return }
        guard let port = NWEndpoint.Port(rawValue: 49877) else { return }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }

        do {
            let lst = try NWListener(using: params)
            lst.newConnectionHandler = { [weak self] conn in
                Task { @MainActor in
                    self?.acceptClient(conn)
                }
            }
            lst.start(queue: listenerQueue)
            listener = lst
        } catch {}

        watchdogTimer?.invalidate()
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                let alive = (ProcessInfo.processInfo.systemUptime - self.lastExtensionPacketAt) < 4.5
                if VoxAppState.shared.broadcastConnected != alive {
                    VoxAppState.shared.broadcastConnected = alive
                }
                if alive {
                    VoxAudioDuckingPlayer.shared.ensureKeepAliveActive()
                }
            }
        }
    }

    private func acceptClient(_ conn: NWConnection) {
        activeClient?.cancel()
        activeClient = conn
        lastExtensionPacketAt = ProcessInfo.processInfo.systemUptime
        VoxAppState.shared.broadcastConnected = true
        VoxAudioDuckingPlayer.shared.startBackgroundKeepAlive()
        VoxAudioDuckingPlayer.shared.ensureKeepAliveActive()

        conn.stateUpdateHandler = { [weak self] st in
            if st == .ready {
                Task { @MainActor in
                    self?.pushCurrentControlModeToExtension()
                }
            }
        }
        conn.start(queue: listenerQueue)
        readNextPacketHeader(from: conn)
    }

    func pushCurrentControlModeToExtension() {
        guard let conn = activeClient else { return }
        // Full-Duplex v1.3: never send mode 3 deafening! SampleHandler records 100% of audio continuously.
        let modeByte = UInt8(VoxAppState.shared.sourceMode.rawValue)
        let pkt = Data([0x80, modeByte])
        conn.send(content: pkt, completion: .contentProcessed { _ in })
    }

    private nonisolated func readNextPacketHeader(from conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 5, maximumLength: 5) { [weak self] data, _, isComplete, err in
            guard let self = self else { return }
            guard let hdr = data, hdr.count == 5, err == nil else {
                if !isComplete { conn.cancel() }
                return
            }
            let pktType = hdr[hdr.startIndex]
            var lenBE: UInt32 = 0
            _ = withUnsafeMutableBytes(of: &lenBE) { dst in
                hdr.subdata(in: (hdr.startIndex + 1)..<(hdr.startIndex + 5)).copyBytes(to: dst)
            }
            let payloadLen = Int(UInt32(bigEndian: lenBE))
            if payloadLen <= 0 || payloadLen > 3_500_000 {
                if !isComplete { self.readNextPacketHeader(from: conn) }
                return
            }
            self.readExactPayload(from: conn, type: pktType, remaining: payloadLen, buffer: Data())
        }
    }

    private nonisolated func readExactPayload(from conn: NWConnection, type: UInt8, remaining: Int, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: remaining) { [weak self] chunk, _, isComplete, err in
            guard let self = self else { return }
            guard let c = chunk, !c.isEmpty, err == nil else {
                if !isComplete { conn.cancel() }
                return
            }
            var acc = buffer
            acc.append(c)
            let left = remaining - c.count
            if left > 0 {
                self.readExactPayload(from: conn, type: type, remaining: left, buffer: acc)
            } else {
                Task { @MainActor in
                    self.handleIncomingPacket(type: type, payload: acc)
                }
                self.readNextPacketHeader(from: conn)
            }
        }
    }

    private func handleIncomingPacket(type: UInt8, payload: Data) {
        let now = ProcessInfo.processInfo.systemUptime
        lastExtensionPacketAt = now
        if !VoxAppState.shared.broadcastConnected {
            VoxAppState.shared.broadcastConnected = true
        }
        VoxAudioDuckingPlayer.shared.ensureKeepAliveActive()

        switch type {
        case 0x01:
            guard VoxAppState.shared.sourceMode != .audioOnly else { return }
            guard !inFlightVideoReq else { return }
            inFlightVideoReq = true
            Task {
                defer { self.inFlightVideoReq = false }
                await self.dispatchVideoCropJPEG(payload)
            }
        case 0x02:
            guard VoxAppState.shared.sourceMode != .subOnly else { return }
            // In Hybrid mode, yield ONLY if a REAL visual subtitle was confirmed by the server within the last 2.2s
            if VoxAppState.shared.sourceMode == .hybrid && (now - lastConfirmedVisualSubAt) < 2.2 {
                return
            }
            VoxAppState.shared.receivedAudioChunks += 1
            if VoxAppState.shared.spokenCount == 0 {
                VoxAppState.shared.lastSubtitle = "🎧 Đang dịch câu thoại #\(VoxAppState.shared.receivedAudioChunks) từ ứng dụng..."
            }
            // True Pipelined Translation: even while AVAudioPlayer is speaking the current sentence,
            // immediately translate the flushed pre-TTS utterance on RTX 4090 so the next sentence plays with 0ms gap!
            if inFlightAudioReq {
                if pendingAudioQueue.count >= 3 {
                    pendingAudioQueue.removeFirst(pendingAudioQueue.count - 2)
                }
                pendingAudioQueue.append(payload)
                return
            }
            inFlightAudioReq = true
            Task {
                await self.processAudioQueue(initialWAV: payload)
            }
        case 0x03:
            pushCurrentControlModeToExtension()
        case 0x04:
            guard VoxAppState.shared.sourceMode != .audioOnly else { return }
            guard let ccText = String(data: payload, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  ccText.count >= 2 else { return }
            if ccText == lastVisualSubText { return }
            lastVisualSubText = ccText
            lastConfirmedVisualSubAt = now
            Task {
                await self.dispatchFastTextDub(ccText, isTailOnly: false, voiceOverride: nil, isVisualCC: true)
            }
        default:
            break
        }
    }

    private func processAudioQueue(initialWAV: Data) async {
        var current: Data? = initialWAV
        while let wav = current {
            await dispatchAudioUtteranceWAV(wav)
            if !pendingAudioQueue.isEmpty {
                current = pendingAudioQueue.removeFirst()
            } else {
                current = nil
            }
        }
        inFlightAudioReq = false
    }

    // MARK: - 3-Tier Dispatch (Home LAN -> Tailscale -> 5G HTTPS Cloud Bridge)

    func dispatchVideoCropJPEG(_ jpegData: Data) async {
        let b64 = jpegData.base64EncodedString()
        let st = VoxAppState.shared

        if let directHost = directSidecarBase(for: st.activeTier) {
            if await tryDirectSidecarCrop(baseURL: directHost, imageB64: b64) {
                return
            }
        }
        await sendCloudBridgeRequest([
            "type": "crop_frame",
            "image_b64": b64,
            "voice_id": st.femaleVoice,
            "tempo": st.tempo,
            "clause_split": true,
        ], isVisualCrop: true)
    }

    func dispatchAudioUtteranceWAV(_ wavData: Data) async {
        let b64 = wavData.base64EncodedString()
        let st = VoxAppState.shared
        let guards = VoxAudioDuckingPlayer.shared.recentSpokenTexts

        let payload: [String: Any] = [
            "type": "audio_utterance",
            "audio_b64": b64,
            "format": "wav",
            "out_format": "mp3",
            "app_kind": "cinema",
            "profile": "ios_universal_live",
            "voice_id": st.femaleVoice,
            "female_voice_id": st.femaleVoice,
            "male_voice_id": st.maleVoice,
            "fixed_audio_voice": st.autoGender ? "" : st.femaleVoice,
            "tempo": st.tempo,
            "echo_guard_texts": guards,
        ]

        if let directHost = directSidecarBase(for: st.activeTier),
           let u = URL(string: directHost + "/api/vox/dub-audio") {
            var req = URLRequest(url: u)
            req.httpMethod = "POST"
            req.timeoutInterval = 7
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
            if let (d, r) = try? await URLSession.shared.data(for: req),
               let hr = r as? HTTPURLResponse, hr.statusCode == 200 {
                let (tail, voiceUsed) = handleBridgeJSONResponseWithVoice(d, isVisualCrop: false)
                if let tailText = tail, !tailText.isEmpty {
                    await dispatchFastTextDub(tailText, isTailOnly: true, voiceOverride: voiceUsed, isVisualCC: false)
                }
                return
            }
        }
        await sendCloudBridgeRequest(payload, isVisualCrop: false)
    }

    func dispatchFastTextDub(_ text: String, isTailOnly: Bool, voiceOverride: String?, isVisualCC: Bool, playImmediately: Bool = true) async -> Data? {
        let st = VoxAppState.shared
        let targetVoice = voiceOverride ?? st.femaleVoice
        let payload: [String: Any] = [
            "type": "dub_text",
            "text": text,
            "tail_only": isTailOnly,
            "clause_split": !isTailOnly && playImmediately,
            "profile": "ios_universal_live",
            "voice_id": targetVoice,
            "tempo": st.tempo,
        ]
        if let directHost = directSidecarBase(for: st.activeTier),
           let u = URL(string: directHost + "/api/vox/dub-text") {
            var req = URLRequest(url: u)
            req.httpMethod = "POST"
            req.timeoutInterval = 6
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
            if let (d, r) = try? await URLSession.shared.data(for: req),
               let hr = r as? HTTPURLResponse, hr.statusCode == 200 {
                if !playImmediately {
                    if let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                       let b64 = (obj["audio_b64"] as? String),
                       let audioData = Data(base64Encoded: b64) {
                        return audioData
                    }
                    return nil
                }
                let (tail, voiceUsed) = handleBridgeJSONResponseWithVoice(d, isVisualCrop: false)
                if !isTailOnly, let tailText = tail, !tailText.isEmpty {
                    await dispatchFastTextDub(tailText, isTailOnly: true, voiceOverride: voiceUsed, isVisualCC: isVisualCC)
                }
                return nil
            }
        }
        if !playImmediately {
            guard st.isPaired, let url = URL(string: st.cloudHTTPSURL) else { return nil }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 9
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(st.deviceToken, forHTTPHeaderField: "X-Vox-Token")
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
            if let (d, r) = try? await URLSession.shared.data(for: req),
               (r as? HTTPURLResponse)?.statusCode == 200,
               let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
               let b64 = (obj["audio_b64"] as? String) {
                return Data(base64Encoded: b64)
            }
            return nil
        }
        await sendCloudBridgeRequest(payload, isTailFollowup: isTailOnly, isVisualCrop: false)
        return nil
    }

    func fetchYouTubeLookaheadCues(url: String, playheadSec: Double) async -> [[String: Any]] {
        let st = VoxAppState.shared
        let body: [String: Any] = [
            "type": "yt_lookahead",
            "url": url,
            "playhead_sec": playheadSec,
            "window_sec": 22.0,
        ]
        if let directHost = directSidecarBase(for: st.activeTier),
           let u = URL(string: directHost + "/api/vox/yt-lookahead") {
            var req = URLRequest(url: u)
            req.httpMethod = "POST"
            req.timeoutInterval = 11
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
            if let (d, r) = try? await URLSession.shared.data(for: req),
               (r as? HTTPURLResponse)?.statusCode == 200,
               let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
               let cues = obj["cues"] as? [[String: Any]] {
                return cues
            }
        }
        guard st.isPaired, let cloudURL = URL(string: st.cloudHTTPSURL) else { return [] }
        var req = URLRequest(url: cloudURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 13
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(st.deviceToken, forHTTPHeaderField: "X-Vox-Token")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        if let (d, r) = try? await URLSession.shared.data(for: req),
           (r as? HTTPURLResponse)?.statusCode == 200,
           let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
           let cues = obj["cues"] as? [[String: Any]] {
            return cues
        }
        return []
    }

    func sendCloudBridgeRequest(_ body: [String: Any], isTailFollowup: Bool = false, isVisualCrop: Bool = false) async {
        let st = VoxAppState.shared
        guard st.isPaired, let url = URL(string: st.cloudHTTPSURL) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 13
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(st.deviceToken, forHTTPHeaderField: "X-Vox-Token")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return }
            let (tail, voiceUsed) = handleBridgeJSONResponseWithVoice(data, isVisualCrop: isVisualCrop)
            if !isTailFollowup, let tailText = tail, !tailText.isEmpty {
                await sendCloudBridgeRequest([
                    "type": "dub_text",
                    "text": tailText,
                    "tail_only": true,
                    "voice_id": voiceUsed,
                    "tempo": st.tempo,
                ], isTailFollowup: true, isVisualCrop: isVisualCrop)
            }
        } catch {}
    }

    private func handleBridgeJSONResponseWithVoice(_ data: Data, isVisualCrop: Bool) -> (String?, String) {
        let fallbackVoice = VoxAppState.shared.femaleVoice
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (obj["ok"] as? Bool) == true,
              (obj["empty"] as? Bool) != true else { return (nil, fallbackVoice) }
        guard let b64 = (obj["audio_b64"] as? String) ?? (obj["wav_b64"] as? String),
              let audioData = Data(base64Encoded: b64) else { return (nil, fallbackVoice) }
        let fullText = ((obj["full_text"] as? String) ?? (obj["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if isVisualCrop && fullText.count >= 2 {
            if fullText == lastVisualSubText {
                return (nil, fallbackVoice)
            }
            lastVisualSubText = fullText
            lastConfirmedVisualSubAt = ProcessInfo.processInfo.systemUptime
        }
        let spk = (obj["voice"] as? String) ?? (obj["speaker"] as? String) ?? fallbackVoice
        VoxAudioDuckingPlayer.shared.enqueueDubAudio(mp3OrWavData: audioData, text: fullText, speaker: spk)
        return (obj["tail_text"] as? String, spk)
    }

    private func directSidecarBase(for tier: String) -> String? {
        if tier == "lan" { return "http://192.168.0.211:8766" }
        if tier == "tailscale" { return "http://100.68.97.40:8766" }
        return nil
    }

    private func tryDirectSidecarCrop(baseURL: String, imageB64: String) async -> Bool {
        let st = VoxAppState.shared
        guard let ocrURL = URL(string: baseURL + "/api/internal/ocr-crop"),
              let ttsURL = URL(string: baseURL + "/api/internal/tts-wav") else { return false }
        var ocrReq = URLRequest(url: ocrURL)
        ocrReq.httpMethod = "POST"
        ocrReq.timeoutInterval = 5.5
        ocrReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        ocrReq.httpBody = try? JSONSerialization.data(withJSONObject: [
            "image_b64": imageB64,
            "app_kind": "cinema",
            "pre_cropped": true,
        ])
        guard let (od, orsp) = try? await URLSession.shared.data(for: ocrReq),
              (orsp as? HTTPURLResponse)?.statusCode == 200,
              let oj = (try? JSONSerialization.jsonObject(with: od)) as? [String: Any] else { return false }
        let vi = ((oj["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if vi.count < 2 { return true }
        if vi == lastVisualSubText {
            lastConfirmedVisualSubAt = ProcessInfo.processInfo.systemUptime
            return true
        }
        lastVisualSubText = vi
        lastConfirmedVisualSubAt = ProcessInfo.processInfo.systemUptime

        var ttsReq = URLRequest(url: ttsURL)
        ttsReq.httpMethod = "POST"
        ttsReq.timeoutInterval = 7
        ttsReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        ttsReq.httpBody = try? JSONSerialization.data(withJSONObject: [
            "text": vi,
            "voice_id": st.femaleVoice,
            "tempo": st.tempo,
            "format": "mp3",
            "vip": true,
        ])
        guard let (td, trsp) = try? await URLSession.shared.data(for: ttsReq),
              (trsp as? HTTPURLResponse)?.statusCode == 200,
              td.count > 128 else { return false }
        VoxAudioDuckingPlayer.shared.enqueueDubAudio(mp3OrWavData: td, text: vi, speaker: st.femaleVoice)
        return true
    }
}
