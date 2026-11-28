import ReplayKit
import SwiftUI
import UIKit

@main
struct VoxUniversalApp: App {
    @StateObject private var appState = VoxAppState.shared

    var body: some Scene {
        WindowGroup {
            VoxRootTabView()
                .environmentObject(appState)
                .preferredColorScheme(.dark)
                .onAppear {
                    VoxLoopbackHub.shared.startServer()
                    VoxPiPSubtitleController.shared.attachIfNeeded()
                    Task {
                        await appState.refreshNetworkTier()
                    }
                }
                .onOpenURL { url in
                    appState.handleDeepLink(url)
                }
        }
    }
}

// Mounts the AVSampleBufferDisplayLayer in the active UIWindow so AVPictureInPictureController can pop out anytime
struct PiPHostMountRepresentable: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        container.alpha = 0.01
        container.isUserInteractionEnabled = false
        let pipView = VoxPiPSubtitleController.shared.hostView
        pipView.frame = CGRect(x: 0, y: 0, width: 320, height: 74)
        container.addSubview(pipView)
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}

// Custom 1-Tap Full-Width Broadcast Trigger wrapping RPSystemBroadcastPickerView
// Dynamically derives "<CurrentHostBundleID>.broadcast" so Signulous Wildcard re-signing works 100%!
final class TappableBroadcastContainer: UIView {
    private let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 60, height: 60))

    override init(frame: CGRect) {
        super.init(frame: frame)
        let hostBundle = Bundle.main.bundleIdentifier ?? "xyz.tonytk.voxuniversal"
        picker.preferredExtension = hostBundle + ".broadcast"
        picker.showsMicrophoneButton = false
        picker.alpha = 0.02
        addSubview(picker)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func triggerBroadcastSheet() {
        let hostBundle = Bundle.main.bundleIdentifier ?? "xyz.tonytk.voxuniversal"
        picker.preferredExtension = hostBundle + ".broadcast"
        for sub in picker.subviews {
            if let btn = sub as? UIButton {
                btn.sendActions(for: .touchUpInside)
                return
            }
        }
    }
}

struct BroadcastLauncherButton: UIViewRepresentable {
    let isConnected: Bool

    final class Coordinator: NSObject {
        weak var holder: TappableBroadcastContainer?
        @objc func onTap() {
            Task { @MainActor in
                VoxAudioDuckingPlayer.shared.startBackgroundKeepAlive()
            }
            holder?.triggerBroadcastSheet()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let wrapper = UIView()
        let bc = TappableBroadcastContainer(frame: CGRect(x: 0, y: 0, width: 60, height: 60))
        wrapper.addSubview(bc)
        context.coordinator.holder = bc

        let tapBtn = UIButton(type: .system)
        tapBtn.translatesAutoresizingMaskIntoConstraints = false
        tapBtn.layer.cornerRadius = 18
        tapBtn.titleLabel?.font = UIFont.systemFont(ofSize: 16.5, weight: .heavy)
        tapBtn.setTitleColor(UIColor(red: 0.02, green: 0.10, blue: 0.06, alpha: 1.0), for: .normal)
        tapBtn.addTarget(context.coordinator, action: #selector(Coordinator.onTap), for: .touchUpInside)
        wrapper.addSubview(tapBtn)

        NSLayoutConstraint.activate([
            tapBtn.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            tapBtn.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            tapBtn.topAnchor.constraint(equalTo: wrapper.topAnchor),
            tapBtn.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
        ])
        tapBtn.tag = 901
        updateButtonAppearance(tapBtn, active: isConnected)
        return wrapper
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        if let tapBtn = uiView.viewWithTag(901) as? UIButton {
            updateButtonAppearance(tapBtn, active: isConnected)
        }
    }

    private func updateButtonAppearance(_ btn: UIButton, active: Bool) {
        if active {
            btn.backgroundColor = UIColor(red: 0.96, green: 0.62, blue: 0.05, alpha: 1.0)
            btn.setTitle("⏹ Đang Lồng Tiếng Toàn Máy (Chạm Để Bật/Tắt)", for: .normal)
        } else {
            btn.backgroundColor = UIColor(red: 0.06, green: 0.73, blue: 0.51, alpha: 1.0)
            btn.setTitle("🎙️ BẬT LỒNG TIẾNG TOÀN MÁY (1 CHẠM)", for: .normal)
        }
    }
}

struct VoxRootTabView: View {
    @EnvironmentObject var appState: VoxAppState

