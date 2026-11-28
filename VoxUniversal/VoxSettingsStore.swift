import Combine
import Foundation
import Security
import UIKit

enum VoxCaptureSourceMode: Int, CaseIterable, Identifiable {
    case hybrid = 0
    case audioOnly = 1
    case subOnly = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .hybrid: return "Tự Động Hybrid"
        case .audioOnly: return "Chỉ Nghe Tiếng"
        case .subOnly: return "Chỉ Đọc Chữ"
        }
    }

    var subtitle: String {
        switch self {
        case .hybrid: return "Đọc tức thì phụ đề [CC] (8ms M4) + dịch cabin đồng thời 1.1s"
        case .audioOnly: return "Phiên dịch cabin âm thanh đồng thời (không trễ giữ câu)"
        case .subOnly: return "Chỉ đọc tức thì phụ đề [CC] / chữ trên màn hình bằng Neural Engine"
        }
    }
}

enum VoxKeychain {
    private static let serviceName = "xyz.tonytk.voxuniversal.store"

    static func save(_ value: String, account: String) {
        guard let data = value.data(using: .utf8) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(attrs as CFDictionary, nil)
    }

    static func load(account: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

struct VoxCueItem: Identifiable, Equatable {
    let id: String
    let start: Double
    let end: Double
    let slot: Double
    let text: String
}

@MainActor
final class VoxAppState: ObservableObject {
    static let shared = VoxAppState()

    @Published var deviceToken: String {
        didSet { VoxKeychain.save(deviceToken, account: "vox_token") }
    }
    @Published var pairedUsername: String {
        didSet { UserDefaults.standard.set(pairedUsername, forKey: "vox_username") }
    }
    @Published var lanWSURL: String {
        didSet { UserDefaults.standard.set(lanWSURL, forKey: "vox_lan_ws") }
    }
    @Published var tailscaleWSURL: String {
        didSet { UserDefaults.standard.set(tailscaleWSURL, forKey: "vox_ts_ws") }
    }
    @Published var cloudHTTPSURL: String {
        didSet { UserDefaults.standard.set(cloudHTTPSURL, forKey: "vox_cloud_https") }
    }
    @Published var femaleVoice: String {
        didSet { UserDefaults.standard.set(femaleVoice, forKey: "vox_female_voice") }
    }
    @Published var maleVoice: String {
        didSet { UserDefaults.standard.set(maleVoice, forKey: "vox_male_voice") }
    }
    @Published var autoGender: Bool {
        didSet { UserDefaults.standard.set(autoGender, forKey: "vox_auto_gender") }
    }
    @Published var tempo: Double {
        didSet { UserDefaults.standard.set(tempo, forKey: "vox_tempo") }
    }
    @Published var sourceMode: VoxCaptureSourceMode {
        didSet {
            UserDefaults.standard.set(sourceMode.rawValue, forKey: "vox_source_mode")
            onControlModeChanged?()
        }
    }
    @Published var pipSubtitleEnabled: Bool = false
    @Published var broadcastConnected: Bool = false
    @Published var transportStatus: String = "Chưa kiểm tra mạng"
    @Published var activeTier: String = "cloud" // "lan" | "tailscale" | "cloud"
    @Published var lastSubtitle: String = "Sẵn sàng lồng tiếng toàn máy trên RTX 4090"
    @Published var lastSpeaker: String = "VoxUniversal"
    @Published var spokenCount: Int = 0
    @Published var receivedAudioChunks: Int = 0
    @Published var showPairSheet: Bool = false
    @Published var selectedTab: Int = 0
    @Published var pendingWebURL: String = ""

    let availableFemaleVoices = ["Ngọc Huyền", "Đoan Trang", "Thục Đoan"]
    let availableMaleVoices = ["Minh Triết", "Hải Đăng", "Quang Sơn"]

    var onControlModeChanged: (() -> Void)?

    var isPaired: Bool {
        !deviceToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private init() {
        let savedToken = VoxKeychain.load(account: "vox_token")
        self.deviceToken = savedToken
        self.pairedUsername = UserDefaults.standard.string(forKey: "vox_username") ?? ""
        self.lanWSURL = UserDefaults.standard.string(forKey: "vox_lan_ws") ?? "ws://192.168.0.211:8766/ws/client-stream"
        self.tailscaleWSURL = UserDefaults.standard.string(forKey: "vox_ts_ws") ?? "wss://tungnguyen-ubuntu.tail0e11db.ts.net:8767/ws/client-stream"
        self.cloudHTTPSURL = UserDefaults.standard.string(forKey: "vox_cloud_https") ?? "https://giaitri.tonytk.xyz/api/vox/bridge-dub"
        self.femaleVoice = UserDefaults.standard.string(forKey: "vox_female_voice") ?? "Ngọc Huyền"
        self.maleVoice = UserDefaults.standard.string(forKey: "vox_male_voice") ?? "Minh Triết"
        if UserDefaults.standard.object(forKey: "vox_auto_gender") == nil {
            self.autoGender = true
        } else {
            self.autoGender = UserDefaults.standard.bool(forKey: "vox_auto_gender")
        }
        let savedTempo = UserDefaults.standard.double(forKey: "vox_tempo")
        self.tempo = (savedTempo >= 0.90 && savedTempo <= 1.40) ? savedTempo : 1.15
        if !UserDefaults.standard.bool(forKey: "vox_v31_pure_audio_migrated") {
            UserDefaults.standard.set(true, forKey: "vox_v31_pure_audio_migrated")
            UserDefaults.standard.set(VoxCaptureSourceMode.audioOnly.rawValue, forKey: "vox_source_mode")
            self.sourceMode = .audioOnly
        } else {
            let savedMode = UserDefaults.standard.integer(forKey: "vox_source_mode")
            self.sourceMode = VoxCaptureSourceMode(rawValue: savedMode) ?? .audioOnly
        }
    }

    func handleDeepLink(_ url: URL) {
        guard url.scheme?.lowercased() == "voxuniversal" else { return }
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        let items = comps.queryItems ?? []
        func val(_ name: String) -> String? {
            items.first(where: { $0.name == name })?.value
        }
        if let watchURL = val("url"), !watchURL.isEmpty {
            pendingWebURL = watchURL
            selectedTab = 1
        }
        if let tok = val("token"), !tok.isEmpty {
            deviceToken = tok
            if let h = val("https"), !h.isEmpty { cloudHTTPSURL = h }
            if let l = val("lan"), !l.isEmpty { lanWSURL = l }
            if let t = val("ts"), !t.isEmpty { tailscaleWSURL = t }
            if pairedUsername.isEmpty { pairedUsername = "Thành viên TonyTK" }
            showPairSheet = false
            Task { await refreshNetworkTier() }
        }
    }

    func pairWithCredentials(username: String, password: String, pin: String) async throws {
        guard let pairURL = URL(string: "https://giaitri.tonytk.xyz/api/vox/ios-pair") else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: pairURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 12
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let devModel = UIDevice.current.name
        var body: [String: Any] = ["device_name": devModel]
        if !pin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            body["pin"] = pin.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            body["username"] = username.trimmingCharacters(in: .whitespacesAndNewlines)
            body["password"] = password
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 || (obj["ok"] as? Bool) != true {
            let msg = (obj["error"] as? String) ?? "Không ghép được khóa bảo mật (HTTP \(http.statusCode))."
            throw NSError(domain: "VoxPair", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        if let tok = obj["token"] as? String, !tok.isEmpty {
            deviceToken = tok
        }
        if let un = obj["username"] as? String, !un.isEmpty {
            pairedUsername = un
        }
        if let eps = obj["endpoints"] as? [String: Any] {
            if let l = eps["lan_ws"] as? String, !l.isEmpty { lanWSURL = l }
            if let t = eps["tailscale_ws"] as? String, !t.isEmpty { tailscaleWSURL = t }
            if let c = eps["cloud_https"] as? String, !c.isEmpty { cloudHTTPSURL = c }
        }
        await refreshNetworkTier()
    }

    func unpairDevice() {
        deviceToken = ""
        pairedUsername = ""
        VoxKeychain.delete(account: "vox_token")
        transportStatus = "Đã gỡ khóa thiết bị"
    }

    // MARK: - 3-Tier Auto-Routing (Wi-Fi LAN -> Tailscale -> 5G HTTPS)

    func refreshNetworkTier() async {
        // Tier 1: Direct Home LAN (:8766 HTTP state check < 0.9s)
        if await probeHTTPState("http://192.168.0.211:8766/api/state", timeout: 0.85) {
            activeTier = "lan"
            transportStatus = "⚡ Mạng Nhà LAN (<1ms • RTX 4090)"
            return
        }
        // Tier 2: Tailscale Direct (:8766 HTTP state check < 1.1s)
        if await probeHTTPState("http://100.68.97.40:8766/api/state", timeout: 1.05) {
            activeTier = "tailscale"
            transportStatus = "🔒 Tailscale Trực Tiếp (RTX 4090)"
            return
        }
        // Tier 3: 5G / Cellular Cloud Bridge (HTTPS giaitri.tonytk.xyz)
        guard isPaired, let cloudURL = URL(string: cloudHTTPSURL) else {
            activeTier = "cloud"
            transportStatus = isPaired ? "☁️ 5G Cloud Sẵn Sàng" : "🔐 Chưa ghép khóa 5G"
            return
        }
        var req = URLRequest(url: cloudURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 4.5
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(deviceToken, forHTTPHeaderField: "X-Vox-Token")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["type": "ping"])
        do {
            let (d, r) = try await URLSession.shared.data(for: req)
            if let hr = r as? HTTPURLResponse, hr.statusCode == 200,
               let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
               (j["ok"] as? Bool) == true {
                activeTier = "cloud"
                transportStatus = "☁️ 5G HTTPS Trực Tiếp (Không cần VPN)"
                return
            }
        } catch {}
        activeTier = "cloud"
        transportStatus = "⚠️ Đang chờ kết nối máy chủ"
    }

    private func probeHTTPState(_ urlStr: String, timeout: TimeInterval) async -> Bool {
        guard let u = URL(string: urlStr) else { return false }
        var req = URLRequest(url: u)
        req.timeoutInterval = timeout
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            return (resp as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }
}
