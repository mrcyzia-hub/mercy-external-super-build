import SwiftUI
import UIKit
import AVFoundation
import CryptoKit

private enum SuperBuildStartupPolicy {
    static func isSupported(major: Int, minor: Int, patch: Int, build: String) -> Bool {
        guard minor >= 0, patch >= 0 else { return false }

        switch major {
        case 17:
            return true
        case 18:
            return minor < 7 || (minor == 7 && patch <= 1)
        case 26:
            return minor == 6 || (minor == 7 && patch <= 2)
        case 27:
            if minor < 2 { return true }
            if minor == 2 { return patch <= 1 }
            return minor == 3 && build == "24C5037i"
        default:
            return false
        }
    }
}

struct ContentView: View {
    @AppStorage("mercy.theme") private var themeKey = "red"
    @State private var licenseSession: MercyLicenseSession?
    @State private var selectedTab = 0
    @State private var selectedGame: MercyGameChoice?
    @State private var requiredUpdate: MercyRequiredUpdate?
    @StateObject private var bannerPlayer = MercyBannerPlayer()
    @State private var isVerifyingLicense = true
    @State private var startupVersionSupported = true

    var body: some View {
        Group {
            if !startupVersionSupported {
                UnsupportedStartupVersionView()
            } else if isVerifyingLicense {
                LicenseVerificationGateView()
            } else if licenseSession == nil {
                KeyActivationView { session in
                    licenseSession = session
                }
            } else if let update = requiredUpdate {
                MercyRequiredUpdateView(
                    update: update,
                    onOpen: { url in UIApplication.shared.open(url) },
                    onRetry: { Task { await recheckLicense() } }
                )
            } else if let game = selectedGame {
                MercyGameDashboardView(
                    game: game,
                    onBack: { selectedGame = nil },
                    onSignOut: { signOutAndReset() }
                )
            } else {
                MercyGameSelectionView { game in
                    selectedGame = game
                }
            }
        }
        .tint(MercyTheme.red)
        .id(themeKey)
        .environmentObject(bannerPlayer)
        .task {
            startupVersionSupported = SuperBuildStartupPolicy.isSupported(
                major: AppInfo.versionTuple.major,
                minor: AppInfo.versionTuple.minor,
                patch: AppInfo.versionTuple.patch,
                build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
            )
            if startupVersionSupported {
                await verifySavedLicenseOnLaunch()
            } else {
                bannerPlayer.stop()
            }
        }
    }

    private var mainTabs: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $selectedTab) {
                FunctionsView()
                    .tag(0)

                AccountView(
                    maskedKey: licenseSession?.maskedKey ?? "",
                    expiresAtString: licenseSession?.expiresAt ?? "",
                    onThemeChanged: restartAfterThemeChange,
                    onSignOut: {
                        if let session = licenseSession {
                            Task {
                                await MercyLicenseAPI.deactivate(
                                    session: session,
                                    fingerprint: MercyLicenseCrypto.deviceFingerprint()
                                )
                            }
                        }
                        MercyLicenseStore.clear()
                        licenseSession = nil
                    }
                )
                .tag(1)

                LogsBackgroundView()
                    .tag(2)
            }
            .toolbar(.hidden, for: .tabBar)
            .background(Color.clear)
            .scrollContentBackground(.hidden)

            HStack(spacing: 20) {
                MercyBottomBarButton(
                    title: "Functions",
                    systemImage: "square.grid.2x2.fill",
                    isSelected: selectedTab == 0
                ) {
                    selectedTab = 0
                }

                MercyBottomBarButton(
                    title: "Account",
                    systemImage: "person.crop.circle",
                    isSelected: selectedTab == 1
                ) {
                    selectedTab = 1
                }

                MercyBottomBarButton(
                    title: "Logs",
                    systemImage: "text.alignleft",
                    isSelected: selectedTab == 2
                ) {
                    selectedTab = 2
                }
            }
            .frame(height: 62)
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
            .background(Color.clear)
        }
        .background(Color.black.ignoresSafeArea())
    }

    private func restartAfterThemeChange() {
        bannerPlayer.stop()
        selectedTab = 0
        isVerifyingLicense = true
        Task { @MainActor in
            await verifySavedLicenseOnLaunch()
        }
    }

    private func signOutAndReset() {
        if let session = licenseSession {
            Task {
                await MercyLicenseAPI.deactivate(
                    session: session,
                    fingerprint: MercyLicenseCrypto.deviceFingerprint()
                )
            }
        }
        MercyLicenseStore.clear()
        selectedGame = nil
        licenseSession = nil
    }

    @MainActor
    private func recheckLicense() async {
        isVerifyingLicense = true
        await verifySavedLicenseOnLaunch()
    }

    /// Applies the update instructions returned by the signed license verify
    /// response: a required update blocks the app with the update screen, an
    /// optional update is downloaded in the background silently.
    @MainActor
    private func handleUpdateResponse(_ response: MercyLicenseResponse) async {
        if response.updateRequired {
            requiredUpdate = MercyRequiredUpdate(
                name: response.updateName.isEmpty ? "MRCY EXTERNAL UPDATE" : response.updateName,
                version: response.updateVersion,
                url: response.updateURL
            )
            bannerPlayer.stop()
            return
        }
        if let url = response.updateURL {
            _ = try? await MercyAPI.downloadUpdate(from: url)
        }
    }

    @MainActor
    private func verifySavedLicenseOnLaunch() async {
        requiredUpdate = nil
        guard let stored = MercyLicenseStore.load(),
              MercyLicenseValidator.isLocallyValid(stored) else {
            MercyLicenseStore.clear()
            bannerPlayer.stop()
            licenseSession = nil
            isVerifyingLicense = false
            return
        }

        // Master key sessions are signed locally and never call the license
        // server; re-issue them so the grace window timestamp stays fresh.
        if MercyMasterKey.matches(stored.key) {
            let refreshed = MercyMasterKey.makeSession()
            guard MercyLicenseStore.save(refreshed) else {
                MercyLicenseStore.clear()
                bannerPlayer.stop()
                licenseSession = nil
                isVerifyingLicense = false
                return
            }
            licenseSession = refreshed
            isVerifyingLicense = false
            return
        }

        licenseSession = stored
        let nonce = MercyLicenseCrypto.randomNonce()
        do {
            let response = try await MercyLicenseAPI.verify(
                session: stored,
                deviceID: MercyLicenseCrypto.deviceID(),
                fingerprint: MercyLicenseCrypto.deviceFingerprint(),
                nonce: nonce
            )
            guard MercyLicenseStore.save(response.session) else {
                throw MercyLicenseAPIError.invalidResponse
            }
            licenseSession = response.session
            isVerifyingLicense = false
            await handleUpdateResponse(response)
        } catch {
            // A short signed offline grace window survives temporary outages.
            // Revocation, expiry, signature and replay failures fail closed.
            if isTemporaryTransportFailure(error),
               MercyLicenseValidator.isLocallyValid(stored) {
                isVerifyingLicense = false
                return
            }
            MercyLicenseStore.clear()
            bannerPlayer.stop()
            licenseSession = nil
            isVerifyingLicense = false
        }
    }

    private func isTemporaryTransportFailure(_ error: Error) -> Bool {
        guard case MercyLicenseAPIError.server(let message) = error else { return false }
        return message == "Unable to reach the license server."
    }
}

private struct UnsupportedStartupVersionView: View {
    var body: some View {
        ZStack {
            MercyBackground().ignoresSafeArea()
            StarField().ignoresSafeArea()

            VStack(spacing: 18) {
                Image(systemName: "xmark.octagon.fill")
                    .font(.system(size: 56, weight: .semibold))
                    .foregroundStyle(MercyTheme.red)

                Text("Unsupported iOS version")
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)

                Text("Entry is not available for this iOS version.")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)

                Text("Please use another supported iOS version, or use the main MRCY External build.")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.78))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)

                Text("This is the Super Build for supported Super iOS versions.")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(MercyTheme.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)

                Text("Supported: iOS 17.x • 18.0–18.7.1 • 26.6–26.7.2 • 27.0–27.2 • 27.3 Beta 1")
                    .font(.caption.monospaced())
                    .foregroundStyle(.white.opacity(0.62))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
            }
            .padding(28)
        }
    }
}

private struct LicenseVerificationGateView: View {
    var body: some View {
        ZStack {
            MercyBackground().ignoresSafeArea()
            StarField().ignoresSafeArea()

            VStack(spacing: 18) {
                ProgressView()
                    .tint(MercyTheme.red)
                    .scaleEffect(1.2)

                Text("MRCY External")
                    .font(.system(size: 30, weight: .bold, design: .rounded))

                Text("Verifying license...")
                    .font(.headline)
                    .foregroundStyle(.white)

                Text("Checking your license and device binding before entry.")
                    .font(.subheadline)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
            }
            .padding(28)
        }
    }
}

private struct StartupUpdateGateView: View {
    let update: MercyAPI.StartupUpdate?
    let isChecking: Bool
    let onDownload: () -> Void
    let onRetry: () -> Void

    var body: some View {
        ZStack {
            MercyBackground().ignoresSafeArea()
            StarField().ignoresSafeArea()

            VStack(spacing: 22) {
                Spacer()

                Image(systemName: isChecking ? "arrow.triangle.2.circlepath" : "arrow.down.circle.fill")
                    .font(.system(size: 54, weight: .semibold))
                    .foregroundStyle(MercyTheme.red)

                Text("MRCY External")
                    .font(.largeTitle.weight(.bold))

                if isChecking {
                    Text("Checking online content...")
                        .font(.headline)
                        .foregroundStyle(.white)

                    ProgressView()
                        .tint(MercyTheme.red)
                } else {
                    Text("UPDATE REQUIRED")
                        .font(.title2.weight(.heavy))
                        .foregroundStyle(MercyTheme.red)

                    Text(update?.name.isEmpty == false ? update!.name : "A required online update is available.")
                        .font(.headline)
                        .multilineTextAlignment(.center)

                    if let version = update?.version, !version.isEmpty {
                        Text("Version \\(version)")
                            .font(.subheadline)
                            .foregroundStyle(.white)
                    }

                    Text("You must download and install this update before continuing to the app.")
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)

                    if update?.url != nil {
                        Button(action: onDownload) {
                            Text("DOWNLOAD")
                                .font(.headline.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 15)
                                .background(
                                    MercyTheme.red,
                                    in: RoundedRectangle(cornerRadius: 15, style: .continuous)
                                )
                        }
                    } else {
                        Text("Update download link is not available from the server.")
                            .font(.footnote)
                            .foregroundStyle(MercyTheme.red)
                            .multilineTextAlignment(.center)
                    }

                    Button("Check Again", action: onRetry)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(MercyTheme.red)
                }

                Spacer()
            }
            .padding(24)
        }
    }
}

// MARK: - Theme

struct MercyBackground: View {
    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black
            }
        }
        .allowsHitTesting(false)
    }
}

enum MercyTheme {
    enum Theme: String, CaseIterable, Identifiable {
        case red, blue, gold, orange, green

        var id: String { rawValue }

        var title: String {
            rawValue.capitalized
        }

        var bannerResourceName: String {
            "banner-\(rawValue)"
        }
    }

    static var selected: Theme {
        Theme(rawValue: UserDefaults.standard.string(forKey: "mercy.theme") ?? "red") ?? .red
    }

    static var red: Color {
        color(for: selected)
    }

    static let green = Color.green

    static func color(for theme: Theme) -> Color {
        switch theme {
        case .red:
            // Overall MRCY EXTERNAL theme: professional Pink & Blue.
            return Color(red: 1.0, green: 0.18, blue: 0.53)
        case .blue:
            return Color(red: 0.08, green: 0.35, blue: 0.95)
        case .gold:
            return Color(red: 0.95, green: 0.68, blue: 0.12)
        case .orange:
            return Color(red: 0.98, green: 0.34, blue: 0.04)
        case .green:
            return Color(red: 0.08, green: 0.70, blue: 0.28)
        }
    }

