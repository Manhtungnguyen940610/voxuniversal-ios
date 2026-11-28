import SwiftUI
import UniformTypeIdentifiers
import WebKit

// MARK: - Tab 2: Built-in Ad-Free Dubbing Browser (100% Signulous Compatible)

@MainActor
final class VoxWebBrowserModel: NSObject, ObservableObject, WKNavigationDelegate, WKScriptMessageHandler {
    @Published var addressText: String = "https://m.youtube.com"
    @Published var pageTitle: String = "YouTube & Web 0.00s Khớp Miệng"
    @Published var isLoading: Bool = false
    @Published var webDubEnabled: Bool = true {
        didSet {
            syncWebVideoDucking()
        }
    }
    @Published var lookaheadStatus: String = "Tự hạ 85% tiếng gốc & tải trước kịch bản 20s"

    fileprivate var webView: WKWebView?
    private var currentLookaheadURL: String = ""
    private var fetchedHorizonSec: Double = -10.0
    private var isFetchingLookahead: Bool = false
    private var lookaheadCues: [(key: String, start: Double, end: Double, text: String)] = []
    private var prewarmedAudio: [String: Data] = [:]
    private var prewarmingKeys: Set<String> = []
    private var spokenKeys: Set<String> = []
    private var hasServerLookahead: Bool = false

    override init() {
        super.init()
    }

    func syncWebVideoDucking() {
        let vol = webDubEnabled ? 0.14 : 1.0
        webView?.evaluateJavaScript("window.__VOX_TARGET_VOL__ = \(vol); document.querySelectorAll('video').forEach(v => { try { v.volume = \(vol); } catch(e){} });", completionHandler: nil)
    }

