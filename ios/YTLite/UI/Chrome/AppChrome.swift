import SwiftUI

/// Root chrome: bottom tabs on compact width (stock iPhone); sidebar + split only on
/// regular width (iPad, iPhone Duo inner display, wide Split View).
/// Compact path must stay a plain VStack + `MainTabBar` — never wrap iPhone in
/// `NavigationSplitView`, or the sidebar list replaces the normal tab UI.
struct AppChrome<Content: View>: View {
    @Binding var selectedTab: AppTab
    var isAuthenticated: Bool
    var isKeyboardVisible: Bool
    @ViewBuilder var content: () -> Content

    @EnvironmentObject private var playerPresentation: PlayerPresentation
    @EnvironmentObject private var review: ReviewPromptCoordinator
    #if !targetEnvironment(macCatalyst)
    @ObservedObject private var macLink = MacCacheLinkCenter.shared
    @ObservedObject private var macImport = MacSingleImportBoard.shared
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var trackActions: TrackActionPresenter
    @Environment(\.libraryStore) private var libraryStore
    @Environment(\.selectAppTab) private var selectAppTab
    #endif
    /// Height the mini player column reports. Tab content reads it without observing playback.
    @State private var miniPlayerInset: CGFloat = 0
    /// Content area the Mac link button can move inside.
    @State private var linkPadSize: CGSize = .zero
    /// Top-left of the button after the last drag. Nil keeps the default bottom-left spot.
    @State private var linkOrigin: CGPoint?
    /// Finger delta during the current drag. Applied with no animation so the button stays under the finger.
    @State private var linkDrag: CGSize = .zero
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var isRegular: Bool {
        // Size class only — iPhone Duo inner display is regular width (not `.pad`).
        YTLiteAdaptive.isRegularWidth(horizontalSizeClass)
    }

    var body: some View {
        Group {
            if isRegular {
                regularChrome
            } else {
                compactChrome
                    .playerDetailPresentation(isPresented: $playerPresentation.isPresented)
            }
        }
        .onChange(of: playerPresentation.isPresented) { _, presented in
            review.setBusy("player", presented)
            AdSceneLifecycle.setUIBlocked("player_detail", blocked: presented)
            if presented {
                AdSceneLifecycle.onPlayerDetailPresented()
            } else {
                AdSceneLifecycle.cancelPlayStartInterstitial()
                AdSceneLifecycle.cancelPlayerDetailInterstitial()
            }
        }
        .overlay { PlaybackNoticeHost() }
        .onPreferenceChange(MiniPlayerInsetPreference.self) { value in
            guard miniPlayerInset != value else { return }
            miniPlayerInset = value
        }
        #if !targetEnvironment(macCatalyst)
        .overlay {
            if macImport.isPresented {
                MacSingleImportWindow()
            }
        }
        .onChange(of: macImport.importFinished) { _, finished in
            if finished {
                trackActions.notifyListsChanged()
            }
        }
        #endif
        #if !targetEnvironment(macCatalyst)
        .fullScreenCover(isPresented: Binding(
            get: { macLink.showsTransferPage && !playerPresentation.isPresented },
            set: { presented in
                if !presented { macLink.showsTransferPage = false }
            }
        )) {
            MacCacheReceiveSheet {
                trackActions.notifyListsChanged()
            }
            .environmentObject(appModel)
            .environmentObject(trackActions)
            .environment(\.libraryStore, libraryStore)
            .environment(\.selectAppTab, selectAppTab)
        }
        #endif
    }

