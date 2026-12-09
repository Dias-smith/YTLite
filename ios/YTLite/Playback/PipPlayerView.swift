import SwiftUI
import AVKit
import AVFoundation
import MediaPlayer
import UIKit

extension Notification.Name {
    /// Posted when the user toggles Picture in Picture in Settings.
    static let ytlitePictureInPictureSettingDidChange = Notification.Name("ytlitePictureInPictureSettingDidChange")
}

/// Shared PiP preference (must match `AppModel.pictureInPictureKey`).
enum PictureInPictureSettings {
    static let defaultsKey = "picture_in_picture_enabled"

    /// Default OFF when the user has never toggled the setting. Mac has no system PiP.
    static var isEnabled: Bool {
        #if targetEnvironment(macCatalyst)
        return false
        #else
        if UserDefaults.standard.object(forKey: defaultsKey) != nil {
            return UserDefaults.standard.bool(forKey: defaultsKey)
        }
        return false
        #endif
    }
}

/// Inline player surface: no system chrome; supports programmatic PiP + fullscreen.
struct PipPlayerView: UIViewControllerRepresentable {
    let player: AVPlayer
    /// Drives the custom fullscreen controls. Mini player leaves this nil.
    var playback: PlaybackController? = nil
    var pipRequestID: Int = 0
    var fullscreenRequestID: Int = 0
    /// App playback intent — restored if fullscreen presentation is torn down mid-play.
    var isPlaying: Bool = false
    var playbackSpeed: Float = 1.0
    /// Android mini uses ZOOM; detail canvas uses fit.
    var videoGravity: AVLayerVideoGravity = .resizeAspect
    var pictureInPictureEnabled: Bool = false

    func makeUIViewController(context: Context) -> PlayerSurfaceController {
        let controller = PlayerSurfaceController()
        controller.configure(
            player: player,
            playback: playback,
            videoGravity: videoGravity,
            isPlaying: isPlaying,
            playbackSpeed: playbackSpeed,
            pictureInPictureEnabled: pictureInPictureEnabled
        )
        // Avoid treating leftover request IDs as new taps after the representable is recreated.
        context.coordinator.lastPipRequestID = pipRequestID
        context.coordinator.lastFullscreenRequestID = fullscreenRequestID
        context.coordinator.surface = controller
        return controller
    }

