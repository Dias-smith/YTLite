import SwiftUI
import UIKit

// MARK: - Color (driven by ThemeStore.activePalette)

enum YTLiteColor {
    private static var p: ThemePalette { ThemeRuntime.activePalette }

    static var accent: Color { p.accent.color }
    static var accentDeep: Color { p.accentDeep.color }
    static var background: Color { p.background.color }
    static var surface: Color { p.surface.color }
    static var surfaceElevated: Color { p.surfaceElevated.color }
    static var surfaceChip: Color { p.surfaceChip.color }
    static var surfaceVariant: Color { p.surfaceVariant.color }
    static var onSurface: Color { p.onSurface.color }
    static var onSurfaceVariant: Color { p.onSurfaceVariant.color }
    static var feedMeta: Color { p.feedMeta.color }
    /// Legacy Google blue — prefer `accent` for primary CTAs.
    static let signInBlue = Color(red: 0.024, green: 0.373, blue: 0.831) // #065FD4
    static var miniPlayer: Color { p.miniPlayer.color }
    static var miniProgress: Color { p.miniProgress.color }
    static var miniProgressTrack: Color { p.miniProgressTrack.color }
    static var miniMeta: Color { p.miniMeta.color }
    static var tabBar: Color { p.tabBar.color }
    static var danger: Color { p.danger.color }
    static var onAccent: Color { p.onAccent.color }
    /// Icons / labels drawn on video, photos, or dimmed media overlays (always light).
    static let onMedia = Color.white
    static let onMediaMuted = Color.white.opacity(0.78)
    static var chromeDivider: Color { p.chromeDivider.color }
    static var searchField: Color { p.searchField.color }
}

// MARK: - Typography (SF semantic tokens)

enum YTLiteType {
    /// Library / Subs page headers (~22)
    static let pageTitle = Font.title2.bold()
    /// Section headers e.g. "Recent searches" (~17 semibold)
    static let sectionTitle = Font.headline
    /// List / card primary titles (~15 semibold)
    static let rowTitle = Font.subheadline.weight(.semibold)
    /// Compact row title when slightly lighter weight is needed
    static let rowTitleMedium = Font.subheadline.weight(.medium)
    /// Body copy (~15 regular)
    static let body = Font.subheadline
    /// Secondary meta: channel, views (~12)
    static let meta = Font.system(size: 12, weight: .regular)
    /// Home feed large-card title (catalog-like ~14 semibold)
    static let feedTitle = Font.system(size: 14, weight: .semibold)
    /// Home feed meta under title (~12)
    static let feedMeta = Font.system(size: 12, weight: .regular)
    /// Chip / filter / inline button label
    static let label = Font.subheadline
    /// Chip selected emphasis
    static let labelEmphasized = Font.subheadline.weight(.semibold)
    /// Bottom tab labels
    static let tabLabel = Font.caption2
    static let tabLabelSelected = Font.caption2.weight(.semibold)
    /// Duration badge
    static let badge = Font.caption2.weight(.semibold)
    /// Caption-sized action text under icons
    static let iconCaption = Font.caption2
    /// Empty-state / hero supporting
    static let emptyTitle = Font.title3.weight(.bold)
}

// MARK: - Layout

enum YTLiteLayout {
    static let screenPadding: CGFloat = 16
    static let rowVertical: CGFloat = 8
    static let sectionGap: CGFloat = 24
    static let stackTight: CGFloat = 4
    static let stackDefault: CGFloat = 8
    static let stackLoose: CGFloat = 12
    static let chipHorizontal: CGFloat = 14
    static let chipVertical: CGFloat = 8
    static let chipRadius: CGFloat = 20
    static let cardRadius: CGFloat = 10
    static let thumbRadius: CGFloat = 8
    static let searchThumbWidth: CGFloat = 112
    static let searchThumbHeight: CGFloat = 63
    static let feedThumbHeight: CGFloat = 200
    static let feedThumbHorizontal: CGFloat = 12
    static let feedThumbRadius: CGFloat = 12
    static let feedAvatar: CGFloat = 36
    static let feedInfoHorizontal: CGFloat = 12
    static let feedInfoTop: CGFloat = 12
    static let feedInfoBottom: CGFloat = 14
    static let feedAvatarTextGap: CGFloat = 12
    static let feedTitleMetaGap: CGFloat = 8
    static let feedTitleLineSpacing: CGFloat = 4
    static let feedDurationInset: CGFloat = 8
    static let miniThumb: CGFloat = 40
    /// Android `MiniPlayerBarHeight`
    static let miniBarHeight: CGFloat = 56
    /// Android mini media 16:9 slot (height fills bar → width ≈ 99).
    static let miniMediaAspect: CGFloat = 16.0 / 9.0
    static let miniProgressHeight: CGFloat = 2
    static let miniControlSize: CGFloat = 48
    /// 1pt hairline in the current display scale (avoid `UIScreen.main` for Duo).
    static func hairlineHeight(displayScale: CGFloat) -> CGFloat {
        1 / max(displayScale, 1)
    }