    private var compactChrome: some View {
        VStack(spacing: 0) {
            macLinkHost(
                content()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(YTLiteColor.background)
            )
                .environment(\.miniPlayerBottomInset, miniPlayerInset)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    AppMiniPlayerColumn(isKeyboardVisible: isKeyboardVisible, docked: false)
                }

            if !isKeyboardVisible {
                MainTabBar(selected: $selectedTab, isAuthenticated: isAuthenticated)
            }
        }
        .coordinateSpace(name: BubbleGuideStore.coordinateSpaceName)
        .bubbleGuideLayer(
            .miniPlayerSwipe,
            text: L("guide.mini_player_swipe"),
            placement: .above,
            isActive: miniPlayerInset > 0 && !playerPresentation.isPresented && !isKeyboardVisible
        )
    }

    private var regularChrome: some View {
        NavigationSplitView {
            NavigationStack {
                AppSidebar(selected: $selectedTab, isAuthenticated: isAuthenticated)
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 300)
        } detail: {
            macLinkHost(
                content()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(YTLiteColor.background)
            )
                .environment(\.miniPlayerBottomInset, miniPlayerInset)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    #if targetEnvironment(macCatalyst)
                    // Keep the bar's space in the column. The visible bar is overlaid
                    // below so a pushed page cannot cover it.
                    Color.clear.frame(height: miniPlayerInset)
                    #else
                    AppMiniPlayerColumn(isKeyboardVisible: isKeyboardVisible, docked: docksMiniPlayer)
                    #endif
                }
                .overlay(alignment: .bottom) {
                    #if targetEnvironment(macCatalyst)
                    AppMiniPlayerColumn(isKeyboardVisible: isKeyboardVisible, docked: false)
                    #endif
                }
                .coordinateSpace(name: BubbleGuideStore.coordinateSpaceName)
                .bubbleGuideLayer(
                    .miniPlayerSwipe,
                    text: L("guide.mini_player_swipe"),
                    placement: .above,
                    isActive: miniPlayerInset > 0 && !playerPresentation.isPresented && !isKeyboardVisible
                )
                .playerDetailPresentation(isPresented: $playerPresentation.isPresented)
        }
        .navigationSplitViewStyle(.balanced)
    }

    private func macLinkHost<V: View>(_ view: V) -> some View {
        view
            .background {
                GeometryReader { geo in
                    Color.clear.preference(key: MacLinkPadSizeKey.self, value: geo.size)
                }
            }
            .onPreferenceChange(MacLinkPadSizeKey.self) { size in
                guard size.width > 1, size.height > 1 else { return }
                linkPadSize = size
                if let origin = linkOrigin {
                    linkOrigin = Self.linkButtonPoint(in: size, origin: origin, translation: .zero)
                }
            }
            .overlay(alignment: .topLeading) { macLinkButton }
    }

    @ViewBuilder
    private var macLinkButton: some View {
        #if targetEnvironment(macCatalyst)
        EmptyView()
        #else
        if !macLink.showsTransferPage, !isKeyboardVisible, !playerPresentation.isPresented, linkPadSize.width > 1 {
            let point = Self.linkButtonPoint(in: linkPadSize, origin: linkOrigin, translation: linkDrag)
            let connected = macLink.isConnected
            Image(systemName: "laptopcomputer")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(connected ? YTLiteColor.onAccent : YTLiteColor.onSurface)
                .frame(width: MacLinkButton.side, height: MacLinkButton.side)
                .background(
                    (connected ? YTLiteColor.accent : YTLiteColor.onSurfaceVariant).opacity(0.82),
                    in: Circle()
                )
                .shadow(color: Color.black.opacity(0.38), radius: 10, x: 0, y: 4)
                .contentShape(Circle())
                .offset(x: point.x, y: point.y)
                .highPriorityGesture(linkDragGesture)
                .accessibilityLabel(L(connected ? "import.mac.link_button" : "import.mac.menu"))
                .accessibilityAddTraits(.isButton)
        }
        #endif
    }

    #if !targetEnvironment(macCatalyst)
    private var linkDragGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    linkDrag = value.translation
                }
            }
            .onEnded { value in
                let distance = hypot(value.translation.width, value.translation.height)
                let dropped = Self.linkButtonPoint(in: linkPadSize, origin: linkOrigin, translation: value.translation)
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    linkDrag = .zero
                    if distance < 8 {
                        macLink.showsTransferPage = true
                    } else {
                        linkOrigin = dropped
                    }
                }
            }
    }
    #endif

    /// Top-left of the 56pt button, kept inside the content pad.
    private static func linkButtonPoint(in size: CGSize, origin: CGPoint?, translation: CGSize) -> CGPoint {
        let maxX = max(MacLinkButton.margin, size.width - MacLinkButton.side - MacLinkButton.margin)
        let maxY = max(MacLinkButton.margin, size.height - MacLinkButton.side - MacLinkButton.margin)
        let base = origin ?? CGPoint(x: MacLinkButton.margin, y: maxY)
        return CGPoint(
            x: min(max(MacLinkButton.margin, base.x + translation.width), maxX),
            y: min(max(MacLinkButton.margin, base.y + translation.height), maxY)
        )
    }

    /// iPad floats a short dock. Mac uses a full-width bar so list rows do not show beside it.
    private var docksMiniPlayer: Bool {
        #if targetEnvironment(macCatalyst)
        false
        #else
        isRegular
        #endif
    }
}