    func updateUIViewController(_ uiViewController: PlayerSurfaceController, context: Context) {
        uiViewController.configure(
            player: player,
            playback: playback,
            videoGravity: videoGravity,
            isPlaying: isPlaying,
            playbackSpeed: playbackSpeed,
            pictureInPictureEnabled: pictureInPictureEnabled
        )
        context.coordinator.surface = uiViewController
        if pipRequestID != context.coordinator.lastPipRequestID {
            context.coordinator.lastPipRequestID = pipRequestID
            if PictureInPictureSettings.isEnabled {
                uiViewController.startPictureInPicture()
            }
        }
        if fullscreenRequestID != context.coordinator.lastFullscreenRequestID {
            context.coordinator.lastFullscreenRequestID = fullscreenRequestID
            // Mac presents nothing: a presented full-screen controller is rejected inside
            // the player cover, so the button looked dead. The Mac control toggles the window.
            #if !targetEnvironment(macCatalyst)
            uiViewController.enterFullscreen()
            #endif
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator {
        weak var surface: PlayerSurfaceController?
        var lastPipRequestID = 0
        var lastFullscreenRequestID = 0
    }
}

final class PlayerSurfaceController: UIViewController, AVPictureInPictureControllerDelegate {
    private let playerView = PlayerLayerView()
    private var pipController: AVPictureInPictureController?
    private var fullscreenController: CustomFullscreenPlayerController?
    /// Strong ref so restore still works if the fullscreen surface clears `player` during dismiss.
    private var fullscreenPlayer: AVPlayer?
    private weak var playback: PlaybackController?
    private var isFullscreenActive = false
    private var prefersPlaying = false
    private var playbackSpeed: Float = 1.0
    private var pictureInPictureEnabled = false
    private weak var configuredPlayer: AVPlayer?
    private var lifecycleObservers: [NSObjectProtocol] = []
    /// When PiP is off, detach the layer on resign-active so iOS cannot open a floating window;
    /// AVPlayer keeps playing audio without a layer.
    private var detachedLayerForAudioOnlyBackground = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        // Inline surface never needs touches — SwiftUI owns controls; UIKit otherwise steals hits.
        view.isUserInteractionEnabled = false
        playerView.translatesAutoresizingMaskIntoConstraints = false
        playerView.isUserInteractionEnabled = false
        view.addSubview(playerView)
        NSLayoutConstraint.activate([
            playerView.topAnchor.constraint(equalTo: view.topAnchor),
            playerView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            playerView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            playerView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        // Tear down auto-PiP *before* backgrounding. Leaving from player detail otherwise
        // still starts a floating window even when the setting is off.
        let center = NotificationCenter.default
        lifecycleObservers = [
            center.addObserver(
                forName: UIApplication.willResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.suppressAutomaticPictureInPictureForBackground()
            },
            center.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.suppressAutomaticPictureInPictureForBackground()
            },
            center.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.restoreLayerAfterAudioOnlyBackgroundIfNeeded()
            },
            center.addObserver(
                forName: .ytlitePictureInPictureSettingDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                // Setting flipped while foreground — destroy controller only; do not detach layer.
                self?.applyPictureInPictureSetting(destroyControllerIfDisabled: true)
            },
        ]
    }

    deinit {
        for observer in lifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        AppOrientation.registerVideoSurfaceHost(self)
        // Heal black canvas if fullscreen flag got stuck or layer was detached.
        if !isFullscreenActive, let configuredPlayer {
            attachInlinePlayer(configuredPlayer, forceRefresh: true)
            detachedLayerForAudioOnlyBackground = false
        }
        applyPictureInPictureSetting(destroyControllerIfDisabled: true)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        AppOrientation.unregisterVideoSurfaceHost(self)
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        AppOrientation.mask
    }

    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation {
        AppOrientation.mask == .landscapeRight ? .landscapeRight : .portrait
    }

    override var shouldAutorotate: Bool { true }

    func configure(
        player: AVPlayer,
        playback: PlaybackController? = nil,
        videoGravity: AVLayerVideoGravity = .resizeAspect,
        isPlaying: Bool = false,
        playbackSpeed: Float = 1.0,
        pictureInPictureEnabled: Bool = false
    ) {
        prefersPlaying = isPlaying
        self.playbackSpeed = playbackSpeed
        self.playback = playback
        self.pictureInPictureEnabled = PictureInPictureSettings.isEnabled && pictureInPictureEnabled
        configuredPlayer = player

        // Self-heal if dismiss callback never ran.
        if isFullscreenActive, presentedViewController == nil, fullscreenController == nil {
            isFullscreenActive = false
            fullscreenPlayer = nil
            AppOrientation.endVideoFullscreen(from: self)
        }

        // AVPlayer may only drive one surface; do not steal it back from fullscreen.
        // Also skip while intentionally detached for audio-only background (PiP off).
        if !isFullscreenActive, !detachedLayerForAudioOnlyBackground {
            attachInlinePlayer(player)
        }
        playerView.playerLayer.videoGravity = videoGravity
        applyPictureInPictureSetting(destroyControllerIfDisabled: true)
    }

    func startPictureInPicture() {
        guard PictureInPictureSettings.isEnabled, !isFullscreenActive else { return }
        restoreLayerAfterAudioOnlyBackgroundIfNeeded()
        applyPictureInPictureSetting(destroyControllerIfDisabled: false)
        guard let pip = pipController, pip.isPictureInPicturePossible else { return }
        if pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        } else {
            pip.startPictureInPicture()
        }
    }