    /// Mini player chrome above tab content (bar + progress + hairline divider).
    static func miniPlayerChromeHeight(displayScale: CGFloat) -> CGFloat {
        miniBarHeight + miniProgressHeight + hairlineHeight(displayScale: displayScale)
    }
    static let channelAvatar: CGFloat = 56
}

// MARK: - Shared components

struct YTLiteChip: View {
    let title: String
    var selected: Bool = false
    var action: () -> Void = {}

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(selected ? YTLiteType.labelEmphasized : YTLiteType.label)
                .foregroundStyle(selected ? YTLiteColor.onAccent : YTLiteColor.onSurface)
                .padding(.horizontal, YTLiteLayout.chipHorizontal)
                .padding(.vertical, YTLiteLayout.chipVertical)
                .background(
                    Capsule()
                        .fill(selected ? YTLiteColor.accent : YTLiteColor.surfaceChip)
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// Playlist or album size shown on the cover, such as "98 videos".
enum CollectionCountText {
    static func label(from raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let compact = raw.filter { !$0.isWhitespace }
        if compact.allSatisfy({ $0.isNumber || $0 == "," || $0 == "." }),
           let count = Int(raw.filter(\.isNumber)),
           count > 0
        {
            return Lf("common.n_songs", count)
        }
        return raw
    }
}

struct CollectionCountBadge: View {
    let text: String

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "list.bullet")
                .font(.system(size: 8, weight: .bold))
            Text(text)
                .font(YTLiteType.badge)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .foregroundStyle(Color.white)
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(Color.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}

struct DurationBadge: View {
    let text: String
    var body: some View {
        Text(text)
            .font(YTLiteType.badge)
            .foregroundStyle(Color.white)
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: true)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 4))
    }
}

struct LiveBadge: View {
    var body: some View {
        Text("LIVE")
            .font(YTLiteType.badge)
            .foregroundStyle(Color.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.red, in: RoundedRectangle(cornerRadius: 4))
            .accessibilityLabel(L("a11y.live"))
    }
}

/// Shared video cover with optional duration badge at bottom-trailing.
struct VideoThumbnail: View {
    let url: URL?
    var durationText: String? = nil
    var width: CGFloat? = nil
    var height: CGFloat
    var cornerRadius: CGFloat = YTLiteLayout.thumbRadius
    var badgePadding: CGFloat = 4
    var contentMode: ContentMode = .fill

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            RemoteImage(
                url: url,
                contentMode: contentMode,
                maxPointSize: max(width ?? height, height)
            )
                .frame(width: width, height: height)
                .frame(maxWidth: width == nil ? .infinity : width)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius))

            if let durationText, !durationText.isEmpty {
                DurationBadge(text: durationText)
                    .padding(badgePadding)
            }
        }
        .frame(width: width, height: height)
        .frame(maxWidth: width == nil ? .infinity : width)
    }
}

struct SectionHeaderRow: View {
    let title: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        HStack {
            Text(title)
                .font(YTLiteType.sectionTitle)
                .foregroundStyle(YTLiteColor.onSurface)
            Spacer()
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .font(YTLiteType.labelEmphasized)
                    .foregroundStyle(YTLiteColor.accent)
            }
        }
    }
}