    static let backgroundTop = Color.black
    static let backgroundBottom = Color.black
}

/// App-wide appearance preference. Defaults to following the system, so the UI
/// switches to Dark Mode automatically whenever the device Dark Mode is enabled.
enum MercyAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    static let storageKey = "mercy.appearance"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var symbol: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max.fill"
        case .dark: return "moon.stars.fill"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    /// Resolved preference from UserDefaults.
    static var current: MercyAppearance {
        MercyAppearance(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "") ?? .system
    }

    /// Resolved color scheme override (nil = follow the device setting).
    static var currentColorScheme: ColorScheme? {
        current.colorScheme
    }
}

/// Compact appearance switcher (System / Light / Dark).
struct MercyAppearancePicker: View {
    @AppStorage(MercyAppearance.storageKey) private var appearanceRaw = MercyAppearance.system.rawValue
    @Environment(\.colorScheme) private var colorScheme

    private var selected: MercyAppearance {
        MercyAppearance(rawValue: appearanceRaw) ?? .system
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("APPEARANCE")
                    .font(.system(size: 12, weight: .heavy))
                    .tracking(1.2)
                    .foregroundStyle(mercyAccent)
                Spacer()
                Text(selected == .system
                    ? "System • \(colorScheme == .dark ? "Dark" : "Light")"
                    : selected.title)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white.opacity(0.55))
            }

            HStack(spacing: 8) {
                ForEach(MercyAppearance.allCases) { option in
                    let active = option == selected
                    Button {
                        appearanceRaw = option.rawValue
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: option.symbol)
                                .font(.system(size: 13, weight: .bold))
                            Text(option.title)
                                .font(.system(size: 12, weight: .heavy))
                        }
                        .foregroundStyle(active ? Color.white : Color.white.opacity(0.72))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(
                                    active
                                        ? AnyShapeStyle(
                                            LinearGradient(
                                                colors: [mercyPink.opacity(0.85), mercyBlue.opacity(0.85)],
                                                startPoint: .leading,
                                                endPoint: .trailing
                                            )
                                        )
                                        : AnyShapeStyle(Color.white.opacity(0.05))
                                )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(
                                    active ? Color.white.opacity(0.25) : mercyBlue.opacity(0.25),
                                    lineWidth: 1
                                )
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("\(option.title) appearance"))
                }
            }

            Text("Dark forces Dark Mode. System switches automatically when the device Dark Mode is enabled.")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white.opacity(0.45))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [mercyDarkTop, mercyDarkBottom],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [mercyPink.opacity(0.5), mercyBlue.opacity(0.4)],
                        startPoint: .leading,
                        endPoint: .trailing
                    ),
                    lineWidth: 1
                )
        )
    }
}

@MainActor
private final class MercyBannerPlayer: ObservableObject {
    let player = AVPlayer()
    private var currentTheme: MercyTheme.Theme?
    private var endObserver: NSObjectProtocol?

    init() {
        configureAudio()
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  notification.object as? AVPlayerItem === self.player.currentItem else { return }
            self.player.seek(to: .zero)
            self.player.play()
        }
    }

    deinit {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
    }

    func syncTheme() {
        let theme = MercyTheme.selected
        guard theme != currentTheme else {
            if player.timeControlStatus != .playing {
                player.play()
            }
            return
        }

        currentTheme = theme
        guard let url = Bundle.main.url(
            forResource: theme.bannerResourceName,
            withExtension: "mov"
        ) else {
            player.replaceCurrentItem(with: nil)
            return
        }

        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)
        player.actionAtItemEnd = .none
        player.play()
    }

    func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        currentTheme = nil
    }

    private func configureAudio() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            // Video remains usable even if the audio session cannot be configured.
        }
    }
}

private struct BannerVideoView: View {
    @EnvironmentObject private var bannerPlayer: MercyBannerPlayer

    var body: some View {
        PlayerLayerView(player: bannerPlayer.player)
            .clipped()
            .onAppear {
                bannerPlayer.syncTheme()
                bannerPlayer.player.play()
            }
    }
}

private struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerLayerContainer {
        let view = PlayerLayerContainer()
        view.player = player
        return view
    }

    func updateUIView(_ uiView: PlayerLayerContainer, context: Context) {
        uiView.player = player
    }
}

private final class PlayerLayerContainer: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }

    private var playerLayer: AVPlayerLayer {
        layer as! AVPlayerLayer
    }

    var player: AVPlayer? {
        get { playerLayer.player }
        set {
            playerLayer.player = newValue
            playerLayer.videoGravity = .resizeAspectFill
        }
    }
}

private struct StarField: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase = false

    var body: some View {
        GeometryReader { proxy in
            TimelineView(.animation(minimumInterval: reduceMotion ? 1 : 0.05)) { timeline in
                Canvas { context, size in
                    let seed = Int(timeline.date.timeIntervalSince1970 * 10) % 240
                    let count = 52
                    for index in 0..<count {
                        let xSeed = CGFloat((index * 47 + seed * 3) % 997) / 997
                        let baseY = CGFloat((index * 83) % 1200) / 1200
                        let speed = CGFloat((index % 5) + 1) / 5
                        let y = ((baseY + (reduceMotion ? 0 : phaseOffset(index: index, speed: speed)))
                            .truncatingRemainder(dividingBy: 1)) * size.height
                        let point = CGPoint(x: xSeed * size.width, y: y)
                        let radius: CGFloat = index % 7 == 0 ? 1.5 : 0.8
                        let rect = CGRect(x: point.x, y: point.y, width: radius, height: radius)
                        context.fill(
                            Path(ellipseIn: rect),
                            with: .color(Color.white.opacity(0.72))
                        )
                    }
                }
            }
        }
        .allowsHitTesting(false)
        .onAppear { phase = true }
        .accessibilityHidden(true)
    }

    private func phaseOffset(index: Int, speed: CGFloat) -> CGFloat {
        phase ? CGFloat(index % 13) * 0.003 * speed : 0
    }
}

private struct TransparentBanner<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(.clear)
            content()
        }
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(Color.white.opacity(0.18), lineWidth: 0.8)
        )
    }
}

// MARK: - Functions

private struct FunctionsView: View {
    var body: some View {
        NavigationStack {
            ZStack {
                MercyBackground().ignoresSafeArea()
                StarField().ignoresSafeArea()

                ScrollView(showsIndicators: false) {
                    VStack(spacing: 18) {
                        TransparentBanner {
                            BannerVideoView()
                                .frame(height: 190)
                                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                        }
                        .frame(height: 190)
                        .accessibilityLabel("Theme banner video")

                        Text("SELECT APP")
                            .font(.caption.weight(.bold))
                            .tracking(1.4)
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        OnlineAppSelectionCard(
                            title: "Free Fire",
                            subtitle: "Online injectors",
                            category: "free_fire_india",
                            iconName: "freefire.jpeg"
                        )

                        OnlineAppSelectionCard(
                            title: "Free Fire Max",
                            subtitle: "Online injectors",
                            category: "pubg_mobile",
                            iconName: "freefiremax.jpeg"
                        )
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .padding(.bottom, 92)
                }
            }
            .navigationTitle("Functions")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

private struct OnlineAppSelectionCard: View {
    let title: String
    let subtitle: String
    let category: String
    let iconName: String

    var body: some View {
        NavigationLink {
            OnlineAppDetailView(appName: title, category: category)
        } label: {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(.clear)
                    MercyAppIconResourceView(resourceName: iconName)
                        .frame(width: 44, height: 44)
                }
                .frame(width: 58, height: 58)

                VStack(alignment: .leading, spacing: 5) {
                    Text(title)
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.white)
                }

                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .stroke(Color.white.opacity(0.18), lineWidth: 0.8)
            )
        }
        .buttonStyle(.plain)
    }
}

private struct OnlineAppDetailView: View {
    let appName: String
    let category: String

    @State private var packages: [MercyOnlinePackage] = []
    @State private var isLoading = true
    @State private var errorMessage: String?