/// Toast and mini player. This is the view that observes playback, so buffering does not rebuild the tabs.
private struct PlaybackNoticeHost: View {
    @EnvironmentObject private var playback: PlaybackController

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .ytLiteToast(playback.playbackNotice, bottomPadding: 120)
    }
}

private struct MiniPlayerInsetPreference: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct AppMiniPlayerColumn: View {
    var isKeyboardVisible: Bool
    var docked: Bool

    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var playerPresentation: PlayerPresentation
    @ObservedObject private var librarySavePrompt = LibrarySavePromptStore.shared
    @Environment(\.displayScale) private var displayScale
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        slot
            .background {
                Color.clear.preference(key: MiniPlayerInsetPreference.self, value: inset)
            }
    }

    @ViewBuilder
    private var slot: some View {
        if showsMiniPlayer {
            VStack(spacing: 0) {
                if showsPlaybackLoginPrompt {
                    PlaybackLoginBanner()
                }
                if showsLibrarySavePrompt {
                    LibrarySavePromptBanner()
                }
                MiniPlayerBar()
            }
            .frame(maxWidth: docked ? YTLiteAdaptive.miniPlayerDockWidth : .infinity)
            .frame(maxWidth: .infinity)
            .padding(.bottom, docked && !isKeyboardVisible ? 8 : 0)
            .opacity(isKeyboardVisible ? 0 : 1)
            .allowsHitTesting(!isKeyboardVisible)
            .accessibilityHidden(isKeyboardVisible)
            .frame(maxHeight: isKeyboardVisible ? 0 : nil)
            .clipped()
        }
    }

    private var showsMiniPlayer: Bool {
        playback.nowPlaying != nil
    }

    private var showsLibrarySavePrompt: Bool {
        guard showsMiniPlayer, !isKeyboardVisible, !playerPresentation.isPresented else { return false }
        guard librarySavePrompt.offerVideoId == playback.nowPlaying?.videoId else { return false }
        return !playback.isFavorite
    }

    private var showsPlaybackLoginPrompt: Bool {
        guard showsMiniPlayer, !isKeyboardVisible, !playerPresentation.isPresented else { return false }
        return playback.needsLoginForPlayback && !playback.isPlaying && !playback.isBuffering
    }

    private var docksMiniPlayer: Bool {
        #if targetEnvironment(macCatalyst)
        false
        #else
        YTLiteAdaptive.isRegularWidth(horizontalSizeClass)
        #endif
    }

    private var inset: CGFloat {
        guard showsMiniPlayer, !isKeyboardVisible else { return 0 }
        let saveBanner = showsLibrarySavePrompt ? LibrarySavePromptBanner.reservedHeight : 0
        let loginBanner = showsPlaybackLoginPrompt ? PlaybackLoginBanner.reservedHeight : 0
        return YTLiteLayout.miniPlayerChromeHeight(displayScale: displayScale)
            + saveBanner
            + loginBanner
            + (docked && docksMiniPlayer ? 8 : 0)
    }
}