    var body: some View {
        ZStack(alignment: .topLeading) {
            PiPHostMountRepresentable()
                .frame(width: 1, height: 1)

            TabView(selection: $appState.selectedTab) {
                VoxSystemWideTabView()
                    .tabItem {
                        Label("Toàn Máy", systemImage: "waveform.circle.fill")
                    }
                    .tag(0)

                VoxWebDubTabView()
                    .tabItem {
                        Label("YouTube 0.00s", systemImage: "bolt.horizontal.circle.fill")
                    }
                    .tag(1)

                SubSyncDRMTabView()
                    .tabItem {
                        Label("SubSync DRM", systemImage: "captions.bubble.fill")
                    }
                    .tag(2)
            }
            .tint(.mint)
        }
        .sheet(isPresented: $appState.showPairSheet) {
            VoxPairingSheetView()
                .environmentObject(appState)
        }
    }
}

struct VoxSystemWideTabView: View {
    @EnvironmentObject var appState: VoxAppState

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    // Hero Status Banner
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Circle()
                                .fill(appState.broadcastConnected ? Color.green : (appState.isPaired ? Color.cyan : Color.orange))
                                .frame(width: 10, height: 10)
                            Text(appState.transportStatus)
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(.mint)
                            Spacer()
                            Button(action: { appState.showPairSheet = true }) {
                                Text(appState.isPaired ? "✅ Đã Ghép Khóa" : "🔐 Ghép Khóa 5G")
                                    .font(.system(size: 12, weight: .heavy))
                                    .foregroundColor(.black)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(appState.isPaired ? Color.mint : Color.yellow)
                                    .clipShape(Capsule())
                            }
                        }

                        Text("“\(appState.lastSubtitle)”")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(.white)
                            .lineLimit(3)

                        HStack {
                            Text("Giọng: \(appState.lastSpeaker)")
                            Spacer()
                            Text("Thu âm: \(appState.receivedAudioChunks) • Đã đọc: \(appState.spokenCount) câu")
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.gray)
                    }
                    .padding(16)
                    .background(
                        LinearGradient(
                            colors: [Color(red: 0.06, green: 0.20, blue: 0.19), Color(red: 0.06, green: 0.09, blue: 0.16)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 18)
                            .stroke(Color.mint.opacity(0.35), lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 18))

                    // 1-Tap ReplayKit Broadcast Button
                    BroadcastLauncherButton(isConnected: appState.broadcastConnected)
                        .frame(height: 56)

                    // Zero-Delay 0.00s YouTube / Shorts Quick Launch Card
                    HStack(spacing: 10) {
                        Button(action: {
                            appState.pendingWebURL = "__PASTE__"
                            appState.selectedTab = 1
                        }) {
                            Label("Dán Link 0.00s Độ Trễ", systemImage: "doc.on.clipboard.fill")
                                .font(.system(size: 13.5, weight: .heavy))
                                .foregroundColor(.black)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Color.cyan)
                                .clipShape(RoundedRectangle(cornerRadius: 13))
                        }

                        Button(action: {
                            appState.pendingWebURL = "https://m.youtube.com"
                            appState.selectedTab = 1
                        }) {
                            Label("Mở YouTube 0.00s", systemImage: "play.rectangle.fill")
                                .font(.system(size: 13.5, weight: .heavy))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Color.white.opacity(0.11))
                                .clipShape(RoundedRectangle(cornerRadius: 13))
                        }
                    }

                    // PiP Floating Subtitle Toggle (Default OFF per Chief's preference)
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("🪟 Thanh Phụ Đề Nổi PiP Đè Mọi App")
                                .font(.system(size: 14.5, weight: .bold))
                                .foregroundColor(.white)
                            Text("Mặc định tắt cho thoáng màn hình; bật khi muốn đọc chữ trên TikTok / Game")
                                .font(.system(size: 12))
                                .foregroundColor(.gray)
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { appState.pipSubtitleEnabled },
                            set: { val in
                                appState.pipSubtitleEnabled = val
                                VoxPiPSubtitleController.shared.togglePiP(val)
                            }
                        ))
                        .labelsHidden()
                        .tint(.mint)
                    }
                    .padding(15)
                    .background(Color.white.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 16))

                    // 3-Mode Source Selector
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Chế Độ Bắt Thoại (TikTok / YouTube / Game)")
                            .font(.system(size: 14, weight: .heavy))
                            .foregroundColor(.white)

                        Picker("Nguồn Dịch", selection: $appState.sourceMode) {
                            ForEach(VoxCaptureSourceMode.allCases) { m in
                                Text(m.title).tag(m)
                            }
                        }
                        .pickerStyle(.segmented)

                        Text(appState.sourceMode.subtitle)
                            .font(.system(size: 12.5))
                            .foregroundColor(.mint)
                    }
                    .padding(15)
                    .background(Color.white.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 16))

                    // Voice & F0 Gender Card
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Giọng Đọc RTX 4090 & Tốc Độ Khớp Miệng")
                            .font(.system(size: 14, weight: .heavy))
                            .foregroundColor(.white)

                        HStack {
                            Text("Giọng Nữ chính")
                                .font(.system(size: 13.5))
                                .foregroundColor(.white.opacity(0.85))
                            Spacer()
                            Picker("Giọng Nữ", selection: $appState.femaleVoice) {
                                ForEach(appState.availableFemaleVoices, id: \.self) { v in
                                    Text(v).tag(v)
                                }
                            }
                            .tint(.mint)
                        }

                        Toggle("Tự chia giọng Nam / Nữ theo tần số F0", isOn: $appState.autoGender)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(.white)
                            .tint(.mint)

                        if appState.autoGender {
                            HStack {
                                Text("Giọng Nam đối đáp")
                                    .font(.system(size: 13.5))
                                    .foregroundColor(.white.opacity(0.85))
                                Spacer()
                                Picker("Giọng Nam", selection: $appState.maleVoice) {
                                    ForEach(appState.availableMaleVoices, id: \.self) { v in
                                        Text(v).tag(v)
                                    }
                                }
                                .tint(.cyan)
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Tốc độ đọc")
                                    .font(.system(size: 13.5))
                                Spacer()
                                Text(String(format: "%.2fx", appState.tempo))
                                    .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                                    .foregroundColor(.mint)
                            }
                            Slider(value: $appState.tempo, in: 0.95...1.35, step: 0.05)
                                .tint(.mint)
                        }

                        Button(action: {
                            VoxAudioDuckingPlayer.shared.flushSpeechQueue()
                        }) {
                            Label("Xả Hàng Đợi Câu Đang Đọc", systemImage: "forward.end.fill")
                                .font(.system(size: 13.5, weight: .bold))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(Color.white.opacity(0.08))
                                .clipShape(RoundedRectangle(cornerRadius: 11))
                        }
                    }
                    .padding(15)
                    .background(Color.white.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                }
                .padding(14)
            }
            .background(Color(red: 0.03, green: 0.05, blue: 0.09).ignoresSafeArea())
            .navigationTitle("VoxUniversal AI v3.1")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