    func enterFullscreen() {
        guard !isFullscreenActive, presentedViewController == nil else { return }
        restoreLayerAfterAudioOnlyBackgroundIfNeeded()
        guard let playback else { return }
        guard let player = playerView.playerLayer.player ?? configuredPlayer else { return }
        guard view.window != nil else { return }

        let pipEnabled = PictureInPictureSettings.isEnabled
        pictureInPictureEnabled = pipEnabled
        let preferPortrait = Self.isPortraitVideo(player: player)

        isFullscreenActive = true
        fullscreenPlayer = player
        // One AVPlayer, one layer. The fullscreen surface takes it until dismiss.
        playerView.playerLayer.player = nil
        // Inline PiP controller must not survive across fullscreen / Home.
        destroyPipController()

        AppOrientation.beginVideoFullscreen(portrait: preferPortrait)

        let vc = CustomFullscreenPlayerController(playback: playback)
        vc.preferPortrait = preferPortrait
        vc.attach(player: player)
        vc.allowsPictureInPicturePlayback = pipEnabled
        vc.modalPresentationStyle = .fullScreen
        vc.modalPresentationCapturesStatusBarAppearance = true
        vc.onDidDismiss = { [weak self] in
            self?.restoreAfterFullscreen()
        }
        fullscreenController = vc
        present(vc, animated: true) { [weak self] in
            vc.setNeedsUpdateOfSupportedInterfaceOrientations()
            guard let self else { return }
            if self.presentedViewController !== vc {
                self.restoreAfterFullscreen()
            }
        }
    }

    /// Uses `presentationSize` (includes preferred transform). Square → portrait fullscreen.
    private static func isPortraitVideo(player: AVPlayer) -> Bool {
        guard let item = player.currentItem else { return false }
        let size = item.presentationSize
        guard size.width > 1, size.height > 1 else { return false }
        return size.height >= size.width
    }

    // MARK: - AVPictureInPictureControllerDelegate

    func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        // Last-chance block: if the setting is off, stop immediately after start.
        if !PictureInPictureSettings.isEnabled {
            DispatchQueue.main.async {
                pictureInPictureController.stopPictureInPicture()
            }
        }
    }

    func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        if !PictureInPictureSettings.isEnabled {
            pictureInPictureController.stopPictureInPicture()
            destroyPipController()
        }
    }

    // MARK: - Private

    private func restoreAfterFullscreen() {
        AppOrientation.endVideoFullscreen(from: self)
        let player = fullscreenPlayer ?? fullscreenController?.takePlayer() ?? configuredPlayer
        fullscreenController = nil
        fullscreenPlayer = nil
        isFullscreenActive = false
        detachedLayerForAudioOnlyBackground = false
        guard let player else { return }
        attachInlinePlayer(player, forceRefresh: true)
        applyPictureInPictureSetting(destroyControllerIfDisabled: true)
        if prefersPlaying {
            player.playImmediately(atRate: playbackSpeed)
        } else {
            player.pause()
        }
    }

    private func attachInlinePlayer(_ player: AVPlayer, forceRefresh: Bool = false) {
        if forceRefresh || playerView.playerLayer.player !== player {
            playerView.playerLayer.player = nil
            playerView.playerLayer.player = player
        }
    }

    /// Destroy the PiP controller and detach the video layer so the system cannot open a
    /// floating window from the player detail surface. Audio continues on `AVPlayer`.
    private func suppressAutomaticPictureInPictureForBackground() {
        guard !PictureInPictureSettings.isEnabled else {
            // Keep auto-PiP armed when the setting is on.
            applyPictureInPictureSetting(destroyControllerIfDisabled: false)
            return
        }
        stopPictureInPictureIfSettingDisabled()
        destroyPipController()
        guard !isFullscreenActive else {
            fullscreenController?.allowsPictureInPicturePlayback = false
            return
        }
        if playerView.playerLayer.player != nil {
            playerView.playerLayer.player = nil
            detachedLayerForAudioOnlyBackground = true
        }
    }

    private func restoreLayerAfterAudioOnlyBackgroundIfNeeded() {
        guard detachedLayerForAudioOnlyBackground else { return }
        detachedLayerForAudioOnlyBackground = false
        guard !isFullscreenActive, let configuredPlayer else { return }
        attachInlinePlayer(configuredPlayer, forceRefresh: true)
        applyPictureInPictureSetting(destroyControllerIfDisabled: true)
    }

    /// When PiP is off, destroy the controller entirely — leaving `canStart…=false` on a live
    /// controller is not enough; Home from player detail can still open a floating window.
    private func applyPictureInPictureSetting(destroyControllerIfDisabled: Bool) {
        let enabled = PictureInPictureSettings.isEnabled
        pictureInPictureEnabled = enabled
        fullscreenController?.allowsPictureInPicturePlayback = enabled

        if !enabled {
            stopPictureInPictureIfSettingDisabled()
            if destroyControllerIfDisabled {
                destroyPipController()
            }
            return
        }

        ensurePipController()
        if let pip = pipController, #available(iOS 14.2, *) {
            pip.canStartPictureInPictureAutomaticallyFromInline = true
        }
    }

    private func ensurePipController() {
        guard PictureInPictureSettings.isEnabled else { return }
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        if pipController == nil {
            let pip = AVPictureInPictureController(playerLayer: playerView.playerLayer)
            pip?.delegate = self
            if #available(iOS 14.2, *) {
                pip?.canStartPictureInPictureAutomaticallyFromInline = true
            }
            pipController = pip
        }
    }

    private func destroyPipController() {
        guard let pip = pipController else { return }
        if #available(iOS 14.2, *) {
            pip.canStartPictureInPictureAutomaticallyFromInline = false
        }
        if pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        }
        pip.delegate = nil
        pipController = nil
    }

    private func stopPictureInPictureIfSettingDisabled() {
        guard !PictureInPictureSettings.isEnabled else { return }
        if let pip = pipController, pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        }
    }
}