/// Download control that sits immediately to the left of a song's rich-menu button.
/// iPhone renders only the menu.
struct MacSongSaveSlot<Menu: View>: View {
    let videoId: String
    var thumbnailURL: URL? = nil
    var isLive: Bool = false
    @ViewBuilder var menu: () -> Menu

    var body: some View {
        HStack(spacing: 2) {
            #if targetEnvironment(macCatalyst)
            MacSongSaveButton(videoId: videoId, thumbnailURL: thumbnailURL, isLive: isLive)
            #endif
            menu()
        }
    }
}

#if targetEnvironment(macCatalyst)
struct MacSongSaveButton: View {
    let videoId: String
    var thumbnailURL: URL? = nil
    var isLive: Bool = false
    var side: CGFloat = 28
    var iconPointSize: CGFloat = 16
    /// Action-bar layout: icon above a caption, same width as Like / Save.
    var labeled: Bool = false

    var body: some View {
        MacSongSaveButtonGate(
            videoId: videoId,
            thumbnailURL: thumbnailURL,
            isLive: isLive,
            side: side,
            iconPointSize: iconPointSize,
            labeled: labeled
        )
    }
}

private struct MacSongSaveButtonGate: View {
    let videoId: String
    var thumbnailURL: URL?
    var isLive: Bool
    var side: CGFloat
    var iconPointSize: CGFloat
    var labeled: Bool
    @ObservedObject private var song: MacSaveSongState
    @Environment(\.libraryStore) private var libraryStore

    init(
        videoId: String,
        thumbnailURL: URL?,
        isLive: Bool,
        side: CGFloat,
        iconPointSize: CGFloat,
        labeled: Bool
    ) {
        self.videoId = videoId
        self.thumbnailURL = thumbnailURL
        self.isLive = isLive
        self.side = side
        self.iconPointSize = iconPointSize
        self.labeled = labeled
        _song = ObservedObject(wrappedValue: MacSavedMediaIndex.shared.songState(videoId: videoId))
    }

    var body: some View {
        EquatableView(content: MacSongSaveButtonFace(
            videoId: videoId,
            thumbnailURL: thumbnailURL,
            isLive: isLive,
            side: side,
            iconPointSize: iconPointSize,
            labeled: labeled,
            fraction: song.fraction,
            savedInIndex: song.saved,
            queued: song.queued,
            stalled: song.stalled,
            localAudioEpoch: libraryStore?.localAudioEpoch ?? 0
        ))
    }
}

