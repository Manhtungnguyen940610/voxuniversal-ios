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

/// ReplayKit Broadcast Upload Extension (< 15 MB RSS, Zero App-Group Entitlement for Signulous Wildcard compatibility).
/// Connects over 127.0.0.1:49877 TCP loopback to VoxUniversal Host App, streaming:
///   - 0x01: Tight 640px JPEG crop of bottom 28% subtitle band ONLY when glyph signature changes & stabilizes
///   - 0x02: 16kHz 16-bit mono RIFF WAV utterance sliced by RMS VAD from .audioApp (when Hybrid 1.5s fallback or Audio-Only)
///   - 0x03: Heartbeat every 1.2s (receives 0x80 control byte: 0=hybrid, 1=audioOnly, 2=subOnly, 3=muteAudioDuringTTS)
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

    // Video OCR state (throttled to ~3.2 fps)
    private var lastVideoSampleTime: TimeInterval = 0
    private var lastVisualSubtitleAt: TimeInterval = 0
    private var lastSentCropAt: TimeInterval = 0
    private var prevSig = [UInt8](repeating: 0, count: 96 * 24)
    private var hasPrevSig = false
    private var stableVideoTicks = 0

    // Audio VAD state (16kHz mono Int16)
    private let targetSR: Double = 16000.0
    private var preRollRing = [Int16]()
    private let maxPreRollSamples = 3200 // 200ms @ 16kHz
    private var activeSpeechPCM = [Int16]()
    private var speechActive = false
    private var silenceSamples = 0
    private let silenceCommitSamples = 4800 // 300ms silence commits utterance
    private let minSpeechSamples = 5600     // 350ms minimum valid utterance
    private let maxSpeechSamples = 92800    // 5.8s max chunk before forced split

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        ioQueue.async { [weak self] in
            self?.resetVAD()
            self?.ensureLoopbackConnected(force: true)
        }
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
            if now - lastHeartbeatSent >= 1.2 {
                lastHeartbeatSent = now
                sendFrame(type: 0x03, payload: Data([controlMode]))
            }
            return
        }
        if !force && (now - lastConnectAttempt) < 1.0 { return }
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
                // Packet [0x80, modeByte]
                if d[d.startIndex] == 0x80 {
                    let newMode = d[d.startIndex + 1]
                    if newMode == 3 && self.controlMode != 3 {
                        // Host App started speaking Vietnamese TTS -> wipe VAD immediately so 0% echo leaks!
                        self.resetVAD()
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

    // MARK: - Video Subtitle Strip Detector (< 0.5ms 96x24 Luma Signature)

    private func handleVideoBuffer(_ sampleBuffer: CMSampleBuffer) {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastVideoSampleTime < 0.30 { return }
        lastVideoSampleTime = now

        ioQueue.async { [weak self] in
            self?.ensureLoopbackConnected(force: false)
        }
        if controlMode == 1 { return } // audioOnly mode skips video OCR completely

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var ciImage = CIImage(cvPixelBuffer: pixelBuffer)

        if let orientAttachment = CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber,
           let cgOrient = CGImagePropertyOrientation(rawValue: orientAttachment.uint32Value) {
            ciImage = ciImage.oriented(cgOrient)
        }

        let ext = ciImage.extent
        guard ext.width >= 160, ext.height >= 160 else { return }

        // Bottom 28% subtitle band (central 88% width)
        let cropRect = CGRect(
            x: ext.origin.x + ext.width * 0.06,
            y: ext.origin.y + ext.height * 0.03, // CIImage origin is bottom-left!
            width: ext.width * 0.88,
            height: ext.height * 0.27
        ).integral

        let croppedCI = ciImage.cropped(to: cropRect)

        // Render tiny 96x24 RGBA signature buffer to detect crisp white/yellow outlined glyphs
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
                let isWhite = (lum >= 135 && (mx - mn) <= 42)
                let isYellow = (r >= 175 && g >= 155 && b <= 98 && (r - b) >= 80)
                if !isWhite && !isYellow { continue }

                let pLeft = (idx - 1) * 4
                let pRight = (idx + 1) * 4
                let lumL = (77 * Int(rgba[pLeft]) + 150 * Int(rgba[pLeft + 1]) + 29 * Int(rgba[pLeft + 2])) >> 8
                let lumR = (77 * Int(rgba[pRight]) + 150 * Int(rgba[pRight + 1]) + 29 * Int(rgba[pRight + 2])) >> 8
                if max(abs(lum - lumL), abs(lum - lumR)) >= 32 && min(lumL, lumR) <= 96 {
                    curSig[idx] = 1
                    hits += 1
                }
            }
        }

        if hits < 9 || hits > 850 {
            hasPrevSig = false
            stableVideoTicks = 0
            return
        }

        ioQueue.async { [weak self] in
            self?.lastVisualSubtitleAt = now
        }

        if hasPrevSig {
            var inter = 0
            var uni = 0
            for i in 0..<curSig.count {
                if curSig[i] == 1 || prevSig[i] == 1 {
                    uni += 1
                    if curSig[i] == 1 && prevSig[i] == 1 { inter += 1 }
                }
            }
            let iou = uni > 0 ? Double(inter) / Double(uni) : 1.0
            if iou >= 0.66 {
                stableVideoTicks += 1
            } else {
                stableVideoTicks = 0
            }

            if stableVideoTicks == 1 && (now - lastSentCropAt) >= 0.42 {
                lastSentCropAt = now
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

    // MARK: - Clean .audioApp PCM Extractor + 16kHz Mono VAD

    private func handleAppAudioBuffer(_ sampleBuffer: CMSampleBuffer) {
        let mode = controlMode
        // Skip if Sub-Only (2) or Host App is actively speaking Vietnamese TTS (3 = Anti-Echo Gate!)
        if mode == 2 || mode == 3 { return }
        let now = ProcessInfo.processInfo.systemUptime
        // In Hybrid mode (0), yield to visual OCR while subtitles were seen within the last 1.6s
        if mode == 0 && (now - lastVisualSubtitleAt) < 1.6 { return }

        guard let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc) else { return }
        let asbd = asbdPtr.pointee
        let inSR = asbd.mSampleRate
        guard inSR >= 8000 else { return }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isBigEndian = (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let channels = max(1, Int(asbd.mChannelsPerFrame))

        var blockBuffer: CMBlockBuffer?
        let listSize = MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.size * max(0, channels - 1)
        let rawListPtr = UnsafeMutableRawPointer.allocate(byteCount: listSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawListPtr.deallocate() }
        let ablPtr = rawListPtr.bindMemory(to: AudioBufferList.self, capacity: 1)

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: listSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        guard let firstBuf = buffers.first, let mData = firstBuf.mData, firstBuf.mDataByteSize > 0 else { return }

        var monoFloat = [Float]()
        if isFloat {
            let totalFloats = Int(firstBuf.mDataByteSize) / MemoryLayout<Float>.size
            let frames = isNonInterleaved ? totalFloats : (totalFloats / channels)
            guard frames > 0 else { return }
            monoFloat.reserveCapacity(frames)
            if isNonInterleaved {
                let ch0 = mData.assumingMemoryBound(to: UInt32.self)
                for i in 0..<frames {
                    let bits = isBigEndian ? UInt32(bigEndian: ch0[i]) : ch0[i]
                    monoFloat.append(Float(bitPattern: bits))
                }
            } else {
                let ptr = mData.assumingMemoryBound(to: UInt32.self)
                for f in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<channels {
                        let bits = isBigEndian ? UInt32(bigEndian: ptr[f * channels + c]) : ptr[f * channels + c]
                        sum += Float(bitPattern: bits)
                    }
                    monoFloat.append(sum / Float(channels))
                }
            }
        } else {
            // 16-bit Signed Integer PCM (ReplayKit default on iOS is often Big-Endian Int16!)
            let totalInt16 = Int(firstBuf.mDataByteSize) / MemoryLayout<Int16>.size
            let frames = isNonInterleaved ? totalInt16 : (totalInt16 / channels)
            guard frames > 0 else { return }
            monoFloat.reserveCapacity(frames)
            let ptr = mData.assumingMemoryBound(to: Int16.self)
            if isNonInterleaved {
                for i in 0..<frames {
                    let s = isBigEndian ? Int16(bigEndian: ptr[i]) : ptr[i]
                    monoFloat.append(Float(s) / 32768.0)
                }
            } else {
                for f in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<channels {
                        let s = isBigEndian ? Int16(bigEndian: ptr[f * channels + c]) : ptr[f * channels + c]
                        sum += Float(s) / 32768.0
                    }
                    monoFloat.append(sum / Float(channels))
                }
            }
        }

        // Downsample to 16kHz mono Int16
        let step = inSR / targetSR
        let outCount = Int(Double(monoFloat.count) / step)
        guard outCount > 0 else { return }
        var pcm16k = [Int16](repeating: 0, count: outCount)
        var sumSq: Float = 0
        for i in 0..<outCount {
            let srcIdx = min(monoFloat.count - 1, Int(Double(i) * step))
            let v = max(-1.0, min(1.0, monoFloat[srcIdx]))
            sumSq += v * v
            pcm16k[i] = Int16(v * 32767.0)
        }
        let rms = sqrt(sumSq / Float(outCount))

        ioQueue.async { [weak self] in
            self?.pushVADChunk(pcm16k, rms: rms)
        }
    }

    private func pushVADChunk(_ samples: [Int16], rms: Float) {
        if controlMode == 2 || controlMode == 3 {
            resetVAD()
            return
        }
        let isVoice = rms >= 0.013
        if isVoice {
            if !speechActive {
                speechActive = true
                activeSpeechPCM.removeAll(keepingCapacity: true)
                activeSpeechPCM.append(contentsOf: preRollRing)
            }
            activeSpeechPCM.append(contentsOf: samples)
            silenceSamples = 0
            if activeSpeechPCM.count >= maxSpeechSamples {
                commitUtteranceIfValid()
            }
        } else {
            if speechActive {
                activeSpeechPCM.append(contentsOf: samples)
                silenceSamples += samples.count
                if silenceSamples >= silenceCommitSamples {
                    commitUtteranceIfValid()
                }
            } else {
                preRollRing.append(contentsOf: samples)
                if preRollRing.count > maxPreRollSamples {
                    preRollRing.removeFirst(preRollRing.count - maxPreRollSamples)
                }
            }
        }
    }

    private func commitUtteranceIfValid() {
        defer { resetVAD() }
        guard speechActive, activeSpeechPCM.count >= minSpeechSamples else { return }
        let wavData = Self.encodeRIFFWav16kMono(activeSpeechPCM)
        sendFrame(type: 0x02, payload: wavData)
    }

    private func resetVAD() {
        speechActive = false
        silenceSamples = 0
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