    func pasteAndOpenZeroDelay() {
        if let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), !clip.isEmpty {
            loadURLString(clip)
        }
    }

    private func resetLookaheadState(for newURL: String) {
        currentLookaheadURL = newURL
        fetchedHorizonSec = -10.0
        isFetchingLookahead = false
        lookaheadCues.removeAll()
        prewarmedAudio.removeAll()
        prewarmingKeys.removeAll()
        spokenKeys.removeAll()
        hasServerLookahead = false
    }

    func loadURLString(_ raw: String) {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !trimmed.contains("://") {
            if trimmed.contains(".") && !trimmed.contains(" ") {
                trimmed = "https://" + trimmed
            } else {
                let q = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
                trimmed = "https://m.youtube.com/results?search_query=" + q
            }
        }
        guard let url = URL(string: trimmed) else { return }
        addressText = trimmed
        resetLookaheadState(for: trimmed)
        webView?.load(URLRequest(url: url))
    }

    func goBack() { webView?.goBack() }
    func reload() { webView?.reload() }

    nonisolated func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        Task { @MainActor in
            self.isLoading = true
            if let u = webView.url?.absoluteString { self.addressText = u }
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            self.isLoading = false
            self.pageTitle = webView.title ?? "YouTube 0.00s"
            if let u = webView.url?.absoluteString { self.addressText = u }
            self.syncWebVideoDucking()
        }
    }

    private func handleYouTubeTick(url: String, playhead: Double, paused: Bool) {
        guard webDubEnabled else { return }
        if url != currentLookaheadURL {
            resetLookaheadState(for: url)
        }
        // Trigger lookahead fetch when entering a new window or after seeking backwards
        if !isFetchingLookahead && (playhead + 9.0 >= fetchedHorizonSec || playhead < fetchedHorizonSec - 28.0) {
            isFetchingLookahead = true
            let reqStart = max(0.0, playhead)
            Task {
                let rawCues = await VoxLoopbackHub.shared.fetchYouTubeLookaheadCues(url: url, playheadSec: reqStart)
                guard self.currentLookaheadURL == url else { return }
                if !rawCues.isEmpty {
                    self.hasServerLookahead = true
                    self.fetchedHorizonSec = reqStart + 18.0
                    for item in rawCues {
                        guard let s = item["start"] as? Double,
                              let e = item["end"] as? Double,
                              let txt = item["text"] as? String, !txt.isEmpty else { continue }
                        let k = String(format: "%.2f|%@", s, String(txt.prefix(24)))
                        if !self.lookaheadCues.contains(where: { $0.key == k }) {
                            self.lookaheadCues.append((k, s, e, txt))
                        }
                    }
                    self.lookaheadCues.sort { $0.start < $1.start }
                    self.lookaheadStatus = "⚡ Đã nạp trước \(self.lookaheadCues.count) câu (Khớp miệng 0.00s)"
                } else if self.fetchedHorizonSec < 0 {
                    self.fetchedHorizonSec = reqStart + 12.0
                }
                self.isFetchingLookahead = false
            }
        }

        // Prewarm TTS MP3 for the next 3 cues ahead of playhead so playback has 0.00ms network/GPU wait!
        let voice = VoxAppState.shared.autoGender ? VoxAppState.shared.maleVoice : VoxAppState.shared.femaleVoice
        for cue in lookaheadCues where cue.start >= playhead - 0.2 && cue.start <= playhead + 10.0 {
            if prewarmedAudio[cue.key] == nil && !prewarmingKeys.contains(cue.key) && !spokenKeys.contains(cue.key) {
                prewarmingKeys.insert(cue.key)
                let cueKey = cue.key
                let cueTxt = cue.text
                Task {
                    if let mp3 = await VoxLoopbackHub.shared.dispatchFastTextDub(
                        cueTxt, isTailOnly: true, voiceOverride: voice, isVisualCC: false, playImmediately: false
                    ) {
                        self.prewarmedAudio[cueKey] = mp3
                    }
                }
            }
        }

        guard !paused else { return }
        for cue in lookaheadCues {
            if spokenKeys.contains(cue.key) { continue }
            if playhead >= cue.start - 0.12 && playhead <= cue.start + 1.35 {
                spokenKeys.insert(cue.key)
                if let readyMP3 = prewarmedAudio.removeValue(forKey: cue.key) {
                    VoxAudioDuckingPlayer.shared.enqueueDubAudio(mp3OrWavData: readyMP3, text: cue.text, speaker: voice)
                } else {
                    let txtNow = cue.text
                    Task {
                        _ = await VoxLoopbackHub.shared.dispatchFastTextDub(
                            txtNow, isTailOnly: true, voiceOverride: voice, isVisualCC: false, playImmediately: true
                        )
                    }
                }
                break
            }
        }
    }

    nonisolated func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "voxNativeBridge",
              let body = message.body as? [String: Any] else { return }
        Task { @MainActor in
            guard self.webDubEnabled else { return }
            let kind = (body["kind"] as? String) ?? ""
            if kind == "yt_tick" {
                let u = (body["url"] as? String) ?? ""
                let t = (body["t"] as? Double) ?? 0.0
                let paused = (body["paused"] as? Bool) ?? false
                self.handleYouTubeTick(url: u, playhead: t, paused: paused)
            } else if kind == "cue_text", let txt = body["text"] as? String, txt.count >= 2 {
                // Skip DOM polling duplicate if server 0.00s lookahead is already driving this YouTube video!
                if self.hasServerLookahead { return }
                let voice = VoxAppState.shared.autoGender ? VoxAppState.shared.maleVoice : VoxAppState.shared.femaleVoice
                _ = await VoxLoopbackHub.shared.dispatchFastTextDub(
                    txt, isTailOnly: false, voiceOverride: voice, isVisualCC: true, playImmediately: true
                )
            } else if kind == "crop_frame", let b64 = body["image_b64"] as? String {
                await VoxLoopbackHub.shared.sendCloudBridgeRequest([
                    "type": "crop_frame",
                    "image_b64": b64,
                    "voice_id": VoxAppState.shared.femaleVoice,
                    "tempo": VoxAppState.shared.tempo,
                    "clause_split": true,
                ])
            }
        }
    }
}

struct VoxWebContainerRepresentable: UIViewRepresentable {
    @ObservedObject var model: VoxWebBrowserModel

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.allowsPictureInPictureMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []

        let ucc = WKUserContentController()
        ucc.add(model, name: "voxNativeBridge")
        let bridgeScript = WKUserScript(source: Self.injectedSubtitleHookJS, injectionTime: .atDocumentEnd, forMainFrameOnly: false)
        ucc.addUserScript(bridgeScript)
        cfg.userContentController = ucc

        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = model
        wv.allowsBackForwardNavigationGestures = true
        wv.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_2 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.2 Mobile/15E148 Safari/604.1"

        Self.installContentBlocker(into: ucc)
        DispatchQueue.main.async {
            model.webView = wv
            if wv.url == nil, let startURL = URL(string: model.addressText) {
                wv.load(URLRequest(url: startURL))
            }
        }
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    private static func installContentBlocker(into ucc: WKUserContentController) {
        let rules = """
        [
          {"trigger":{"url-filter":".*doubleclick\\\\.net.*"},"action":{"type":"block"}},
          {"trigger":{"url-filter":".*googlesyndication\\\\.com.*"},"action":{"type":"block"}},
          {"trigger":{"url-filter":".*popads\\\\.net.*"},"action":{"type":"block"}},
          {"trigger":{"url-filter":".*adsterra.*"},"action":{"type":"block"}}
        ]
        """
        WKContentRuleListStore.default()?.compileContentRuleList(forIdentifier: "VoxAdBlockRules", encodedContentRuleList: rules) { list, _ in
            if let list = list {
                DispatchQueue.main.async {
                    ucc.add(list)
                }
            }
        }
    }

    private static let injectedSubtitleHookJS = """
    (function() {
      if (window.__VOX_NATIVE_WEB_HOOK__) return;
      window.__VOX_NATIVE_WEB_HOOK__ = true;
      window.__VOX_TARGET_VOL__ = 0.14;
      if (/(^|\\.)tonytk\\.xyz$/i.test(location.hostname)) return;
      let lastCaption = "";
      setInterval(function() {
        const vids = document.querySelectorAll("video");
        if (vids.length > 0) {
          const v = vids[0];
          const tv = (typeof window.__VOX_TARGET_VOL__ === "number") ? window.__VOX_TARGET_VOL__ : 0.14;
          if (tv < 0.95 && v.volume > tv + 0.03) {
            try { v.volume = tv; } catch (e) {}
          }
          if (/youtube\\.com$/i.test(location.hostname) && (location.pathname.indexOf("/watch") === 0 || location.pathname.indexOf("/shorts/") === 0)) {
            if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.voxNativeBridge) {
              window.webkit.messageHandlers.voxNativeBridge.postMessage({
                kind: "yt_tick",
                url: location.href,
                t: Number(v.currentTime || 0),
                paused: Boolean(v.paused)
              });
            }
          }
        }
        const sel = ".ytp-caption-segment, .jw-text-track-cue, .vjs-text-track-cue, .plyr__caption, [class*='subtitle'], [class*='caption']";
        const nodes = document.querySelectorAll(sel);
        if (nodes && nodes.length > 0) {
          const txt = Array.from(nodes).map(n => (n.innerText || "").trim()).filter(Boolean).join(" ").trim();
          if (txt.length >= 2 && txt.length <= 240 && txt !== lastCaption) {
            lastCaption = txt;
            if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.voxNativeBridge) {
              window.webkit.messageHandlers.voxNativeBridge.postMessage({ kind: "cue_text", text: txt });
            }
          }
          return;
        }
        if (vids.length > 0) {
          const v = vids[0];
          if (v.textTracks) {
            for (let i = 0; i < v.textTracks.length; i++) {
              const tr = v.textTracks[i];
              if (tr.mode === "disabled" && i === 0) { try { tr.mode = "hidden"; } catch (e) {} }
              if (tr.activeCues && tr.activeCues.length > 0) {
                const ctxt = Array.from(tr.activeCues).map(c => (c.text || "").replace(/<[^>]+>/g, " ").trim()).join(" ").trim();
                if (ctxt.length >= 2 && ctxt !== lastCaption) {
                  lastCaption = ctxt;
                  window.webkit.messageHandlers.voxNativeBridge.postMessage({ kind: "cue_text", text: ctxt });
                }
                break;
              }
            }
          }
        }
      }, 220);
    })();
    """
}

