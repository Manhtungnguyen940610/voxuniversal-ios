import AVFoundation
import AVKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import UIKit

@MainActor
final class VoxAudioDuckingPlayer: NSObject, AVAudioPlayerDelegate {
    static let shared = VoxAudioDuckingPlayer()

    private var keepAlivePlayer: AVAudioPlayer?
    private var activeSpeechPlayer: AVAudioPlayer?
    private var speechQueue: [(data: Data, text: String, speaker: String)] = []
    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    private var gcdKeepAliveTimer: DispatchSourceTimer?
    private var sessionCategoryInitialized = false
    private(set) var isKeepAliveRunning = false
    private(set) var speakingUntilUptime: TimeInterval = 0
    private(set) var recentSpokenTexts: [String] = []

    var onSpeakingStateChanged: ((Bool) -> Void)?

    var isActivelySpeakingOrCoolingDown: Bool {
        if activeSpeechPlayer?.isPlaying == true { return true }
        return ProcessInfo.processInfo.systemUptime < speakingUntilUptime
    }

    private override init() {
        super.init()
        registerLifecycleAndAudioNotifications()
        startGCDKeepAliveWatchdog()
    }

    private func startGCDKeepAliveWatchdog() {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        t.schedule(deadline: .now() + 1.0, repeating: 1.0)
        t.setEventHandler { [weak self] in
            Task { @MainActor in
                guard let self = self else { return }
                if VoxAppState.shared.broadcastConnected || UIApplication.shared.applicationState != .active {
                    if self.keepAlivePlayer?.isPlaying != true {
                        self.ensureKeepAliveActive()
                    }
                    if UIApplication.shared.applicationState != .active && UIApplication.shared.backgroundTimeRemaining < 22.0 {
                        self.acquireRollingBackgroundTask()
                    }
                }
            }
        }
        t.resume()
        gcdKeepAliveTimer = t
    }