/// Full-screen video using the app player layer and controls, not `AVPlayerViewController`.
private final class CustomFullscreenPlayerController: UIViewController {
    var onDidDismiss: (() -> Void)?
    /// Vertical / square video stays upright; landscape video locks landscape right.
    var preferPortrait = false
    var allowsPictureInPicturePlayback = false {
        didSet {
            guard isViewLoaded, allowsPictureInPicturePlayback != oldValue else { return }
            if allowsPictureInPicturePlayback {
                ensurePipController()
            } else {
                destroyPipController()
            }
        }
    }

    private let playback: PlaybackController
    private let playerView = PlayerLayerView()
    private var chromeHost: UIHostingController<VideoFullscreenChrome>?
    private var pipController: AVPictureInPictureController?
    private var player: AVPlayer?

    init(playback: PlaybackController) {
        self.playback = playback
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func attach(player: AVPlayer) {
        self.player = player
        if isViewLoaded {
            playerView.playerLayer.player = player
        }
    }

    func takePlayer() -> AVPlayer? {
        let current = player
        player = nil
        if isViewLoaded {
            playerView.playerLayer.player = nil
        }
        return current
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        playerView.translatesAutoresizingMaskIntoConstraints = false
        playerView.playerLayer.videoGravity = .resizeAspect
        playerView.playerLayer.player = player
        view.addSubview(playerView)

        let chrome = VideoFullscreenChrome(
            playback: playback,
            progress: playback.progress,
            onClose: { [weak self] in
                self?.dismiss(animated: true)
            },
            onPictureInPicture: { [weak self] in
                self?.togglePictureInPicture()
            }
        )
        let host = UIHostingController(rootView: chrome)
        host.view.backgroundColor = .clear
        host.view.isOpaque = false
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host)
        view.addSubview(host.view)
        host.didMove(toParent: self)
        chromeHost = host

        NSLayoutConstraint.activate([
            playerView.topAnchor.constraint(equalTo: view.topAnchor),
            playerView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            playerView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            playerView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        if allowsPictureInPicturePlayback {
            ensurePipController()
        }
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        preferPortrait ? .portrait : .landscapeRight
    }

    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation {
        preferPortrait ? .portrait : .landscapeRight
    }

    override var shouldAutorotate: Bool { false }

    override var prefersStatusBarHidden: Bool { true }

    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Do NOT use `presentingViewController == nil` — that is true before present
        // and was clearing the inline layer permanently (black canvas, audio still plays).
        guard isBeingDismissed else { return }
        destroyPipController()
        playerView.playerLayer.player = nil
        let callback = onDidDismiss
        onDidDismiss = nil
        callback?()
    }

    private func togglePictureInPicture() {
        guard allowsPictureInPicturePlayback else { return }
        ensurePipController()
        guard let pip = pipController, pip.isPictureInPicturePossible else { return }
        if pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        } else {
            pip.startPictureInPicture()
        }
    }