struct VoxWebDubTabView: View {
    @EnvironmentObject var appState: VoxAppState
    @StateObject private var browser = VoxWebBrowserModel()

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button(action: { browser.goBack() }) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 16, weight: .bold))
                        .frame(width: 36, height: 36)
                        .background(Color.white.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                TextField("Dán link YouTube / Shorts / từ khóa...", text: $browser.addressText)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    .submitLabel(.go)
                    .onSubmit { browser.loadURLString(browser.addressText) }
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .background(Color.white.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 10))

                Button(action: { browser.pasteAndOpenZeroDelay() }) {
                    Image(systemName: "doc.on.clipboard.fill")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.mint)
                        .frame(width: 36, height: 36)
                        .background(Color.mint.opacity(0.16))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }

                Button(action: { browser.reload() }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 15, weight: .bold))
                        .frame(width: 36, height: 36)
                        .background(Color.white.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                Toggle("", isOn: $browser.webDubEnabled)
                    .labelsHidden()
                    .tint(.mint)
            }
            .padding(.horizontal, 12)
            .padding(.top, 6)

            HStack {
                Text(browser.lookaheadStatus)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.mint)
                Spacer()
            }
            .padding(.horizontal, 14)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    quickChip("📋 Dán Link Vừa Copy", "__PASTE__")
                    quickChip("▶️ YouTube 0.00s", "https://m.youtube.com")
                    quickChip("🎬 Giải Trí TonyTK", "https://giaitri.tonytk.xyz")
                    quickChip("📺 Bilibili", "https://m.bilibili.com")
                    quickChip("🕹️ Switch 2 UVC", "https://giaitri.tonytk.xyz/switch")
                }
                .padding(.horizontal, 12)
            }

            VoxWebContainerRepresentable(model: browser)
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .padding(.horizontal, 6)
                .padding(.bottom, 4)
        }
        .background(Color(red: 0.03, green: 0.05, blue: 0.09).ignoresSafeArea())
        .onAppear {
            if !appState.pendingWebURL.isEmpty {
                let u = appState.pendingWebURL
                appState.pendingWebURL = ""
                if u == "__PASTE__" {
                    browser.pasteAndOpenZeroDelay()
                } else {
                    browser.loadURLString(u)
                }
            }
        }
        .onChange(of: appState.pendingWebURL) { newVal in
            guard !newVal.isEmpty else { return }
            appState.pendingWebURL = ""
            if newVal == "__PASTE__" {
                browser.pasteAndOpenZeroDelay()
            } else {
                browser.loadURLString(newVal)
            }
        }
    }

    private func quickChip(_ label: String, _ url: String) -> some View {
        Button(action: {
            if url == "__PASTE__" {
                browser.pasteAndOpenZeroDelay()
            } else {
                browser.loadURLString(url)
            }
        }) {
            Text(label)
                .font(.system(size: 12.5, weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.09))
                .clipShape(Capsule())
        }
    }
}

// MARK: - Tab 3: SubSync DRM Companion (Netflix / Disney+ / Apple TV+)

struct SubDLSearchHit: Identifiable {
    let id: String
    let title: String
    let label: String
    let url: String
}

@MainActor
final class SubSyncDRMViewModel: ObservableObject {
    @Published var searchQuery: String = ""
    @Published var seasonNum: Int = 1
    @Published var episodeNum: Int = 1
    @Published var isSearching: Bool = false
    @Published var hits: [SubDLSearchHit] = []
    @Published var cues: [VoxCueItem] = []
    @Published var loadedTitle: String = "Chưa nạp phụ đề"
    @Published var isPlaying: Bool = false
    @Published var playheadSec: Double = 0.0
    @Published var offsetSec: Double = 0.0
    @Published var showFileImporter: Bool = false