    var body: some View {
        ZStack {
            MercyBackground().ignoresSafeArea()
            StarField().ignoresSafeArea()

            ScrollView(showsIndicators: false) {
                VStack(spacing: 14) {
                    TransparentBanner {
                        BannerVideoView()
                             .frame(height: 190)
                            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    }
                    .frame(height: 190)

                    Text(appName)
                        .font(.title2.weight(.bold))
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Text("ONLINE INJECTORS")
                        .font(.caption.weight(.bold))
                        .tracking(1.2)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if isLoading {
                        ProgressView()
                            .tint(MercyTheme.red)
                            .padding(.vertical, 30)
                    } else if packages.isEmpty {
                        TransparentBanner {
                            VStack(spacing: 7) {
                                Text("No injectors available")
                                    .font(.headline)
                                Text(errorMessage ?? "No available injectors were returned by the server.")
                                    .font(.subheadline)
                                    .foregroundStyle(.white)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(18)
                        }
                    } else {
                        ForEach(packages) { package in
                            NavigationLink {
                                OnlinePatchDetailView(package: package)
                            } label: {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(package.name)
                                            .font(.headline.weight(.semibold))
                                            .foregroundStyle(.white)
                                        if !package.description.isEmpty {
                                            Text(package.description)
                                                .font(.subheadline)
                                                .foregroundStyle(.white)
                                                .lineLimit(2)
                                        }
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(.white)
                                }
                                .padding(16)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                                        .stroke(Color.white.opacity(0.18), lineWidth: 0.8)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(16)
            }
        }
        .navigationTitle(appName)
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadPatches() }
    }

    private func loadPatches() async {
        isLoading = true
        errorMessage = nil
        do {
            packages = try await MercyAPI.fetchPatchPackages(category: category, appName: appName)
        } catch {
            packages = []
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }
}

private struct OnlinePatchDetailView: View {
    let package: MercyOnlinePackage

    @Environment(\.appLanguage) private var language
    @EnvironmentObject private var patchStore: PatchProjectStore
    @State private var project: PatchProject?
    @State private var isDownloading = false
    @State private var isOn = false
    @State private var isBusy = false
    @State private var errorMessage: String?
    @State private var statusMessage: String?
    @State private var operationStartedAt: Date?
    @State private var operationKind: OperationKind?
    @State private var showRestoreAnyway = false
    @State private var changedPaths: [String] = []
    @State private var anotherAppliedProjectName: String?

    private enum OperationKind {
        case inject
        case restore
    }

    var body: some View {
        ZStack {
            MercyBackground().ignoresSafeArea()
            StarField().ignoresSafeArea()

            ScrollView(showsIndicators: false) {
                VStack(spacing: 16) {
                    TransparentBanner {
                        BannerVideoView()
                             .frame(height: 190)
                            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    }
                    .frame(height: 190)

                    VStack(spacing: 10) {
                        Text(package.name)
                            .font(.title2.weight(.bold))
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .frame(maxWidth: .infinity)

                    if let project {
                        Button {
                            if isOn {
                                restore()
                            } else {
                                apply()
                            }
                        } label: {
                            Text(isOn ? "RESTORE" : "INJECT")
                                .font(.system(size: 22, weight: .heavy, design: .rounded))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 17)
                                .background(
                                    isOn ? Color.red : Color.green,
                                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                                )
                        }
                        .disabled(isBusy)

                        if project.rules.isEmpty {
                            Text("Injector is ready.")
                                .font(.footnote)
                                .foregroundStyle(.white)
                        }
                    } else {
                        TransparentBanner {
                            VStack(spacing: 12) {
                                Image(systemName: anotherAppliedProjectName == nil ? "arrow.down.circle" : "arrow.uturn.left.circle")
                                    .font(.system(size: 30, weight: .semibold))
                                    .foregroundStyle(MercyTheme.red)

                                if let anotherAppliedProjectName {
                                    Text("Restore current patch first")
                                        .font(.headline)

                                    Text("\(anotherAppliedProjectName) is currently marked as applied. Restore it before injecting a different patch.")
                                        .font(.subheadline)
                                        .foregroundStyle(.white)
                                        .multilineTextAlignment(.center)

                                    Text("The existing applied state is not removed automatically.")
                                        .font(.caption)
                                        .foregroundStyle(.white.opacity(0.7))
                                        .multilineTextAlignment(.center)
                                } else {
                                    Text("Ready to inject")
                                        .font(.headline)

                                    Text("Fetch the latest online package and import it for this patch.")
                                        .font(.subheadline)
                                        .foregroundStyle(.white)
                                        .multilineTextAlignment(.center)

                                    Button {
                                        downloadAndInstall()
                                    } label: {
                                        Group {
                                            if isDownloading {
                                                ProgressView().tint(.white)
                                            } else {
                                                Text("INJECT")
                                            }
                                        }
                                        .font(.headline.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 14)
                                        .background(
                                            MercyTheme.red,
                                            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        )
                                    }
                                    .disabled(isDownloading)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(18)
                        }
                    }

                    if isBusy {
                        TransparentBanner {
                            VStack(spacing: 10) {
                                Text(operationKind == .restore ? "RESTORING" : "INJECTING")
                                    .font(.caption.weight(.bold))
                                    .tracking(1.1)

                                ProgressView()
                                    .tint(MercyTheme.red)
                                    .frame(maxWidth: .infinity)

                                TimelineView(.periodic(from: .now, by: 0.1)) { context in
                                    let elapsed = max(0, context.date.timeIntervalSince(operationStartedAt ?? context.date))
                                    Text(String(format: "%.1f seconds", elapsed))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.white)
                                }
                            }
                            .padding(14)
                        }
                    }

                    if let statusMessage {
                        Text(statusMessage)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.green)
                            .multilineTextAlignment(.center)
                    }

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(MercyTheme.red)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(16)
            }
        }
        .navigationTitle(package.appName)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            reloadInstalledProject()
        }
        .onAppear {
            isOn = project.map {
                DevicePatchService.latestReceipt(projectID: $0.id) != nil
            } ?? false
        }
        .alert("Restore Anyway", isPresented: $showRestoreAnyway) {
            Button("Restore Anyway", role: .destructive) {
                restore(allowChangedTargets: true)
            }
            Button("Cancel", role: .cancel) {
                isOn = true
            }
        }
    }

    private func reloadInstalledProject() {
        patchStore.reload()

        project = patchStore.items.first(where: {
            $0.origin?.packageIdentifier == package.id
        })?.project

        if let project {
            isOn = DevicePatchService.latestReceipt(projectID: project.id) != nil
        } else {
            isOn = false
        }

        anotherAppliedProjectName = patchStore.items
            .filter { $0.origin?.packageIdentifier != package.id }
            .compactMap { item -> String? in
                guard let itemProject = item.project,
                      DevicePatchService.latestReceipt(projectID: itemProject.id) != nil else {
                    return nil
                }
                return itemProject.name
            }
            .first
    }

    private func downloadAndInstall() {
        guard !isDownloading else { return }

        reloadInstalledProject()
        guard anotherAppliedProjectName == nil else {
            errorMessage = "Restore the currently applied patch before injecting another patch."
            return
        }

        isDownloading = true
        errorMessage = nil
        statusMessage = nil
        Task {
            do {
                await MainActor.run { statusMessage = "Downloading package…" }
                let downloadedPatch = try await MercyAPI.downloadPackage(
                    id: package.id,
                    category: package.category,
                    directURL: package.downloadURL
                )
                let data = downloadedPatch.data

                await MainActor.run { statusMessage = "Preparing file…" }

                // Identify the official game this package belongs to. Free Fire
                // Global is com.dts.freefireth, Free Fire MAX is com.dts.freefiremax.
                let expectedBundle = MercyGameCatalog.canonicalBundleID(
                    (package.bundleID?.isEmpty == false)
                        ? package.bundleID!
                        : MercyGameCatalog.bundleID(forCategory: package.category)
                )

                // Validate the downloaded file before touching the stored library.
                let decoded: DecodedPatchPackage
                do {
                    decoded = try PatchPackageCodec.decode(data, password: nil)
                } catch {
                    throw MercyAPIError.server("The downloaded file is not a valid MRCY patch package.")
                }
                let projectBundles = decoded.project.allBundleIdentifiers.map { MercyGameCatalog.canonicalBundleID($0) }
                let targetBundle: String
                if !expectedBundle.isEmpty {
                    guard projectBundles.contains(expectedBundle) else {
                        let actual = projectBundles.joined(separator: ", ")
                        throw MercyAPIError.server(
                            "This file targets \(MercyGameCatalog.title(forBundleID: actual)) (\(actual)), not \(MercyGameCatalog.title(forBundleID: expectedBundle)) (\(expectedBundle))."
                        )
                    }
                    targetBundle = expectedBundle
                } else {
                    targetBundle = projectBundles.first ?? ""
                }
                guard !targetBundle.isEmpty else {
                    throw MercyAPIError.server("This file does not name a target game.")
                }
                guard ContainerStore.isOfficialAppInstalled(bundleID: targetBundle) else {
                    throw MercyAPIError.server(
                        "\(MercyGameCatalog.title(forBundleID: targetBundle)) (\(targetBundle)) is not installed on this device. Install the official app first."
                    )
                }

                // A new online import replaces the stored library after all active patches
                // have already been restored by the guard above.
                guard patchStore.deleteAllStoredPackages() else {
                    throw MercyAPIError.server("Restore the currently applied patch before importing a new patch.")
                }

                let origin = PatchPackageOrigin(
                    repositoryName: "MRCY External",
                    repositoryURL: MercyAPI.baseURL.appendingPathComponent("v1/content/latest"),
                    packageIdentifier: package.id
                )

                await MainActor.run { statusMessage = "Importing into MRCY library…" }
                guard patchStore.importPackage(
                    data: data,
                    password: nil,
                    origin: origin
                ) else {
                    throw MercyAPIError.server("Patch import is currently busy.")
                }

                // Large packages can take a while to decode, verify and
                // materialize; wait for the import to actually finish instead
                // of giving up after a fixed short timeout.
                for _ in 0..<1200 {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    if !patchStore.isBusy { break }
                }

                await MainActor.run {
                    patchStore.reload()
                    let imported = patchStore.items.first(where: {
                        $0.origin?.packageIdentifier == package.id
                    })
                    project = imported?.project
                    isDownloading = false
                    if let imported, imported.project != nil,
                       FileManager.default.fileExists(atPath: imported.packageURL.path),
                       imported.project?.allBundleIdentifiers.contains(where: {
                           MercyGameCatalog.canonicalBundleID($0) == targetBundle
                       }) == true {
                        errorMessage = nil
                        statusMessage = "File prepared for \(MercyGameCatalog.title(forBundleID: targetBundle)) (\(targetBundle))."
                    } else {
                        project = nil
                        statusMessage = nil
                        if patchStore.isBusy {
                            errorMessage = "The package is still being installed. Please wait and try again."
                        } else if let alert = patchStore.alert {
                            errorMessage = alert.message(language: language)
                        } else {
                            errorMessage = "The package was downloaded, but it could not be imported."
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    isDownloading = false
                    statusMessage = nil
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func apply() {
        guard !isBusy, let project else {
            isOn = false
            return
        }

        isBusy = true
        errorMessage = nil
        statusMessage = nil
        operationStartedAt = Date()
        operationKind = .inject

        Task {
            do {
                _ = try await Task.detached(priority: .userInitiated) {
                    try DevicePatchService.apply(project: project)
                }.value

                await MainActor.run {
                    isBusy = false
                    operationStartedAt = nil
                    operationKind = nil
                    isOn = true
                    statusMessage = "Patch applied successfully."
                }
                log("patch: applied \(project.name)")
            } catch {
                await MainActor.run {
                    isBusy = false
                    operationStartedAt = nil
                    operationKind = nil
                    isOn = false
                    errorMessage = error.localizedDescription
                }
                log("patch: apply failed \(project.name): \(error)")
            }
        }
    }

    private func restore(allowChangedTargets: Bool = false) {
        guard !isBusy, let project,
              let receipt = DevicePatchService.latestReceipt(projectID: project.id) else {
            return
        }

        isBusy = true
        errorMessage = nil
        statusMessage = nil
        operationStartedAt = Date()
        operationKind = .restore

        Task {
            do {
                // One pass only: PatchTransaction.restore performs the changed-file
                // inspection itself (throwing restoreTargetsChanged when needed),
                // so the container is resolved and the journal read just once.
                try await Task.detached(priority: .userInitiated) {
                    try DevicePatchService.restore(
                        receipt: receipt,
                        allowChangedTargets: allowChangedTargets
                    )
                }.value

                await MainActor.run {
                    isBusy = false
                    operationStartedAt = nil
                    operationKind = nil
                    isOn = false
                    statusMessage = "Patch restored successfully."
                }
                log("patch: restored \(project.name)")
            } catch let error as PatchPackageError {
                if case .restoreTargetsChanged(let paths) = error, !allowChangedTargets {
                    await MainActor.run {
                        changedPaths = paths
                        isBusy = false
                        operationStartedAt = nil
                        operationKind = nil
                        showRestoreAnyway = true
                    }
                    return
                }
                await MainActor.run {
                    isBusy = false
                    operationStartedAt = nil
                    operationKind = nil
                    isOn = true
                    errorMessage = error.localizedDescription
                }
                log("patch: restore failed \(project.name): \(error)")
            } catch {
                await MainActor.run {
                    isBusy = false
                    operationStartedAt = nil
                    operationKind = nil
                    isOn = true
                    errorMessage = error.localizedDescription
                }
                log("patch: restore failed \(project.name): \(error)")
            }
        }
    }
}

private struct AppIconView: View {
    let bundleID: String

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.primary.opacity(0.07))
            Image(systemName: "app.fill")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(MercyTheme.red)
        }
        .frame(width: 58, height: 58)
    }
}

// MARK: - Account

private struct AccountView: View {
    let maskedKey: String
    let expiresAtString: String
    let onThemeChanged: () -> Void
    let onSignOut: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        NavigationStack {
            ZStack {
                MercyBackground().ignoresSafeArea()
                StarField().ignoresSafeArea()
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 18) {
                        statusBanner
                        aboutAppBanner
                        brandBanner
                        licenseBanner
                        themeBanner
                        Button(action: onSignOut) {
                            Text("Sign Out")
                                .font(.headline.weight(.semibold))
                                .foregroundStyle(MercyTheme.red)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 15)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 16)
                    .padding(.bottom, 92)
                }
            }
            .navigationTitle("Account")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var statusBanner: some View {
        TransparentBanner {
            VStack(alignment: .leading, spacing: 13) {
                statusRow(title: "iOS Protected", value: "Verified", good: true)
                statusRow(title: "Key", value: maskedKey.isEmpty ? "—" : maskedKey, good: true)
                statusRow(title: "Supported", value: "Yes", good: true)
                statusRow(title: "Latest iOS", value: AppInfo.osVersion, good: true)
            }
            .padding(18)
        }
    }

    private func statusRow(title: String, value: String, good: Bool) -> some View {
        HStack {
            Text(title)
                .foregroundStyle(.white)
            Spacer()
            Text(value)
                .fontWeight(.semibold)
                .foregroundStyle(title == "Supported" && value == "Yes" ? MercyTheme.green : (good ? .primary : MercyTheme.red))
        }
    }

    private var aboutAppBanner: some View {
        TransparentBanner {
            VStack(alignment: .leading, spacing: 12) {
                Text("ABOUT APP")
                    .font(.caption.weight(.bold))
                    .tracking(1.2)
                    .foregroundStyle(.white)

                HStack {
                    Text("App Name")
                        .foregroundStyle(.white)
                    Spacer()
                    Text("MRCY External")
                        .fontWeight(.semibold)
                        .foregroundStyle(.white)
                }

                HStack {
                    Text("Version")
                        .foregroundStyle(.white)
                    Spacer()
                    Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
                        .fontWeight(.semibold)
                        .foregroundStyle(.white)
                }
            }
            .padding(18)
        }
    }

    private var brandBanner: some View {
        TransparentBanner {
            HStack(spacing: 10) {
                Text("MRCY External")
                    .font(.title3.weight(.bold))
                Text("SUPER BUILD")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(MercyTheme.green)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(MercyTheme.green.opacity(0.10), in: Capsule())
                    .overlay(Capsule().stroke(MercyTheme.green.opacity(0.65), lineWidth: 0.8))
                Spacer()
            }
            .padding(18)
        }
    }

    private var licenseBanner: some View {
        TransparentBanner {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let remaining = max(0, Int((expiryDate ?? context.date).timeIntervalSince(context.date)))
                VStack(spacing: 9) {
                    Text("LICENSE")
                        .font(.caption.weight(.bold))
                        .tracking(1.2)
                        .foregroundStyle(.white)

                    Text(formattedRemaining(remaining))
                        .font(.system(size: 28, weight: .bold, design: .rounded))
                        .monospacedDigit()

                    Text(remaining > 0 ? "ACTIVE" : "EXPIRED")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(remaining > 0 ? .green : MercyTheme.red)

                    Text("Expires \(formattedExpiry)")
                        .font(.subheadline.weight(.semibold))

                    Text("MRCY External")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                }
                .frame(maxWidth: .infinity)
                .padding(20)
            }
        }
    }

    private var themeBanner: some View {
        TransparentBanner {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("THEME COLOR")
                        .font(.caption.weight(.bold))
                        .tracking(1.2)
                        .foregroundStyle(.white)
                    Spacer()
                    Text(MercyTheme.selected.title)
                        .font(.subheadline.weight(.semibold))
                }

                HStack(spacing: 12) {
                    ForEach(MercyTheme.Theme.allCases) { theme in
                        Button {
                            UserDefaults.standard.set(theme.rawValue, forKey: "mercy.theme")
                            onThemeChanged()
                        } label: {
                            VStack(spacing: 6) {
                                Circle()
                                    .fill(MercyTheme.color(for: theme))
                                    .frame(width: 38, height: 38)
                                    .overlay(
                                        Circle()
                                            .stroke(
                                                Color.black,
                                                lineWidth: MercyTheme.selected == theme ? 2.2 : 0.8
                                            )
                                    )
                                Text(theme.title)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.white)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(18)
        }
    }

    private var expiryDate: Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: expiresAtString) {
            return date
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: expiresAtString)
    }

    private var formattedExpiry: String {
        guard let date = expiryDate else {
            return "Unavailable"
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "dd MMM yyyy, hh:mm a"
        return formatter.string(from: date)
    }

    private func formattedRemaining(_ remaining: Int) -> String {
        guard remaining > 0 else { return "EXPIRED" }
        let days = remaining / 86400
        let hours = (remaining % 86400) / 3600
        let minutes = (remaining % 3600) / 60
        let seconds = remaining % 60
        return String(format: "%dd %02dh %02dm %02ds", days, hours, minutes, seconds)
    }
}

// MARK: - Logs

private struct LogsBackgroundView: View {
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            StarField().ignoresSafeArea()

            LogView()
                .background(Color.clear)
                .scrollContentBackground(.hidden)
                .foregroundStyle(.white)
        }
        .background(Color.black)
        .toolbarBackground(.hidden, for: .navigationBar)
    }
}

// MARK: - Startup Update

private struct StartupUpdateView: View {
    @Binding var isChecking: Bool
    let update: MercyAPI.StartupUpdate?
    let onContinue: () -> Void
    @State private var didOpenUpdate = false

    var body: some View {
        ZStack {
            MercyBackground().ignoresSafeArea()
            StarField().ignoresSafeArea()

            ScrollView(showsIndicators: false) {
                VStack(spacing: 20) {
                    Spacer(minLength: 70)

                    Text("MRCY External")
                        .font(.system(size: 34, weight: .bold, design: .rounded))

                    Text("UPDATE")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(MercyTheme.green)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(MercyTheme.green.opacity(0.10), in: Capsule())
                        .overlay(Capsule().stroke(MercyTheme.green.opacity(0.65), lineWidth: 0.8))

                    TransparentBanner {
                        VStack(spacing: 14) {
                            if isChecking {
                                ProgressView()
                                    .tint(MercyTheme.red)
                                Text("Checking for the latest update...")
                                    .font(.headline)
                                Text("Please wait.")
                                    .font(.subheadline)
                                    .foregroundStyle(.white)
                            } else if let update {
                                Text("UPDATE REQUIRED")
                                    .font(.caption.weight(.bold))
                                    .tracking(1.3)
                                    .foregroundStyle(MercyTheme.red)

                                Text(update.name.isEmpty ? "MRCY External Update" : update.name)
                                    .font(.title2.weight(.bold))
                                    .multilineTextAlignment(.center)

                                if !update.version.isEmpty {
                                    Text("Version \(update.version)")
                                        .font(.subheadline)
                                        .foregroundStyle(.white)
                                }

                                Text("Download and install the latest update before entering your license key.")
                                    .font(.subheadline)
                                    .foregroundStyle(.white)
                                    .multilineTextAlignment(.center)

                                if let url = update.url {
                                    Button {
                                        didOpenUpdate = true
                                        UIApplication.shared.open(url)
                                    } label: {
                                        Text(didOpenUpdate ? "Update Opened" : "Download & Install")
                                            .font(.headline.weight(.semibold))
                                            .foregroundStyle(.white)
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 14)
                                            .background(
                                                MercyTheme.red,
                                                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            )
                                    }
                                } else {
                                    Text("The server did not provide an update download link.")
                                        .font(.footnote)
                                        .foregroundStyle(MercyTheme.red)
                                        .multilineTextAlignment(.center)
                                }

                                if didOpenUpdate || update.url == nil {
                                    Button("Continue to License") {
                                        onContinue()
                                    }
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                }
                            } else {
                                Text("No Update Required")
                                    .font(.title2.weight(.bold))
                                Button("Continue to License") {
                                    onContinue()
                                }
                                .font(.headline.weight(.semibold))
                            }
                        }
                        .padding(20)
                    }

                    Spacer(minLength: 40)
                }
                .padding(.horizontal, 16)
            }
        }
    }
}

// MARK: - Activation

private struct KeyActivationView: View {
    let onActivated: (MercyLicenseSession) -> Void
    @State private var key = ""
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var pendingUpdateURL: URL?
    @State private var isOpeningUpdate = false

    var body: some View {
        ZStack {
            MercyBackground().ignoresSafeArea()
            StarField().ignoresSafeArea()
            ScrollView(showsIndicators: false) {
                VStack(spacing: 20) {
                    Spacer(minLength: 48)
                    ZStack {
                        Circle()
                            .fill(
                                LinearGradient(
                                    colors: [
                                        mercyPink,
                                        Color(red: 0.45, green: 0.30, blue: 0.95),
                                        mercyBlue
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                        Circle().stroke(Color.white.opacity(0.35), lineWidth: 1.2)
                        Text("M")
                            .font(.system(size: 30, weight: .black, design: .rounded))
                            .foregroundStyle(.white)
                    }
                    .frame(width: 76, height: 76)
                    .shadow(color: mercyPink.opacity(0.55), radius: 16, x: 0, y: 6)

                    VStack(spacing: 6) {
                        Text("MRCY EXTERNAL")
                            .font(.system(size: 32, weight: .black, design: .rounded))
                            .tracking(1.6)
                            .foregroundStyle(.white)
                        Text("PREMIUM EXTERNAL • LICENSE SYSTEM")
                            .font(.system(size: 10.5, weight: .heavy))
                            .tracking(1.6)
                            .foregroundStyle(mercyPink)
                        HStack(spacing: 5) {
                            Image(systemName: "crown.fill")
                                .font(.system(size: 9, weight: .bold))
                            Text("WHITE VIP EDITION")
                                .font(.system(size: 9.5, weight: .black))
                                .tracking(1.2)
                        }
                        .foregroundStyle(Color(red: 0.72, green: 0.08, blue: 0.36))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Color.white, in: Capsule())
                        .shadow(color: Color.white.opacity(0.45), radius: 8, x: 0, y: 3)
                    }

                    VStack(spacing: 14) {
                        HStack(spacing: 8) {
                            Image(systemName: "key.fill")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(mercyPink)
                            Text("LICENSE KEY")
                                .font(.system(size: 12, weight: .heavy))
                                .tracking(1.4)
                                .foregroundStyle(.white)
                            Spacer()
                            Text("REQUIRED")
                                .font(.system(size: 9, weight: .heavy))
                                .tracking(1.1)
                                .foregroundStyle(mercyBlueSoft)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(mercyBlue.opacity(0.16), in: Capsule())
                        }

                        Text("Enter your license key to unlock MRCY External.")
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.62))
                            .frame(maxWidth: .infinity, alignment: .leading)

                        HStack(spacing: 10) {
                            Image(systemName: "number")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(mercyBlueSoft.opacity(0.85))
                            TextField("XXXX-XXXX-XXXX-XXXX", text: $key)
                                .textInputAutocapitalization(.characters)
                                .autocorrectionDisabled()
                                .font(.system(size: 15, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 13)
                        .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .stroke(mercyBlue.opacity(0.35), lineWidth: 1)
                        )

                        Button {
                            activate()
                        } label: {
                            Group {
                                if isLoading {
                                    ProgressView().tint(.white)
                                } else {
                                    HStack(spacing: 8) {
                                        Image(systemName: "lock.open.fill")
                                            .font(.system(size: 13, weight: .bold))
                                        Text("ACTIVATE LICENSE")
                                            .font(.system(size: 14, weight: .heavy))
                                            .tracking(1.2)
                                    }
                                }
                            }
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 15)
                            .background(
                                LinearGradient(
                                    colors: [mercyPink, mercyBlue],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                ),
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                            )
                            .shadow(color: mercyPink.opacity(0.35), radius: 10, x: 0, y: 5)
                        }
                        .disabled(isLoading || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .opacity(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.6 : 1)
                    }
                    .padding(18)
                    .background(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color(red: 0.15, green: 0.08, blue: 0.30),
                                        Color(red: 0.06, green: 0.05, blue: 0.16)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .stroke(
                                LinearGradient(
                                    colors: [mercyPink.opacity(0.65), mercyBlue.opacity(0.55)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                ),
                                lineWidth: 1.2
                            )
                    )

                    Link(destination: MercyAppInfo.whatsappChannelURL) {
                        HStack(spacing: 7) {
                            Image(systemName: "phone.bubble.left.fill")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(Color(red: 0.20, green: 0.88, blue: 0.46))
                            Text("Need a key? Contact us on WhatsApp")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.white.opacity(0.82))
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 10, weight: .heavy))
                                .foregroundStyle(mercyPink)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.white.opacity(0.045), in: Capsule())
                        .overlay(Capsule().stroke(mercyBlue.opacity(0.28), lineWidth: 0.9))
                    }
                    .buttonStyle(.plain)

                    Text("Official MRCY External • Developed by Mercy")
                        .multilineTextAlignment(.center)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.45))

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(MercyTheme.red)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)

                        if errorMessage == "UPDATE REQUIRED" {
                            if let updateURL = pendingUpdateURL {
                                Button {
                                    openUpdate(url: updateURL)
                                } label: {
                                    Text(isOpeningUpdate ? "Opening Update..." : "Download & Install Update")
                                        .font(.headline.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 14)
                                        .background(
                                            MercyTheme.red,
                                            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        )
                                }
                                .disabled(isOpeningUpdate)
                                .padding(.horizontal)
                            } else {
                                Text("The server did not provide an update download link.")
                                    .font(.footnote)
                                    .foregroundStyle(.white)
                                    .multilineTextAlignment(.center)
                            }
                        }
                    }
                    Spacer(minLength: 40)
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private func activate() {
        guard MercyIntegrityGuard.isLicenseEnvironmentTrusted else {
            errorMessage = "License verification environment is not trusted."
            return
        }
        isLoading = true
        errorMessage = nil

        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if MercyMasterKey.matches(trimmedKey) {
            let session = MercyMasterKey.makeSession()
            if MercyLicenseStore.save(session) {
                isLoading = false
                errorMessage = nil
                onActivated(session)
            } else {
                isLoading = false
                errorMessage = "Unable to store the license on this device."
            }
            return
        }

        Task {
            do {
                let response = try await MercyLicenseAPI.activate(
                    key: trimmedKey,
                    deviceID: MercyLicenseCrypto.deviceID(),
                    fingerprint: MercyLicenseCrypto.deviceFingerprint(),
                    nonce: MercyLicenseCrypto.randomNonce()
                )
                guard MercyLicenseStore.save(response.session) else {
                    throw MercyLicenseAPIError.invalidResponse
                }

                await MainActor.run {
                    errorMessage = nil
                }

                // Only check online update metadata AFTER license verification.
                // Required updates block access; optional updates are downloaded
                // automatically before entering the main app.
                if response.updateRequired {
                    await MainActor.run {
                        pendingUpdateURL = response.updateURL
                        isLoading = false
                        errorMessage = "UPDATE REQUIRED"
                    }
                    return
                }

                if let updateURL = response.updateURL {
                    await MainActor.run {
                        errorMessage = "License verified. Downloading update..."
                    }
                    _ = try await MercyAPI.downloadUpdate(from: updateURL)
                }

                await MainActor.run {
                    isLoading = false
                    errorMessage = nil
                    onActivated(response.session)
                }
            } catch {
                await MainActor.run {
                    isLoading = false
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func openUpdate(url: URL) {
        isOpeningUpdate = true
        UIApplication.shared.open(url) { _ in
            Task { @MainActor in
                isOpeningUpdate = false
            }
        }
    }

}

// MARK: - API

private enum MercyAPI {
    static let baseURL = URL(string: "https://shafaydashexternal.lovable.app")!
    static let productHeaderValue = "MRCY EXTERNAL"

    struct StartupUpdate {
        let required: Bool
        let name: String
        let version: String
        let url: URL?
    }

    static func startupUpdate() async throws -> StartupUpdate {
        let data = try await latestContent()
        guard let root = try? JSONSerialization.jsonObject(with: data) else {
            throw MercyAPIError.invalidResponse
        }

        var found: StartupUpdate?
        findStartupUpdate(root, result: &found)
        return found ?? StartupUpdate(required: false, name: "", version: "", url: nil)
    }

    private static func findStartupUpdate(_ value: Any, result: inout StartupUpdate?) {
        guard result == nil else { return }

        if let object = value as? [String: Any] {
            let required = firstBool(object, keys: ["required_update", "update_required", "updateRequired"])
            let updateObject = (object["update"] as? [String: Any]) ?? (object["app_update"] as? [String: Any])
            let nestedRequired = firstBool(updateObject, keys: ["required", "required_update", "update_required", "updateRequired"])
            let isRequired = required ?? nestedRequired

            if isRequired == true {
                let source = updateObject ?? object
                let name = firstString(source, keys: ["name", "title", "update_name", "updateName", "update_title", "updateTitle"]) ?? "MRCY External Update"
                let version = firstString(source, keys: ["version", "update_version", "updateVersion"]) ?? ""
                let urlString = firstString(source, keys: ["url", "download_url", "downloadUrl", "install_url", "installUrl", "update_url", "updateUrl"])
                result = StartupUpdate(required: true, name: name, version: version, url: urlString.flatMap(URL.init(string:)))
                return
            }

            for child in object.values {
                findStartupUpdate(child, result: &result)
                if result != nil { return }
            }
        } else if let array = value as? [Any] {
            for child in array {
                findStartupUpdate(child, result: &result)
                if result != nil { return }
            }
        }
    }

    static func latestContent() async throws -> Data {
        var request = makeRequest(path: "v1/content/latest")
        request.httpMethod = "GET"
        return try await sendData(request)
    }

    static func fetchPatchPackages(category: String, appName: String) async throws -> [MercyOnlinePackage] {
        let options = try await fetchPatchManifest(category: category)

        return options.compactMap { option in
            guard option.available else { return nil }

            return MercyOnlinePackage(
                id: option.id,
                appName: appName,
                name: option.name,
                description: option.description,
                version: option.version,
                bundleID: option.bundleID,
                category: category,
                section: option.section,
                tag: option.tag,
                downloadURL: option.downloadURL
            )
        }
    }

    private struct ParsedPatchOption {
        let id: String
        let category: String
        let name: String
        let description: String
        let version: String
        let bundleID: String?
        let available: Bool
        let hasFile: Bool
        let downloadURL: URL?
        let section: String
        let tag: String
        let raw: [String: Any]
    }

    private static func patchOptionsURL(base: URL, category: String) -> URL? {
        guard var components = URLComponents(
            url: base.appendingPathComponent("api/public/v1/patch/options"),
            resolvingAgainstBaseURL: false
        ) else { return nil }
        components.queryItems = [URLQueryItem(name: "category", value: category)]
        return components.url
    }

    private static func fetchPatchManifest(category: String) async throws -> [ParsedPatchOption] {
        // Feature lists for Free Fire Normal / Free Fire MAX are managed in
        // the MRCY IPA MANAGEMENT dashboard; resolve its live URL and read the
        // per-game patch options from there.
        guard let base = await MercyLicenseConfiguration.resolveServerBaseURL(),
              let url = Self.patchOptionsURL(base: base, category: category) else {
            throw MercyAPIError.invalidResponse
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData

        var patchResponse: (data: Data, response: URLResponse)
        do {
            patchResponse = try await URLSession.shared.data(for: request)
        } catch {
            // Retry once with an uncached lookup if the tunnel URL just changed.
            guard let freshBase = await MercyLicenseConfiguration.resolveServerBaseURL(fresh: true),
                  freshBase != base,
                  let freshURL = Self.patchOptionsURL(base: freshBase, category: category) else {
                throw error
            }
            var retry = request
            retry.url = freshURL
            patchResponse = try await URLSession.shared.data(for: retry)
        }
        // A dead tunnel answers 404/502/503/504 (or any non-2xx): re-resolve
        // the lookup (the launcher may have reconnected on a new URL) and
        // retry once so new dashboard patches still sync automatically.
        if let http = patchResponse.response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode),
           let freshBase = await MercyLicenseConfiguration.resolveServerBaseURL(fresh: true),
           freshBase != base,
           let freshURL = Self.patchOptionsURL(base: freshBase, category: category) {
            var retry = request
            retry.url = freshURL
            if let again = try? await URLSession.shared.data(for: retry) {
                patchResponse = again
            }
        }
        let data = patchResponse.data
        let response = patchResponse.response
        guard let http = response as? HTTPURLResponse else {
            throw MercyAPIError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw MercyAPIError.server("Patch options request failed (HTTP \(http.statusCode)).")
        }
        guard !data.isEmpty else {
            throw MercyAPIError.server("The patch server returned an empty response.")
        }

        let json = try JSONSerialization.jsonObject(with: data)
        var dictionaries: [[String: Any]] = []

        func walk(_ value: Any) {
            if let object = value as? [String: Any] {
                dictionaries.append(object)
                object.values.forEach(walk)
            } else if let array = value as? [Any] {
                array.forEach(walk)
            }
        }

        walk(json)

        var result: [ParsedPatchOption] = []
        var seen = Set<String>()

        for object in dictionaries {
            guard let id = firstString(object, keys: [
                "id", "option_id", "optionId", "patch_id", "patchId"
            ]),
            let name = firstString(object, keys: [
                "name", "title", "display_name", "displayName"
            ]) else {
                continue
            }

            let available = firstBool(object, keys: [
                "available", "is_available", "isAvailable", "enabled", "active"
            ]) ?? true

            guard available else { continue }

            let directURL = firstString(object, keys: [
                "download_url", "downloadUrl", "file_url", "fileUrl",
                "download", "url"
            ]).flatMap(URL.init(string:))

            let nestedURL = findDownloadURL(in: object)
            let downloadURL = directURL ?? nestedURL

            let hasFile = firstBool(object, keys: [
                "has_file", "hasFile", "file_available", "fileAvailable"
            ]) ?? (downloadURL != nil)

            let categoryName = firstString(object, keys: [
                "category", "category_name", "categoryName"
            ]) ?? category

            let key = categoryName + "|" + id
            guard seen.insert(key).inserted else { continue }

            let sectionName = firstString(object, keys: [
                "section", "section_key", "sectionKey"
            ])?.lowercased() ?? ""
            let tagName = firstString(object, keys: [
                "tag", "subtitle", "label"
            ]) ?? ""

            result.append(
                ParsedPatchOption(
                    id: id,
                    category: categoryName,
                    name: name,
                    description: firstString(object, keys: [
                        "description", "details", "summary"
                    ]) ?? "",
                    version: firstString(object, keys: [
                        "version", "patch_version", "patchVersion"
                    ]) ?? "",
                    bundleID: firstString(object, keys: [
                        "bundle_id", "bundleID", "bundleId"
                    ]),
                    available: true,
                    hasFile: hasFile,
                    downloadURL: downloadURL,
                    section: sectionName,
                    tag: tagName,
                    raw: object
                )
            )
        }

        // An empty list is valid: the dashboard simply has no patches in this
        // game yet. Sections are shown with a friendly empty state.
        return result
    }

    private static func findDownloadURL(in value: Any) -> URL? {
        if let object = value as? [String: Any] {
            for key in ["download_url", "downloadUrl", "file_url", "fileUrl", "download", "url"] {
                if let string = object[key] as? String,
                   let url = URL(string: string),
                   url.scheme?.lowercased() == "https" {
                    return url
                }
            }

            for child in object.values {
                if let url = findDownloadURL(in: child) {
                    return url
                }
            }
        } else if let array = value as? [Any] {
            for child in array {
                if let url = findDownloadURL(in: child) {
                    return url
                }
            }
        }

        return nil
    }

    struct DownloadedPatch {
        let data: Data
        let localURL: URL
    }

    static func downloadPackage(
        id: String,
        category: String,
        directURL: URL? = nil
    ) async throws -> DownloadedPatch {
        // Fast path: the feature list already carried the download URL, so the
        // file is fetched with a single request (no extra manifest round-trip).
        var downloadURL: URL?
        if let directURL, directURL.scheme?.lowercased() == "https" {
            downloadURL = directURL
        } else {
            let options = try await fetchPatchManifest(category: category)
            guard let option = options.first(where: { $0.id == id }) else {
                throw MercyAPIError.server("Patch is no longer available.")
            }
            downloadURL = option.downloadURL
        }

        guard let downloadURL else {
            throw MercyAPIError.server("The patch file is not available from the server.")
        }

        var downloadRequest = URLRequest(url: downloadURL)
        downloadRequest.httpMethod = "GET"
        downloadRequest.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        downloadRequest.cachePolicy = .reloadIgnoringLocalCacheData

        let (patchData, patchResponse) = try await URLSession.shared.data(for: downloadRequest)

        guard let patchHTTP = patchResponse as? HTTPURLResponse,
              (200..<300).contains(patchHTTP.statusCode) else {
            throw MercyAPIError.server("Patch download failed (HTTP \((patchResponse as? HTTPURLResponse)?.statusCode ?? 0)).")
        }

        guard !patchData.isEmpty else {
            throw MercyAPIError.server("The patch file returned by the server is empty.")
        }

        // The caller imports straight from `data`; writing a second copy of the
        // whole package to the caches directory only added disk I/O latency.
        let cacheDirectory = try FileManager.default.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let localURL = cacheDirectory.appendingPathComponent("active_patch.3106")

        return DownloadedPatch(data: patchData, localURL: localURL)
    }

    static func downloadUpdate(from url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)

        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw MercyAPIError.server("The optional update download failed.")
        }

        guard !data.isEmpty else {
            throw MercyAPIError.server("The optional update download was empty.")
        }

        // Keep the downloaded update available locally for the app's update
        // handler. iOS does not permit a third-party app to silently install
        // another IPA, so installation itself must be handled by the server's
        // supported update mechanism.
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("Mercy-External-update-(UUID().uuidString)")
        try data.write(to: fileURL, options: .atomic)

        return data
    }

    static func requestWritePermit() async throws {
        var request = makeRequest(path: "api/v1/write-permit", authenticated: true)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        _ = try await sendData(request)
    }

    private static func firstString(
        _ dictionary: [String: Any]?,
        keys: [String]
    ) -> String? {
        guard let dictionary else { return nil }
        for key in keys {
            guard let value = dictionary[key] else { continue }
            if let string = value as? String {
                let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
            if let number = value as? NSNumber {
                return number.stringValue
            }
        }
        return nil
    }

    private static func firstBool(
        _ dictionary: [String: Any]?,
        keys: [String]
    ) -> Bool? {
        guard let dictionary else { return nil }
        for key in keys {
            guard let value = dictionary[key] else { continue }
            if let bool = value as? Bool { return bool }
            if let number = value as? NSNumber { return number.boolValue }
            if let string = value as? String {
                switch string.lowercased() {
                case "true", "1", "yes", "required": return true
                case "false", "0", "no", "none": return false
                default: break
                }
            }
        }
        return nil
    }

    private static func makeRequest(
        path: String,
        authenticated: Bool = false
    ) -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.setValue(productHeaderValue, forHTTPHeaderField: "x-vita-product")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        if authenticated,
           let token = MercyLicenseStore.load()?.sessionToken,
           !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        return request
    }

    private static func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        let data = try await sendData(request)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw MercyAPIError.invalidResponse
        }
    }

    private static func sendData(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw MercyAPIError.invalidResponse
        }

        guard (200..<300).contains(http.statusCode) else {
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let error = object["error"] as? String, !error.isEmpty {
                    throw MercyAPIError.server(error)
                }
                if let message = object["message"] as? String, !message.isEmpty {
                    throw MercyAPIError.server(message)
                }
                if let detail = object["detail"] as? String, !detail.isEmpty {
                    throw MercyAPIError.server(detail)
                }
            }

            throw MercyAPIError.server("HTTP \(http.statusCode)")
        }

        return data
    }
}

private struct MercyOnlinePackage: Identifiable, Hashable {
    let id: String
    let appName: String
    let name: String
    let description: String
    let version: String
    let bundleID: String?
    let category: String
    let section: String
    let tag: String
    let downloadURL: URL?