    private func ensurePipController() {
        guard allowsPictureInPicturePlayback else { return }
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        guard pipController == nil else { return }
        pipController = AVPictureInPictureController(playerLayer: playerView.playerLayer)
    }

    private func destroyPipController() {
        guard let pip = pipController else { return }
        if pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        }
        pipController = nil
    }
}

/// Controls for custom video fullscreen. The picture stays on the controller's player layer.
private struct VideoFullscreenChrome: View {
    @ObservedObject var playback: PlaybackController
    @ObservedObject var progress: PlaybackProgressModel
    var onClose: () -> Void
    var onPictureInPicture: () -> Void

    @State private var overlayVisible = true
    @State private var controlsLocked = false
    @State private var hideTask: Task<Void, Never>?
    @State private var showSpeedSheet = false
    @State private var showEqualizerSheet = false
    @State private var showSleepTimerSheet = false
    @State private var showHLSQualitySheet = false
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var levelHUD: FullscreenLevelHUD?
    @State private var levelOrigin: CGFloat?
    @State private var activeLevel: FullscreenLevelHUD.Kind?
    @State private var hudHideTask: Task<Void, Never>?

    private let overlayAutoHideSeconds: UInt64 = 5_000_000_000
    private var isLandscapeFullscreen: Bool { verticalSizeClass == .compact }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard !controlsLocked else { return }
                        toggleOverlay()
                    }

                if playback.isBuffering, playback.lastError == nil {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .controlSize(.large)
                        .tint(.white)
                        .padding(20)
                        .background(.black.opacity(0.45), in: Circle())
                        .allowsHitTesting(false)
                }

                if overlayVisible, !playback.isBuffering, !controlsLocked {
                    controls
                        .transition(.opacity)
                }

                if let levelHUD {
                    levelHUDView(levelHUD)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .leading) {
                if !controlsLocked {
                    levelZone(.brightness)
                        .frame(width: geo.size.width * 0.26)
                        .padding(.top, 88)
                        .padding(.bottom, 80)
                }
            }
            .overlay(alignment: .trailing) {
                if !controlsLocked {
                    levelZone(.volume)
                        .frame(width: geo.size.width * 0.26)
                        .padding(.top, 88)
                        .padding(.bottom, 80)
                }
            }
            .overlay(alignment: .topLeading) {
                if !controlsLocked {
                    exitButton
                        .padding(.leading, YTLiteLayout.stackLoose)
                        .padding(.top, YTLiteLayout.stackLoose)
                }
            }
            .overlay(alignment: .leading) {
                if controlsLocked || (overlayVisible && !playback.isBuffering) {
                    lockButton
                        .padding(.leading, YTLiteLayout.stackLoose)
                }
            }
        }
        .onAppear { bumpOverlayAutoHide() }
        .onChange(of: playback.isPlaying) { _, playing in
            if playing, !playback.isBuffering { bumpOverlayAutoHide() }
        }
        .onChange(of: playback.isBuffering) { _, buffering in
            if buffering {
                hideTask?.cancel()
                withAnimation(.easeInOut(duration: 0.15)) { overlayVisible = false }
            } else if overlayVisible {
                bumpOverlayAutoHide()
            }
        }
        .onChange(of: playback.playsAudioOnly) { _, audioOnly in
            if audioOnly { onClose() }
        }
        .sheet(isPresented: $showSpeedSheet) {
            SpeedPickerSheet(selected: $playback.playbackSpeed)
                .presentationDetents(isLandscapeFullscreen ? [.height(210)] : [.medium])
                .presentationDragIndicator(isLandscapeFullscreen ? .visible : .automatic)
                .presentationCompactAdaptation(isLandscapeFullscreen ? .none : .automatic)
                .presentationBackground(YTLiteColor.surfaceElevated)
        }
        .sheet(isPresented: $showEqualizerSheet) {
            EqualizerSheet()
                .environmentObject(playback)
                .environmentObject(playback.equalizerStore)
                .presentationDetents(isLandscapeFullscreen ? [.fraction(0.94)] : [.large])
                .presentationDragIndicator(.visible)
                .presentationBackground(YTLiteColor.surfaceElevated)
        }
        .sheet(isPresented: $showSleepTimerSheet) {
            SleepTimerSheet()
                .environmentObject(playback)
                .presentationDetents(isLandscapeFullscreen ? [.height(156)] : [.medium])
                .presentationDragIndicator(isLandscapeFullscreen ? .visible : .automatic)
                .presentationCompactAdaptation(isLandscapeFullscreen ? .none : .automatic)
                .presentationBackground(YTLiteColor.surfaceElevated)
        }
        .sheet(isPresented: $showHLSQualitySheet) {
            HLSQualityPickerSheet()
                .environmentObject(playback)
                .presentationDetents([.medium])
                .presentationBackground(YTLiteColor.surfaceElevated)
        }
    }

    private var exitButton: some View {
        Button(action: onClose) {
            Image(systemName: "chevron.down")
                .font(.body.weight(.semibold))
                .foregroundStyle(YTLiteColor.onMedia)
                .frame(width: 40, height: 40)
                .background(Color.black.opacity(0.5), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L("common.close"))
    }

    private var controls: some View {
        ZStack {
            LinearGradient(
                colors: [Color.black.opacity(0.78), .clear],
                startPoint: .top,
                endPoint: .center
            )
            .allowsHitTesting(false)
            LinearGradient(
                colors: [.clear, Color.black.opacity(0.78)],
                startPoint: .center,
                endPoint: .bottom
            )
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                topBar
                    .padding(.horizontal, YTLiteLayout.stackDefault)
                    .padding(.top, YTLiteLayout.stackDefault)
                Spacer()
                transport
                    .padding(.bottom, YTLiteLayout.stackDefault)
                Spacer()
                if playback.isPlayingHLS {
                    qualityButton
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, YTLiteLayout.stackLoose)
                        .padding(.bottom, 10)
                } else {
                    PlayerOverlayProgress { seconds in
                        playback.seek(to: seconds)
                        bumpOverlayAutoHide()
                    }
                    .environmentObject(progress)
                    .padding(.horizontal, YTLiteLayout.stackLoose)
                    .padding(.bottom, 10)
                }
            }
        }
    }

    private var lockButton: some View {
        Button {
            controlsLocked.toggle()
            if controlsLocked {
                hideTask?.cancel()
                hudHideTask?.cancel()
                levelHUD = nil
                activeLevel = nil
                withAnimation(.easeInOut(duration: 0.15)) { overlayVisible = false }
            } else {
                withAnimation(.easeInOut(duration: 0.15)) { overlayVisible = true }
                bumpOverlayAutoHide()
            }
        } label: {
            Image(systemName: controlsLocked ? "lock.fill" : "lock.open")
                .font(.body.weight(.semibold))
                .foregroundStyle(YTLiteColor.onMedia)
                .frame(width: 40, height: 40)
                .background(Color.black.opacity(0.5), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L(controlsLocked ? "player.fullscreen.unlock" : "player.fullscreen.lock"))
    }

    private func levelZone(_ kind: FullscreenLevelHUD.Kind) -> some View {
        GeometryReader { geo in
            Color.clear
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard !controlsLocked else { return }
                            let distance = hypot(value.translation.width, value.translation.height)
                            guard distance >= 12 else { return }
                            applyLevel(
                                kind,
                                translation: value.translation.height,
                                height: geo.size.height
                            )
                        }
                        .onEnded { value in
                            guard !controlsLocked else { return }
                            let distance = hypot(value.translation.width, value.translation.height)
                            activeLevel = nil
                            levelOrigin = nil
                            if distance < 12 {
                                levelHUD = nil
                                toggleOverlay()
                            } else {
                                scheduleHUDHide()
                            }
                        }
                )
        }
    }

    private func applyLevel(
        _ kind: FullscreenLevelHUD.Kind,
        translation: CGFloat,
        height: CGFloat
    ) {
        if activeLevel != kind {
            activeLevel = kind
            switch kind {
            case .brightness:
                levelOrigin = Self.screenBrightness()
            case .volume:
                levelOrigin = CGFloat(AVAudioSession.sharedInstance().outputVolume)
            }
        }
        let origin = levelOrigin ?? 0
        let next = min(max(origin - translation / max(height, 1), 0), 1)
        switch kind {
        case .brightness:
            Self.setScreenBrightness(next)
        case .volume:
            FullscreenSystemVolume.set(Float(next))
        }
        levelHUD = FullscreenLevelHUD(kind: kind, level: next)
        hudHideTask?.cancel()
    }

    private func scheduleHUDHide() {
        hudHideTask?.cancel()
        hudHideTask = Task {
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.2)) {
                    levelHUD = nil
                }
            }
        }
    }

    private func levelHUDView(_ hud: FullscreenLevelHUD) -> some View {
        HStack(spacing: 8) {
            Image(systemName: hud.symbolName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(YTLiteColor.onMedia)
                .frame(width: 22)
            Capsule()
                .fill(YTLiteColor.onMedia.opacity(0.35))
                .frame(width: 88, height: 4)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(YTLiteColor.accent)
                        .frame(width: max(4, 88 * hud.level), height: 4)
                }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L(hud.kind == .brightness ? "player.fullscreen.brightness" : "player.fullscreen.volume"))
    }

    private static func screenBrightness() -> CGFloat {
        foregroundScreen()?.brightness ?? 0.5
    }

    private static func setScreenBrightness(_ value: CGFloat) {
        foregroundScreen()?.brightness = min(max(value, 0), 1)
    }

    private static func foregroundScreen() -> UIScreen? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return scene?.screen
    }

    private var topBar: some View {
        HStack(spacing: YTLiteLayout.stackDefault) {
            Spacer(minLength: 44)
            HStack(spacing: 0) {
                Button {
                    showSleepTimerSheet = true
                    bumpOverlayAutoHide()
                } label: {
                    Group {
                        if let endsAt = playback.sleepTimerEndsAt {
                            PlayerSleepTimerCountdown(endsAt: endsAt)
                                .environmentObject(progress)
                        } else {
                            Image(systemName: "moon.zzz")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(YTLiteColor.onMedia)
                                .frame(width: 36, height: 36)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("player.sleep_timer"))

                Button {
                    showSpeedSheet = true
                    bumpOverlayAutoHide()
                } label: {
                    Text(PlaybackSpeeds.formatLabel(playback.playbackSpeed))
                        .font(YTLiteType.badge)
                        .foregroundStyle(YTLiteColor.onMedia)
                        .frame(minWidth: 36)
                        .padding(.horizontal, 10)
                        .padding(.vertical, YTLiteLayout.rowVertical)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("player.playback_speed"))

                Button {
                    showEqualizerSheet = true
                    bumpOverlayAutoHide()
                } label: {
                    Image(systemName: "slider.vertical.3")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(
                            playback.equalizerStore.isEnabled ? YTLiteColor.accent : YTLiteColor.onMedia
                        )
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("equalizer.title"))

                AirPlayRoutePicker()
                    .frame(width: 36, height: 36)

                if PictureInPictureSettings.isEnabled {
                    plainIcon("pip.enter") {
                        onPictureInPicture()
                        bumpOverlayAutoHide()
                    }
                }
                plainIcon("arrow.down.right.and.arrow.up.left") {
                    onClose()
                }
            }
            .background(Color.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 20))
        }
    }

    private var transport: some View {
        HStack(spacing: YTLiteLayout.stackTight) {
            if !playback.isPlayingHLS {
                plainIcon("gobackward.15", size: 20) {
                    playback.seekRelative(by: -15)
                    bumpOverlayAutoHide()
                }
            }
            plainIcon("backward.fill", size: 20) {
                playback.playPrevious()
                bumpOverlayAutoHide()
            }
            plainIcon(playback.isPlaying ? "pause.fill" : "play.fill", size: 26) {
                playback.togglePlayPause()
                bumpOverlayAutoHide()
            }
            plainIcon("forward.fill", size: 20) {
                playback.playNext()
                bumpOverlayAutoHide()
            }
            if !playback.isPlayingHLS {
                plainIcon("goforward.30", size: 20) {
                    playback.seekRelative(by: 30)
                    bumpOverlayAutoHide()
                }
            }
        }
        .padding(.horizontal, YTLiteLayout.stackDefault)
        .padding(.vertical, YTLiteLayout.stackTight)
        .background(Color.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 20))
    }

    private var qualityButton: some View {
        Button {
            showHLSQualitySheet = true
            bumpOverlayAutoHide()
        } label: {
            HStack(spacing: 6) {
                if playback.isLoadingHLSVariants && playback.hlsVariants.isEmpty {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(YTLiteColor.onMedia)
                } else {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(YTLiteColor.onMedia)
                    Text(playback.selectedHLSQualityLabel)
                        .font(YTLiteType.badge)
                        .foregroundStyle(YTLiteColor.onMedia)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, YTLiteLayout.rowVertical)
            .background(Color.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 20))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L("player.quality"))
    }

    private func plainIcon(
        _ systemName: String,
        size: CGFloat = 18,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(YTLiteColor.onMedia)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func toggleOverlay() {
        guard !playback.isBuffering else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            overlayVisible.toggle()
        }
        if overlayVisible {
            bumpOverlayAutoHide()
        } else {
            hideTask?.cancel()
        }
    }

    private func bumpOverlayAutoHide() {
        hideTask?.cancel()
        guard playback.isPlaying, !playback.isBuffering else { return }
        hideTask = Task {
            try? await Task.sleep(nanoseconds: overlayAutoHideSeconds)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard !playback.isBuffering else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    overlayVisible = false
                }
            }
        }
    }
}