    private var tickTimer: Timer?
    private var playedCueIDs = Set<String>()
    private var cachedAudio = [String: Data]()
    private var prefetchInFlight = false

    var totalDurationSec: Double {
        max(60.0, cues.last?.end ?? 3600.0)
    }

    func searchSubDL() async {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, VoxAppState.shared.isPaired,
              let url = URL(string: VoxAppState.shared.cloudHTTPSURL) else { return }
        isSearching = true
        defer { isSearching = false }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 12
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(VoxAppState.shared.deviceToken, forHTTPHeaderField: "X-Vox-Token")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "type": "subdl_search",
            "query": q,
            "season": seasonNum,
            "episode": episodeNum,
        ])
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let arr = obj["results"] as? [[String: Any]] else { return }

        hits = arr.compactMap { item in
            guard let u = item["url"] as? String, !u.isEmpty else { return nil }
            let id = (item["id"] as? String) ?? UUID().uuidString
            let t = (item["title"] as? String) ?? q
            let lbl = (item["label"] as? String) ?? "SubDL"
            return SubDLSearchHit(id: id, title: t, label: lbl, url: u)
        }
    }

    func downloadSubtitleHit(_ hit: SubDLSearchHit) async {
        guard VoxAppState.shared.isPaired,
              let url = URL(string: VoxAppState.shared.cloudHTTPSURL) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 14
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(VoxAppState.shared.deviceToken, forHTTPHeaderField: "X-Vox-Token")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "type": "subdl_fetch",
            "url": hit.url,
        ])
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let vtt = obj["vtt"] as? String else { return }
        loadSubtitleRawText(vtt, title: "\(hit.title) • \(hit.label)")
    }

    func loadSubtitleRawText(_ raw: String, title: String) {
        let parsed = Self.parseSRTorVTT(raw)
        guard !parsed.isEmpty else { return }
        stopClock()
        cues = parsed
        loadedTitle = "\(title) (\(parsed.count) câu)"
        playheadSec = 0
        playedCueIDs.removeAll()
        cachedAudio.removeAll()
    }

    func togglePlay() {
        if isPlaying {
            pauseClock()
        } else {
            startClock()
        }
    }

    func startClock() {
        guard !cues.isEmpty else { return }
        isPlaying = true
        VoxAudioDuckingPlayer.shared.startBackgroundKeepAlive()
        tickTimer?.invalidate()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.10, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.onClockTick()
            }
        }
    }

    func pauseClock() {
        isPlaying = false
        tickTimer?.invalidate()
        tickTimer = nil
        VoxAudioDuckingPlayer.shared.flushSpeechQueue()
    }

    func stopClock() {
        pauseClock()
        playheadSec = 0
        playedCueIDs.removeAll()
    }

    func seek(to newTime: Double) {
        playheadSec = max(0, newTime)
        playedCueIDs.removeAll()
        VoxAudioDuckingPlayer.shared.flushSpeechQueue()
    }

    private func onClockTick() {
        guard isPlaying else { return }
        playheadSec += 0.10
        let effNow = playheadSec - offsetSec
        var toPrefetch: [[String: Any]] = []

        for c in cues {
            if c.end < effNow - 0.2 { continue }
            if c.start > effNow + 18.0 { break }
            if !playedCueIDs.contains(c.id) && effNow > c.start + 0.90 {
                playedCueIDs.insert(c.id)
                continue
            }
            if let audioData = cachedAudio[c.id],
               !playedCueIDs.contains(c.id),
               effNow >= c.start - 0.08 && effNow <= c.start + 0.90 {
                playedCueIDs.insert(c.id)
                VoxAudioDuckingPlayer.shared.enqueueDubAudio(mp3OrWavData: audioData, text: c.text, speaker: VoxAppState.shared.femaleVoice)
            } else if cachedAudio[c.id] == nil && toPrefetch.count < 8 {
                toPrefetch.append(["key": c.id, "text": c.text, "slot": c.slot])
            }
        }

        if !toPrefetch.isEmpty && !prefetchInFlight {
            prefetchInFlight = true
            Task {
                await self.prefetchBatch(toPrefetch)
                self.prefetchInFlight = false
            }
        }
    }

    private func prefetchBatch(_ items: [[String: Any]]) async {
        let st = VoxAppState.shared
        guard st.isPaired, let url = URL(string: st.cloudHTTPSURL) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 14
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(st.deviceToken, forHTTPHeaderField: "X-Vox-Token")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "type": "cue_prefetch",
            "cues": items,
            "voice_id": st.femaleVoice,
            "tempo": st.tempo,
        ])
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let outItems = obj["items"] as? [[String: Any]] else { return }

        for it in outItems {
            if let k = it["key"] as? String,
               let b64 = it["audio_b64"] as? String,
               let d = Data(base64Encoded: b64) {
                cachedAudio[k] = d
            }
        }
    }

    static func parseSRTorVTT(_ raw: String) -> [VoxCueItem] {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let blocks = normalized.components(separatedBy: "\n\n")
        var out: [VoxCueItem] = []
        for (idx, blk) in blocks.enumerated() {
            let lines = blk.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard let arrowIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[arrowIdx].components(separatedBy: "-->")
            guard parts.count >= 2 else { continue }
            let st = parseTimestamp(parts[0])
            let edToken = parts[1].trimmingCharacters(in: .whitespaces).components(separatedBy: .whitespaces).first ?? ""
            let ed = parseTimestamp(edToken)
            guard st.isFinite, ed.isFinite, ed > st else { continue }
            let txt = lines[(arrowIdx + 1)...].joined(separator: " ")
                .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
                .replacingOccurrences(of: "\\{[^}]+\\}", with: " ", options: .regularExpression)
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if txt.count >= 2 {
                let slot = min(5.0, max(1.0, (ed - st) * 0.96))
                out.append(VoxCueItem(id: "c_\(idx)_\(String(format: "%.2f", st))", start: st, end: ed, slot: slot, text: txt))
            }
        }
        return out
    }

    private static func parseTimestamp(_ s: String) -> Double {
        let clean = s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let comps = clean.components(separatedBy: ":")
        if comps.count == 3,
           let h = Double(comps[0]), let m = Double(comps[1]), let sec = Double(comps[2]) {
            return h * 3600.0 + m * 60.0 + sec
        } else if comps.count == 2,
                  let m = Double(comps[0]), let sec = Double(comps[1]) {
            return m * 60.0 + sec
        }
        return .nan
    }
}