    init(
        id: String,
        appName: String,
        name: String,
        description: String,
        version: String,
        bundleID: String?,
        category: String = "",
        section: String = "",
        tag: String = "",
        downloadURL: URL? = nil
    ) {
        self.id = id
        self.appName = appName
        self.name = name
        self.description = description
        self.version = version
        self.bundleID = bundleID
        self.category = category
        self.section = section
        self.tag = tag
        self.downloadURL = downloadURL
    }
}


@MainActor
private final class MercyOnlineContentStore: ObservableObject {
    @Published private(set) var packages: [MercyOnlinePackage] = []
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?

    private var didRefresh = false

    func refreshIfNeeded() {
        guard !didRefresh else { return }
        didRefresh = true
        refresh()
    }

    func refresh() {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil

        Task {
            do {
                let normal = try await Self.fetchOptions(category: "free_fire_india")
                let max = try await Self.fetchOptions(category: "pubg_mobile")
                let packages = Self.makePackages(normal: normal, max: max)

                await MainActor.run {
                    self.packages = packages
                    self.isLoading = false
                    if packages.isEmpty {
                        self.errorMessage = "No available patches were returned by the server."
                    }
                }
            } catch {
                await MainActor.run {
                    self.isLoading = false
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    private struct PatchOption {
        let id: String
        let category: String
        let name: String
        let description: String
        let available: Bool
        let hasFile: Bool
    }

    private static func fetchOptions(category: String) async throws -> [PatchOption] {
        func makeURL(base: URL) -> URL? {
            guard var components = URLComponents(
                url: base.appendingPathComponent("api/public/v1/patch/options"),
                resolvingAgainstBaseURL: false
            ) else { return nil }
            components.queryItems = [URLQueryItem(name: "category", value: category)]
            return components.url
        }
        guard let base = await MercyLicenseConfiguration.resolveServerBaseURL(),
              let url = makeURL(base: base) else {
            throw MercyAPIError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let patchResponse: (data: Data, response: URLResponse)
        do {
            patchResponse = try await URLSession.shared.data(for: request)
        } catch {
            guard let freshBase = await MercyLicenseConfiguration.resolveServerBaseURL(fresh: true),
                  freshBase != base,
                  let freshURL = makeURL(base: freshBase) else {
                throw error
            }
            var retry = request
            retry.url = freshURL
            patchResponse = try await URLSession.shared.data(for: retry)
        }
        let data = patchResponse.data
        let response = patchResponse.response
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw MercyAPIError.server("Patch options request failed.")
        }

        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MercyAPIError.invalidResponse
        }

        var result: [PatchOption] = []
        if let options = root["options"] as? [[String: Any]] {
            for option in options {
                guard let id = option["id"] as? String,
                      let name = option["name"] as? String else { continue }
                result.append(
                    PatchOption(
                        id: id,
                        category: option["category"] as? String ?? category,
                        name: name,
                        description: option["description"] as? String ?? "",
                        available: option["available"] as? Bool ?? false,
                        hasFile: option["has_file"] as? Bool ?? false
                    )
                )
            }
            return result
        }

        guard let categories = root["categories"] as? [[String: Any]] else {
            throw MercyAPIError.invalidResponse
        }
        for categoryObject in categories {
            let categoryName = (categoryObject["category"] as? String) ?? category
            let options = (categoryObject["options"] as? [[String: Any]]) ?? []
            for option in options {
                guard let id = option["id"] as? String,
                      let name = option["name"] as? String else { continue }
                result.append(
                    PatchOption(
                        id: id,
                        category: categoryName,
                        name: name,
                        description: option["description"] as? String ?? "",
                        available: option["available"] as? Bool ?? false,
                        hasFile: option["has_file"] as? Bool ?? false
                    )
                )
            }
        }
        return result
    }

    private static func makePackages(normal: [PatchOption], max: [PatchOption]) -> [MercyOnlinePackage] {
        let normalPackages = normal.filter { $0.available && $0.hasFile }.map {
            MercyOnlinePackage(
                id: $0.id,
                appName: "Free Fire Normal",
                name: $0.name,
                description: $0.description,
                version: "",
                bundleID: nil
            )
        }

        let maxPackages = max.filter { $0.available && $0.hasFile }.map {
            MercyOnlinePackage(
                id: $0.id,
                appName: "Free Fire MAX",
                name: $0.name,
                description: $0.description,
                version: "",
                bundleID: nil
            )
        }

        return normalPackages + maxPackages
    }
}

private enum MercyAPIError: LocalizedError {
    case invalidResponse
    case invalidChallenge
    case server(String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "The server returned an invalid response."
        case .invalidChallenge:
            return "The activation server returned an invalid challenge."
        case .server(let message):
            return message
        }
    }
}

private struct MercyBottomBarButton: View {
    let title: String
    let systemImage: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 19, weight: .semibold))