private struct MacSongSaveButtonFace: View, Equatable {
    let videoId: String
    var thumbnailURL: URL?
    var isLive: Bool
    var side: CGFloat
    var iconPointSize: CGFloat
    var labeled: Bool
    var fraction: Double?
    var savedInIndex: Bool
    var queued: Bool
    var stalled: Bool
    var localAudioEpoch: Int
    @Environment(\.libraryStore) private var libraryStore
    @Environment(\.playbackCatalog) private var playbackCatalog

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.videoId == rhs.videoId
            && lhs.thumbnailURL == rhs.thumbnailURL
            && lhs.isLive == rhs.isLive
            && lhs.side == rhs.side
            && lhs.iconPointSize == rhs.iconPointSize
            && lhs.labeled == rhs.labeled
            && lhs.fraction == rhs.fraction
            && lhs.savedInIndex == rhs.savedInIndex
            && lhs.queued == rhs.queued
            && lhs.stalled == rhs.stalled
            && lhs.localAudioEpoch == rhs.localAudioEpoch
    }

    /// Files already on this Mac: local imports and tracks brought in from another source.
    private var isImported: Bool {
        if LocalTrackID.isLocal(videoId) { return true }
        return libraryStore?.track(id: videoId)?.isImportedLocally == true
    }

    var body: some View {
        if labeled {
            labeledBody
        } else {
            compactBody
        }
    }

    @ViewBuilder
    private var compactBody: some View {
        if videoId.isEmpty {
            EmptyView()
        } else if isSaved {
            Image(systemName: "checkmark")
                .font(.system(size: max(13, iconPointSize * 0.8), weight: .bold))
                .foregroundStyle(Color.green)
                .frame(width: side, height: side)
                .accessibilityHidden(true)
        } else if isLive {
            Color.clear.frame(width: side, height: side)
        } else if let fraction, !queued {
            MacSaveProgressControl(
                fraction: fraction,
                stalled: stalled,
                diameter: side,
                inset: max(0, (side - iconPointSize - 2) / 2),
                onCancel: cancelDownload
            )
        } else {
            Button(action: startDownload) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: iconPointSize, weight: .semibold))
                    .foregroundStyle(YTLiteColor.onSurfaceVariant)
                    .frame(width: side, height: side)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(L("mac.save.download"))
        }
    }

    @ViewBuilder
    private var labeledBody: some View {
        if videoId.isEmpty || isLive {
            EmptyView()
        } else if isSaved {
            labeledColumn(tint: .green) {
                Image(systemName: "checkmark")
                    .font(.body.weight(.bold))
            }
            .accessibilityLabel(L("mac.save.download"))
        } else if let fraction {
            labeledColumn(tint: YTLiteColor.onSurface) {
                MacSaveProgressControl(
                    fraction: fraction,
                    stalled: stalled,
                    diameter: 22,
                    inset: 1,
                    onCancel: cancelDownload
                )
            }
        } else {
            Button(action: startDownload) {
                labeledColumn(tint: YTLiteColor.onSurface) {
                    Image(systemName: "arrow.down.circle")
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("mac.save.download"))
        }
    }

    private var isSaved: Bool {
        isImported || savedInIndex
    }

    private func labeledColumn<Icon: View>(tint: Color, @ViewBuilder icon: () -> Icon) -> some View {
        VStack(spacing: 6) {
            icon()
            Text(L("mac.save.download"))
                .font(YTLiteType.iconCaption)
        }
        .foregroundStyle(tint)
        .frame(maxWidth: .infinity)
    }

    private func cancelDownload() {
        MacSongSaveDownloads.cancel(videoId: videoId)
    }

    private func startDownload() {
        playbackCatalog.downloadToMac(
            videoId: videoId,
            thumbnailURL: thumbnailURL,
            libraryStore: libraryStore
        )
    }
}

/// Progress ring. A tap cancels only after byte progress has stopped.
private struct MacSaveProgressControl: View {
    let fraction: Double
    let stalled: Bool
    var diameter: CGFloat
    var inset: CGFloat = 5
    let onCancel: () -> Void

    var body: some View {
        Button {
            if stalled {
                onCancel()
            }
        } label: {
            MacSaveProgressRing(fraction: fraction, inset: inset)
                .frame(width: diameter, height: diameter)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(L("mac.save.download"))
    }
}

private struct MacSaveProgressRing: View {
    let fraction: Double
    var inset: CGFloat = 5

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.green.opacity(0.22), lineWidth: 2.5)
            Circle()
                .trim(from: 0, to: max(0.04, min(1, fraction)))
                .stroke(Color.green, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .padding(inset)
    }
}
#endif

/// Subtitle under a song title. Offline songs (imported or fully saved) lead with an airplane.
struct SongSubtitleLine: View {
    let videoId: String
    let text: String
    var font: Font = YTLiteType.meta
    var color: Color = YTLiteColor.onSurfaceVariant
    var lineLimit: Int = 1
    var fillsWidth: Bool = false

    var body: some View {
        #if targetEnvironment(macCatalyst)
        MacSavedSubtitleLine(
            videoId: videoId,
            text: text,
            font: font,
            color: color,
            lineLimit: lineLimit,
            fillsWidth: fillsWidth
        )
        #else
        PhoneSubtitleLine(
            videoId: videoId,
            text: text,
            font: font,
            color: color,
            lineLimit: lineLimit,
            fillsWidth: fillsWidth
        )
        #endif
    }
}

/// Reads the local-file set. `localAudioEpoch` is the only signal that the set changed.
private struct PhoneSubtitleLine: View {
    let videoId: String
    let text: String
    var font: Font
    var color: Color
    var lineLimit: Int
    var fillsWidth: Bool

    @Environment(\.libraryStore) private var libraryStore
    @ObservedObject private var phoneSave = PhoneOnlineSaveIndex.shared

    var body: some View {
        let _ = libraryStore?.localAudioEpoch
        let offline = libraryStore?.hasLocalAudioFile(videoId: videoId) == true
        SongSubtitleBody(
            showsAirplane: offline,
            showsReplayDot: !offline && phoneSave.contains(videoId),
            text: text,
            font: font,
            color: color,
            lineLimit: lineLimit,
            fillsWidth: fillsWidth
        )
    }
}