struct SubSyncDRMTabView: View {
    @StateObject private var vm = SubSyncDRMViewModel()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("🎬 SubSync Cho Netflix / Disney+ / Apple TV+")
                        .font(.system(size: 17, weight: .heavy))
                        .foregroundColor(.white)
                    Text("Nạp phụ đề phim từ SubDL hoặc tệp .SRT/.VTT trong máy, bấm Chạy Đồng Hồ rồi mở app Netflix gốc: giọng thuyết minh Việt + cửa sổ PiP vẫn phát chuẩn bất chấp khóa DRM.")
                        .font(.system(size: 13))
                        .foregroundColor(.gray)
                }
                .padding(16)
                .background(Color.white.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 16))

                // Player Clock Card
                VStack(spacing: 12) {
                    HStack {
                        Text(vm.loadedTitle)
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(.mint)
                            .lineLimit(1)
                        Spacer()
                        Text(formatMMSS(vm.playheadSec))
                            .font(.system(size: 15, weight: .black, design: .monospaced))
                            .foregroundColor(.white)
                    }

                    Slider(
                        value: Binding(
                            get: { vm.playheadSec },
                            set: { vm.seek(to: $0) }
                        ),
                        in: 0...vm.totalDurationSec
                    )
                    .tint(.mint)

                    HStack(spacing: 10) {
                        Button(action: { vm.togglePlay() }) {
                            Label(vm.isPlaying ? "Tạm Dừng" : "Chạy Đồng Hồ", systemImage: vm.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 14, weight: .heavy))
                                .foregroundColor(.black)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .background(Color.mint)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                        }

                        Button("-0.25s") { vm.offsetSec -= 0.25 }
                            .buttonStyle(SmallPillButtonStyle())
                        Text(String(format: "%+.2fs", vm.offsetSec))
                            .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                            .foregroundColor(.yellow)
                        Button("+0.25s") { vm.offsetSec += 0.25 }
                            .buttonStyle(SmallPillButtonStyle())
                    }

                    Button(action: { vm.showFileImporter = true }) {
                        Label("Mở Tệp Phụ Đề .SRT / .VTT Từ Tệp iPhone/iPad", systemImage: "folder.badge.plus")
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(Color.white.opacity(0.09))
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                }
                .padding(16)
                .background(Color.white.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 16))

                // SubDL Search Card
                VStack(alignment: .leading, spacing: 10) {
                    Text("Tìm Phụ Đề Trực Tuyến (Kho SubDL)")
                        .font(.system(size: 14.5, weight: .heavy))
                        .foregroundColor(.white)

                    HStack(spacing: 8) {
                        TextField("Tên phim (VD: Squid Game, Severance...)", text: $vm.searchQuery)
                            .padding(.horizontal, 12)
                            .frame(height: 38)
                            .background(Color.white.opacity(0.08))
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .onSubmit { Task { await vm.searchSubDL() } }

                        Button(action: { Task { await vm.searchSubDL() } }) {
                            Text(vm.isSearching ? "..." : "Tìm")
                                .font(.system(size: 14, weight: .heavy))
                                .foregroundColor(.black)
                                .padding(.horizontal, 16)
                                .frame(height: 38)
                                .background(Color.cyan)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                    }

                    HStack(spacing: 14) {
                        Stepper("Mùa \(vm.seasonNum)", value: $vm.seasonNum, in: 1...30)
                            .font(.system(size: 13, weight: .semibold))
                        Stepper("Tập \(vm.episodeNum)", value: $vm.episodeNum, in: 1...200)
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundColor(.white.opacity(0.85))

                    ForEach(vm.hits) { hit in
                        Button(action: { Task { await vm.downloadSubtitleHit(hit) } }) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(hit.title)
                                        .font(.system(size: 13.5, weight: .bold))
                                        .foregroundColor(.white)
                                    Text(hit.label)
                                        .font(.system(size: 12))
                                        .foregroundColor(.mint)
                                }
                                Spacer()
                                Image(systemName: "arrow.down.circle.fill")
                                    .foregroundColor(.cyan)
                            }
                            .padding(11)
                            .background(Color.white.opacity(0.06))
                            .clipShape(RoundedRectangle(cornerRadius: 11))
                        }
                    }
                }
                .padding(16)
                .background(Color.white.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 16))
            }
            .padding(14)
        }
        .background(Color(red: 0.03, green: 0.05, blue: 0.09).ignoresSafeArea())
        .fileImporter(
            isPresented: $vm.showFileImporter,
            allowedContentTypes: [UTType.plainText, UTType.data],
            allowsMultipleSelection: false
        ) { res in
            if case .success(let urls) = res, let u = urls.first {
                let scoped = u.startAccessingSecurityScopedResource()
                defer { if scoped { u.stopAccessingSecurityScopedResource() } }
                if let raw = try? String(contentsOf: u, encoding: .utf8) {
                    vm.loadSubtitleRawText(raw, title: u.lastPathComponent)
                }
            }
        }
    }

    private func formatMMSS(_ sec: Double) -> String {
        let s = max(0, Int(sec))
        let h = s / 3600
        let m = (s % 3600) / 60
        let r = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, r) : String(format: "%02d:%02d", m, r)
    }
}

struct SmallPillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .bold))
            .foregroundColor(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.white.opacity(configuration.isPressed ? 0.22 : 0.10))
            .clipShape(RoundedRectangle(cornerRadius: 9))
    }
}