                Text(title)
                    .font(.system(size: 14, weight: .semibold))
            }
            .foregroundStyle(isSelected ? MercyTheme.red : Color.white.opacity(0.88))
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct MercyAppIconResourceView: View {
    let resourceName: String

    var body: some View {
        Group {
            if let image = loadImage() {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "app.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(MercyTheme.red)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.white.opacity(0.12), lineWidth: 0.6)
        )
    }

    private func loadImage() -> UIImage? {
        let ns = resourceName as NSString
        let base = ns.deletingPathExtension
        let ext = ns.pathExtension.isEmpty ? nil : ns.pathExtension

        if let url = Bundle.main.url(forResource: base, withExtension: ext) {
            return UIImage(contentsOfFile: url.path)
        }

        if let url = Bundle.main.url(forResource: resourceName, withExtension: nil) {
            return UIImage(contentsOfFile: url.path)
        }

        return nil
    }
}

// MARK: - MRCY EXTERNAL — Game Selection & Dashboard (reference design)

private let mercyPink = Color(red: 1.0, green: 0.18, blue: 0.53)
private let mercyBlue = Color(red: 0.25, green: 0.49, blue: 1.0)
private let mercyAccent = mercyPink
private let mercyBlueSoft = Color(red: 0.47, green: 0.69, blue: 1.0)
private let mercyDarkTop = Color(red: 0.095, green: 0.07, blue: 0.19)
private let mercyDarkBottom = Color(red: 0.04, green: 0.032, blue: 0.09)
private let mercyCardStroke = LinearGradient(
    colors: [mercyPink.opacity(0.70), mercyBlue.opacity(0.60)],
    startPoint: .topLeading,
    endPoint: .bottomTrailing
)

enum MercyAppInfo {
    static let appName = "MRCY EXTERNAL"
    static let developer = "Mercy"
    static let tagline = "OFFICIAL INFO"
    /// Official WhatsApp channel link.
    static let whatsappChannelURL = URL(string: "https://chat.whatsapp.com/IsV6DwhPkeJH40vC17XJV2?s=cl&p=i&iam=2")!
    /// Supported & working iOS versions.
    static let availability = "iOS 17.x • 18.0-18.7.1 • 26.6-26.7.2 • 27.0-27.2 • 27.3 Beta 1"
    /// Supported device families for this build.
    static let supportedDevices = "iPhone XR / XS / XS Max and newer (A12 Bionic or later)\niPad (2018 and later) • iPad Air (2019 and later)\niPad mini (2019 and later) • iPad Pro (2018 and later)"
    /// Official support/contact description shown in the Info section.
    static let contactName = "Official WhatsApp Group"
    static let contactSubtitle = "Tap to join the official MRCY External WhatsApp group"
    static let brandLine = "MRCY External • Official Information"
}

/// Official game identities used when importing/preparing patch files.
/// Free Fire Global is `com.dts.freefireth`; Free Fire MAX is `com.dts.freefiremax`.
/// (`free_fire_india` / `pubg_mobile` are the legacy dashboard category keys
/// that map to Global / MAX respectively.)
enum MercyGameCatalog {
    static let freeFireGlobalBundleID = "com.dts.freefireth"
    static let freeFireMaxBundleID = "com.dts.freefiremax"

    static func bundleID(forCategory category: String) -> String {
        switch category.lowercased() {
        case "free_fire_india": return freeFireGlobalBundleID
        case "pubg_mobile": return freeFireMaxBundleID
        default: return ""
        }
    }

    /// Normalizes known bundle-id variants to the official identifier.
    static func canonicalBundleID(_ raw: String) -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch value {
        case "com.dts.firemax", "com.dts.freefiremax": return freeFireMaxBundleID
        case "com.dts.freefireth": return freeFireGlobalBundleID
        default: return value
        }
    }

    static func title(forBundleID bundleID: String) -> String {
        switch canonicalBundleID(bundleID) {
        case freeFireGlobalBundleID: return "Free Fire Global"
        case freeFireMaxBundleID: return "Free Fire MAX"
        default: return bundleID
        }
    }
}

struct MercyGameChoice: Identifiable, Hashable {
    let id: String
    let title: String
    let subtitle: String
    let category: String
    let gameTag: String
    let iconSymbol: String