private struct FullscreenLevelHUD {
    enum Kind {
        case brightness
        case volume
    }

    var kind: Kind
    var level: CGFloat

    var symbolName: String {
        switch kind {
        case .brightness:
            return level > 0.5 ? "sun.max.fill" : "sun.min.fill"
        case .volume:
            if level <= 0.01 { return "speaker.slash.fill" }
            if level < 0.34 { return "speaker.fill" }
            if level < 0.67 { return "speaker.wave.1.fill" }
            return "speaker.wave.2.fill"
        }
    }
}

/// Sets the system output volume from the fullscreen gesture.
@MainActor
private enum FullscreenSystemVolume {
    private static var hiddenVolumeView: MPVolumeView?

    static func set(_ value: Float) {
        let clamped = min(max(value, 0), 1)
        let view = volumeView()
        apply(clamped, on: view)
        DispatchQueue.main.async {
            apply(clamped, on: view)
        }
    }

    private static func apply(_ value: Float, on view: MPVolumeView) {
        view.layoutIfNeeded()
        guard let slider = view.subviews.compactMap({ $0 as? UISlider }).first else { return }
        guard abs(slider.value - value) > 0.004 else { return }
        slider.value = value
    }

    private static func volumeView() -> MPVolumeView {
        if let hiddenVolumeView { return hiddenVolumeView }
        let view = MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 1, height: 1))
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        let host = windows.first(where: \.isKeyWindow) ?? windows.first
        host?.addSubview(view)
        hiddenVolumeView = view
        return view
    }
}

private final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}