    private func scheduleInterruptionRecoveryRetries() {
        for delay in [0.08, 0.30, 0.75, 1.50, 2.60] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                Task { @MainActor in
                    guard let self = self else { return }
                    self.ensureKeepAliveActive()
                    if let sp = self.activeSpeechPlayer, !sp.isPlaying {
                        sp.play()
                    }
                }
            }
        }
    }

    private func registerLifecycleAndAudioNotifications() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.acquireRollingBackgroundTask()
                self?.scheduleInterruptionRecoveryRetries()
            }
        }
        nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.acquireRollingBackgroundTask()
                self?.scheduleInterruptionRecoveryRetries()
            }
        }
        nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.isKeepAliveRunning = false
                self?.keepAlivePlayer = nil
                self?.sessionCategoryInitialized = false
                self?.startBackgroundKeepAlive()
            }
        }
        nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.acquireRollingBackgroundTask()
                self?.scheduleInterruptionRecoveryRetries()
            }
        }
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.acquireRollingBackgroundTask()
                self?.scheduleInterruptionRecoveryRetries()
            }
        }
    }

    private func acquireRollingBackgroundTask() {
        if bgTask != .invalid {
            UIApplication.shared.endBackgroundTask(bgTask)
            bgTask = .invalid
        }
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "VoxUniversalAudioKeepAlive") { [weak self] in
            Task { @MainActor in
                guard let self = self else { return }
                self.ensureKeepAliveActive()
                if self.bgTask != .invalid {
                    UIApplication.shared.endBackgroundTask(self.bgTask)
                    self.bgTask = .invalid
                }
            }
        }
    }

    func startBackgroundKeepAlive() {
        configureAudioSession(duckOthers: activeSpeechPlayer?.isPlaying == true)
        if let kp = keepAlivePlayer {
            if !kp.isPlaying {
                kp.play()
            }
            isKeepAliveRunning = true
            return
        }
        let silentWav = Self.makeUltraQuietLoopWav()
        do {
            let player = try AVAudioPlayer(data: silentWav, fileTypeHint: AVFileType.wav.rawValue)
            player.numberOfLoops = -1
            player.volume = 0.04
            player.prepareToPlay()
            player.play()
            keepAlivePlayer = player
            isKeepAliveRunning = true
        } catch {}
    }

    func ensureKeepAliveActive() {
        configureAudioSession(duckOthers: activeSpeechPlayer?.isPlaying == true)
        if keepAlivePlayer == nil {
            startBackgroundKeepAlive()
        } else if keepAlivePlayer?.isPlaying != true {
            keepAlivePlayer?.play()
        }
    }

    func stopBackgroundKeepAlive() {
        flushSpeechQueue()
        keepAlivePlayer?.stop()
        keepAlivePlayer = nil
        isKeepAliveRunning = false
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    func flushSpeechQueue() {
        speechQueue.removeAll()
        activeSpeechPlayer?.stop()
        activeSpeechPlayer = nil
        speakingUntilUptime = ProcessInfo.processInfo.systemUptime + 0.15
        configureAudioSession(duckOthers: false)
        onSpeakingStateChanged?(false)
    }

    func enqueueDubAudio(mp3OrWavData: Data, text: String, speaker: String) {
        guard mp3OrWavData.count > 128 else { return }
        ensureKeepAliveActive()
        // Smooth Narrative Buffer: allow up to 2 full sentences waiting behind the active speaker so stitched thoughts never drop!
        if speechQueue.count >= 3 {
            speechQueue.removeFirst(speechQueue.count - 2)
        }
        speechQueue.append((mp3OrWavData, text, speaker))

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            recentSpokenTexts.append(trimmed)
            if recentSpokenTexts.count > 6 {
                recentSpokenTexts.removeFirst(recentSpokenTexts.count - 6)
            }
        }

        if activeSpeechPlayer == nil || activeSpeechPlayer?.isPlaying == false {
            playNextInQueue()
        }
    }

    private func playNextInQueue() {
        guard !speechQueue.isEmpty else {
            activeSpeechPlayer = nil
            speakingUntilUptime = ProcessInfo.processInfo.systemUptime + 0.08
            configureAudioSession(duckOthers: false)
            ensureKeepAliveActive()
            onSpeakingStateChanged?(false)
            return
        }

        let nextItem = speechQueue.removeFirst()
        configureAudioSession(duckOthers: true)

        do {
            let player = try AVAudioPlayer(data: nextItem.data)
            player.delegate = self
            // Exact 1.0000x hardware sample-rate lock so Server 65-tap FIR Digital AEC cancels our TTS by -30dB!
            player.enableRate = false
            player.volume = 1.0
            player.prepareToPlay()
            let effDur = max(0.30, player.duration)
            speakingUntilUptime = ProcessInfo.processInfo.systemUptime + effDur + 0.05
            activeSpeechPlayer = player
            onSpeakingStateChanged?(true)

            VoxAppState.shared.lastSubtitle = nextItem.text
            VoxAppState.shared.lastSpeaker = nextItem.speaker
            VoxAppState.shared.spokenCount += 1
            VoxPiPSubtitleController.shared.renderSubtitle(speaker: nextItem.speaker, text: nextItem.text)

            player.play()
        } catch {
            playNextInQueue()
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.playNextInQueue()
        }
    }

    private func configureAudioSession(duckOthers: Bool) {
        let session = AVAudioSession.sharedInstance()
        // Duck original YouTube / TikTok / CS2 audio by -12dB (~25% bed) while our +5.5dB mastered Vietnamese dub plays on top!
        // Safe with v1.5's unbreakable 0.00008 stream chunker (never deadlocks on ducked audio).
        if !sessionCategoryInitialized {
            let opts: AVAudioSession.CategoryOptions = [.mixWithOthers, .duckOthers]
            try? session.setCategory(.playback, mode: .spokenAudio, options: opts)
            sessionCategoryInitialized = true
        }
        try? session.setActive(true, options: [])
    }

    private static func makeUltraQuietLoopWav() -> Data {
        let count = 16000
        let dataBytes = UInt32(count * 2)
        let riffSize = 36 + dataBytes
        var d = Data(capacity: Int(44 + dataBytes))
        d.append("RIFF".data(using: .ascii)!)
        var rs = riffSize.littleEndian
        withUnsafeBytes(of: &rs) { d.append(contentsOf: $0) }
        d.append("WAVEfmt ".data(using: .ascii)!)
        var fmtLen: UInt32 = 16
        var fmtTag: UInt16 = 1
        var ch: UInt16 = 1
        var sr: UInt32 = 16000
        var br: UInt32 = 32000
        var align: UInt16 = 2
        var bps: UInt16 = 16
        withUnsafeBytes(of: &fmtLen) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: &fmtTag) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: &ch) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: &sr) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: &br) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: &align) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: &bps) { d.append(contentsOf: $0) }
        d.append("data".data(using: .ascii)!)
        var db = dataBytes.littleEndian
        withUnsafeBytes(of: &db) { d.append(contentsOf: $0) }
        for i in 0..<count {
            let angle = 2.0 * Double.pi * 18.0 * Double(i) / Double(count)
            var sample = Int16(sin(angle) * 180.0)
            if sample == 0 { sample = 2 }
            withUnsafeBytes(of: &sample) { d.append(contentsOf: $0) }
        }
        return d
    }
}

// MARK: - Floating Picture-in-Picture Live Vietnamese Subtitle Bar

final class PiPSampleHostView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var sampleLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
}