    static let freeFireNormal = MercyGameChoice(
        id: "free_fire_normal",
        title: "FREE FIRE NORMAL",
        subtitle: "ONLINE INJECTORS",
        category: "free_fire_india",
        gameTag: "FF NORMAL",
        iconSymbol: "scope"
    )

    static let freeFireMax = MercyGameChoice(
        id: "free_fire_max",
        title: "FREE FIRE MAX",
        subtitle: "ONLINE INJECTORS",
        category: "pubg_mobile",
        gameTag: "FF MAX",
        iconSymbol: "flame.fill"
    )

    static let all: [MercyGameChoice] = [.freeFireNormal, .freeFireMax]
}

enum MercyDashSection: String, CaseIterable, Identifiable {
    case main = "m"
    case hologram = "hologram"
    case modes = "modes"
    case extras = "extras"
    case info = "info"

    var id: String { rawValue }

    var navLabel: String {
        switch self {
        case .main: return "M"
        case .hologram: return "HOLOGRAMS"
        case .modes: return "MODE SKINS"
        case .extras: return "EXTRAS"
        case .info: return "INFO"
        }
    }

    var navIcon: String {
        switch self {
        case .main: return "scope"
        case .hologram: return "cube.transparent"
        case .modes: return "sparkles"
        case .extras: return "square.grid.2x2"
        case .info: return "ellipsis"
        }
    }
}

private struct MercyDashBackground: View {
    var body: some View {
        ZStack {
            Color(red: 0.025, green: 0.02, blue: 0.06).ignoresSafeArea()
            RadialGradient(
                colors: [mercyPink.opacity(0.30), Color.clear],
                center: .topLeading,
                startRadius: 10,
                endRadius: 430
            )
            .ignoresSafeArea()
            RadialGradient(
                colors: [mercyBlue.opacity(0.28), Color.clear],
                center: .bottomTrailing,
                startRadius: 10,
                endRadius: 470
            )
            .ignoresSafeArea()
        }
    }
}

private struct MercyBrandHeaderCard: View {
    var onTap: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [mercyPink, Color(red: 0.45, green: 0.30, blue: 0.95), mercyBlue],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Circle().stroke(Color.white.opacity(0.35), lineWidth: 1)
                Text("M")
                    .font(.system(size: 21, weight: .black, design: .rounded))
                    .foregroundStyle(.white)
            }
            .frame(width: 46, height: 46)
            .shadow(color: mercyPink.opacity(0.45), radius: 10, x: 0, y: 4)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(MercyAppInfo.appName)
                        .font(.system(size: 19, weight: .heavy, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Text("VIP")
                        .font(.system(size: 8.5, weight: .black))
                        .tracking(0.8)
                        .foregroundStyle(Color(red: 0.72, green: 0.08, blue: 0.36))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.white, in: Capsule())
                        .shadow(color: Color.white.opacity(0.45), radius: 6, x: 0, y: 2)
                }
                Text("\(MercyAppInfo.appName) • \(MercyAppInfo.tagline)")
                    .font(.system(size: 10.5, weight: .bold))
                    .tracking(1.1)
                    .foregroundStyle(mercyAccent)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }

            Spacer(minLength: 6)

            ZStack {
                Circle().fill(mercyPink.opacity(0.16))
                Circle().stroke(mercyCardStroke, lineWidth: 1.3)
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 17, weight: .heavy))
                    .foregroundStyle(mercyPink)
            }
            .frame(width: 44, height: 44)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.15, green: 0.08, blue: 0.30),
                            Color(red: 0.06, green: 0.05, blue: 0.16)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(mercyCardStroke, lineWidth: 1.2)
        )
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .onTapGesture { onTap?() }
    }
}

