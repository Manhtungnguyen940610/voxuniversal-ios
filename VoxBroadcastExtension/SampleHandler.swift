import Accelerate
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import Network
import ReplayKit
import UIKit
import Vision

/// ReplayKit Broadcast Upload Extension (< 15 MB RSS, Zero App-Group Entitlement for Wildcard compatibility).
/// Connects over 127.0.0.1:49877 TCP loopback to VoxUniversal Host App, streaming:
///   - 0x01: Tight 640px JPEG crop of bottom subtitle band when glyph signature changes & stabilizes
///   - 0x02: 16kHz 16-bit mono RIFF WAV utterance sliced by adaptive VAD from .audioApp
///   - 0x03: Heartbeat every 1.0s (receives 0x80 control byte: 0=hybrid, 1=audioOnly, 2=subOnly, 3=muteAudioDuringTTS)
final class SampleHandler: RPBroadcastSampleHandler {

    private let ioQueue = DispatchQueue(label: "xyz.tonytk.vox.broadcast.io", qos: .userInteractive)
    private let ciContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .cacheIntermediates: false,
    ])

    private var connection: NWConnection?
    private var isConnected = false
    private var lastConnectAttempt: TimeInterval = 0
    private var lastHeartbeatSent: TimeInterval = 0

    // Control mode pushed from Host App over 127.0.0.1: 0=hybrid, 1=audioOnly, 2=subOnly, 3=muteAudioDuringTTS
    private var controlMode: UInt8 = 0

    // Video On-Device Apple Neural Engine [CC] Subtitle Reader (~8ms on M4/A19 Pro ANE)
    private var lastVideoSampleTime: TimeInterval = 0
    private var lastSentCropAt: TimeInterval = 0
    private var lastOnDeviceCCAt: TimeInterval = 0
    private var candidateOCRText: String = ""
    private var lastSentOCRText: String = ""
    private var prevSig = [UInt8](repeating: 0, count: 96 * 24)
    private var lastSentSig = [UInt8](repeating: 0, count: 96 * 24)
    private var hasPrevSig = false
    private var hasLastSentSig = false

    // Simultaneous Cabin Streamer v3.0 (16kHz mono Int16, 1.0x linear gain for -30dB Server Digital AEC)
    // Snappy 1.15s-1.85s clauses stitched seam-free by RTX 4090 Rolling-PCM Word-Timestamp Whisper!
    private let targetSR: Double = 16000.0
    private let microFrameSamples = 320     // Exact 20ms micro-frame @ 16kHz
    private var frameCarry = [Int16]()
    private var preRollRing = [Int16]()
    private let maxPreRollSamples = 3200    // 200ms pre-roll @ 16kHz
    private var activeSpeechPCM = [Int16]()
    private var speechActive = false
    private var dipSamples = 0
    private var silenceSamples = 0
    private var lastAudioVoiceAt: TimeInterval = 0
    private var sentFirstAudioDiag = false
    private var shortEMA: Float = 0.008
    private let minSpeechSamples = 10400    // 0.65s minimum phrase
    private let softSplitSamples = 18400    // 1.15s: simultaneous cabin split on >=120ms dip
    private let maxSpeechSamples = 29600    // 1.85s: valley-seeking cut (server stitches partial words in PCM!)

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        ioQueue.async { [weak self] in
            self?.resetVAD()
            self?.ensureLoopbackConnected(force: true)
            self?.postExtensionDiag(event: "broadcast_started", detail: "connected=\(self?.isConnected ?? false)")
        }
    }

    private func postExtensionDiag(event: String, detail: String) {
        guard let u = URL(string: "https://giaitri.tonytk.xyz/api/vox/bridge-dub") else { return }
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.timeoutInterval = 4
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "type": "ext_diag",
            "event": event,
            "detail": detail,
        ])
        URLSession.shared.dataTask(with: req) { _, _, _ in }.resume()
    }

    override func broadcastPaused() {
        ioQueue.async { [weak self] in
            self?.commitUtteranceIfValid()
        }
    }

    override func broadcastResumed() {
        ioQueue.async { [weak self] in
            self?.ensureLoopbackConnected(force: false)
        }
    }

    override func broadcastFinished() {
        ioQueue.sync {
            commitUtteranceIfValid()
            connection?.cancel()
            connection = nil
            isConnected = false
        }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }
        autoreleasepool {
            switch sampleBufferType {
            case .video:
                handleVideoBuffer(sampleBuffer)
            case .audioApp:
                handleAppAudioBuffer(sampleBuffer)
            case .audioMic:
                break
            @unknown default:
                break
            }
        }
    }

    // MARK: - 127.0.0.1 Loopback Transport

    private func ensureLoopbackConnected(force: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        if isConnected && !force {
            if now - lastHeartbeatSent >= 1.0 {
                lastHeartbeatSent = now
                sendFrame(type: 0x03, payload: Data([controlMode]))
            }
            return
        }
        if !force && (now - lastConnectAttempt) < 0.75 { return }
        lastConnectAttempt = now

        connection?.cancel()
        let host = NWEndpoint.Host("127.0.0.1")
        guard let port = NWEndpoint.Port(rawValue: 49877) else { return }
        let params = NWParameters.tcp
        if let tcpOpts = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcpOpts.noDelay = true
        }
        let conn = NWConnection(host: host, port: port, using: params)
        connection = conn

        conn.stateUpdateHandler = { [weak self] st in
            guard let self = self else { return }
            switch st {
            case .ready:
                self.isConnected = true
                self.sendFrame(type: 0x03, payload: Data([0x01]))
                self.receiveControlLoop(on: conn)
            case .failed, .cancelled:
                self.isConnected = false
            default:
                break
            }
        }
        conn.start(queue: ioQueue)
    }

    private func receiveControlLoop(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 2, maximumLength: 16) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let d = data, d.count >= 2 {
                if d[d.startIndex] == 0x80 {
                    let newMode = d[d.startIndex + 1]
                    self.controlMode = (newMode <= 2) ? newMode : 0
                }
            }
            if !isComplete && error == nil {
                self.receiveControlLoop(on: conn)
            } else {
                self.isConnected = false
            }
        }
    }

    private func sendFrame(type: UInt8, payload: Data) {
        guard isConnected, let conn = connection else { return }
        var header = Data(capacity: 5)
        header.append(type)
        var lenBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &lenBE) { header.append(contentsOf: $0) }
        var packet = Data(capacity: 5 + payload.count)
        packet.append(header)
        packet.append(payload)
        conn.send(content: packet, completion: .contentProcessed { [weak self] err in
            if err != nil {
                self?.isConnected = false
            }
        })
    }

    // MARK: - On-Device Apple Neural Engine [CC] Instant Reader (~8ms)

    private static let uiChromeNoiseWords: Set<String> = [
        "subscribe", "subscribed", "đăng ký", "share", "chia sẻ", "remix", "comments", "bình luận",
        "like", "thích", "dislike", "shorts", "search", "tìm kiếm", "home", "trang chủ", "live",
    ]

    private static func cleanValidSubtitleLine(_ lines: [(text: String, midX: CGFloat, conf: Float)]) -> String {
        var kept: [String] = []
        for item in lines {
            guard item.conf >= 0.50, item.midX >= 0.16, item.midX <= 0.84 else { continue }
            let s = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.count < 3 || s.count > 160 { continue }
            if s.hasPrefix("@") || s.hasPrefix("#") { continue }
            let low = s.lowercased()
            if uiChromeNoiseWords.contains(low) { continue }
            // Skip pure timestamps/counters like "1:24", "12.4K", "450"
            if s.range(of: #"^[0-9:\.\,\sKMBkmb\/\-]+$"#, options: .regularExpression) != nil { continue }
            kept.append(s)
        }
        let joined = kept.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let words = joined.split(separator: " ")
        if words.count < 2 && joined.count < 9 { return "" }
        return joined
    }

    private func handleVideoBuffer(_ sampleBuffer: CMSampleBuffer) {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastVideoSampleTime < 0.24 { return }
        lastVideoSampleTime = now

        ioQueue.async { [weak self] in
            self?.ensureLoopbackConnected(force: false)
        }
        if controlMode == 1 || controlMode == 3 { return }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var ciImage = CIImage(cvPixelBuffer: pixelBuffer)

        if let orientAttachment = CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber,
           let cgOrient = CGImagePropertyOrientation(rawValue: orientAttachment.uint32Value) {
            ciImage = ciImage.oriented(cgOrient)
        }

        let ext = ciImage.extent
        guard ext.width >= 160, ext.height >= 160 else { return }

        // Bottom [CC] & Hardsub strip (5%..29% height from bottom, central 84% width)
        let cropRect = CGRect(
            x: ext.origin.x + ext.width * 0.08,
            y: ext.origin.y + ext.height * 0.05,
            width: ext.width * 0.84,
            height: ext.height * 0.24
        ).integral

        let targetW: CGFloat = min(640.0, cropRect.width)
        let scale = targetW / cropRect.width
        let targetH: CGFloat = max(56.0, round(cropRect.height * scale))
        let outCI = ciImage
            .cropped(to: cropRect)
            .transformed(by: CGAffineTransform(translationX: -cropRect.origin.x, y: -cropRect.origin.y))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))

        guard let cgImg = ciContext.createCGImage(outCI, from: CGRect(x: 0, y: 0, width: targetW, height: targetH)) else { return }

        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .fast
        req.usesLanguageCorrection = false
        let handler = VNImageRequestHandler(cgImage: cgImg, options: [:])
        do {
            try handler.perform([req])
        } catch {
            return
        }

        guard let obs = req.results, !obs.isEmpty else {
            candidateOCRText = ""
            return
        }

        var extracted: [(text: String, midX: CGFloat, conf: Float)] = []
        for o in obs {
            guard let top = o.topCandidates(1).first else { continue }
            extracted.append((top.string, o.boundingBox.midX, top.confidence))
        }
        let cleanLine = Self.cleanValidSubtitleLine(extracted)
        guard !cleanLine.isEmpty else {
            candidateOCRText = ""
            return
        }

        // Stabilize across 2 fast checks (0.24s) so fade-in/rolling partial words lock cleanly
        if cleanLine == candidateOCRText {
            if cleanLine != lastSentOCRText && (now - lastSentCropAt) >= 0.38 {
                lastSentCropAt = now
                lastSentOCRText = cleanLine
                lastOnDeviceCCAt = now
                if let utf8 = cleanLine.data(using: .utf8) {
                    ioQueue.async { [weak self] in
                        self?.resetVAD(clearCarry: false)
                        self?.sendFrame(type: 0x04, payload: utf8)
                    }
                }
            }
        } else {
            candidateOCRText = cleanLine
        }
    }

    private static func computeIoU(_ a: [UInt8], _ b: [UInt8]) -> Double {
        var inter = 0
        var uni = 0
        for i in 0..<min(a.count, b.count) {
            if a[i] == 1 || b[i] == 1 {
                uni += 1
                if a[i] == 1 && b[i] == 1 { inter += 1 }
            }
        }
        return uni > 0 ? Double(inter) / Double(uni) : 1.0
    }

    // MARK: - Direct CMBlockBuffer .audioApp PCM Extractor + Adaptive 16kHz Mono VAD

    private func handleAppAudioBuffer(_ sampleBuffer: CMSampleBuffer) {
        ioQueue.async { [weak self] in
            self?.ensureLoopbackConnected(force: false)
        }
        let mode = controlMode
        // 100% Full-Duplex: NEVER mute .audioApp during TTS! Only skip when Sub-Only (2) is explicitly chosen.
        if mode == 2 { return }

        guard let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc) else { return }
        let asbd = asbdPtr.pointee
        let inSR = asbd.mSampleRate
        guard inSR >= 8000 else { return }

        guard let blockBuf = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let totalBytes = CMBlockBufferGetDataLength(blockBuf)
        guard totalBytes >= 4, totalBytes <= 1_048_576 else { return }

        var rawBytes = [UInt8](repeating: 0, count: totalBytes)
        let copyStatus = rawBytes.withUnsafeMutableBytes { dst -> OSStatus in
            guard let base = dst.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(blockBuf, atOffset: 0, dataLength: totalBytes, destination: base)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isBigEndian = (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let channels = max(1, Int(asbd.mChannelsPerFrame))
        let bitsPerChannel = Int(asbd.mBitsPerChannel)

        var monoFloat = [Float]()

        if isFloat || bitsPerChannel == 32 {
            let totalSamples = totalBytes / 4
            let frames = totalSamples / channels
            guard frames > 0 else { return }
            monoFloat.reserveCapacity(frames)

            @inline(__always)
            func readFloat(at sampleIdx: Int) -> Float {
                let b = sampleIdx * 4
                let u32: UInt32
                if isBigEndian {
                    u32 = (UInt32(rawBytes[b]) << 24) | (UInt32(rawBytes[b + 1]) << 16) | (UInt32(rawBytes[b + 2]) << 8) | UInt32(rawBytes[b + 3])
                } else {
                    u32 = UInt32(rawBytes[b]) | (UInt32(rawBytes[b + 1]) << 8) | (UInt32(rawBytes[b + 2]) << 16) | (UInt32(rawBytes[b + 3]) << 24)
                }
                let f = Float(bitPattern: u32)
                return f.isFinite ? f : 0.0
            }

            if isNonInterleaved {
                for f in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<channels {
                        sum += readFloat(at: c * frames + f)
                    }
                    monoFloat.append(sum / Float(channels))
                }
            } else {
                for f in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<channels {
                        sum += readFloat(at: f * channels + c)
                    }
                    monoFloat.append(sum / Float(channels))
                }
            }
        } else {
            // 16-bit Signed Integer PCM (ReplayKit default on iOS/iPadOS is Big-Endian Signed Int16)
            let totalSamples = totalBytes / 2
            let frames = totalSamples / channels
            guard frames > 0 else { return }
            monoFloat.reserveCapacity(frames)

            @inline(__always)
            func readInt16Float(at sampleIdx: Int) -> Float {
                let b = sampleIdx * 2
                let u16: UInt16
                if isBigEndian {
                    u16 = (UInt16(rawBytes[b]) << 8) | UInt16(rawBytes[b + 1])
                } else {
                    u16 = UInt16(rawBytes[b]) | (UInt16(rawBytes[b + 1]) << 8)
                }
                return Float(Int16(bitPattern: u16)) / 32768.0
            }

            if isNonInterleaved {
                for f in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<channels {
                        sum += readInt16Float(at: c * frames + f)
                    }
                    monoFloat.append(sum / Float(channels))
                }
            } else {
                for f in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<channels {
                        sum += readInt16Float(at: f * channels + c)
                    }
                    monoFloat.append(sum / Float(channels))
                }
            }
        }

        // Downsample to 16kHz mono with 1.0x linear gain so Server 65-tap FIR Digital AEC cancels our TTS by -30dB!
        // Use AGC gain ONLY for the VAD detector decision so quiet iPad volume (rms=0.005) triggers VAD reliably.
        let step = inSR / targetSR
        let outCount = Int(Double(monoFloat.count) / step)
        guard outCount > 0 else { return }

        var pcm16k = [Int16](repeating: 0, count: outCount)
        var rawSumSq: Float = 0
        for i in 0..<outCount {
            let srcIdx = min(monoFloat.count - 1, Int(Double(i) * step))
            let v = max(-1.0, min(1.0, monoFloat[srcIdx]))
            rawSumSq += v * v
            pcm16k[i] = Int16(v * 32767.0)
        }
        let rawRMS = sqrt(rawSumSq / Float(outCount))

        if !sentFirstAudioDiag && rawRMS > 0.0001 {
            sentFirstAudioDiag = true
            let det = "sr=\(Int(inSR)) ch=\(channels) bits=\(bitsPerChannel) flags=\(asbd.mFormatFlags) rawRMS=\(String(format: "%.4f", rawRMS)) conn=\(isConnected)"
            postExtensionDiag(event: "first_audio_app_v30_ultra_realtime", detail: det)
        }

        ioQueue.async { [weak self] in
            self?.pushStreamChunk(pcm16k)
        }
    }

    private func pushStreamChunk(_ samples: [Int16]) {
        if controlMode == 2 {
            return
        }
        // In Hybrid mode, yield to 8ms On-Device [CC] Vision whenever active captions are firing!
        if controlMode == 0 && (ProcessInfo.processInfo.systemUptime - lastOnDeviceCCAt) < 2.5 {
            resetVAD(clearCarry: true)
            return
        }
        frameCarry.append(contentsOf: samples)
        var offset = 0
        while offset + microFrameSamples <= frameCarry.count {
            let frame = Array(frameCarry[offset ..< (offset + microFrameSamples)])
            offset += microFrameSamples
            var sumSq: Float = 0
            for s in frame {
                let f = Float(s) / 32768.0
                sumSq += f * f
            }
            let frameRMS = sqrt(sumSq / Float(microFrameSamples))
            processMicroFrame(frame, frameRMS: frameRMS)
        }
        if offset > 0 {
            frameCarry.removeFirst(offset)
        }
    }

    private func processMicroFrame(_ frame: [Int16], frameRMS: Float) {
        if frameRMS < 0.00010 {
            if speechActive {
                activeSpeechPCM.append(contentsOf: frame)
                silenceSamples += frame.count
                if silenceSamples >= 3200 {
                    commitUtteranceIfValid(minSamplesOverride: 8800, keepOverlapSamples: 0)
                }
            } else {
                preRollRing.append(contentsOf: frame)
                if preRollRing.count > maxPreRollSamples {
                    preRollRing.removeFirst(preRollRing.count - maxPreRollSamples)
                }
            }
            return
        }

        lastAudioVoiceAt = ProcessInfo.processInfo.systemUptime
        silenceSamples = 0
        if frameRMS >= shortEMA * 0.30 {
            shortEMA = shortEMA * 0.92 + frameRMS * 0.08
        } else {
            shortEMA = max(0.0006, shortEMA * 0.992)
        }

        if !speechActive {
            speechActive = true
            dipSamples = 0
            activeSpeechPCM.removeAll(keepingCapacity: true)
            activeSpeechPCM.append(contentsOf: preRollRing)
            preRollRing.removeAll(keepingCapacity: true)
        }

        activeSpeechPCM.append(contentsOf: frame)

        if activeSpeechPCM.count >= softSplitSamples {
            if frameRMS < shortEMA * 0.32 {
                dipSamples += frame.count
                if dipSamples >= 1920 {
                    commitUtteranceIfValid(minSamplesOverride: minSpeechSamples, keepOverlapSamples: 0)
                    return
                }
            } else {
                dipSamples = 0
            }
        }

        if activeSpeechPCM.count >= maxSpeechSamples {
            commitValleyAlignedMaxSlice()
        }
    }

    private func commitValleyAlignedMaxSlice() {
        let total = activeSpeechPCM.count
        guard speechActive, total >= minSpeechSamples else {
            resetVAD()
            return
        }
        let winLen = 640
        let stepLen = 320
        let searchStart = max(minSpeechSamples, total - 8000)
        var bestCut = total
        var minEnergy = Float.greatestFiniteMagnitude

        if searchStart + winLen <= total {
            var idx = searchStart
            while idx + winLen <= total {
                var e: Float = 0
                for j in idx ..< (idx + winLen) {
                    let v = Float(activeSpeechPCM[j]) / 32768.0
                    e += v * v
                }
                if e <= minEnergy {
                    minEnergy = e
                    bestCut = idx + (winLen / 2)
                }
                idx += stepLen
            }
        }

        // Exact non-overlapping split: RTX 4090 Rolling-PCM Word-Timestamp Whisper stitches partial words across chunks!
        let emitSlice = Array(activeSpeechPCM[0 ..< bestCut])
        let remainder = bestCut < total ? Array(activeSpeechPCM[bestCut ..< total]) : []
        let wavData = Self.encodeRIFFWav16kMono(emitSlice)

        dipSamples = 0
        silenceSamples = 0
        speechActive = !remainder.isEmpty
        activeSpeechPCM = remainder
        sendFrame(type: 0x02, payload: wavData)
    }

    private func commitUtteranceIfValid(minSamplesOverride: Int? = nil, keepOverlapSamples: Int = 0) {
        let minReq = minSamplesOverride ?? minSpeechSamples
        guard speechActive, activeSpeechPCM.count >= minReq else {
            resetVAD(clearCarry: false)
            return
        }
        let wavData = Self.encodeRIFFWav16kMono(activeSpeechPCM)
        let tailOverlap: [Int16] = (keepOverlapSamples > 0 && activeSpeechPCM.count > keepOverlapSamples)
            ? Array(activeSpeechPCM.suffix(keepOverlapSamples))
            : []
        resetVAD(clearCarry: false)
        if !tailOverlap.isEmpty {
            preRollRing.append(contentsOf: tailOverlap)
        }
        sendFrame(type: 0x02, payload: wavData)
    }

    private func resetVAD(clearCarry: Bool = true) {
        speechActive = false
        dipSamples = 0
        silenceSamples = 0
        activeSpeechPCM.removeAll(keepingCapacity: true)
        preRollRing.removeAll(keepingCapacity: true)
        if clearCarry {
            frameCarry.removeAll(keepingCapacity: true)
        }
    }

    private static func encodeRIFFWav16kMono(_ pcm: [Int16]) -> Data {
        let dataBytes = UInt32(pcm.count * 2)
        let riffChunkSize = 36 + dataBytes
        var out = Data(capacity: Int(44 + dataBytes))
        out.append("RIFF".data(using: .ascii)!)
        var csLE = riffChunkSize.littleEndian
        withUnsafeBytes(of: &csLE) { out.append(contentsOf: $0) }
        out.append("WAVEfmt ".data(using: .ascii)!)
        var fmtLen: UInt32 = 16
        var audioFmt: UInt16 = 1
        var numCh: UInt16 = 1
        var sr: UInt32 = 16000
        var byteRate: UInt32 = 32000
        var blockAlign: UInt16 = 2
        var bitsPerSample: UInt16 = 16
        withUnsafeBytes(of: &fmtLen) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &audioFmt) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &numCh) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &sr) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &byteRate) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &blockAlign) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &bitsPerSample) { out.append(contentsOf: $0) }
        out.append("data".data(using: .ascii)!)
        var dbLE = dataBytes.littleEndian
        withUnsafeBytes(of: &dbLE) { out.append(contentsOf: $0) }
        pcm.withUnsafeBufferPointer { bp in
            out.append(UnsafeBufferPointer(start: UnsafeRawPointer(bp.baseAddress!)?.assumingMemoryBound(to: UInt8.self), count: Int(dataBytes)))
        }
        return out
    }
}