#if targetEnvironment(macCatalyst)
/// Membership of this id only. Download progress does not redraw the subtitle.
private struct MacSavedSubtitleLine: View {
    let videoId: String
    let text: String
    var font: Font
    var color: Color
    var lineLimit: Int
    var fillsWidth: Bool

    @Environment(\.libraryStore) private var libraryStore
    @ObservedObject private var song: MacSaveSongState

    init(
        videoId: String,
        text: String,
        font: Font,
        color: Color,
        lineLimit: Int,
        fillsWidth: Bool
    ) {
        self.videoId = videoId
        self.text = text
        self.font = font
        self.color = color
        self.lineLimit = lineLimit
        self.fillsWidth = fillsWidth
        _song = ObservedObject(wrappedValue: MacSavedMediaIndex.shared.songState(videoId: videoId))
    }

    var body: some View {
        let _ = libraryStore?.localAudioEpoch
        let offline = libraryStore?.hasLocalAudioFile(videoId: videoId) == true
        let saved = song.saved
        EquatableView(content: SongSubtitleBody(
            showsAirplane: saved || offline,
            showsReplayDot: false,
            text: text,
            font: font,
            color: color,
            lineLimit: lineLimit,
            fillsWidth: fillsWidth
        ))
    }
}
#endif

private struct SongSubtitleBody: View, Equatable {
    let showsAirplane: Bool
    var showsReplayDot: Bool = false
    let text: String
    var font: Font
    var color: Color
    var lineLimit: Int
    var fillsWidth: Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.showsAirplane == rhs.showsAirplane
            && lhs.showsReplayDot == rhs.showsReplayDot
            && lhs.text == rhs.text
            && lhs.font == rhs.font
            && lhs.color == rhs.color
            && lhs.lineLimit == rhs.lineLimit
            && lhs.fillsWidth == rhs.fillsWidth
    }

    var body: some View {
        if showsAirplane || showsReplayDot || !text.isEmpty {
            HStack(alignment: .center, spacing: 4) {
                if showsAirplane {
                    Image(systemName: "airplane")
                        .font(font)
                        .foregroundStyle(color)
                        .fixedSize()
                        .accessibilityLabel(L("song.offline_available"))
                }
                if !text.isEmpty {
                    Text(text)
                        .font(font)
                        .foregroundStyle(color)
                        .lineLimit(lineLimit)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: fillsWidth ? .infinity : nil, alignment: .leading)
                }
                if showsReplayDot {
                    Circle()
                        .fill(color.opacity(0.45))
                        .frame(width: 4, height: 4)
                        .accessibilityHidden(true)
                }
            }
        }
    }
}

struct FeedVideoCard: View {
    let item: VideoItem
    var onTap: (() -> Void)? = nil
    var onMore: (() -> Void)? = nil
    /// Tighter horizontal padding for multi-column grids on iPad.
    var compact: Bool = false

    private var thumbHorizontal: CGFloat {
        compact ? 4 : YTLiteLayout.feedThumbHorizontal
    }

    private var infoHorizontal: CGFloat {
        compact ? 4 : YTLiteLayout.feedInfoHorizontal
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .bottomTrailing) {
                RemoteImage(url: item.thumbnailURL, maxPointSize: 420)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()

                if let durationText = item.durationText, !durationText.isEmpty {
                    DurationBadge(text: durationText)
                        .padding(YTLiteLayout.feedDurationInset)
                }

                if item.isLive {
                    LiveBadge()
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(YTLiteLayout.feedDurationInset)
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: YTLiteLayout.feedThumbRadius, style: .continuous))
            .padding(.horizontal, thumbHorizontal)
            .contentShape(Rectangle())
            .onTapGesture { onTap?() }
            .accessibilityHidden(true)