/// White VIP card: a premium white-on-pink/blue layer that sits above the
/// reference dashboard so the VIP membership stands out clearly.
private struct MercyVipBanner: View {
    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [mercyPink, Color(red: 0.45, green: 0.30, blue: 0.95), mercyBlue],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Image(systemName: "crown.fill")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
            }
            .frame(width: 38, height: 38)
            .shadow(color: mercyPink.opacity(0.35), radius: 8, x: 0, y: 4)

            VStack(alignment: .leading, spacing: 2) {
                Text("MRCY EXTERNAL VIP")
                    .font(.system(size: 14, weight: .black, design: .rounded))
                    .tracking(1.0)
                    .foregroundStyle(
                        LinearGradient(
                            colors: [Color(red: 0.72, green: 0.08, blue: 0.36), Color(red: 0.16, green: 0.32, blue: 0.78)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                Text("WHITE VIP EDITION • ALL FEATURES UNLOCKED")
                    .font(.system(size: 8.5, weight: .heavy))
                    .tracking(0.9)
                    .foregroundStyle(Color(red: 0.28, green: 0.26, blue: 0.40))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            Spacer(minLength: 4)
            Text("VIP")
                .font(.system(size: 11, weight: .black))
                .tracking(1.0)
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(
                    LinearGradient(
                        colors: [mercyPink, mercyBlue],
                        startPoint: .leading,
                        endPoint: .trailing
                    ),
                    in: Capsule()
                )
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color.white, Color(red: 0.96, green: 0.95, blue: 1.0)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.95), mercyPink.opacity(0.55), mercyBlue.opacity(0.55)],
                        startPoint: .leading,
                        endPoint: .trailing
                    ),
                    lineWidth: 1.1
                )
        )
        .shadow(color: Color.white.opacity(0.20), radius: 10, x: 0, y: 4)
    }
}

private struct MercyGameCard: View {
    let game: MercyGameChoice

    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [mercyPink, Color(red: 0.46, green: 0.30, blue: 0.96), mercyBlue],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Color.white.opacity(0.28), lineWidth: 1)
                Image(systemName: game.iconSymbol)
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(.white)
            }
            .frame(width: 58, height: 58)
            .shadow(color: mercyPink.opacity(0.4), radius: 10, x: 0, y: 5)

            VStack(alignment: .leading, spacing: 5) {
                Text(game.title)
                    .font(.system(size: 20, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text(game.subtitle)
                    .font(.system(size: 11, weight: .heavy))
                    .tracking(1.3)
                    .foregroundStyle(mercyPink)
            }

            Spacer(minLength: 6)

            Image(systemName: "chevron.right")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(mercyBlueSoft)
        }
        .padding(15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [mercyDarkTop, mercyDarkBottom],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [mercyPink.opacity(0.65), mercyBlue.opacity(0.55)],
                        startPoint: .leading,
                        endPoint: .trailing
                    ),
                    lineWidth: 1.1
                )
        )
    }
}

struct MercyGameSelectionView: View {
    let onSelect: (MercyGameChoice) -> Void

    var body: some View {
        ZStack {
            MercyDashBackground()
            ScrollView(showsIndicators: false) {
                VStack(spacing: 14) {
                    Text("MRCY")
                        .font(.system(size: 22, weight: .heavy, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.top, 6)

                    MercyBrandHeaderCard()

                    HStack(spacing: 8) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 15, weight: .black))
                            .foregroundStyle(mercyAccent)
                        Text("SELECT GAME")
                            .font(.system(size: 15, weight: .heavy))
                            .tracking(1.4)
                            .foregroundStyle(mercyAccent)
                        Spacer()
                        Text("2 GAMES")
                            .font(.system(size: 11, weight: .bold))
                            .tracking(1.2)
                            .foregroundStyle(.white.opacity(0.45))
                    }
                    .padding(.horizontal, 4)
                    .padding(.top, 4)

                    ForEach(MercyGameChoice.all) { game in
                        Button {
                            onSelect(game)
                        } label: {
                            MercyGameCard(game: game)
                        }
                        .buttonStyle(.plain)
                    }

                    MercyAppearancePicker()

                    Text("MRCY EXTERNAL • SELECT A GAME TO OPEN ITS DASHBOARD")
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(1.2)
                        .foregroundStyle(.white.opacity(0.35))
                        .multilineTextAlignment(.center)
                        .padding(.top, 8)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 28)
            }
        }
    }
}

private struct MercyPatchRow: View {
    let package: MercyOnlinePackage

    private var subtitle: String {
        package.tag.uppercased()
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(package.name.uppercased())
                        .font(.system(size: 17, weight: .heavy, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Text("VIP")
                        .font(.system(size: 8, weight: .black))
                        .tracking(0.7)
                        .foregroundStyle(Color(red: 0.72, green: 0.08, blue: 0.36))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(Color.white, in: Capsule())
                }
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11, weight: .bold))
                        .tracking(1.1)
                        .foregroundStyle(mercyBlueSoft)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            NavigationLink(value: package) {
                Text("INJECT")
                    .font(.system(size: 13, weight: .heavy))
                    .tracking(1.3)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 17)
                    .padding(.vertical, 11)
                    .background(
                        LinearGradient(
                            colors: [mercyPink, mercyBlue],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .shadow(color: mercyPink.opacity(0.35), radius: 8, x: 0, y: 4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [mercyDarkTop, mercyDarkBottom],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(mercyBlue.opacity(0.22), lineWidth: 1)
        )
    }
}

private struct MercyInfoRow: View {
    let label: String
    let value: String
    var highlight: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 10, weight: .heavy))
                .tracking(1.2)
                .foregroundStyle(mercyBlueSoft.opacity(0.85))
            Text(value)
                .font(.system(size: 15, weight: highlight ? .heavy : .semibold, design: .rounded))
                .foregroundStyle(highlight ? mercyPink : Color.white.opacity(0.90))
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [mercyDarkTop, mercyDarkBottom],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(mercyBlue.opacity(0.20), lineWidth: 1)
        )
    }
}

struct MercyGameDashboardView: View {
    let game: MercyGameChoice
    let onBack: () -> Void
    let onSignOut: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var section: MercyDashSection? = .main
    @State private var packages: [MercyOnlinePackage] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var didLoad = false

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                MercyDashBackground()