// MARK: - Bubble guide (coach marks)

/// Coach-mark tips — one-shot: persisted after dismiss, never shown again.
@MainActor
final class BubbleGuideStore: ObservableObject {
    static let shared = BubbleGuideStore()

    enum ID: String, Hashable {
        case homeFilter = "bubble_guide.home_filter.v1"
        case searchFilter = "bubble_guide.search_filter.v1"
        case miniPlayerSwipe = "bubble_guide.mini_player_swipe.v1"
    }

    enum Placement: Hashable {
        /// Callout below the target (Home / Search filter chips).
        case below
        /// Callout above the target (mini player near the tab bar).
        case above
    }

    /// Named coordinate space shared by `bubbleGuideTarget` + `bubbleGuideLayer`.
    static let coordinateSpaceName = "YTLite.BubbleGuide"

    @Published private(set) var revision = 0
    private var dismissedThisSession: Set<ID> = []

    func isVisible(_ id: ID) -> Bool {
        _ = revision
        if dismissedThisSession.contains(id) { return false }
        return !UserDefaults.standard.bool(forKey: id.rawValue)
    }

    func dismiss(_ id: ID) {
        guard isVisible(id) else { return }
        dismissedThisSession.insert(id)
        UserDefaults.standard.set(true, forKey: id.rawValue)
        revision += 1
    }
}

// MARK: Frame reporting (CGRect in BubbleGuide coordinate space)

private enum MacLinkButton {
    static let side: CGFloat = 56
    static let margin: CGFloat = 16
}

private struct MacLinkPadSizeKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}

private struct BubbleGuideFrameKey: PreferenceKey {
    static var defaultValue: [BubbleGuideStore.ID: CGRect] = [:]

    static func reduce(
        value: inout [BubbleGuideStore.ID: CGRect],
        nextValue: () -> [BubbleGuideStore.ID: CGRect]
    ) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct BubbleGuideCalloutSizeKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}

/// Design-mock callout: accent capsule with caret tip aimed at the target.
/// Arrow sits near the trailing side; body extends left.
struct BubbleGuideCallout: View {
    let text: String
    var placement: BubbleGuideStore.Placement = .below

    static let arrowWidth: CGFloat = 16
    static let arrowHeight: CGFloat = 8
    /// Distance from callout trailing edge to arrow tip (under filter icon).
    static let arrowTipFromTrailing: CGFloat = 22

    private var arrowOnTop: Bool { placement == .below }

    var body: some View {
        Text(text)
            .font(YTLiteType.meta.weight(.semibold))
            .foregroundStyle(YTLiteColor.onAccent)
            .lineLimit(2)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(YTLiteColor.accent, in: Capsule())
            .overlay(alignment: arrowOnTop ? .topTrailing : .bottomTrailing) {
                BubbleGuideArrow()
                    .fill(YTLiteColor.accent)
                    .frame(width: Self.arrowWidth, height: Self.arrowHeight)
                    .rotationEffect(.degrees(arrowOnTop ? 0 : 180))
                    .offset(
                        x: -(Self.arrowTipFromTrailing - Self.arrowWidth / 2),
                        y: arrowOnTop ? -Self.arrowHeight : Self.arrowHeight
                    )
            }
            // Reserve space so the arrow stays inside the view bounds for tip math.
            .padding(.top, arrowOnTop ? Self.arrowHeight : 0)
            .padding(.bottom, arrowOnTop ? 0 : Self.arrowHeight)
            .shadow(color: .black.opacity(0.28), radius: 8, y: 3)
            .fixedSize()
            .accessibilityHidden(true)
            .allowsHitTesting(false)
    }
}