            HStack(alignment: .top, spacing: YTLiteLayout.feedAvatarTextGap) {
                Button {
                    onTap?()
                } label: {
                    HStack(alignment: .top, spacing: YTLiteLayout.feedAvatarTextGap) {
                        feedAvatar

                        VStack(alignment: .leading, spacing: YTLiteLayout.feedTitleMetaGap) {
                            Text(item.title)
                                .font(YTLiteType.feedTitle)
                                .foregroundStyle(YTLiteColor.onSurface)
                                .lineLimit(2)
                                .lineSpacing(YTLiteLayout.feedTitleLineSpacing)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            SongSubtitleLine(
                                videoId: item.videoId,
                                text: item.feedMetaLine,
                                font: YTLiteType.feedMeta,
                                color: YTLiteColor.feedMeta,
                                lineLimit: 2,
                                fillsWidth: true
                            )
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .playableSongAccessibility(
                    title: item.title,
                    artist: item.channelName,
                    duration: item.durationText,
                    isLive: item.isLive
                )

                MacSongSaveSlot(
                    videoId: item.videoId,
                    thumbnailURL: item.thumbnailURL,
                    isLive: item.isLive
                ) {
                    Button {
                        onMore?()
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(YTLiteColor.onSurfaceVariant)
                            .rotationEffect(.degrees(90))
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(L("common.more"))
                }
            }
            .padding(.horizontal, infoHorizontal)
            .padding(.top, YTLiteLayout.feedInfoTop)
            .padding(.bottom, YTLiteLayout.feedInfoBottom)
        }
        // Keep clear so the shared app wallpaper shows between / around feed rows.
        .background(Color.clear)
    }

    private var feedAvatar: some View {
        FeedChannelAvatar(
            url: item.channelAvatarURL,
            channelName: item.channelName,
            size: YTLiteLayout.feedAvatar
        )
    }
}

/// Channel avatar with letter fallback when URL is missing or image fails to load.
struct FeedChannelAvatar: View {
    let url: URL?
    let channelName: String
    var size: CGFloat = YTLiteLayout.feedAvatar

    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    YTLiteColor.surfaceVariant
                    Text(String(channelName.prefix(1)).uppercased())
                        .font(.system(size: size * 0.39, weight: .semibold))
                        .foregroundStyle(YTLiteColor.onSurface)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .task(id: "\(url?.absoluteString ?? "")|\(Int(displayScale * 100))") {
            await load()
        }
    }

    private func load() async {
        image = nil
        guard let url else { return }
        let maxPx = max(1, Int(size * displayScale))
        if let mem = ImageStore.shared.memoryHit(url, maxPixelSize: maxPx) {
            image = mem
            return
        }
        let loaded = await ImageStore.shared.image(for: url, maxPixelSize: maxPx)
        guard !Task.isCancelled else { return }
        image = loaded
    }
}

/// Recycled vertical track list that skips redraws when only `PlaybackController` publishes.
/// Bump `tracksVersion` whenever `tracks` content changes.
struct MediaTracksListPane: View, Equatable {
    let tracks: [VideoItem]
    let tracksVersion: Int
    var emptyTitle: String = L("common.no_videos")
    var emptySystemImage: String = "play.slash"
    var emptyDescription: String = ""
    let onPlay: (Int) -> Void
    var onMore: ((VideoItem) -> Void)? = nil

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.tracksVersion == rhs.tracksVersion
            && lhs.emptyTitle == rhs.emptyTitle
            && lhs.emptyDescription == rhs.emptyDescription
    }