struct VoxPairingSheetView: View {
    @EnvironmentObject var appState: VoxAppState
    @Environment(\.dismiss) private var dismiss

    @State private var username = ""
    @State private var password = ""
    @State private var pinCode = ""
    @State private var errorMsg = ""
    @State private var loading = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Đăng nhập tài khoản giaitri.tonytk.xyz hoặc nhập mã PIN 6 số từ trang /vox-ios (chỉ làm 1 lần, lưu vĩnh viễn vào iOS Keychain).")
                        .font(.system(size: 13.5))
                        .foregroundColor(.gray)

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Cách 1 — Mã PIN 6 Số Nhanh (/vox-ios)")
                            .font(.system(size: 14, weight: .bold))
                        TextField("Nhập mã 6 số (VD: 482910)", text: $pinCode)
                            .keyboardType(.numberPad)
                            .padding(12)
                            .background(Color.white.opacity(0.08))
                            .clipShape(RoundedRectangle(cornerRadius: 11))
                    }
                    .padding(14)
                    .background(Color.white.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 14))

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Cách 2 — Tài khoản giaitri.tonytk.xyz")
                            .font(.system(size: 14, weight: .bold))
                        TextField("Tên đăng nhập", text: $username)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                            .padding(12)
                            .background(Color.white.opacity(0.08))
                            .clipShape(RoundedRectangle(cornerRadius: 11))
                        SecureField("Mật khẩu", text: $password)
                            .padding(12)
                            .background(Color.white.opacity(0.08))
                            .clipShape(RoundedRectangle(cornerRadius: 11))
                    }
                    .padding(14)
                    .background(Color.white.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 14))

                    if !errorMsg.isEmpty {
                        Text(errorMsg)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.red)
                    }

                    Button(action: submitPair) {
                        Text(loading ? "⏳ Đang xác thực..." : "🔐 Lưu Khóa Vào iOS Keychain")
                            .font(.system(size: 15, weight: .heavy))
                            .foregroundColor(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Color.mint)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                    }
                    .disabled(loading)

                    if appState.isPaired {
                        Button(role: .destructive, action: {
                            appState.unpairDevice()
                            dismiss()
                        }) {
                            Text("Gỡ khóa thiết bị hiện tại (\(appState.pairedUsername))")
                                .font(.system(size: 13.5, weight: .bold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                        }
                    }
                }
                .padding(16)
            }
            .background(Color(red: 0.04, green: 0.06, blue: 0.11).ignoresSafeArea())
            .navigationTitle("Ghép Khóa Bảo Mật 5G")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Đóng") { dismiss() }
                }
            }
        }
    }

    private func submitPair() {
        loading = true
        errorMsg = ""
        Task {
            do {
                try await appState.pairWithCredentials(username: username, password: password, pin: pinCode)
                loading = false
                dismiss()
            } catch {
                loading = false
                errorMsg = error.localizedDescription
            }
        }
    }
}