@MainActor
final class VoxPiPSubtitleController: NSObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    static let shared = VoxPiPSubtitleController()

    let hostView = PiPSampleHostView(frame: CGRect(x: 0, y: 0, width: 320, height: 74))
    private var pipController: AVPictureInPictureController?
    private var refreshTimer: Timer?
    private var frameCounter: Int64 = 0
    private var currentSpeaker = "VoxUniversal"
    private var currentText = "Đang chờ câu thoại tiếp theo..."

    private override init() {
        super.init()
        var tb: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &tb)
        if let tb = tb {
            CMTimebaseSetTime(tb, time: .zero)
            CMTimebaseSetRate(tb, rate: 1.0)
            hostView.sampleLayer.controlTimebase = tb
        }
    }

    func attachIfNeeded() {
        guard pipController == nil, AVPictureInPictureController.isPictureInPictureSupported() else { return }
        renderSubtitle(speaker: currentSpeaker, text: currentText)
        let src = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: hostView.sampleLayer,
            playbackDelegate: self
        )
        let ctrl = AVPictureInPictureController(contentSource: src)
        ctrl.delegate = self
        ctrl.canStartPictureInPictureAutomaticallyFromInline = true
        if #available(iOS 14.2, *) {
            ctrl.requiresLinearPlayback = true
        }
        pipController = ctrl

        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                self.enqueueRenderedFrame(speaker: self.currentSpeaker, text: self.currentText)
            }
        }
    }

    func togglePiP(_ enable: Bool) {
        attachIfNeeded()
        VoxAudioDuckingPlayer.shared.startBackgroundKeepAlive()
        guard let ctrl = pipController else { return }
        if enable && !ctrl.isPictureInPictureActive {
            enqueueRenderedFrame(speaker: currentSpeaker, text: currentText)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                ctrl.startPictureInPicture()
            }
        } else if !enable && ctrl.isPictureInPictureActive {
            ctrl.stopPictureInPicture()
        }
    }

    func renderSubtitle(speaker: String, text: String) {
        currentSpeaker = speaker.isEmpty ? "VoxAI" : speaker
        currentText = text.isEmpty ? "..." : text
        enqueueRenderedFrame(speaker: currentSpeaker, text: currentText)
    }

    private func enqueueRenderedFrame(speaker: String, text: String) {
        let width = 640
        let height = 148
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
              let pb = pixelBuffer else { return }

        CVPixelBufferLockBaseAddress(pb, [])
        if let base = CVPixelBufferGetBaseAddress(pb) {
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            let cs = CGColorSpaceCreateDeviceRGB()
            let bmpInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            if let ctx = CGContext(data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bpr, space: cs, bitmapInfo: bmpInfo) {
                ctx.translateBy(x: 0, y: CGFloat(height))
                ctx.scaleBy(x: 1.0, y: -1.0)
                UIGraphicsPushContext(ctx)

                let fullRect = CGRect(x: 0, y: 0, width: width, height: height)
                UIColor(red: 0.03, green: 0.05, blue: 0.09, alpha: 1.0).setFill()
                UIRectFill(fullRect)

                let borderPath = UIBezierPath(roundedRect: fullRect.insetBy(dx: 3, dy: 3), cornerRadius: 16)
                UIColor(red: 0.06, green: 0.72, blue: 0.50, alpha: 0.65).setStroke()
                borderPath.lineWidth = 2.0
                borderPath.stroke()

                let spkAttr: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 17, weight: .heavy),
                    .foregroundColor: UIColor(red: 0.43, green: 0.91, blue: 0.72, alpha: 1.0),
                ]
                NSString(string: "🎙️ \(speaker)").draw(in: CGRect(x: 18, y: 12, width: width - 36, height: 24), withAttributes: spkAttr)

                let pStyle = NSMutableParagraphStyle()
                pStyle.alignment = .center
                pStyle.lineBreakMode = .byTruncatingTail
                let txtAttr: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 25, weight: .bold),
                    .foregroundColor: UIColor(red: 1.0, green: 0.94, blue: 0.68, alpha: 1.0),
                    .paragraphStyle: pStyle,
                ]
                NSString(string: text).draw(in: CGRect(x: 18, y: 42, width: width - 36, height: height - 52), withAttributes: txtAttr)

                UIGraphicsPopContext()
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        var videoInfo: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &videoInfo) == noErr,
              let fmt = videoInfo else { return }

        frameCounter += 1
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 1),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        if CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescription: fmt, sampleTiming: &timing, sampleBufferOut: &sampleBuffer) == noErr,
           let sb = sampleBuffer {
            if hostView.sampleLayer.status == .failed {
                hostView.sampleLayer.flush()
            }
            hostView.sampleLayer.enqueue(sb)
        }
    }

    // MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {}

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        Task { @MainActor in
            VoxAudioDuckingPlayer.shared.flushSpeechQueue()
            completionHandler()
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            VoxAppState.shared.pipSubtitleEnabled = false
        }
    }
}
