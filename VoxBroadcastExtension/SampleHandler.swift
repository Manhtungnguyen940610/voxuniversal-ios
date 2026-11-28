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

    // Video OCR state (throttled to ~3.3 fps)
    private var lastVideoSampleTime: TimeInterval = 0
    private var lastSentCropAt: TimeInterval = 0
    private var prevSig = [UInt8](repeating: 0, count: 96 * 24)
    private var lastSentSig = [UInt8](repeating: 0, count: 96 * 24)
    private var hasPrevSig = false
    private var hasLastSentSig = false

    // Audio VAD + AGC state (16kHz mono Int16) — tuned for fast CS2 Esports casts & YouTube at any device volume
    private let targetSR: Double = 16000.0
    private var preRollRing = [Int16]()
    private let maxPreRollSamples = 3200    // 200ms pre-roll @ 16kHz
    private var activeSpeechPCM = [Int16]()
    private var speechActive = false
    private var silenceSamples = 0
    private var lastAudioVoiceAt: TimeInterval = 0
    private var sentFirstAudioDiag = false
    private var rollingPeakRMS: Float = 0.012
    private var peakUtteranceRMS: Float = 0.03
    private var noiseFloorRMS: Float = 0.010
    private let silenceCommitSamples = 3520 // 220ms pause commits phrase
    private let minSpeechSamples = 11200    // 700ms minimum normal phrase (no 1-word scraps)
    private let softSplitSamples = 22400    // 1.40s: commit on any 110ms micro-pause
    private let maxSpeechSamples = 32000    // 2.00s: fast cap for nonstop CS2 shoutcasters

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
                    if newMode == 3 && self.controlMode != 3 {
                        // Host App just started speaking previous sentence -> flush any clean pre-TTS speech (>=0.55s)
                        // so RTX 4090 translates the next sentence in parallel while the speaker plays!
                        self.commitUtteranceIfValid(minSamplesOverride: 8800, keepOverlap: false)
                    }
                    self.controlMode = newMode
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

    // MARK: - Video Subtitle Strip Detector

    private func handleVideoBuffer(_ sampleBuffer: CMSampleBuffer) {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastVideoSampleTime < 0.28 { return }
        lastVideoSampleTime = now

        ioQueue.async { [weak self] in
            self?.ensureLoopbackConnected(force: false)
        }
        if controlMode == 1 || controlMode == 3 { return }
        // In Hybrid mode (0), yield to .audioApp while voice audio is active so we never OCR YouTube comments/UI
        if controlMode == 0 && (now - lastAudioVoiceAt) < 2.8 { return }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var ciImage = CIImage(cvPixelBuffer: pixelBuffer)

        if let orientAttachment = CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber,
           let cgOrient = CGImagePropertyOrientation(rawValue: orientAttachment.uint32Value) {
            ciImage = ciImage.oriented(cgOrient)
        }

        let ext = ciImage.extent
        guard ext.width >= 160, ext.height >= 160 else { return }

        // Focused bottom subtitle strip (3%..23% height from bottom, central 86% width)
        let cropRect = CGRect(
            x: ext.origin.x + ext.width * 0.07,
            y: ext.origin.y + ext.height * 0.03,
            width: ext.width * 0.86,
            height: ext.height * 0.20
        ).integral

        let croppedCI = ciImage.cropped(to: cropRect)

        let sigW = 96
        let sigH = 24
        var rgba = [UInt8](repeating: 0, count: sigW * sigH * 4)
        let scaleX = CGFloat(sigW) / cropRect.width
        let scaleY = CGFloat(sigH) / cropRect.height
        let tinyCI = croppedCI
            .transformed(by: CGAffineTransform(translationX: -cropRect.origin.x, y: -cropRect.origin.y))
            .transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))

        ciContext.render(
            tinyCI,
            toBitmap: &rgba,
            rowBytes: sigW * 4,
            bounds: CGRect(x: 0, y: 0, width: sigW, height: sigH),
            format: .RGBA8,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )

        var curSig = [UInt8](repeating: 0, count: sigW * sigH)
        var hits = 0
        for y in 1..<(sigH - 1) {
            for x in 2..<(sigW - 2) {
                let idx = y * sigW + x
                let p = idx * 4
                let r = Int(rgba[p])
                let g = Int(rgba[p + 1])
                let b = Int(rgba[p + 2])
                let lum = (77 * r + 150 * g + 29 * b) >> 8
                let mx = max(r, max(g, b))
                let mn = min(r, min(g, b))
                let isWhite = (lum >= 140 && (mx - mn) <= 44)
                let isYellow = (r >= 175 && g >= 155 && b <= 98 && (r - b) >= 80)
                if !isWhite && !isYellow { continue }

                let pLeft = (idx - 1) * 4
                let pRight = (idx + 1) * 4
                let lumL = (77 * Int(rgba[pLeft]) + 150 * Int(rgba[pLeft + 1]) + 29 * Int(rgba[pLeft + 2])) >> 8
                let lumR = (77 * Int(rgba[pRight]) + 150 * Int(rgba[pRight + 1]) + 29 * Int(rgba[pRight + 2])) >> 8
                if max(abs(lum - lumL), abs(lum - lumR)) >= 34 && min(lumL, lumR) <= 95 {
                    curSig[idx] = 1
                    hits += 1
                }
            }
        }

        if hits < 10 || hits > 720 {
            hasPrevSig = false
            return
        }

        if hasPrevSig {
            let iouPrev = Self.computeIoU(curSig, prevSig)
            let iouSent = hasLastSentSig ? Self.computeIoU(curSig, lastSentSig) : 0.0
            if iouPrev >= 0.46 && iouSent < 0.72 && (now - lastSentCropAt) >= 0.52 {
                lastSentCropAt = now
                lastSentSig = curSig
                hasLastSentSig = true

                let targetW: CGFloat = min(680.0, cropRect.width)
                let outScale = targetW / cropRect.width
                let targetH: CGFloat = max(64.0, round(cropRect.height * outScale))
                let outCI = croppedCI
                    .transformed(by: CGAffineTransform(translationX: -cropRect.origin.x, y: -cropRect.origin.y))
                    .transformed(by: CGAffineTransform(scaleX: outScale, y: outScale))
                if let cgImg = ciContext.createCGImage(outCI, from: CGRect(x: 0, y: 0, width: targetW, height: targetH)) {
                    let uiImg = UIImage(cgImage: cgImg)
                    if let jpg = uiImg.jpegData(compressionQuality: 0.76) {
                        ioQueue.async { [weak self] in
                            self?.sendFrame(type: 0x01, payload: jpg)
                        }
                    }
                }
            }
        }
        prevSig = curSig
        hasPrevSig = true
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
        // Skip ONLY if Sub-Only (2) or Host App is actively speaking Vietnamese TTS (3 = Anti-Echo Gate)
        if mode == 2 || mode == 3 { return }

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

        // Downsample to 16kHz mono + Auto-Gain Control (AGC) so low iPad volume (e.g. rms=0.005) still triggers VAD & Whisper cleanly
        let step = inSR / targetSR
        let outCount = Int(Double(monoFloat.count) / step)
        guard outCount > 0 else { return }

        var rawSumSq: Float = 0
        for i in 0..<outCount {
            let srcIdx = min(monoFloat.count - 1, Int(Double(i) * step))
            let v = monoFloat[srcIdx]
            rawSumSq += v * v
        }
        let rawRMS = sqrt(rawSumSq / Float(outCount))

        if rawRMS >= 0.00035 {
            rollingPeakRMS = max(0.0025, max(rawRMS, rollingPeakRMS * 0.993))
        }
        let agcGain: Float = (rawRMS >= 0.00035) ? min(24.0, max(1.0, 0.085 / rollingPeakRMS)) : 1.0

        var pcm16k = [Int16](repeating: 0, count: outCount)
        var normSumSq: Float = 0
        for i in 0..<outCount {
            let srcIdx = min(monoFloat.count - 1, Int(Double(i) * step))
            let v = max(-1.0, min(1.0, monoFloat[srcIdx] * agcGain))
            normSumSq += v * v
            pcm16k[i] = Int16(v * 32767.0)
        }
        let rms = sqrt(normSumSq / Float(outCount))

        if !sentFirstAudioDiag && rawRMS > 0.001 {
            sentFirstAudioDiag = true
            let det = "sr=\(Int(inSR)) ch=\(channels) bits=\(bitsPerChannel) flags=\(asbd.mFormatFlags) rawRMS=\(String(format: "%.4f", rawRMS)) normRMS=\(String(format: "%.4f", rms)) gain=\(String(format: "%.1f", agcGain)) conn=\(isConnected)"
            postExtensionDiag(event: "first_audio_app_v12", detail: det)
        }

        ioQueue.async { [weak self] in
            self?.pushVADChunk(pcm16k, rms: rms, rawRMS: rawRMS)
        }
    }

    private func pushVADChunk(_ samples: [Int16], rms: Float, rawRMS: Float) {
        if controlMode == 2 || controlMode == 3 {
            return
        }

        if rawRMS < 0.00030 {
            // True digital silence between clips
            if speechActive {
                activeSpeechPCM.append(contentsOf: samples)
                silenceSamples += samples.count
                if silenceSamples >= 2400 {
                    commitUtteranceIfValid(minSamplesOverride: 8800, keepOverlap: false)
                }
            }
            return
        }

        if rms < noiseFloorRMS {
            noiseFloorRMS = noiseFloorRMS * 0.85 + rms * 0.15
        } else {
            noiseFloorRMS = min(0.040, noiseFloorRMS * 0.995 + rms * 0.005)
        }

        let startThreshold = max(0.016, min(0.052, noiseFloorRMS * 1.55))
        let keepThreshold = max(0.012, startThreshold * 0.76, speechActive ? (peakUtteranceRMS * 0.26) : 0.012)
        let isVoice = speechActive ? (rms >= keepThreshold) : (rms >= startThreshold)

        if isVoice {
            lastAudioVoiceAt = ProcessInfo.processInfo.systemUptime
            if !speechActive {
                speechActive = true
                peakUtteranceRMS = max(rms, 0.025)
                activeSpeechPCM.removeAll(keepingCapacity: true)
                activeSpeechPCM.append(contentsOf: preRollRing)
            } else if rms > peakUtteranceRMS {
                peakUtteranceRMS = rms
            }
            activeSpeechPCM.append(contentsOf: samples)
            silenceSamples = 0
            if activeSpeechPCM.count >= maxSpeechSamples {
                commitUtteranceIfValid(minSamplesOverride: minSpeechSamples, keepOverlap: true)
            }
        } else {
            if speechActive {
                activeSpeechPCM.append(contentsOf: samples)
                silenceSamples += samples.count
                let reqSilence = (activeSpeechPCM.count >= softSplitSamples) ? 1600 : silenceCommitSamples
                if silenceSamples >= reqSilence {
                    commitUtteranceIfValid(minSamplesOverride: minSpeechSamples, keepOverlap: false)
                }
            } else {
                preRollRing.append(contentsOf: samples)
                if preRollRing.count > maxPreRollSamples {
                    preRollRing.removeFirst(preRollRing.count - maxPreRollSamples)
                }
            }
        }
    }

    private func commitUtteranceIfValid(minSamplesOverride: Int? = nil, keepOverlap: Bool = false) {
        let minReq = minSamplesOverride ?? minSpeechSamples
        guard speechActive, activeSpeechPCM.count >= minReq else {
            resetVAD()
            return
        }
        let wavData = Self.encodeRIFFWav16kMono(activeSpeechPCM)
        let tailOverlap: [Int16] = (keepOverlap && activeSpeechPCM.count > 1600)
            ? Array(activeSpeechPCM.suffix(1600))
            : []
        resetVAD()
        if !tailOverlap.isEmpty {
            preRollRing.append(contentsOf: tailOverlap)
        }
        sendFrame(type: 0x02, payload: wavData)
    }

    private func resetVAD() {
        speechActive = false
        silenceSamples = 0
        peakUtteranceRMS = 0.02
        activeSpeechPCM.removeAll(keepingCapacity: true)
        preRollRing.removeAll(keepingCapacity: true)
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