                ScrollView(showsIndicators: false) {
                    VStack(spacing: 14) {
                        titleRow
                        MercyBrandHeaderCard(onTap: { section = .info })
                        MercyVipBanner()

                        if let active = section {
                            if active == .info {
                                infoContent
                            } else {
                                patchContent(for: active)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 116)
                }
                .refreshable { await loadPatches(silent: true) }

                bottomNav
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: MercyOnlinePackage.self) { pkg in
                OnlinePatchDetailView(package: pkg)
            }
        }
        .task {
            guard !didLoad else { return }
            didLoad = true
            await loadPatches()
            // Live sync: while the dashboard is open, poll the online feature
            // list every 20 seconds so a patch added/edited/removed in the
            // admin dashboard appears in the app without any manual refresh.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                if Task.isCancelled { break }
                await loadPatches(silent: true)
            }
        }
        .onChange(of: scenePhase) { phase in
            // Live features: re-fetch the online list whenever the app returns
            // to the foreground so dashboard changes appear automatically.
            if phase == .active {
                Task { await loadPatches(silent: true) }
            }
        }
    }

    // MARK: Title

    private var titleRow: some View {
        ZStack {
            if let section {
                Text(section.navLabel)
                    .font(.system(size: 21, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white)
            }
            HStack {
                Button {
                    onBack()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 13, weight: .heavy))
                        Text("GAMES")
                            .font(.system(size: 11, weight: .heavy))
                            .tracking(1.0)
                    }
                    .foregroundStyle(mercyAccent)
                    .padding(.vertical, 6)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Spacer()
            }
        }
        .padding(.top, 2)
    }

    // MARK: Patch list

    private func packages(in section: MercyDashSection) -> [MercyOnlinePackage] {
        packages.filter { pkg in
            let key = pkg.section.isEmpty ? "m" : pkg.section
            return key == section.rawValue
        }
    }

    private func patchContent(for active: MercyDashSection) -> some View {
        let list = packages(in: active)
        return VStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 15, weight: .black))
                    .foregroundStyle(mercyAccent)
                Text(game.gameTag)
                    .font(.system(size: 15, weight: .heavy))
                    .tracking(1.4)
                    .foregroundStyle(mercyAccent)
                Spacer()
                Text("SELECT PATCH")
                    .font(.system(size: 11, weight: .bold))
                    .tracking(1.2)
                    .foregroundStyle(.white.opacity(0.45))
            }
            .padding(.horizontal, 4)
            .padding(.top, 6)

            if isLoading {
                ProgressView()
                    .tint(mercyAccent)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 34)
            } else if let errorMessage {
                VStack(spacing: 10) {
                    Text("UNABLE TO LOAD PATCHES")
                        .font(.system(size: 15, weight: .heavy))
                        .tracking(1.0)
                        .foregroundStyle(.white)
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.55))
                        .multilineTextAlignment(.center)
                    Button {
                        Task { await loadPatches() }
                    } label: {
                        Text("RETRY")
                            .font(.system(size: 12, weight: .heavy))
                            .tracking(1.1)
                            .foregroundStyle(mercyAccent)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(mercyAccent.opacity(0.7), lineWidth: 1.2)
                            )
                    }
                    .buttonStyle(.plain)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 26)
                .padding(.horizontal, 16)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color.white.opacity(0.035))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(mercyAccent.opacity(0.18), lineWidth: 1)
                )
            } else if list.isEmpty {
                Text("NO PATCHES AVAILABLE")
                    .font(.system(size: 15, weight: .heavy))
                    .tracking(1.0)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 30)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(Color.white.opacity(0.035))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(mercyAccent.opacity(0.18), lineWidth: 1)
                    )
            } else {
                ForEach(list) { pkg in
                    MercyPatchRow(package: pkg)
                }
            }
        }
    }

    // MARK: Info

    private var infoContent: some View {
        VStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 15, weight: .black))
                    .foregroundStyle(mercyAccent)
                Text("OFFICIAL INFO")
                    .font(.system(size: 15, weight: .heavy))
                    .tracking(1.4)
                    .foregroundStyle(mercyAccent)
                Spacer()
                Text(MercyAppInfo.appName)
                    .font(.system(size: 11, weight: .bold))
                    .tracking(1.2)
                    .foregroundStyle(.white.opacity(0.45))
            }
            .padding(.horizontal, 4)
            .padding(.top, 6)

            // Brand + official contact card
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [mercyPink, Color(red: 0.45, green: 0.30, blue: 0.95), mercyBlue],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    Circle().stroke(Color.white.opacity(0.35), lineWidth: 1)
                    Text("M")
                        .font(.system(size: 22, weight: .black, design: .rounded))
                        .foregroundStyle(.white)
                }
                .frame(width: 48, height: 48)
                .shadow(color: mercyPink.opacity(0.45), radius: 10, x: 0, y: 4)

                VStack(alignment: .leading, spacing: 4) {
                    Text("MRCY EXTERNAL")
                        .font(.system(size: 19, weight: .heavy, design: .rounded))
                        .foregroundStyle(.white)
                    Text(MercyAppInfo.brandLine)
                        .font(.system(size: 10.5, weight: .bold))
                        .tracking(1.0)
                        .foregroundStyle(mercyAccent)
                        .lineLimit(2)
                        .minimumScaleFactor(0.75)
                }
                Spacer(minLength: 4)
                VStack(spacing: 5) {
                    Text("VIP")
                        .font(.system(size: 8.5, weight: .black))
                        .tracking(1.0)
                        .foregroundStyle(Color(red: 0.72, green: 0.08, blue: 0.36))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.white, in: Capsule())
                    Text("OFFICIAL")
                        .font(.system(size: 8.5, weight: .heavy))
                        .tracking(1.0)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            LinearGradient(
                                colors: [mercyPink.opacity(0.85), mercyBlue.opacity(0.85)],
                                startPoint: .leading,
                                endPoint: .trailing
                            ),
                            in: Capsule()
                        )
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.15, green: 0.08, blue: 0.30),
                                Color(red: 0.06, green: 0.05, blue: 0.16)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(mercyCardStroke, lineWidth: 1.2)
            )

            // Official WhatsApp channel logo + link
            Link(destination: MercyAppInfo.whatsappChannelURL) {
                HStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color(red: 0.16, green: 0.84, blue: 0.42),
                                        Color(red: 0.06, green: 0.66, blue: 0.32)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                        Circle().stroke(Color.white.opacity(0.35), lineWidth: 1)
                        Image(systemName: "phone.bubble.left.fill")
                            .font(.system(size: 21, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    .frame(width: 46, height: 46)
                    .shadow(color: Color.green.opacity(0.45), radius: 9, x: 0, y: 4)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("WHATSAPP OFFICIAL CHANNEL")
                            .font(.system(size: 10, weight: .heavy))
                            .tracking(1.1)
                            .foregroundStyle(mercyBlueSoft.opacity(0.9))
                        Text(MercyAppInfo.contactName)
                            .font(.system(size: 16, weight: .heavy, design: .rounded))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        Text(MercyAppInfo.contactSubtitle)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.55))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 14, weight: .heavy))
                        .foregroundStyle(mercyPink)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [mercyDarkTop, mercyDarkBottom],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(
                            LinearGradient(
                                colors: [mercyPink.opacity(0.65), mercyBlue.opacity(0.55)],
                                startPoint: .leading,
                                endPoint: .trailing
                            ),
                            lineWidth: 1.1
                        )
                )
            }
            .buttonStyle(.plain)

            MercyInfoRow(label: "DEVELOPER", value: MercyAppInfo.developer, highlight: true)
            MercyInfoRow(label: "SUPPORTED iOS VERSIONS", value: MercyAppInfo.availability)
            MercyInfoRow(label: "SUPPORTED DEVICES", value: MercyAppInfo.supportedDevices)
            MercyInfoRow(label: "OFFICIAL BRANDING", value: MercyAppInfo.brandLine)
            MercyInfoRow(
                label: "CONTACT & SUPPORT",
                value: "Join the official WhatsApp group for the latest updates, feature announcements and support."
            )

            MercyAppearancePicker()

            Text("© 2026 MRCY External • Official Information")
                .font(.system(size: 10, weight: .semibold))
                .tracking(1.0)
                .foregroundStyle(.white.opacity(0.35))
                .padding(.top, 6)
        }
    }

    // MARK: Bottom navigation

    private var bottomNav: some View {
        HStack(spacing: 2) {
            ForEach(MercyDashSection.allCases) { item in
                let active = item == section
                Button {
                    section = item
                    Task { await loadPatches(silent: true) }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: item.navIcon)
                            .font(.system(size: 19, weight: .bold))
                            .foregroundStyle(active ? mercyPink : Color.white.opacity(0.72))
                            .frame(height: 24)
                        Text(item.navLabel)
                            .font(.system(size: item.navLabel.count > 6 ? 8.5 : 9.5, weight: .heavy))
                            .tracking(0.6)
                            .foregroundStyle(active ? Color.white : Color.white.opacity(0.66))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 26, style: .continuous)
                            .fill(
                                active
                                    ? AnyShapeStyle(
                                        LinearGradient(
                                            colors: [mercyPink.opacity(0.34), mercyBlue.opacity(0.30)],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        )
                                    )
                                    : AnyShapeStyle(Color.clear)
                            )
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 34, style: .continuous)
                .fill(Color(red: 0.075, green: 0.06, blue: 0.16).opacity(0.98))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 34, style: .continuous)
                .stroke(mercyBlue.opacity(0.35), lineWidth: 1)
        )
        .padding(.horizontal, 14)
        .padding(.bottom, 6)
    }

    // MARK: Data

    @MainActor
    private func loadPatches(silent: Bool = false) async {
        if !silent { isLoading = true }
        errorMessage = nil
        do {
            packages = try await MercyAPI.fetchPatchPackages(category: game.category, appName: game.title)
        } catch {
            // Silent live-refresh failures keep the list already on screen.
            if !silent {
                packages = []
                errorMessage = error.localizedDescription
            }
        }
        isLoading = false
    }
}

// MARK: - Required app update gate (driven by the Admin Dashboard)

struct MercyRequiredUpdate: Equatable {
    let name: String
    let version: String
    let url: URL?
}

struct MercyRequiredUpdateView: View {
    let update: MercyRequiredUpdate
    let onOpen: (URL) -> Void
    let onRetry: () -> Void

    var body: some View {
        ZStack {
            MercyDashBackground()
            ScrollView(showsIndicators: false) {
                VStack(spacing: 16) {
                    MercyBrandHeaderCard()
                        .padding(.top, 8)

                    VStack(spacing: 14) {
                        ZStack {
                            Circle()
                                .fill(mercyPink.opacity(0.16))
                                .frame(width: 86, height: 86)
                            Circle()
                                .stroke(mercyCardStroke, lineWidth: 1.6)
                                .frame(width: 86, height: 86)
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.system(size: 38, weight: .bold))
                                .foregroundStyle(mercyPink)
                        }

                        Text("UPDATE REQUIRED")
                            .font(.system(size: 24, weight: .heavy, design: .rounded))
                            .foregroundStyle(.white)

                        Text(update.name)
                            .font(.system(size: 16, weight: .heavy, design: .rounded))
                            .foregroundStyle(mercyBlueSoft)
                            .multilineTextAlignment(.center)

                        if !update.version.isEmpty {
                            Text("Version \(update.version)")
                                .font(.system(size: 12, weight: .heavy))
                                .tracking(1.2)
                                .foregroundStyle(mercyPink)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(mercyPink.opacity(0.14), in: Capsule())
                        }

                        Text("A new MRCY EXTERNAL update is available. Download and install it to continue.")
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.65))
                            .multilineTextAlignment(.center)

                        if let url = update.url {
                            Button {
                                onOpen(url)
                            } label: {
                                Text("DOWNLOAD & INSTALL UPDATE")
                                    .font(.system(size: 14, weight: .heavy))
                                    .tracking(1.2)
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 15)
                                    .background(
                                        LinearGradient(
                                            colors: [mercyPink, mercyBlue],
                                            startPoint: .leading,
                                            endPoint: .trailing
                                        ),
                                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    )
                                    .shadow(color: mercyPink.opacity(0.35), radius: 12, x: 0, y: 6)
                            }
                            .buttonStyle(.plain)
                        } else {
                            Text("Update download link is not available yet.")
                                .font(.footnote)
                                .foregroundStyle(.white.opacity(0.55))
                        }

                        Button {
                            onRetry()
                        } label: {
                            Text("I'VE INSTALLED — CHECK AGAIN")
                                .font(.system(size: 12, weight: .heavy))
                                .tracking(1.1)
                                .foregroundStyle(mercyBlueSoft)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                                .background(mercyBlue.opacity(0.10), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                                        .stroke(mercyBlue.opacity(0.45), lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [mercyDarkTop, mercyDarkBottom],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .stroke(mercyCardStroke, lineWidth: 1.1)
                    )
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 30)
            }
        }
    }
}