    var body: some View {
        if tracks.isEmpty {
            ContentUnavailableView(
                emptyTitle,
                systemImage: emptySystemImage,
                description: emptyDescription.isEmpty ? nil : Text(emptyDescription)
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(Array(tracks.enumerated()), id: \.element.videoId) { index, item in
                    Group {
                        #if targetEnvironment(macCatalyst)
                        MacMediaTrackRow(
                            index: index,
                            item: item,
                            onPlay: { onPlay(index) },
                            onMore: onMore
                        )
                        #else
                        FeedVideoCard(
                            item: item,
                            onTap: { onPlay(index) },
                            onMore: onMore.map { handler in { handler(item) } }
                        )
                        #endif
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                    .listRowBackground(YTLiteColor.background)
                    .listRowSeparator(.hidden)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(YTLiteColor.background)
        }
    }
}

#if targetEnvironment(macCatalyst)
/// Compact stand-in for the full-width feed card on Mac track lists.
private struct MacMediaTrackRow: View {
    let index: Int
    let item: VideoItem
    let onPlay: () -> Void
    var onMore: ((VideoItem) -> Void)?

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onPlay) {
                HStack(spacing: 12) {
                    Text("\(index + 1)")
                        .font(YTLiteType.meta)
                        .monospacedDigit()
                        .foregroundStyle(YTLiteColor.onSurfaceVariant)
                        .frame(width: 28, alignment: .trailing)
                    VideoThumbnail(
                        url: item.thumbnailURL,
                        durationText: nil,
                        width: 48,
                        height: 48,
                        cornerRadius: 4,
                        badgePadding: 0
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                            .font(YTLiteType.rowTitleMedium)
                            .foregroundStyle(YTLiteColor.onSurface)
                            .lineLimit(1)
                        SongSubtitleLine(
                            videoId: item.videoId,
                            text: subtitle,
                            font: YTLiteType.meta,
                            color: YTLiteColor.onSurfaceVariant
                        )
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .playableSongAccessibility(
                title: item.title,
                artist: item.channelName,
                duration: item.durationText,
                isLive: item.isLive
            )

            if let onMore {
                MacSongSaveSlot(
                    videoId: item.videoId,
                    thumbnailURL: item.thumbnailURL,
                    isLive: item.isLive
                ) {
                    Button {
                        onMore(item)
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(YTLiteColor.onSurfaceVariant)
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(L("common.more"))
                }
            } else {
                MacSongSaveButton(
                    videoId: item.videoId,
                    thumbnailURL: item.thumbnailURL,
                    isLive: item.isLive
                )
            }
        }
        .padding(.horizontal, YTLiteLayout.screenPadding)
        .padding(.vertical, 6)
    }

    private var subtitle: String {
        let artist = item.channelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let duration = item.durationText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !artist.isEmpty, !duration.isEmpty { return "\(artist) • \(duration)" }
        if !artist.isEmpty { return artist }
        return duration
    }
}
#endif

/// VoiceOver helpers. Announcements are skipped when VoiceOver is off.
enum YTLiteAccessibility {
    static func announce(_ message: String) {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, UIAccessibility.isVoiceOverRunning else { return }
        UIAccessibility.post(notification: .announcement, argument: text)
    }

    static func restoreFocus() {
        guard UIAccessibility.isVoiceOverRunning else { return }
        UIAccessibility.post(notification: .screenChanged, argument: nil)
    }

    static func songLabel(
        title: String,
        artist: String? = nil,
        duration: String? = nil,
        isLive: Bool = false
    ) -> String {
        var parts: [String] = []
        if isLive {
            parts.append(L("a11y.live"))
        }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            parts.append(trimmedTitle)
        }
        if let artist {
            let trimmedArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedArtist.isEmpty {
                parts.append(trimmedArtist)
            }
        }
        if let duration {
            let trimmedDuration = duration.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedDuration.isEmpty {
                parts.append(trimmedDuration)
            }
        }
        return parts.joined(separator: ", ")
    }

    static func formatClock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }
}

private struct PlayableSongAccessibilityModifier: ViewModifier {
    let label: String
    var moreAction: (() -> Void)?

    func body(content: Content) -> some View {
        content
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(label)
            .modifier(OptionalNamedAccessibilityAction(name: L("common.more"), action: moreAction))
    }
}

private struct OptionalNamedAccessibilityAction: ViewModifier {
    let name: String
    var action: (() -> Void)?

    func body(content: Content) -> some View {
        if let action {
            content.accessibilityAction(named: Text(name), action)
        } else {
            content
        }
    }
}

extension View {
    /// Combine a song row into one VoiceOver element. Nested more buttons need `moreAction`.
    func playableSongAccessibility(
        title: String,
        artist: String? = nil,
        duration: String? = nil,
        isLive: Bool = false,
        moreAction: (() -> Void)? = nil
    ) -> some View {
        modifier(
            PlayableSongAccessibilityModifier(
                label: YTLiteAccessibility.songLabel(
                    title: title,
                    artist: artist,
                    duration: duration,
                    isLive: isLive
                ),
                moreAction: moreAction
            )
        )
    }
}