private struct BubbleGuideArrow: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

extension View {
    /// Reports this view's frame in `BubbleGuideStore.coordinateSpaceName`.
    func bubbleGuideTarget(_ id: BubbleGuideStore.ID) -> some View {
        background {
            GeometryReader { geo in
                Color.clear.preference(
                    key: BubbleGuideFrameKey.self,
                    value: [id: geo.frame(in: .named(BubbleGuideStore.coordinateSpaceName))]
                )
            }
        }
    }

    /// Floating callout layer. Apply on an ancestor of the target that also sets
    /// `.coordinateSpace(name: BubbleGuideStore.coordinateSpaceName)`.
    /// Does not consume layout space in the chips row.
    func bubbleGuideLayer(
        _ id: BubbleGuideStore.ID,
        text: String,
        /// Horizontal inset from the target's leading edge to the caret tip
        /// (filter-icon center). `nil` = target midX.
        tipXFromLeading: CGFloat? = nil,
        placement: BubbleGuideStore.Placement = .below,
        isActive: Bool = true
    ) -> some View {
        modifier(
            BubbleGuideLayerModifier(
                id: id,
                text: text,
                tipXFromLeading: tipXFromLeading,
                placement: placement,
                isActive: isActive
            )
        )
    }
}

private struct BubbleGuideLayerModifier: ViewModifier {
    let id: BubbleGuideStore.ID
    let text: String
    let tipXFromLeading: CGFloat?
    let placement: BubbleGuideStore.Placement
    let isActive: Bool
    @ObservedObject private var store = BubbleGuideStore.shared
    @State private var reveal = false
    @State private var targetFrame: CGRect = .null
    @State private var calloutSize: CGSize = .zero

    private var shouldShow: Bool {
        isActive && store.isVisible(id) && reveal && !targetFrame.isNull && targetFrame.width > 0
    }

    func body(content: Content) -> some View {
        content
            .onPreferenceChange(BubbleGuideFrameKey.self) { frames in
                // Clear when the target leaves the tree (e.g. Search leaves results).
                targetFrame = frames[id] ?? .null
            }
            .overlay(alignment: .topLeading) {
                if shouldShow {
                    let tipX = targetFrame.minX + (tipXFromLeading ?? targetFrame.width / 2)
                    let tipY = placement == .below ? targetFrame.maxY : targetFrame.minY
                    BubbleGuideCallout(text: text, placement: placement)
                        .background {
                            GeometryReader { geo in
                                Color.clear.preference(
                                    key: BubbleGuideCalloutSizeKey.self,
                                    value: geo.size
                                )
                            }
                        }
                        .onPreferenceChange(BubbleGuideCalloutSizeKey.self) { calloutSize = $0 }
                        // Pin callout so the arrow tip lands on (tipX, tipY).
                        .offset(
                            x: tipX - max(calloutSize.width, 1) + BubbleGuideCallout.arrowTipFromTrailing,
                            y: placement == .below
                                ? tipY
                                : tipY - max(calloutSize.height, 1)
                        )
                        .opacity(calloutSize == .zero ? 0 : 1)
                        .transition(
                            .opacity.combined(
                                with: .scale(
                                    scale: 0.92,
                                    anchor: placement == .below ? .topTrailing : .bottomTrailing
                                )
                            )
                        )
                        .allowsHitTesting(false)
                }
            }
            .onAppear {
                scheduleRevealIfNeeded()
            }
            .onChange(of: isActive) { _, active in
                if active {
                    scheduleRevealIfNeeded()
                } else {
                    reveal = false
                }
            }
            .onChange(of: store.revision) { _, _ in
                if !store.isVisible(id) {
                    reveal = false
                }
            }
    }

    private func scheduleRevealIfNeeded() {
        guard store.isVisible(id) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
            guard store.isVisible(id) else { return }
            withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) {
                reveal = true
            }
        }
    }
}
