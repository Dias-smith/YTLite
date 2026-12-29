import AVFoundation
import CoreImage.CIFilterBuiltins
import Network
import ObjectiveC
import SwiftUI
import UIKit

struct WiFiImportSheet: View {
    var onImported: () -> Void

    @Environment(\.libraryStore) private var store
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var server = WiFiImportServer.shared
    @State private var message: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: 20) {
                        Text(L("import.wifi.hint"))
                            .font(YTLiteType.body)
                            .foregroundStyle(YTLiteColor.onSurfaceVariant)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)

                        if server.isRunning {
                            Text(L("import.wifi.running"))
                                .font(YTLiteType.meta)
                                .foregroundStyle(YTLiteColor.accent)
                        }

                        if let url = server.listenURL {
                            Text(url.absoluteString)
                                .font(YTLiteType.sectionTitle)
                                .foregroundStyle(YTLiteColor.onSurface)
                                .textSelection(.enabled)
                                .contextMenu {
                                    Button(L("import.wifi.copy")) {
                                        UIPasteboard.general.string = url.absoluteString
                                    }
                                }
                            if let qr = mixtubeQRImage(for: url.absoluteString) {
                                Image(uiImage: qr)
                                    .interpolation(.none)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 200, height: 200)
                                    .padding()
                                    .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
                            }
                            Button(L("import.wifi.copy")) {
                                UIPasteboard.general.string = url.absoluteString
                            }
                            .font(YTLiteType.labelEmphasized)
                            .foregroundStyle(YTLiteColor.accent)
                        } else if let err = server.lastError {
                            Text(err)
                                .foregroundStyle(.red)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal)
                            Button(L("import.wifi.retry")) {
                                server.start()
                            }
                            .font(YTLiteType.labelEmphasized)
                            .foregroundStyle(YTLiteColor.accent)
                        } else if server.isRunning {
                            ProgressView()
                            Text(L("import.wifi.waiting_ip"))
                                .font(YTLiteType.meta)
                                .foregroundStyle(YTLiteColor.onSurfaceVariant)
                        }

                        Text(Lf("import.wifi.imported_count", server.importedCount))
                            .font(YTLiteType.meta)
                            .foregroundStyle(YTLiteColor.onSurfaceVariant)

                        if server.failedCount > 0 {
                            Text(Lf("import.wifi.failed_count", server.failedCount))
                                .font(YTLiteType.meta)
                                .foregroundStyle(YTLiteColor.onSurfaceVariant)
                        }

                        if let message {
                            Text(message)
                                .font(YTLiteType.meta)
                                .foregroundStyle(.red)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 24)
                    .padding(.bottom, 16)
                }

                YTLiteSheetPrimaryButton(title: L("import.wifi.close_stop")) {
                    closeAndStop()
                }
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .ytLiteAppBackground()
            .navigationBarHidden(true)
            .safeAreaInset(edge: .top, spacing: 0) {
                Text(L("import.source.wifi"))
                    .font(YTLiteType.sectionTitle)
                    .foregroundStyle(YTLiteColor.onSurface)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .interactiveDismissDisabled(true)
            .onAppear {
                message = nil
                server.onFileReceived = { data, filename in
                    guard let store else { return false }
                    let ext = (filename as NSString).pathExtension
                    do {
                        _ = try await ImportIngestService.shared.ingestData(
                            data,
                            fileExtension: ext.isEmpty ? "mp3" : ext,
                            fileName: filename,
                            sourceKind: .wifi,
                            store: store
                        )
                        message = nil
                        onImported()
                        return true
                    } catch {
                        message = error.localizedDescription
                        return false
                    }
                }
                server.start()
            }
            .onDisappear {
                server.stop()
                server.onFileReceived = nil
            }
        }
    }

    private func closeAndStop() {
        server.stop()
        server.onFileReceived = nil
        dismiss()
    }
    }

func mixtubeQRImage(for string: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
}

#if targetEnvironment(macCatalyst)
struct MacSaveSendSheet: View {
    /// Sidebar page has no cover to dismiss. The transfer still stops when the page disappears.
    var showsCloseButton: Bool = true
    @Environment(\.libraryStore) private var store
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var server = MacSaveTransferServer.shared
    #if targetEnvironment(macCatalyst)
    @ObservedObject private var saveIndex = MacSavedMediaIndex.shared
    #endif
    @State private var tracks: [MacSaveTrackRecord] = []
    @State private var audioById: [String: URL] = [:]
    @State private var coverById: [String: URL] = [:]
    @State private var selected: Set<String> = []
    @State private var loaded = false
    @State private var offerStarted = false
    @State private var sort = MacSendSort.downloadedNewest
    @State private var finishedAt: [String: Date] = [:]

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                if !loaded {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if tracks.isEmpty {
                    Text(L("import.mac.no_songs"))
                        .font(YTLiteType.body)
                        .foregroundStyle(YTLiteColor.onSurfaceVariant)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    HStack(alignment: .top, spacing: 0) {
                        pairingColumn
                            .frame(minWidth: 320, idealWidth: 380, maxWidth: 440)
                            .frame(maxHeight: .infinity)
                        Divider()
                        offerColumn
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if showsCloseButton {
                    YTLiteSheetPrimaryButton(title: L("common.close")) {
                        server.stop()
                        dismiss()
                    }
                    .padding(.bottom, 28)
                }
            }
            .padding(.top, showsCloseButton ? 28 : YTLiteLayout.screenPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ytLiteAppBackground()
            .navigationBarHidden(true)
            .interactiveDismissDisabled(true)
            .task {
                server.downloadLibraryStore = store
                await reload()
            }
            #if targetEnvironment(macCatalyst)
            .onChange(of: saveIndex.videoIds) { _, _ in
                guard loaded else { return }
                Task { await reload() }
            }
            #endif
            .onDisappear { server.stop() }
        }
    }

    private var pairingColumn: some View {
        VStack(spacing: 0) {
            ScrollView {
                pairingDetails
            }
            sendGuideCard
                .padding(.horizontal, YTLiteLayout.screenPadding)
                .padding(.bottom, YTLiteLayout.screenPadding)
        }
    }

    private var pairingDetails: some View {
        VStack(spacing: 16) {
                Text(L("import.mac.code_hint"))
                    .font(YTLiteType.body)
                    .foregroundStyle(YTLiteColor.onSurfaceVariant)
                    .multilineTextAlignment(.center)
                HStack(spacing: 10) {
                    Text(server.pairingCode)
                        .font(YTLiteType.pageTitle)
                        .monospacedDigit()
                        .foregroundStyle(YTLiteColor.onSurface)
                    Button {
                        server.refreshPairingCode()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(YTLiteColor.onSurfaceVariant)
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("common.refresh"))
                }
                if let address = server.listenAddress {
                    Text(L("import.mac.address_hint"))
                        .font(YTLiteType.body)
                        .foregroundStyle(YTLiteColor.onSurfaceVariant)
                        .multilineTextAlignment(.center)
                    Text(address)
                        .font(YTLiteType.sectionTitle)
                        .monospacedDigit()
                        .foregroundStyle(YTLiteColor.onSurface)
                    Text(L("import.mac.qr_hint"))
                        .font(YTLiteType.body)
                        .foregroundStyle(YTLiteColor.onSurfaceVariant)
                        .multilineTextAlignment(.center)
                    if let qr = mixtubeQRImage(for: MacSaveLink.payload(host: address, code: server.pairingCode)) {
                        Image(uiImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 200, height: 200)
                            .padding()
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
                Text(connectionStatus)
                    .font(YTLiteType.meta)
                    .foregroundStyle(YTLiteColor.accent)
                if server.servedCount > 0 {
                    Text(Lf("import.mac.sent_count", server.servedCount))
                        .font(YTLiteType.meta)
                        .foregroundStyle(YTLiteColor.onSurfaceVariant)
                }
                if let lastError = server.lastError {
                    Text(lastError)
                        .font(YTLiteType.meta)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, YTLiteLayout.screenPadding)
            .padding(.bottom, 12)
    }

    private var sendGuideCard: some View {
        Button {
            AppLinks.open(AppLinks.macToIPhone)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "book.closed")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(YTLiteColor.accent)
                    Text(L("import.mac.guide_title"))
                        .font(YTLiteType.rowTitle)
                        .foregroundStyle(YTLiteColor.onSurface)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(YTLiteColor.onSurfaceVariant)
                }
                Text(L("import.mac.guide_body"))
                    .font(YTLiteType.meta)
                    .foregroundStyle(YTLiteColor.onSurfaceVariant)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(YTLiteColor.surfaceElevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L("import.mac.guide_title"))
    }

    private var connectionStatus: String {
        switch server.connectedCount {
        case 0:
            return L("import.mac.waiting")
        case 1:
            return L("import.mac.connected_one")
        default:
            return Lf("import.mac.connected", Int64(server.connectedCount))
        }
    }

    private var offerColumn: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 16) {
                Text(Lf("import.mac.saved_count", Int64(selected.count)))
                    .font(YTLiteType.sectionTitle)
                    .foregroundStyle(YTLiteColor.onSurface)
                Spacer(minLength: 8)
                Menu {
                    ForEach(MacSendSort.allCases) { mode in
                        Button {
                            sort = mode
                            publishOffer(selected, restart: false)
                        } label: {
                            if sort == mode {
                                Label(mode.title, systemImage: "checkmark")
                            } else {
                                Text(mode.title)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.arrow.down")
                        Text(sort.title)
                    }
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .font(YTLiteType.labelEmphasized)
                .foregroundStyle(YTLiteColor.accent)
                .accessibilityLabel(L("library.sort_by"))
                Button(L("common.select_all")) {
                    let next = Set(tracks.map(\.videoId))
                    selected = next
                    publishOffer(next, restart: false)
                }
                .buttonStyle(.plain)
                .font(YTLiteType.labelEmphasized)
                .foregroundStyle(YTLiteColor.accent)
                .disabled(selected.count == tracks.count)
                Button(L("common.deselect_all")) {
                    selected = []
                    publishOffer([], restart: false)
                }
                .buttonStyle(.plain)
                .font(YTLiteType.labelEmphasized)
                .foregroundStyle(YTLiteColor.accent)
                .disabled(selected.isEmpty)
            }
            .padding(.horizontal, YTLiteLayout.screenPadding)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(orderedTracks) { track in
                        Button {
                            var next = selected
                            if next.contains(track.videoId) {
                                next.remove(track.videoId)
                            } else {
                                next.insert(track.videoId)
                            }
                            selected = next
                            publishOffer(next, restart: false)
                        } label: {
                            HStack(alignment: .top, spacing: 12) {
                                Image(systemName: selected.contains(track.videoId) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(YTLiteColor.accent)
                                    .padding(.top, 2)
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(track.title)
                                        .font(YTLiteType.rowTitle)
                                        .foregroundStyle(YTLiteColor.onSurface)
                                        .lineLimit(1)
                                    HStack(spacing: 8) {
                                        if !track.artist.isEmpty {
                                            Text(track.artist)
                                                .lineLimit(1)
                                        }
                                        if let duration = DurationFormat.text(seconds: track.durationSeconds) {
                                            Text(duration)
                                        }
                                    }
                                    .font(YTLiteType.meta)
                                    .foregroundStyle(YTLiteColor.onSurfaceVariant)
                                    transferStatus(videoId: track.videoId)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 8)
                            .padding(.horizontal, YTLiteLayout.screenPadding)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.top, 4)
    }

    @ViewBuilder
    private func transferStatus(videoId: String) -> some View {
        let sends = server.activeSends.filter { $0.videoId == videoId }
        if sends.count == 2 {
            Text(L("import.mac.concurrent_two"))
                .font(YTLiteType.meta)
                .foregroundStyle(YTLiteColor.accent)
        } else if sends.count > 2 {
            Text(Lf("import.mac.concurrent", Int64(sends.count)))
                .font(YTLiteType.meta)
                .foregroundStyle(YTLiteColor.accent)
        } else if let send = sends.first, send.totalBytes > 0 {
            ProgressView(
                value: min(Double(send.sentBytes), Double(send.totalBytes)),
                total: Double(send.totalBytes)
            )
            .tint(YTLiteColor.accent)
            Text("\(min(100, Int((Double(send.sentBytes) / Double(send.totalBytes) * 100).rounded())))%")
                .font(YTLiteType.meta)
                .monospacedDigit()
                .foregroundStyle(YTLiteColor.onSurfaceVariant)
        }
    }

    private func reload() async {
        _ = store?.repairPlaceholderTitlesLocally()
        _ = await store?.repairPlaceholderTitlesFromNetwork()
        let hints = localSongHints()
        let snapshots = await PlaybackMediaStore.shared.savedDetails()
        var records: [MacSaveTrackRecord] = []
        var audio: [String: URL] = [:]
        var covers: [String: URL] = [:]
        var finished: [String: Date] = [:]
        for snapshot in snapshots {
            guard let file = await PlaybackMediaStore.shared.localFileURL(videoId: snapshot.videoId) else { continue }
            let row = store?.track(id: snapshot.videoId)
            let fields = songFields(
                videoId: snapshot.videoId,
                libraryTitle: row?.title ?? "",
                libraryArtist: row?.primaryArtistName,
                libraryDuration: row?.durationSeconds ?? 0,
                hints: hints
            )
            let ext = file.pathExtension.isEmpty ? "m4a" : file.pathExtension.lowercased()
            let cover = await offerCover(videoId: snapshot.videoId, storedThumbnail: row?.thumbnailURLString)
            let hasCover = cover != nil
            records.append(
                MacSaveTrackRecord(
                    videoId: snapshot.videoId,
                    title: fields.title,
                    artist: fields.artist,
                    durationSeconds: fields.duration,
                    byteCount: snapshot.fileSize,
                    fileExtension: ext,
                    hasCover: hasCover
                )
            )
            audio[snapshot.videoId] = file
            finished[snapshot.videoId] = snapshot.storedAt
            if let cover { covers[snapshot.videoId] = cover }
        }
        var seen = Set(records.map(\.videoId))
        for track in store?.importedTracks() ?? [] {
            guard seen.insert(track.trackId).inserted else { continue }
            guard MacSaveHTTP.isSafeTrackID(track.trackId) else { continue }
            guard let file = LocalMediaStore.shared.audioURL(
                trackId: track.trackId,
                relativePath: track.localRelativePath
            ) else { continue }
            let values = try? file.resourceValues(forKeys: [.fileSizeKey, .creationDateKey])
            let size = values?.fileSize.map(Int64.init) ?? 0
            guard size > 0 else { continue }
            let fields = songFields(
                videoId: track.trackId,
                libraryTitle: track.title,
                libraryArtist: track.primaryArtistName,
                libraryDuration: track.durationSeconds,
                hints: hints
            )
            let ext = file.pathExtension.isEmpty ? "m4a" : file.pathExtension.lowercased()
            let cover = await offerCover(videoId: track.trackId, storedThumbnail: track.thumbnailURLString)
            let hasCover = cover != nil
            records.append(
                MacSaveTrackRecord(
                    videoId: track.trackId,
                    title: fields.title,
                    artist: fields.artist,
                    durationSeconds: fields.duration,
                    byteCount: size,
                    fileExtension: ext,
                    hasCover: hasCover
                )
            )
            audio[track.trackId] = file
            finished[track.trackId] = values?.creationDate ?? track.updatedAt
            if let cover { covers[track.trackId] = cover }
        }
        records = await filledPlaceholders(records)
        guard !Task.isCancelled else { return }
        let incoming = Set(records.map(\.videoId))
        let added = incoming.subtracting(tracks.map(\.videoId))
        finishedAt = finished
        let keepSelection = loaded
        tracks = records
        audioById = audio
        coverById = covers
        selected = keepSelection ? selected.intersection(incoming).union(added) : incoming
        loaded = true
        publishOffer(selected, restart: !server.isRunning)
    }

    /// Library rows sometimes stored the video id as the title. Prefer a real title from playback or the home feed.
    private func localSongHints() -> [String: (title: String, artist: String, duration: Int)] {
        var hints: [String: (title: String, artist: String, duration: Int)] = [:]
        func consider(id: String, title: String, artist: String, durationText: String?) {
            guard !id.isEmpty, !TrackTitle.isPlaceholder(title, videoId: id) else { return }
            if hints[id] != nil { return }
            hints[id] = (title, artist, DurationFormat.seconds(from: durationText))
        }
        if let session = PlaybackSessionStore.load() {
            for item in (session.originalOrder ?? []) + session.items {
                consider(
                    id: item.videoId,
                    title: item.title,
                    artist: item.channelName,
                    durationText: item.durationText
                )
            }
        }
        for (id, hint) in HomeFeedStore.titleHintsByVideoId() {
            consider(id: id, title: hint.title, artist: hint.channelName, durationText: nil)
        }
        return hints
    }

    private func songFields(
        videoId: String,
        libraryTitle: String,
        libraryArtist: String?,
        libraryDuration: Int,
        hints: [String: (title: String, artist: String, duration: Int)]
    ) -> (title: String, artist: String, duration: Int) {
        let hint = hints[videoId]
        let title = TrackTitle.preferred(libraryTitle, hint?.title ?? "", videoId: videoId)
        let storedArtist = libraryArtist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let artist = storedArtist.isEmpty ? (hint?.artist ?? "") : storedArtist
        let duration = libraryDuration > 0 ? libraryDuration : (hint?.duration ?? 0)
        return (title, artist, duration)
    }

    /// Look up songs whose only stored name is the video id, then never show that id.
    private func filledPlaceholders(_ records: [MacSaveTrackRecord]) async -> [MacSaveTrackRecord] {
        let missing = records
            .filter { TrackTitle.isPlaceholder($0.title, videoId: $0.videoId) }
            .map(\.videoId)
        let fetched = await InnerTubeClient.fetchVideoSnippets(ids: missing)
        let byId = Dictionary(uniqueKeysWithValues: fetched.map { ($0.videoId, $0) })
        return records.map { record in
            guard TrackTitle.isPlaceholder(record.title, videoId: record.videoId) else { return record }
            let item = byId[record.videoId]
            let duration = record.durationSeconds > 0
                ? record.durationSeconds
                : DurationFormat.seconds(from: item?.durationText)
            return MacSaveTrackRecord(
                videoId: record.videoId,
                title: item?.title ?? L("import.mac.unknown_song"),
                artist: record.artist.isEmpty ? (item?.channelName ?? "") : record.artist,
                durationSeconds: duration,
                byteCount: record.byteCount,
                fileExtension: record.fileExtension,
                hasCover: record.hasCover
            )
        }
    }

    /// Local `cover.jpg` when it exists. Otherwise save the artwork the library already shows, including a remote thumbnail.
    private func offerCover(videoId: String, storedThumbnail: String?) async -> URL? {
        let saved = PlaybackSavedCover.fileURL(videoId: videoId)
        if FileManager.default.fileExists(atPath: saved.path) { return saved }
        let imported = ImportCoverStorage.fileURL(trackId: videoId)
        if FileManager.default.fileExists(atPath: imported.path) { return imported }
        await PlaybackMediaStore.shared.allowCovers(videoIds: [videoId])
        return await PlaybackMediaStore.shared.ensureCover(
            videoId: videoId,
            thumbnailURL: Self.coverSourceURL(videoId: videoId, stored: storedThumbnail)
        )
    }

    private static func coverSourceURL(videoId: String, stored: String?) -> URL? {
        if let resolved = ImportCoverStorage.resolveURL(trackId: videoId, stored: stored) {
            if resolved.isFileURL {
                return URL(fileURLWithPath: resolved.path)
            }
            return resolved
        }
        guard let stored, stored.hasPrefix("http"), let url = URL(string: stored) else { return nil }
        return url
    }

    private var orderedTracks: [MacSaveTrackRecord] {
        tracks.sorted { sort.comesBefore($0, $1, finishedAt: finishedAt) }
    }

    /// Publishes the checked songs. Restarting rebinds the port, so a checkbox change only replaces the offer.
    private func publishOffer(_ ids: Set<String>, restart: Bool) {
        let offered = orderedTracks.filter { ids.contains($0.videoId) }
        var audio: [String: URL] = [:]
        var covers: [String: URL] = [:]
        for track in offered {
            if let file = audioById[track.videoId] { audio[track.videoId] = file }
            if let file = coverById[track.videoId] { covers[track.videoId] = file }
        }
        if tracks.isEmpty {
            offerStarted = false
            server.stop()
        } else if restart || !offerStarted {
            offerStarted = true
            server.start(tracks: offered, audio: audio, covers: covers)
        } else {
            server.replaceOffer(tracks: offered, audio: audio, covers: covers)
        }
    }
}

/// Send-list order. Newest download is the default.
private enum MacSendSort: String, CaseIterable, Identifiable {
    case downloadedNewest
    case downloadedOldest
    case sizeLargest
    case sizeSmallest
    case durationLongest
    case durationShortest
    case titleAscending
    case titleDescending

    var id: String { rawValue }

    var title: String {
        switch self {
        case .downloadedNewest: return L("import.mac.sort.downloaded_newest")
        case .downloadedOldest: return L("import.mac.sort.downloaded_oldest")
        case .sizeLargest: return L("import.mac.sort.size_largest")
        case .sizeSmallest: return L("import.mac.sort.size_smallest")
        case .durationLongest: return L("import.mac.sort.duration_longest")
        case .durationShortest: return L("import.mac.sort.duration_shortest")
        case .titleAscending: return L("import.mac.sort.title_asc")
        case .titleDescending: return L("import.mac.sort.title_desc")
        }
    }

    func comesBefore(_ lhs: MacSaveTrackRecord, _ rhs: MacSaveTrackRecord, finishedAt: [String: Date]) -> Bool {
        switch self {
        case .downloadedNewest, .downloadedOldest:
            let left = finishedAt[lhs.videoId] ?? .distantPast
            let right = finishedAt[rhs.videoId] ?? .distantPast
            if left != right { return self == .downloadedNewest ? left > right : left < right }
        case .sizeLargest, .sizeSmallest:
            if lhs.byteCount != rhs.byteCount {
                return self == .sizeLargest ? lhs.byteCount > rhs.byteCount : lhs.byteCount < rhs.byteCount
            }
        case .durationLongest, .durationShortest:
            if lhs.durationSeconds != rhs.durationSeconds {
                return self == .durationLongest
                    ? lhs.durationSeconds > rhs.durationSeconds
                    : lhs.durationSeconds < rhs.durationSeconds
            }
        case .titleAscending, .titleDescending:
            let order = Self.titleOrder(lhs.title, rhs.title)
            if order != .orderedSame {
                return self == .titleAscending ? order == .orderedAscending : order == .orderedDescending
            }
        }
        let titleOrder = Self.titleOrder(lhs.title, rhs.title)
        if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
        return lhs.videoId < rhs.videoId
    }

    private static func titleOrder(_ lhs: String, _ rhs: String) -> ComparisonResult {
        lhs.compare(
            rhs,
            options: [.caseInsensitive, .diacriticInsensitive, .numeric],
            locale: AppLocalization.locale
        )
    }
}

/// Songs the phone just asked this Mac to download and send back.
@MainActor
final class MacPhoneSyncBoard: ObservableObject {
    static let shared = MacPhoneSyncBoard()

    struct Row: Identifiable, Equatable {
        let videoId: String
        var title: String
        var artist: String
        var id: String { videoId }
    }

    @Published private(set) var rows: [Row] = []
    @Published private(set) var downloaded: Set<String> = []
    @Published private(set) var failed: Set<String> = []
    @Published private(set) var syncFractions: [String: Double] = [:]

    private init() {}

    func present(_ requests: [MacSaveDownloadRequest], ready: Set<String>) {
        rows = requests.map { request in
            let title = request.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return Row(
                videoId: request.videoId,
                title: title.isEmpty ? request.videoId : title,
                artist: request.artist
            )
        }
        downloaded = ready
        failed = []
        syncFractions = [:]
        MacPhoneSyncPanel.show()
    }

    func noteDownloaded(_ videoId: String) {
        guard rows.contains(where: { $0.videoId == videoId }) else { return }
        var done = downloaded
        done.insert(videoId)
        downloaded = done
        var broken = failed
        broken.remove(videoId)
        failed = broken
    }

    func noteDownloadFailed(_ videoId: String) {
        guard rows.contains(where: { $0.videoId == videoId }), !downloaded.contains(videoId) else { return }
        var broken = failed
        broken.insert(videoId)
        failed = broken
    }

    func noteSyncProgress(videoId: String, sent: Int64, total: Int64) {
        guard rows.contains(where: { $0.videoId == videoId }), total > 0 else { return }
        let fraction = min(1, Double(sent) / Double(total))
        guard fraction > (syncFractions[videoId] ?? 0) else { return }
        var next = syncFractions
        next[videoId] = fraction
        syncFractions = next
    }

    func noteTransferred(_ videoId: String) {
        guard rows.contains(where: { $0.videoId == videoId }) else { return }
        var next = syncFractions
        next[videoId] = 1
        syncFractions = next
    }
}

/// Close control for the sync panel. A private nested type is not visible to AppKit actions.
final class MacPhoneSyncChromeTarget: NSObject {
    @objc func closePanel(_ sender: Any?) {
        MainActor.assumeIsolated {
            MacPhoneSyncPanel.dismiss()
        }
    }
}

/// Small floating panel drawn with AppKit. A SwiftUI view cannot be moved into its own Mac window here.
@MainActor
enum MacPhoneSyncPanel {
    private static var panel: NSObject?
    private static var document: NSObject?
    private static var scrollView: NSObject?
    private static var cards: [String: Card] = [:]
    private static var renderedIDs: [String] = []
    private static var renderedWidth: CGFloat = 0
    private static var timer: Timer?
    private static let chromeTarget = MacPhoneSyncChromeTarget()
    private static let headerHeight: CGFloat = 56
    private static let cardHeight: CGFloat = 148
    private static let cardGap: CGFloat = 10

    private struct Card {
        let box: NSObject
        let downloadFill: NSObject
        let syncFill: NSObject
        let downloadPercent: NSObject
        let syncPercent: NSObject
        let barWidth: CGFloat
    }

    static func show() {
        if panel == nil {
            guard let created = makePanel() else {
                MacSaveProbe.log("sync-window", "panel=missing")
                return
            }
            panel = created
        }
        // Put the window on screen before the song cards are built.
        bringToFront()
        startTimer()
        Task { @MainActor in
            refresh()
            bringToFront()
        }
    }

    private static func bringToFront() {
        guard let panel else { return }
        let front = NSSelectorFromString("orderFrontRegardless")
        if panel.responds(to: front) {
            panel.perform(front)
        }
        panel.perform(NSSelectorFromString("makeKeyAndOrderFront:"), with: nil)
        for kind: UInt in 0...2 {
            hideStandardButton(kind, of: panel)
        }
    }

    /// Hides the list. Downloads already running on the Mac keep going.
    static func dismiss() {
        timer?.invalidate()
        timer = nil
        panel?.perform(NSSelectorFromString("orderOut:"), with: nil)
    }

    private static func makePanel() -> NSObject? {
        let size = CGSize(width: 420, height: 560)
        guard let panel = allocatePanel(size: size),
              let root = view(className: "NSView", frame: CGRect(origin: .zero, size: size)),
              let header = view(className: "NSView", frame: CGRect(x: 0, y: size.height - headerHeight, width: size.width, height: headerHeight)),
              let close = makeCloseButton(),
              let scroll = makeScroll(width: size.width, height: size.height - headerHeight)
        else { return nil }
        let title = label(
            L("import.mac.sync_window"),
            size: 17,
            weight: 0.3,
            color: ThemeRuntime.activePalette.onSurface
        )
        document = scroll.document
        scrollView = scroll.scroll
        paint(root, ThemeRuntime.activePalette.background)
        setAutoresizing(18, of: root)
        setAutoresizing(34, of: header)
        place(title, in: header, frame: CGRect(x: 20, y: 17, width: size.width - 88, height: 22))
        setAutoresizing(2, of: title)
        place(close, in: header, frame: CGRect(x: size.width - 48, y: 14, width: 28, height: 28))
        setAutoresizing(1, of: close)
        root.perform(NSSelectorFromString("addSubview:"), with: header)
        root.perform(NSSelectorFromString("addSubview:"), with: scroll.scroll)
        panel.setValue(root, forKey: "contentView")
        panel.setValue(false, forKey: "hidesOnDeactivate")
        panel.setValue(false, forKey: "floatingPanel")
        panel.setValue(false, forKey: "releasedWhenClosed")
        panel.setValue(true, forKey: "movableByWindowBackground")
        panel.setValue("", forKey: "title")
        setInt(1, "setTitleVisibility:", of: panel)
        setInt(1, "setTitlebarSeparatorStyle:", of: panel)
        panel.setValue(true, forKey: "titlebarAppearsTransparent")
        if let background = nsColor(ThemeRuntime.activePalette.background) {
            panel.setValue(background, forKey: "backgroundColor")
        }
        if let appearance = windowAppearance(dark: ThemeRuntime.activePalette.appearance == .dark) {
            panel.setValue(appearance, forKey: "appearance")
        }
        for kind: UInt in 0...2 {
            hideStandardButton(kind, of: panel)
        }
        // Floating, and not allowed to become a fullscreen window.
        setInt(3, "setLevel:", of: panel)
        setUInt(512, "setCollectionBehavior:", of: panel)
        setSize(CGSize(width: 360, height: 280), "setContentMinSize:", of: panel)
        setSize(CGSize(width: 360, height: 280), "setMinSize:", of: panel)
        panel.perform(NSSelectorFromString("center"))
        return panel
    }

    private static func allocatePanel(size: CGSize) -> NSObject? {
        guard let cls = NSClassFromString("NSPanel") as? NSObject.Type else { return nil }
        guard let allocated = cls.perform(NSSelectorFromString("alloc"))?.takeRetainedValue() as? NSObject else {
            return nil
        }
        let selector = NSSelectorFromString("initWithContentRect:styleMask:backing:defer:")
        typealias InitIMP = @convention(c) (AnyObject, Selector, CGRect, UInt, UInt, Bool) -> AnyObject?
        let function = unsafeBitCast(allocated.method(for: selector), to: InitIMP.self)
        // Titled, closable, resizable, full-size content, buffered.
        // Traffic lights are hidden; the header is drawn in-app.
        let style: UInt = 1 | 2 | 8 | (1 << 15)
        return function(allocated, selector, CGRect(origin: .zero, size: size), style, 2, false) as? NSObject
    }

    private static func hideStandardButton(_ kind: UInt, of window: NSObject) {
        let selector = NSSelectorFromString("standardWindowButton:")
        guard window.responds(to: selector) else { return }
        typealias ButtonIMP = @convention(c) (AnyObject, Selector, UInt) -> AnyObject?
        let function = unsafeBitCast(window.method(for: selector), to: ButtonIMP.self)
        guard let button = function(window, selector, kind) as? NSObject else { return }
        button.setValue(true, forKey: "hidden")
    }

    private static func makeScroll(width: CGFloat, height: CGFloat) -> (scroll: NSObject, document: NSObject)? {
        guard let scroll = view(className: "NSScrollView", frame: CGRect(x: 0, y: 0, width: width, height: height)),
              let document = view(className: "NSView", frame: CGRect(x: 0, y: 0, width: width, height: height))
        else { return nil }
        let background = ThemeRuntime.activePalette.background
        setBool(true, "setHasVerticalScroller:", of: scroll)
        setBool(false, "setHasHorizontalScroller:", of: scroll)
        setBool(true, "setAutohidesScrollers:", of: scroll)
        setInt(0, "setBorderType:", of: scroll)
        setInt(1, "setScrollerStyle:", of: scroll)
        setAutoresizing(18, of: scroll)
        if let color = nsColor(background) {
            setBool(true, "setDrawsBackground:", of: scroll)
            scroll.setValue(color, forKey: "backgroundColor")
            if let clip = scroll.value(forKey: "contentView") as? NSObject {
                clip.setValue(color, forKey: "backgroundColor")
            }
        }
        paint(document, background)
        scroll.perform(NSSelectorFromString("setDocumentView:"), with: document)
        return (scroll, document)
    }

    private static func makeCloseButton() -> NSObject? {
        guard let button = view(className: "NSButton", frame: CGRect(x: 0, y: 0, width: 28, height: 28)) else { return nil }
        setInt(5, "setButtonType:", of: button)
        setBool(false, "setBordered:", of: button)
        button.setValue("", forKey: "title")
        paint(button, ThemeRuntime.activePalette.surfaceVariant, radius: 14)
        if let image = symbol("xmark", pointSize: 11, weight: 0.4) {
            image.setValue(true, forKey: "template")
            button.setValue(image, forKey: "image")
            setInt(1, "setImagePosition:", of: button)
            if let tint = nsColor(ThemeRuntime.activePalette.onSurface) {
                button.setValue(tint, forKey: "contentTintColor")
            }
        } else {
            button.setValue("×", forKey: "title")
            if let font = font(size: 14, weight: 0.4) {
                button.setValue(font, forKey: "font")
            }
        }
        let action = NSSelectorFromString("closePanel:")
        let setAction = NSSelectorFromString("setAction:")
        let setTarget = NSSelectorFromString("setTarget:")
        if button.responds(to: setAction) {
            typealias SetAction = @convention(c) (AnyObject, Selector, Selector) -> Void
            unsafeBitCast(button.method(for: setAction), to: SetAction.self)(button, setAction, action)
        }
        if button.responds(to: setTarget) {
            typealias SetTarget = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
            unsafeBitCast(button.method(for: setTarget), to: SetTarget.self)(button, setTarget, chromeTarget)
        }
        button.setValue(L("common.close"), forKey: "toolTip")
        return button
    }

    private static func startTimer() {
        timer?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated { refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private static func refresh() {
        let rows = MacPhoneSyncBoard.shared.rows
        let ids = rows.map(\.videoId)
        let width = contentWidth()
        if ids != renderedIDs || abs(width - renderedWidth) > 1 {
            rebuild(rows, width: width, resetScroll: ids != renderedIDs)
            renderedIDs = ids
            renderedWidth = width
        }
        let save = MacSavedMediaIndex.shared
        let board = MacPhoneSyncBoard.shared
        for row in rows {
            guard let card = cards[row.videoId] else { continue }
            let download = downloadFraction(row.videoId, board: board, save: save)
            let sync = min(1, max(0, board.syncFractions[row.videoId] ?? 0))
            setFill(card.downloadFill, fraction: download, width: card.barWidth)
            setFill(card.syncFill, fraction: sync, width: card.barWidth)
            card.downloadPercent.setValue(percent(download), forKey: "stringValue")
            card.syncPercent.setValue(percent(sync), forKey: "stringValue")
        }
    }

    private static func downloadFraction(
        _ videoId: String,
        board: MacPhoneSyncBoard,
        save: MacSavedMediaIndex
    ) -> Double {
        if board.downloaded.contains(videoId) || save.videoIds.contains(videoId) { return 1 }
        return min(1, max(0, save.fractions[videoId] ?? 0))
    }

    private static func contentWidth() -> CGFloat {
        if let scrollView, let bounds = rect(scrollView.value(forKey: "bounds")), bounds.width > 1 {
            return bounds.width
        }
        return max(rect(panel?.value(forKey: "frame"))?.width ?? 420, 360)
    }

    private static func rebuild(_ rows: [MacPhoneSyncBoard.Row], width: CGFloat, resetScroll: Bool) {
        guard let document else { return }
        let savedY = resetScroll ? nil : currentScrollY()
        for subview in (document.value(forKey: "subviews") as? [NSObject] ?? []) {
            subview.perform(NSSelectorFromString("removeFromSuperview"))
        }
        cards = [:]
        paint(document, ThemeRuntime.activePalette.background)
        let cardWidth = max(280, width - 32)
        let height = CGFloat(rows.count) * (cardHeight + cardGap) + 8
        setFrame(CGRect(x: 0, y: 0, width: width, height: max(height, 120)), of: document)
        for (index, row) in rows.enumerated() {
            let y = height - 8 - CGFloat(index + 1) * cardHeight - CGFloat(index) * cardGap
            let card = makeCard(row, frame: CGRect(x: 16, y: y, width: cardWidth, height: cardHeight))
            document.perform(NSSelectorFromString("addSubview:"), with: card.box)
            cards[row.videoId] = card.controls
        }
        if let savedY {
            scroll(to: savedY)
        } else {
            Self.scrollToTop()
        }
    }

    private static func makeCard(
        _ row: MacPhoneSyncBoard.Row,
        frame: CGRect
    ) -> (box: NSObject, controls: Card) {
        let palette = ThemeRuntime.activePalette
        let box = view(className: "NSView", frame: frame) ?? NSObject()
        paint(box, palette.surfaceElevated, radius: 12)
        let title = label(row.title, size: 15, weight: 0.3, color: palette.onSurface)
        let artist = label(row.artist, size: 12, weight: 0, color: palette.onSurfaceVariant)
        let downloadName = label(L("import.mac.download_bar"), size: 12, weight: 0, color: palette.onSurfaceVariant)
        let downloadPercent = label("0%", size: 12, weight: 0, color: palette.onSurface, monospaced: true)
        let syncName = label(L("import.mac.sync_action"), size: 12, weight: 0, color: palette.onSurfaceVariant)
        let syncPercent = label("0%", size: 12, weight: 0, color: palette.onSurface, monospaced: true)
        let barWidth = frame.width - 28
        let downloadBar = progressTrack(width: barWidth)
        let syncBar = progressTrack(width: barWidth)
        place(title, in: box, frame: CGRect(x: 14, y: frame.height - 36, width: barWidth, height: 20))
        place(artist, in: box, frame: CGRect(x: 14, y: frame.height - 54, width: barWidth, height: 16))
        place(downloadName, in: box, frame: CGRect(x: 14, y: frame.height - 84, width: barWidth - 52, height: 16))
        place(downloadPercent, in: box, frame: CGRect(x: frame.width - 62, y: frame.height - 84, width: 48, height: 16))
        place(downloadBar.track, in: box, frame: CGRect(x: 14, y: frame.height - 96, width: barWidth, height: 6))
        place(syncName, in: box, frame: CGRect(x: 14, y: frame.height - 124, width: barWidth - 52, height: 16))
        place(syncPercent, in: box, frame: CGRect(x: frame.width - 62, y: frame.height - 124, width: 48, height: 16))
        place(syncBar.track, in: box, frame: CGRect(x: 14, y: frame.height - 136, width: barWidth, height: 6))
        downloadPercent.setValue(NSNumber(value: 2), forKey: "alignment")
        syncPercent.setValue(NSNumber(value: 2), forKey: "alignment")
        return (box, Card(
            box: box,
            downloadFill: downloadBar.fill,
            syncFill: syncBar.fill,
            downloadPercent: downloadPercent,
            syncPercent: syncPercent,
            barWidth: barWidth
        ))
    }

    private static func place(_ view: NSObject, in parent: NSObject, frame: CGRect) {
        setFrame(frame, of: view)
        parent.perform(NSSelectorFromString("addSubview:"), with: view)
    }

    private static func scrollToTop() {
        guard let document, let docFrame = rect(document.value(forKey: "frame")) else { return }
        let clip = scrollView?.value(forKey: "contentView") as? NSObject
        let clipHeight = rect(clip?.value(forKey: "bounds"))?.height
            ?? rect(scrollView?.value(forKey: "bounds"))?.height
            ?? 0
        scroll(to: max(0, docFrame.height - clipHeight))
    }

    private static func currentScrollY() -> CGFloat? {
        guard let clip = scrollView?.value(forKey: "contentView") as? NSObject,
              let origin = rect(clip.value(forKey: "bounds"))
        else { return nil }
        return origin.origin.y
    }

    private static func scroll(to y: CGFloat) {
        guard let scroll = scrollView,
              let clip = scroll.value(forKey: "contentView") as? NSObject
        else { return }
        let selector = NSSelectorFromString("scrollToPoint:")
        typealias ScrollIMP = @convention(c) (AnyObject, Selector, CGPoint) -> Void
        guard clip.responds(to: selector) else { return }
        let function = unsafeBitCast(clip.method(for: selector), to: ScrollIMP.self)
        function(clip, selector, CGPoint(x: 0, y: y))
        scroll.perform(NSSelectorFromString("reflectScrolledClipView:"), with: clip)
    }

    private static func percent(_ fraction: Double) -> String {
        "\(Int((min(1, max(0, fraction)) * 100).rounded()))%"
    }

    private static func setFill(_ fill: NSObject, fraction: Double, width: CGFloat) {
        guard var frame = rect(fill.value(forKey: "frame")) else { return }
        frame.size.width = max(0, width * min(1, max(0, fraction)))
        setFrame(frame, of: fill)
    }

    private static func progressTrack(width: CGFloat) -> (track: NSObject, fill: NSObject) {
        let palette = ThemeRuntime.activePalette
        let track = view(className: "NSView", frame: CGRect(x: 0, y: 0, width: width, height: 6)) ?? NSObject()
        let fill = view(className: "NSView", frame: CGRect(x: 0, y: 0, width: 0, height: 6)) ?? NSObject()
        paint(track, palette.surfaceVariant, radius: 3)
        paint(fill, palette.accent, radius: 3)
        track.perform(NSSelectorFromString("addSubview:"), with: fill)
        return (track, fill)
    }

    private static func label(
        _ text: String,
        size: CGFloat,
        weight: CGFloat,
        color: CodableColor,
        monospaced: Bool = false
    ) -> NSObject {
        let field = classObject("NSTextField")?.perform(
            NSSelectorFromString("labelWithString:"),
            with: text as NSString
        )?.takeUnretainedValue() as? NSObject ?? NSObject()
        if let font = font(size: size, weight: weight, monospaced: monospaced) {
            field.setValue(font, forKey: "font")
        }
        if let textColor = nsColor(color) {
            field.setValue(textColor, forKey: "textColor")
        }
        field.setValue(text, forKey: "stringValue")
        field.setValue(false, forKey: "drawsBackground")
        return field
    }

    private static func paint(_ view: NSObject, _ color: CodableColor, radius: CGFloat = 0) {
        view.setValue(true, forKey: "wantsLayer")
        guard let layer = view.value(forKey: "layer") as? NSObject,
              let fill = nsColor(color),
              let cg = fill.perform(NSSelectorFromString("CGColor"))?.takeUnretainedValue()
        else { return }
        layer.setValue(cg, forKey: "backgroundColor")
        if radius > 0 {
            setDouble(Double(radius), "setCornerRadius:", of: layer)
            layer.setValue(true, forKey: "masksToBounds")
        }
    }

    private static func nsColor(_ color: CodableColor) -> NSObject? {
        guard let colorClass = classObject("NSColor") else { return nil }
        let selector = NSSelectorFromString("colorWithSRGBRed:green:blue:alpha:")
        guard let meta = object_getClass(colorClass),
              let implementation = class_getMethodImplementation(meta, selector)
        else { return nil }
        typealias ColorIMP = @convention(c) (AnyObject, Selector, CGFloat, CGFloat, CGFloat, CGFloat) -> AnyObject?
        return unsafeBitCast(implementation, to: ColorIMP.self)(
            colorClass,
            selector,
            CGFloat(color.r),
            CGFloat(color.g),
            CGFloat(color.b),
            CGFloat(color.a)
        ) as? NSObject
    }

    private static func windowAppearance(dark: Bool) -> NSObject? {
        guard let appearanceClass = classObject("NSAppearance") else { return nil }
        let selector = NSSelectorFromString("appearanceNamed:")
        guard let meta = object_getClass(appearanceClass),
              let implementation = class_getMethodImplementation(meta, selector)
        else { return nil }
        typealias AppearanceIMP = @convention(c) (AnyObject, Selector, NSString) -> AnyObject?
        let name = dark ? "NSAppearanceNameDarkAqua" : "NSAppearanceNameAqua"
        return unsafeBitCast(implementation, to: AppearanceIMP.self)(
            appearanceClass,
            selector,
            name as NSString
        ) as? NSObject
    }

    private static func symbol(_ name: String, pointSize: CGFloat, weight: CGFloat) -> NSObject? {
        guard let imageClass = classObject("NSImage") else { return nil }
        let selector = NSSelectorFromString("imageWithSystemSymbolName:accessibilityDescription:")
        guard let meta = object_getClass(imageClass),
              class_respondsToSelector(meta, selector),
              let implementation = class_getMethodImplementation(meta, selector)
        else { return nil }
        typealias ImageIMP = @convention(c) (AnyObject, Selector, NSString, NSString?) -> AnyObject?
        guard let image = unsafeBitCast(implementation, to: ImageIMP.self)(
            imageClass,
            selector,
            name as NSString,
            nil
        ) as? NSObject else { return nil }
        // This method lives on NSImageSymbolConfiguration, not NSImage.
        guard let configClass = classObject("NSImageSymbolConfiguration"),
              let configMeta = object_getClass(configClass)
        else { return image }
        let configSelector = NSSelectorFromString("configurationWithPointSize:weight:scale:")
        guard class_respondsToSelector(configMeta, configSelector),
              let configImplementation = class_getMethodImplementation(configMeta, configSelector)
        else { return image }
        typealias ConfigIMP = @convention(c) (AnyObject, Selector, CGFloat, CGFloat, Int) -> AnyObject?
        guard let config = unsafeBitCast(configImplementation, to: ConfigIMP.self)(
            configClass,
            configSelector,
            pointSize,
            weight,
            2
        ) else { return image }
        let apply = NSSelectorFromString("imageWithSymbolConfiguration:")
        typealias ApplyIMP = @convention(c) (AnyObject, Selector, AnyObject) -> AnyObject?
        guard image.responds(to: apply) else { return image }
        return unsafeBitCast(image.method(for: apply), to: ApplyIMP.self)(image, apply, config) as? NSObject ?? image
    }

    private static func view(className: String, frame: CGRect) -> NSObject? {
        guard let allocated = classObject(className)?.perform(NSSelectorFromString("alloc"))?.takeRetainedValue() as? NSObject
        else { return nil }
        let selector = NSSelectorFromString("initWithFrame:")
        typealias InitIMP = @convention(c) (AnyObject, Selector, CGRect) -> AnyObject?
        let function = unsafeBitCast(allocated.method(for: selector), to: InitIMP.self)
        return function(allocated, selector, frame) as? NSObject
    }

    private static func classObject(_ name: String) -> NSObject.Type? {
        NSClassFromString(name) as? NSObject.Type
    }

    private static func font(size: CGFloat, weight: CGFloat, monospaced: Bool = false) -> NSObject? {
        guard let fontClass = classObject("NSFont") else { return nil }
        let selector = NSSelectorFromString(
            monospaced ? "monospacedDigitSystemFontOfSize:weight:" : "systemFontOfSize:weight:"
        )
        guard let meta = object_getClass(fontClass),
              let implementation = class_getMethodImplementation(meta, selector)
        else { return nil }
        typealias FontIMP = @convention(c) (AnyObject, Selector, CGFloat, CGFloat) -> AnyObject?
        return unsafeBitCast(implementation, to: FontIMP.self)(fontClass, selector, size, weight) as? NSObject
    }

    private static func rect(_ value: Any?) -> CGRect? {
        if let rect = value as? CGRect { return rect }
        guard let value = value as? NSValue else { return nil }
        let selector = NSSelectorFromString("rectValue")
        guard value.responds(to: selector) else { return nil }
        typealias RectIMP = @convention(c) (AnyObject, Selector) -> CGRect
        return unsafeBitCast(value.method(for: selector), to: RectIMP.self)(value, selector)
    }

    private static func setFrame(_ frame: CGRect, of view: NSObject) {
        let selector = NSSelectorFromString("setFrame:")
        guard view.responds(to: selector) else { return }
        typealias SetterIMP = @convention(c) (AnyObject, Selector, CGRect) -> Void
        let function = unsafeBitCast(view.method(for: selector), to: SetterIMP.self)
        function(view, selector, frame)
    }

    private static func setSize(_ size: CGSize, _ name: String, of window: NSObject) {
        let selector = NSSelectorFromString(name)
        guard window.responds(to: selector) else { return }
        typealias SetterIMP = @convention(c) (AnyObject, Selector, CGSize) -> Void
        let function = unsafeBitCast(window.method(for: selector), to: SetterIMP.self)
        function(window, selector, size)
    }

    private static func setDouble(_ value: Double, _ name: String, of object: NSObject) {
        let selector = NSSelectorFromString(name)
        guard object.responds(to: selector) else { return }
        typealias SetterIMP = @convention(c) (AnyObject, Selector, Double) -> Void
        let function = unsafeBitCast(object.method(for: selector), to: SetterIMP.self)
        function(object, selector, value)
    }

    private static func setInt(_ value: Int, _ name: String, of object: NSObject) {
        let selector = NSSelectorFromString(name)
        guard object.responds(to: selector) else { return }
        typealias SetterIMP = @convention(c) (AnyObject, Selector, Int) -> Void
        let function = unsafeBitCast(object.method(for: selector), to: SetterIMP.self)
        function(object, selector, value)
    }

    private static func setUInt(_ value: UInt, _ name: String, of object: NSObject) {
        let selector = NSSelectorFromString(name)
        guard object.responds(to: selector) else { return }
        typealias SetterIMP = @convention(c) (AnyObject, Selector, UInt) -> Void
        let function = unsafeBitCast(object.method(for: selector), to: SetterIMP.self)
        function(object, selector, value)
    }

    private static func setBool(_ value: Bool, _ name: String, of object: NSObject) {
        let selector = NSSelectorFromString(name)
        guard object.responds(to: selector) else { return }
        typealias SetterIMP = @convention(c) (AnyObject, Selector, Bool) -> Void
        let function = unsafeBitCast(object.method(for: selector), to: SetterIMP.self)
        function(object, selector, value)
    }

    private static func setAutoresizing(_ mask: UInt, of view: NSObject) {
        setUInt(mask, "setAutoresizingMask:", of: view)
    }
}
#endif

#if !targetEnvironment(macCatalyst)
struct MacSaveReceiveSheet: View {
    var onImported: () -> Void

    @Environment(\.libraryStore) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.selectAppTab) private var selectAppTab
    @EnvironmentObject private var appModel: AppModel
    @ObservedObject private var link = MacSaveLinkCenter.shared
    @StateObject private var browser = MacSaveTransferBrowser()
    @State private var selectedDeviceID: String?
    @State private var address = Self.storedAddress()
    @State private var code = ""
    @FocusState private var focusedField: MacField?
    @State private var session: MacSaveTransferSession?
    @State private var tracks: [MacSaveTrackRecord] = []
    @State private var selected: Set<String> = []
    @State private var message: String?
    @State private var toastMessage: String?
    @State private var showImportSummary = false
    @State private var importSummaryCount = 0
    @State private var isBusy = false
    @State private var progressText: String?
    @StateObject private var transfer = MacSaveImportProgress()
    @State private var importTask: Task<Void, Never>?
    @State private var showScanner = false
    @State private var showDisconnectConfirm = false
    @State private var isSyncing = false
    @State private var receiveMode: MacReceiveMode = .importMac
    /// `nil` is every syncable song on this iPhone. A playlist id limits the list to that playlist.
    /// `historySourceID` is the History chip, which is not a playlist.
    @State private var phoneSourceID: String?
    @State private var phoneSelected: Set<String> = []
    /// Measured height of the pairing form, so the transfer animation fills the space under it.
    @State private var pairingFormHeight: CGFloat = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    if session != nil {
                        Button {
                            focusedField = nil
                            leavePage()
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(YTLiteColor.onSurfaceVariant)
                                .frame(width: 28, height: 28)
                                .background(YTLiteColor.surfaceVariant, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isBusy || isSyncing)
                        .opacity((isBusy || isSyncing) ? 0.4 : 1)
                        .accessibilityLabel(L("import.nav.back"))
                    }
                    Spacer(minLength: 0)
                    Button {
                        focusedField = nil
                        if session != nil {
                            showDisconnectConfirm = true
                        } else {
                            leavePage()
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(YTLiteColor.onSurfaceVariant)
                            .frame(width: 28, height: 28)
                            .background(YTLiteColor.surfaceVariant, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusy || isSyncing)
                    .opacity((isBusy || isSyncing) ? 0.4 : 1)
                    .accessibilityLabel(L("common.close"))
                }
                .padding(.top, 12)
                .padding(.horizontal, YTLiteLayout.screenPadding)
                if session != nil {
                    connectedModeHeader
                }
                GeometryReader { proxy in
                    if session != nil, receiveMode == .syncPhone, phoneSourceItems.isEmpty {
                        syncEmptyState
                            .padding(.horizontal, YTLiteLayout.screenPadding)
                            .padding(.top, 8)
                            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
                    } else if session == nil {
                        pairingBody(height: proxy.size.height)
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 16) {
                                if receiveMode == .importMac {
                                    trackBody
                                } else {
                                    phoneTrackBody
                                }
                                if let message {
                                    Text(message)
                                        .font(YTLiteType.meta)
                                        .foregroundStyle(.red)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, YTLiteLayout.screenPadding)
                            .padding(.top, 8)
                            .padding(.bottom, 16)
                        }
                        .scrollDismissesKeyboard(.immediately)
                        .refreshable { await refreshCurrent() }
                    }
                }
                if isBusy, !transfer.title.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(transfer.title)
                            .font(YTLiteType.rowTitle)
                            .foregroundStyle(YTLiteColor.onSurface)
                            .lineLimit(1)
                        ProgressView(value: transfer.fraction)
                            .tint(YTLiteColor.accent)
                        Text("\(transfer.percent)%")
                            .font(YTLiteType.meta)
                            .monospacedDigit()
                            .foregroundStyle(YTLiteColor.onSurfaceVariant)
                        if let progressText {
                            Text(progressText)
                                .font(YTLiteType.meta)
                                .foregroundStyle(YTLiteColor.onSurfaceVariant)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, YTLiteLayout.screenPadding)
                    .padding(.top, 8)
                }
                if session == nil {
                    HStack {
                        Spacer(minLength: 0)
                        YTLiteChip(title: L("import.mac.scan"), selected: true) {
                            focusedField = nil
                            Task { await openScanner() }
                        }
                        .disabled(isBusy)
                        .opacity(isBusy ? 0.4 : 1)
                        Spacer(minLength: 0)
                    }
                    .padding(.top, 8)
                    .padding(.bottom, 12)
                } else {
                    VStack(spacing: 8) {
                        if let progressText, isSyncing {
                            Text(progressText)
                                .font(YTLiteType.meta)
                                .foregroundStyle(YTLiteColor.onSurfaceVariant)
                        }
                        Button {
                            focusedField = nil
                            importTask?.cancel()
                            if receiveMode == .importMac {
                                importTask = Task { await importSelected() }
                            } else {
                                let items = phoneSourceItems.filter { phoneSelected.contains($0.videoId) }
                                importTask = Task { await syncFromPhone(items) }
                            }
                        } label: {
                            Text(connectedActionTitle)
                                .font(YTLiteType.labelEmphasized)
                                .foregroundStyle(connectedActionDisabled ? YTLiteColor.onSurface : YTLiteColor.onAccent)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(
                                    connectedActionDisabled ? YTLiteColor.surfaceVariant : YTLiteColor.accent,
                                    in: Capsule()
                                )
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(connectedActionDisabled)
                    }
                    .padding(.horizontal, YTLiteLayout.screenPadding)
                    .padding(.top, 8)
                    .padding(.bottom, 12)
                }
            }
            .padding(.bottom, 16)
            .background(MacKeyboardDismissInstaller { focusedField = nil })
            .ytLiteAppBackground()
            .ytLiteToast($toastMessage, bottomPadding: 96)
            .alert(
                Lf("import.mac.imported_summary", Int64(importSummaryCount)),
                isPresented: $showImportSummary
            ) {
                Button(L("import.mac.view")) {
                    openOfflinePlaylist()
                }
                Button(L("common.close"), role: .cancel) {}
            }
            .navigationBarHidden(true)
            .interactiveDismissDisabled(isBusy || isSyncing)
            .alert(L("import.mac.disconnect_title"), isPresented: $showDisconnectConfirm) {
                Button(L("import.mac.disconnect_action"), role: .destructive) {
                    disconnectAndLeave()
                }
                Button(L("common.cancel"), role: .cancel) {}
            } message: {
                Text(L("import.mac.disconnect_message"))
            }
            .onAppear { restoreLinkIfNeeded() }
            .onChange(of: address) { _, value in
                Self.storeAddress(value)
            }
            .onChange(of: link.isConnected) { _, connected in
                guard !connected else { return }
                session = nil
                tracks = []
                selected = []
                phoneSelected = []
                if link.showsTransferPage {
                    browser.start()
                }
            }
            .onChange(of: isBusy) { _, _ in
                link.transferActive = isBusy || isSyncing
            }
            .onChange(of: isSyncing) { _, _ in
                link.transferActive = isBusy || isSyncing
            }
            .onDisappear {
                importTask?.cancel()
                link.transferActive = false
                browser.stop()
            }
            .sheet(isPresented: $showScanner) {
                MacSaveQRScanner { raw in
                    guard let link = MacSaveLink.parse(raw) else { return false }
                    address = link.host
                    code = link.code
                    showScanner = false
                    importTask = Task { await pair() }
                    return true
                }
                .ignoresSafeArea()
                .overlay(alignment: .topTrailing) {
                    Button {
                        showScanner = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(Color.white)
                            .frame(width: 28, height: 28)
                            .background(Color.black.opacity(0.45), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("common.close"))
                    .padding(.top, 16)
                    .padding(.trailing, YTLiteLayout.screenPadding)
                }
            }
        }
    }

    /// Pairing form stays at the top. The transfer animation fills the open band above Scan.
    @ViewBuilder
    private func pairingBody(height: CGFloat) -> some View {
        let leftover = height - pairingFormHeight
        let showAnimation = focusedField == nil && pairingFormHeight > 1 && leftover >= 128
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    browseBody
                    if let message {
                        Text(message)
                            .font(YTLiteType.meta)
                            .foregroundStyle(.red)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, YTLiteLayout.screenPadding)
                .padding(.top, 8)
                .padding(.bottom, 8)
                .background {
                    GeometryReader { geo in
                        Color.clear.preference(
                            key: MacPairingFormHeightKey.self,
                            value: geo.size.height.rounded()
                        )
                    }
                }
            }
            .scrollDismissesKeyboard(.immediately)
            .refreshable { await refreshCurrent() }
            .onPreferenceChange(MacPairingFormHeightKey.self) { pairingFormHeight = $0 }
            if showAnimation {
                MacReceiveTransferAnimation()
                    .frame(maxWidth: .infinity)
                    .frame(height: leftover)
                    .padding(.horizontal, YTLiteLayout.screenPadding)
                    .padding(.bottom, 4)
            }
        }
    }

    private var browseBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("import.mac.receive_title"))
                .font(YTLiteType.pageTitle)
                .foregroundStyle(YTLiteColor.onSurface)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Text(L("import.mac.nearby"))
                    .font(YTLiteType.sectionTitle)
                    .foregroundStyle(YTLiteColor.onSurface)
                Spacer(minLength: 8)
            }
            if browser.devices.isEmpty {
                Text(L("import.mac.no_devices"))
                    .font(YTLiteType.meta)
                    .foregroundStyle(YTLiteColor.onSurfaceVariant)
            } else {
                ForEach(browser.devices) { device in
                    Button {
                        focusedField = nil
                        selectedDeviceID = device.id
                    } label: {
                        HStack {
                            Text(device.name)
                                .font(YTLiteType.rowTitle)
                                .foregroundStyle(YTLiteColor.onSurface)
                            Spacer()
                            if selectedDeviceID == device.id {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(YTLiteColor.accent)
                            }
                        }
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            if let lastError = browser.lastError, !lastError.isEmpty {
                Text(lastError)
                    .font(YTLiteType.meta)
                    .foregroundStyle(.red)
            }
            macField(
                L("import.mac.enter_address"),
                text: $address,
                keyboard: .numbersAndPunctuation,
                focus: .address
            )
            macField(
                L("import.mac.enter_code"),
                text: $code,
                keyboard: .numberPad,
                monospaced: true,
                focus: .code
            )
            HStack(spacing: 8) {
                YTLiteChip(title: L("import.mac.pair"), selected: canPair) {
                    focusedField = nil
                    Task { await pair() }
                }
                .disabled(!canPair)
                .opacity(canPair ? 1 : 0.4)
            }
            macDownloadOffer
        }
    }

    /// Shown in the empty area under Connect: link to the Mac download page, with the address and a copy button.
    private var macDownloadOffer: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(macDownloadPrompt)
                .font(YTLiteType.body)
                .foregroundStyle(YTLiteColor.onSurfaceVariant)
                .tint(YTLiteColor.accent)
                .environment(\.openURL, OpenURLAction { url in
                    AppLinks.open(url)
                    return .handled
                })
            HStack(spacing: 10) {
                Text(AppLinks.macDownload.absoluteString)
                    .font(YTLiteType.meta)
                    .foregroundStyle(YTLiteColor.onSurface)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Button {
                    UIPasteboard.general.string = AppLinks.macDownload.absoluteString
                    toastMessage = L("import.mac.download_copied")
                } label: {
                    Text(L("import.mac.download_copy"))
                        .font(YTLiteType.labelEmphasized)
                        .foregroundStyle(YTLiteColor.accent)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 8)
    }

    private var macDownloadPrompt: AttributedString {
        var text = AttributedString(L("import.mac.download_prompt"))
        var link = AttributedString(L("import.mac.download_link"))
        link.link = AppLinks.macDownload
        link.underlineStyle = .single
        link.foregroundColor = YTLiteColor.accent
        text.append(link)
        return text
    }

    private enum MacReceiveMode {
        case syncPhone
        case importMac
    }

    private var connectedActionTitle: String {
        receiveMode == .importMac ? L("import.mac.import_songs") : L("import.mac.sync_action")
    }

    private var connectedActionDisabled: Bool {
        if isBusy || isSyncing { return true }
        if receiveMode == .importMac { return selected.isEmpty }
        return phoneSelected.isEmpty
    }

    private var connectedModeHeader: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                YTLiteChip(title: L("import.mac.import_songs"), selected: receiveMode == .importMac) {
                    guard receiveMode != .importMac else { return }
                    receiveMode = .importMac
                }
                .disabled(isBusy || isSyncing)
                YTLiteChip(title: L("import.mac.sync_library"), selected: receiveMode == .syncPhone) {
                    guard receiveMode != .syncPhone else { return }
                    receiveMode = .syncPhone
                    phoneSourceID = nil
                    phoneSelected = Set(allSyncableItems.map(\.videoId))
                }
                .disabled(isBusy || isSyncing)
                Spacer(minLength: 0)
            }
            if receiveMode == .syncPhone {
                let playlists = store?.allPlaylists() ?? []
                let liked = playlists.filter { $0.systemType == SystemPlaylistType.favorites }
                let rest = playlists.filter { $0.systemType != SystemPlaylistType.favorites }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        sourceChip(title: L("import.mac.all_tracks"), selected: phoneSourceID == nil) {
                            selectPhoneSource(nil)
                        }
                        ForEach(liked, id: \.playlistId) { playlist in
                            playlistSourceChip(playlist)
                        }
                        sourceChip(title: L("library.history"), selected: phoneSourceID == Self.historySourceID) {
                            selectPhoneSource(Self.historySourceID)
                        }
                        ForEach(rest, id: \.playlistId) { playlist in
                            playlistSourceChip(playlist)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, YTLiteLayout.screenPadding)
        .padding(.top, 16)
        .padding(.bottom, 4)
    }

    /// Not a playlist id. History is a separate chip after Liked.
    private static let historySourceID = "ytlite.sync.history"

    private func playlistSourceChip(_ playlist: LibraryPlaylist) -> some View {
        sourceChip(title: playlistTitle(playlist), selected: phoneSourceID == playlist.playlistId) {
            selectPhoneSource(playlist.playlistId)
        }
    }

    /// Filter under the mode chips: outline and smaller, so it does not read as another mode.
    private func sourceChip(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? YTLiteColor.accent : YTLiteColor.onSurfaceVariant)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(
                    Capsule().fill(selected ? YTLiteColor.accent.opacity(0.14) : Color.clear)
                )
                .overlay(
                    Capsule().strokeBorder(
                        selected ? YTLiteColor.accent : YTLiteColor.chromeDivider,
                        lineWidth: 1
                    )
                )
        }
        .buttonStyle(.plain)
    }

    private var phoneSourceItems: [VideoItem] {
        if phoneSourceID == Self.historySourceID {
            return syncableHistoryItems()
        }
        if let phoneSourceID, let playlist = store?.playlist(id: phoneSourceID) {
            return syncableItems(in: playlist)
        }
        return allSyncableItems
    }

    private var allSyncableItems: [VideoItem] {
        var seen = Set<String>()
        var items: [VideoItem] = []
        for playlist in store?.allPlaylists() ?? [] {
            for item in syncableItems(in: playlist) where seen.insert(item.videoId).inserted {
                items.append(item)
            }
        }
        return items
    }

    private func selectPhoneSource(_ playlistID: String?) {
        phoneSourceID = playlistID
        phoneSelected = Set(phoneSourceItems.map(\.videoId))
    }

    private func playlistTitle(_ playlist: LibraryPlaylist) -> String {
        if playlist.systemType == SystemPlaylistType.favorites {
            return L("library.liked")
        }
        return playlist.name
    }

    private func syncableHistoryItems() -> [VideoItem] {
        guard let store else { return [] }
        var seen = Set<String>()
        return store.historyVideos().filter { item in
            guard seen.insert(item.videoId).inserted else { return false }
            guard MacSaveHTTP.isSafeTrackID(item.videoId) else { return false }
            return !phoneAlreadyKeeps(item.videoId)
        }
    }

    private func syncableItems(in playlist: LibraryPlaylist) -> [VideoItem] {
        guard let store else { return [] }
        let live = store.liveTracksByIdentifier()
        var seen = Set<String>()
        return playlist.entries
            .sorted { $0.position < $1.position }
            .compactMap { entry -> VideoItem? in
                guard let track = store.storedTrack(for: entry, live: live) else { return nil }
                guard seen.insert(track.trackId).inserted else { return nil }
                guard MacSaveHTTP.isSafeTrackID(track.trackId) else { return nil }
                guard !phoneAlreadyKeeps(track.trackId) else { return nil }
                return track.asVideoItem
            }
    }

    private var phoneTrackBody: some View {
        let items = phoneSourceItems
        return VStack(alignment: .leading, spacing: 12) {
            selectionHeader(
                chosen: phoneSelected.count,
                total: items.count,
                selectAll: { phoneSelected = Set(items.map(\.videoId)) },
                clearAll: { phoneSelected = [] }
            )
            if !items.isEmpty {
                ForEach(items) { item in
                    Button {
                        if phoneSelected.contains(item.videoId) {
                            phoneSelected.remove(item.videoId)
                        } else {
                            phoneSelected.insert(item.videoId)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: phoneSelected.contains(item.videoId) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(YTLiteColor.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .font(YTLiteType.rowTitle)
                                    .foregroundStyle(YTLiteColor.onSurface)
                                    .lineLimit(1)
                                HStack(spacing: 6) {
                                    if !item.channelName.isEmpty {
                                        Text(item.channelName)
                                            .lineLimit(1)
                                    }
                                    if let duration = item.durationText, !duration.isEmpty {
                                        Text(duration)
                                    }
                                }
                                .font(YTLiteType.meta)
                                .foregroundStyle(YTLiteColor.onSurfaceVariant)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusy || isSyncing)
                }
            }
        }
    }

    /// Shown in the middle of the list area when this iPhone has nothing left to sync.
    private var syncEmptyState: some View {
        VStack(alignment: .leading, spacing: 12) {
            selectionHeader(
                chosen: phoneSelected.count,
                total: 0,
                selectAll: { phoneSelected = [] },
                clearAll: { phoneSelected = [] }
            )
            if let message {
                Text(message)
                    .font(YTLiteType.meta)
                    .foregroundStyle(.red)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .overlay {
            Text(L("import.mac.sync_none"))
                .font(YTLiteType.body)
                .foregroundStyle(YTLiteColor.onSurfaceVariant)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
    }

    private func selectionHeader(
        chosen: Int,
        total: Int,
        selectAll: @escaping () -> Void,
        clearAll: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            Text(Lf("import.mac.selected_count", chosen, total))
                .font(YTLiteType.sectionTitle)
                .foregroundStyle(YTLiteColor.onSurface)
                .lineLimit(1)
            Spacer(minLength: 8)
            HStack(spacing: 16) {
                Button(L("common.select_all"), action: selectAll)
                    .buttonStyle(.plain)
                    .disabled(total == 0 || chosen == total)
                Button(L("common.deselect_all"), action: clearAll)
                    .buttonStyle(.plain)
                    .disabled(chosen == 0)
            }
            .font(YTLiteType.labelEmphasized)
            .foregroundStyle(YTLiteColor.accent)
        }
    }

    private var trackBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            selectionHeader(
                chosen: selected.count,
                total: tracks.count,
                selectAll: { selected = Set(tracks.map(\.videoId)) },
                clearAll: { selected = [] }
            )
            if tracks.isEmpty {
                Text(L("import.mac.no_songs"))
                    .font(YTLiteType.body)
                    .foregroundStyle(YTLiteColor.onSurfaceVariant)
            } else {
                ForEach(tracks) { track in
                    Button {
                        if selected.contains(track.videoId) {
                            selected.remove(track.videoId)
                        } else {
                            selected.insert(track.videoId)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: selected.contains(track.videoId) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(YTLiteColor.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(track.title)
                                    .font(YTLiteType.rowTitle)
                                    .foregroundStyle(YTLiteColor.onSurface)
                                    .lineLimit(1)
                                HStack(spacing: 6) {
                                    if !track.artist.isEmpty {
                                        Text(track.artist)
                                            .lineLimit(1)
                                    }
                                    if let duration = DurationFormat.text(seconds: track.durationSeconds) {
                                        Text(duration)
                                    }
                                }
                                .font(YTLiteType.meta)
                                .foregroundStyle(YTLiteColor.onSurfaceVariant)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusy)
                }
            }
        }
    }

    private enum MacField: Hashable {
        case address
        case code
    }

    private static let addressKey = "ytlite.mac-save.last-address"
    private static let legacyAddressKey = "ytlite.mac-cache.last-address"

    private static func storedAddress() -> String {
        let defaults = UserDefaults.standard
        if defaults.string(forKey: addressKey) == nil,
           let legacy = defaults.string(forKey: legacyAddressKey) {
            defaults.set(legacy, forKey: addressKey)
        }
        let raw = defaults.string(forKey: addressKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return isIPv4(raw) ? raw : ""
    }

    private static func storeAddress(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isIPv4(trimmed) else { return }
        UserDefaults.standard.set(trimmed, forKey: addressKey)
    }

    private func macField(
        _ placeholder: String,
        text: Binding<String>,
        keyboard: UIKeyboardType,
        monospaced: Bool = false,
        focus: MacField
    ) -> some View {
        TextField(
            "",
            text: text,
            prompt: Text(placeholder).foregroundStyle(YTLiteColor.onSurfaceVariant)
        )
        .focused($focusedField, equals: focus)
        .font(monospaced ? YTLiteType.body.monospacedDigit() : YTLiteType.body)
        .foregroundStyle(YTLiteColor.onSurface)
        .keyboardType(keyboard)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(YTLiteColor.surfaceVariant, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var canPair: Bool {
        !isBusy && pairEndpoint != nil && code.trimmingCharacters(in: .whitespaces).count >= 4
    }

    private var selectedDevice: MacSaveTransferBrowser.Device? {
        browser.devices.first { $0.id == selectedDeviceID } ?? browser.devices.first
    }

    /// A typed address wins, so a Bonjour miss does not block the transfer.
    private var pairEndpoint: NWEndpoint? {
        let host = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.isIPv4(host) {
            return .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: MacSaveHTTP.port)!)
        }
        return selectedDevice?.endpoint
    }

    private static func isIPv4(_ raw: String) -> Bool {
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard let value = Int(part), (0...255).contains(value), part.count <= 3 else { return false }
            return true
        }
    }

    private func refreshCurrent() async {
        guard !isBusy else { return }
        if session == nil {
            browser.start()
            try? await Task.sleep(nanoseconds: 700_000_000)
            return
        }
        guard let session else { return }
        // Pull-to-refresh is cancelled when this view updates. Fetch on a separate task so the new list still lands.
        let worker = Task { @MainActor in
            await self.loadOffer(session)
        }
        await worker.value
    }

    /// Reloads the Mac's current offer. Songs the user already unchecked stay unchecked.
    private func loadOffer(_ session: MacSaveTransferSession) async {
        do {
            let listed = try await session.tracks()
            showMacOffer(listed, selectingNew: true)
            self.message = nil
        } catch is CancellationError {
            return
        } catch MacSaveTransferError.unauthorized {
            noteLinkRejected()
        } catch {
            message = error.localizedDescription
        }
    }

    private func pair() async {
        guard let endpoint = pairEndpoint else { return }
        isBusy = true
        message = nil
        defer { isBusy = false }
        do {
            let paired = try await MacSaveTransferSession.pair(
                endpoint: endpoint,
                code: code.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            let listed = try await paired.tracks()
            session = paired
            link.adopt(paired)
            showMacOffer(listed, selectingNew: false)
            browser.stop()
            MacSaveProbe.log("pair", "tracks=\(listed.count)")
        } catch is CancellationError {
            return
        } catch MacSaveTransferError.unauthorized {
            MacSaveProbe.log("pair-fail", "unauthorized")
            message = L("import.mac.pair_failed")
        } catch {
            MacSaveProbe.log("pair-fail", error.localizedDescription)
            message = L("import.mac.same_wifi")
        }
    }

    /// Asks the paired Mac to download these catalog songs, then pulls the files back.
    private func syncFromPhone(_ items: [VideoItem]) async {
        guard let session, let store else { return }
        var seen = Set<String>()
        let requests: [MacSaveDownloadRequest] = items.compactMap { item in
            guard seen.insert(item.videoId).inserted,
                  !item.isLive,
                  MacSaveHTTP.isSafeTrackID(item.videoId),
                  !phoneAlreadyKeeps(item.videoId)
            else { return nil }
            return MacSaveDownloadRequest(
                videoId: item.videoId,
                title: item.title,
                artist: item.channelName,
                durationSeconds: DurationFormat.seconds(from: item.durationText),
                thumbnailURL: item.thumbnailURL?.absoluteString
            )
        }
        guard !requests.isEmpty else {
            toastMessage = L("import.mac.sync_none")
            return
        }
        isSyncing = true
        message = nil
        MacSaveProbe.log("sync-start", "count=\(requests.count)")
        defer {
            isSyncing = false
            progressText = nil
        }
        do {
            let requestedIDs = Set(requests.map(\.videoId))
            var status = try await session.requestDownloads(requests)
            var ready = Set(status.filter { $0.state == "ready" && requestedIDs.contains($0.videoId) }.map(\.videoId))
            var failed = Set(status.filter { $0.state == "failed" && requestedIDs.contains($0.videoId) }.map(\.videoId))
            var pending = requestedIDs.subtracting(ready).subtracting(failed)
            while !pending.isEmpty {
                if Task.isCancelled { return }
                progressText = Lf(
                    "import.mac.sync_progress",
                    Int64(ready.count),
                    Int64(requests.count)
                )
                try await Task.sleep(nanoseconds: 2_000_000_000)
                if Task.isCancelled { return }
                status = try await session.downloadStatuses()
                MacSaveProbe.log(
                    "sync-wait",
                    "ready=\(status.filter { $0.state == "ready" && requestedIDs.contains($0.videoId) }.count) pending=\(status.filter { $0.state == "queued" && requestedIDs.contains($0.videoId) }.count) failed=\(status.filter { $0.state == "failed" && requestedIDs.contains($0.videoId) }.count) total=\(requests.count)"
                )
                ready = Set(status.filter { $0.state == "ready" && requestedIDs.contains($0.videoId) }.map(\.videoId))
                failed = Set(status.filter { $0.state == "failed" && requestedIDs.contains($0.videoId) }.map(\.videoId))
                pending = Set(status.filter { $0.state == "queued" && requestedIDs.contains($0.videoId) }.map(\.videoId))
            }
            var listed = try await session.tracks()
            var records = listed.filter { ready.contains($0.videoId) }
            if records.count < ready.count {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                listed = try await session.tracks()
                records = listed.filter { ready.contains($0.videoId) }
            }
            if records.isEmpty {
                MacSaveProbe.log("sync-empty", "failed=\(failed.count)")
                message = failed.isEmpty ? L("import.mac.sync_none") : Lf("import.mac.sync_failed", Int64(failed.count))
                return
            }
            tracks = listed
            selected = Set(records.map(\.videoId))
            dropSongsAlreadyOnPhone()
            await importSelected()
            if failed.count > 0 {
                message = Lf("import.mac.sync_failed", Int64(failed.count))
            }
        } catch is CancellationError {
            return
        } catch MacSaveTransferError.unauthorized {
            MacSaveProbe.log("sync-fail", "unauthorized")
            noteLinkRejected()
        } catch {
            MacSaveProbe.log("sync-fail", error.localizedDescription)
            message = L("import.mac.same_wifi")
        }
    }

    private func importSelected() async {
        guard let session, let store else { return }
        let chosen = tracks.filter { selected.contains($0.videoId) }
        guard !chosen.isEmpty else { return }
        let pending = chosen.filter { !phoneAlreadyKeeps($0.videoId) }
        let already = chosen.filter { phoneAlreadyKeeps($0.videoId) }
        if !already.isEmpty {
            await repairExistingCovers(already, session: session, store: store)
        }
        guard !pending.isEmpty else {
            toastMessage = L("toast.already_imported")
            return
        }
        isBusy = true
        message = nil
        MacSaveProbe.log("import-start", "count=\(pending.count) already=\(already.count)")
        defer { isBusy = false }
        var done = 0
        var failed = 0
        var importedCount = 0
        for track in pending {
            if Task.isCancelled { break }
            done += 1
            progressText = Lf("import.mac.progress", Int64(done), Int64(pending.count))
            transfer.begin(title: track.title)
            let uri = MacSaveLink.uri(for: track.videoId)
            let ext = track.fileExtension.filter { $0.isLetter || $0.isNumber }
            let safeExt = ext.isEmpty ? "m4a" : ext.lowercased()
            let audioURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(safeExt)
            do {
                try Task.checkCancellation()
                try await session.download(videoId: track.videoId, kind: "audio", to: audioURL) { received, total in
                    transfer.note(received: received, total: total)
                }
                try Task.checkCancellation()
                transfer.flush()
                MacSaveProbe.log("ingest-start", "title=\(track.title) pct=\(transfer.percent)")
                let result = try await ImportIngestService.shared.ingestFileURL(
                    audioURL,
                    sourceKind: .mac,
                    store: store,
                    titleHint: track.title,
                    artistHint: track.artist,
                    remoteURI: uri,
                    saveEligible: false
                )
                if let row = store.track(id: result.trackId),
                   row.remoteURI == nil || row.remoteURI?.isEmpty == true {
                    row.remoteURI = uri
                    store.saveLocalOnly()
                }
                await attachTransferredCover(
                    videoId: track.videoId,
                    trackId: result.trackId,
                    session: session,
                    store: store
                )
                try? FileManager.default.removeItem(at: audioURL)
                importedCount += 1
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: audioURL)
                break
            } catch {
                if Task.isCancelled {
                    try? FileManager.default.removeItem(at: audioURL)
                    break
                }
                MacSaveProbe.log("import-fail", "id=\(track.videoId) \(error.localizedDescription)")
                failed += 1
                try? FileManager.default.removeItem(at: audioURL)
            }
        }
        MacSaveProbe.log("import-done", "imported=\(importedCount) failed=\(failed) cancelled=\(Task.isCancelled ? 1 : 0)")
        progressText = nil
        transfer.begin(title: "")
        if Task.isCancelled { return }
        if failed > 0 {
            message = Lf("import.wifi.failed_count", failed)
        }
        onImported()
        dropSongsAlreadyOnPhone()
        if importedCount > 0 {
            importSummaryCount = importedCount
            showImportSummary = true
        }
    }

    /// Hides songs this phone already imported, or can already play from a local file.
    private func phoneAlreadyKeeps(_ videoId: String) -> Bool {
        guard let store, !videoId.isEmpty else { return false }
        if let track = store.track(id: videoId),
           LocalMediaStore.shared.audioURL(
               trackId: videoId,
               relativePath: track.localRelativePath
           ) != nil {
            return true
        }
        guard let transferred = store.importedTrack(remoteURI: MacSaveLink.uri(for: videoId)) else { return false }
        return LocalMediaStore.shared.audioURL(
            trackId: transferred.trackId,
            relativePath: transferred.localRelativePath
        ) != nil
    }

    private func showMacOffer(_ listed: [MacSaveTrackRecord], selectingNew: Bool) {
        let previous = Set(tracks.map(\.videoId))
        let visible = listed.filter { !phoneAlreadyKeeps($0.videoId) }
        let ids = Set(visible.map(\.videoId))
        if selectingNew {
            let added = ids.subtracting(previous)
            selected = selected.intersection(ids).union(added)
        } else {
            selected = ids
        }
        tracks = visible
    }

    private func dropSongsAlreadyOnPhone() {
        let visible = tracks.filter { !phoneAlreadyKeeps($0.videoId) }
        selected = selected.intersection(Set(visible.map(\.videoId)))
        tracks = visible
        phoneSelected = Set(phoneSelected.filter { !phoneAlreadyKeeps($0) })
    }

    /// Fills a cover for a song that is already on the phone but never received artwork.
    private func repairExistingCovers(
        _ tracks: [MacSaveTrackRecord],
        session: MacSaveTransferSession,
        store: LibraryStore
    ) async {
        for track in tracks {
            if Task.isCancelled { return }
            guard let row = store.importedTrack(remoteURI: MacSaveLink.uri(for: track.videoId)) else { continue }
            await attachTransferredCover(
                videoId: track.videoId,
                trackId: row.trackId,
                session: session,
                store: store
            )
        }
    }

    private func attachTransferredCover(
        videoId: String,
        trackId: String,
        session: MacSaveTransferSession,
        store: LibraryStore
    ) async {
        guard ImportIngestService.shared.coverNeedsReplacement(trackId: trackId) else { return }
        let coverURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("jpg")
        defer { try? FileManager.default.removeItem(at: coverURL) }
        if (try? await session.download(videoId: videoId, kind: "cover", to: coverURL)) != nil,
           let data = try? Data(contentsOf: coverURL),
           !data.isEmpty,
           UIImage(data: data) != nil,
           !ImportIngestService.jpegDataIsNearlyBlank(data) {
            try? ImportIngestService.shared.attachCover(
                trackId: trackId,
                jpeg: data,
                store: store,
                overwrite: true
            )
        }
        await ImportIngestService.shared.fillCoverIfBlank(trackId: trackId, store: store)
    }

    private func openOfflinePlaylist() {
        appModel.pendingOfflinePlaylist = true
        selectAppTab?(.library)
        leavePage()
    }

    /// Leaves the page. A paired Mac stays linked until the app backgrounds or the user disconnects.
    private func leavePage() {
        importTask?.cancel()
        link.transferActive = false
        browser.stop()
        dismiss()
    }

    private func disconnectAndLeave() {
        link.disconnect()
        leavePage()
    }

    private func restoreLinkIfNeeded() {
        guard session == nil, let linked = link.session else {
            browser.start()
            return
        }
        session = linked
        browser.stop()
        importTask?.cancel()
        importTask = Task { await loadOffer(linked) }
    }

    private func noteLinkRejected() {
        MacSaveProbe.log("link", "rejected")
        message = L("import.mac.pair_failed")
        link.disconnect()
    }

    private func openScanner() async {
        let allowed = await AVCaptureDevice.requestAccess(for: .video)
        if allowed {
            showScanner = true
        } else {
            message = L("import.mac.camera_denied")
        }
    }
}

/// Compact progress card for one song imported from a paired Mac.
struct MacSingleImportWindow: View {
    @ObservedObject private var board = MacSingleImportBoard.shared

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 8) {
                    Text(L(board.importFinished ? "import.mac.import_done" : "import.mac.importing_title"))
                        .font(YTLiteType.sectionTitle)
                        .foregroundStyle(YTLiteColor.onSurface)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        board.dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(YTLiteColor.onSurfaceVariant)
                            .frame(width: 28, height: 28)
                            .background(YTLiteColor.surfaceVariant, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("common.close"))
                }
                HStack(spacing: 10) {
                    progressBar
                    Text("\(board.percent)%")
                        .font(YTLiteType.meta)
                        .monospacedDigit()
                        .foregroundStyle(YTLiteColor.onSurface)
                        .frame(minWidth: 36, alignment: .trailing)
                }
                if board.failed {
                    Text(L("import.mac.import_failed"))
                        .font(YTLiteType.meta)
                        .foregroundStyle(YTLiteColor.danger)
                }
                if board.showsPauseResume {
                    HStack {
                        Spacer(minLength: 0)
                        Button {
                            board.primaryAction()
                        } label: {
                            Text(L(board.importPaused ? "import.mac.resume_import" : "import.mac.pause_import"))
                                .font(YTLiteType.labelEmphasized)
                                .foregroundStyle(YTLiteColor.onAccent)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .background(YTLiteColor.accent, in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: 320)
            .background(YTLiteColor.surfaceElevated, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .padding(.horizontal, 32)
        }
        .accessibilityAddTraits(.isModal)
    }

    /// Download fills the first half, import the second. It still reads as one bar.
    private var progressBar: some View {
        GeometryReader { geo in
            let fraction = board.importFinished ? 1 : min(1, max(0, board.shownFraction))
            ZStack(alignment: .leading) {
                Capsule().fill(YTLiteColor.surfaceVariant)
                Capsule()
                    .fill(YTLiteColor.accent)
                    .frame(width: geo.size.width * fraction)
            }
        }
        .frame(height: 8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L(board.importFinished ? "import.mac.import_done" : "import.mac.importing_title"))
        .accessibilityValue("\(board.percent)%")
    }
}

private struct MacPairingFormHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Phone and Mac exchanging music in the empty band under the pairing form.
private struct MacReceiveTransferAnimation: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if reduceMotion {
                scene(time: 0, animated: false)
            } else {
                MacTransferLaneHost()
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func scene(time: TimeInterval, animated: Bool) -> some View {
        let toPhone = notePhases(time: time, duration: 2.4, animated: animated)
        let toMac = notePhases(time: time + 1.2, duration: 2.4, animated: animated)
        return HStack(alignment: .center, spacing: 10) {
            deviceTile(systemName: "laptopcomputer", time: time, arrival: arrival(toMac), animated: animated)
            lane(time: time, toPhone: toPhone, toMac: toMac, animated: animated)
                .frame(maxWidth: .infinity)
                .frame(height: 132)
            deviceTile(systemName: "iphone", time: time, arrival: arrival(toPhone), animated: animated)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private func deviceTile(systemName: String, time: TimeInterval, arrival: Double, animated: Bool) -> some View {
        let pulse = animated ? (0.5 + 0.5 * sin(time * 1.7 + (systemName == "iphone" ? 1.4 : 0))) : 0
        return ZStack {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(YTLiteColor.surfaceVariant)
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(YTLiteColor.accent.opacity(0.22 + 0.78 * arrival), lineWidth: 1.5)
            Image(systemName: systemName)
                .font(.system(size: 32, weight: .semibold))
                .foregroundStyle(YTLiteColor.accent)
                .scaleEffect(1 + 0.07 * arrival)
            VStack {
                Spacer()
                equalizer(time: time, count: 4, maxHeight: 12, opacity: 0.95, animated: animated)
                    .padding(.bottom, 8)
            }
        }
        .frame(width: 88, height: 88)
        .scaleEffect(1 + 0.02 * pulse)
    }

    private func lane(time: TimeInterval, toPhone: [Double], toMac: [Double], animated: Bool) -> some View {
        GeometryReader { geo in
            let width = geo.size.width
            let midY = geo.size.height / 2
            ZStack {
                Capsule()
                    .fill(YTLiteColor.accent.opacity(0.16))
                    .frame(width: width, height: 2)
                    .position(x: width / 2, y: midY)
                equalizer(time: time, count: 9, maxHeight: 36, opacity: 0.35, animated: animated)
                    .position(x: width / 2, y: midY)
                ForEach(Array(toPhone.enumerated()), id: \.offset) { index, phase in
                    flyingNote(
                        phase: phase,
                        size: index == 1 ? 20 : 15,
                        x: width * travel(phase),
                        y: midY - 26 * sin(phase * .pi),
                        pointingRight: true
                    )
                }
                ForEach(Array(toMac.enumerated()), id: \.offset) { index, phase in
                    flyingNote(
                        phase: phase,
                        size: index == 1 ? 18 : 14,
                        x: width * travel(1 - phase),
                        y: midY + 24 * sin(phase * .pi),
                        pointingRight: false
                    )
                }
            }
        }
    }

    private func flyingNote(phase: Double, size: CGFloat, x: CGFloat, y: CGFloat, pointingRight: Bool) -> some View {
        Image(systemName: "music.note")
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(YTLiteColor.accent)
            .opacity(noteOpacity(phase))
            .scaleEffect(0.82 + 0.28 * sin(phase * .pi))
            .rotationEffect(.degrees((pointingRight ? -10 : 10) + (pointingRight ? 16 : -16) * phase))
            .position(x: x, y: y)
    }

    private func equalizer(time: TimeInterval, count: Int, maxHeight: CGFloat, opacity: Double, animated: Bool) -> some View {
        HStack(alignment: .center, spacing: 4) {
            ForEach(0..<count, id: \.self) { index in
                let wave = animated
                    ? abs(sin(time * 3.6 + Double(index) * 0.7))
                    : 0.55
                Capsule()
                    .fill(YTLiteColor.accent.opacity(opacity))
                    .frame(width: 3, height: max(6, maxHeight * (0.28 + 0.72 * wave)))
            }
        }
    }

    private func notePhases(time: TimeInterval, duration: Double, animated: Bool) -> [Double] {
        if !animated { return [0.22, 0.52, 0.8] }
        return (0..<3).map { slot in
            let shifted = time + duration * Double(slot) / 3
            return shifted.truncatingRemainder(dividingBy: duration) / duration
        }
    }

    /// Keep notes off the device tiles; 0 and 1 sit on the lane edges.
    private func travel(_ phase: Double) -> Double {
        0.06 + 0.88 * phase
    }

    private func noteOpacity(_ phase: Double) -> Double {
        min(1, min(phase, 1 - phase) / 0.16)
    }

    /// 0...1 while a note is disappearing into this device.
    private func arrival(_ phases: [Double]) -> Double {
        phases.reduce(0) { peak, phase in
            let near = phase > 0.78 ? (phase - 0.78) / 0.22 : 0
            return max(peak, near)
        }
    }
}

/// Layer animation for the pairing lane. Core Animation runs it only while the view is on screen.
private struct MacTransferLaneHost: UIViewRepresentable {
    func makeUIView(context: Context) -> MacTransferLaneView {
        MacTransferLaneView()
    }

    func updateUIView(_ uiView: MacTransferLaneView, context: Context) {}
}

private final class MacTransferLaneView: UIView {
    private let macTile = UIView()
    private let phoneTile = UIView()
    private let lane = UIView()
    private var notes: [UIImageView] = []
    private var bars: [UIView] = []
    private var built = false
    private var travelWidth: CGFloat = -1

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 40, bounds.height > 40 else { return }
        if !built {
            build()
            built = true
        }
        place()
    }

    private func build() {
        let accent = UIColor(YTLiteColor.accent)
        let tileFill = UIColor(YTLiteColor.surfaceVariant)
        for tile in [macTile, phoneTile] {
            tile.backgroundColor = tileFill
            tile.layer.cornerRadius = 18
            tile.layer.borderWidth = 1.5
            tile.layer.borderColor = accent.withAlphaComponent(0.35).cgColor
            addSubview(tile)
        }
        addSymbol("laptopcomputer", to: macTile, tint: accent)
        addSymbol("iphone", to: phoneTile, tint: accent)
        lane.backgroundColor = .clear
        addSubview(lane)
        let rule = UIView()
        rule.backgroundColor = accent.withAlphaComponent(0.16)
        rule.tag = 1
        lane.addSubview(rule)
        for index in 0..<9 {
            let bar = UIView()
            bar.backgroundColor = accent.withAlphaComponent(0.35)
            bar.layer.cornerRadius = 1.5
            lane.addSubview(bar)
            bars.append(bar)
            pulse(bar.layer, duration: 0.7 + Double(index) * 0.08, delay: Double(index) * 0.05)
        }
        for _ in 0..<6 {
            let note = UIImageView(image: UIImage(systemName: "music.note"))
            note.tintColor = accent
            note.contentMode = .scaleAspectFit
            lane.addSubview(note)
            notes.append(note)
        }
    }

    private func addSymbol(_ name: String, to tile: UIView, tint: UIColor) {
        let image = UIImageView(image: UIImage(systemName: name))
        image.tintColor = tint
        image.contentMode = .scaleAspectFit
        image.tag = 2
        tile.addSubview(image)
    }

    private func place() {
        let tileSide: CGFloat = 88
        let y = (bounds.height - tileSide) / 2
        macTile.frame = CGRect(x: 0, y: y, width: tileSide, height: tileSide)
        phoneTile.frame = CGRect(x: bounds.width - tileSide, y: y, width: tileSide, height: tileSide)
        for tile in [macTile, phoneTile] {
            tile.viewWithTag(2)?.frame = CGRect(x: 28, y: 22, width: 32, height: 32)
        }
        let laneX = tileSide + 10
        lane.frame = CGRect(x: laneX, y: 0, width: max(0, bounds.width - laneX * 2), height: bounds.height)
        lane.viewWithTag(1)?.frame = CGRect(x: 0, y: lane.bounds.midY - 1, width: lane.bounds.width, height: 2)
        let barWidth: CGFloat = 3
        let span = CGFloat(bars.count) * (barWidth + 4)
        var barX = (lane.bounds.width - span) / 2
        for bar in bars {
            bar.bounds = CGRect(x: 0, y: 0, width: barWidth, height: 28)
            bar.center = CGPoint(x: barX + barWidth / 2, y: lane.bounds.midY)
            barX += barWidth + 4
        }
        let width = lane.bounds.width
        for (index, note) in notes.enumerated() {
            let size: CGFloat = index % 3 == 1 ? 20 : 15
            note.bounds = CGRect(x: 0, y: 0, width: size, height: size)
            let toPhone = index < 3
            note.center = CGPoint(
                x: width * 0.5,
                y: lane.bounds.midY + (toPhone ? -22 : 22)
            )
            if abs(travelWidth - width) > 1 {
                note.layer.removeAnimation(forKey: "travel")
                travel(note.layer, width: width, toPhone: toPhone, slot: index % 3)
            }
        }
        travelWidth = width
    }

    private func pulse(_ layer: CALayer, duration: CFTimeInterval, delay: CFTimeInterval) {
        let animation = CABasicAnimation(keyPath: "transform.scale.y")
        animation.fromValue = 0.35
        animation.toValue = 1
        animation.duration = duration
        animation.autoreverses = true
        animation.repeatCount = .infinity
        animation.beginTime = CACurrentMediaTime() + delay
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(animation, forKey: "pulse")
    }

    private func travel(_ layer: CALayer, width: CGFloat, toPhone: Bool, slot: Int) {
        guard width > 1 else { return }
        let animation = CABasicAnimation(keyPath: "position.x")
        animation.fromValue = width * (toPhone ? 0.08 : 0.92)
        animation.toValue = width * (toPhone ? 0.92 : 0.08)
        animation.duration = 2.4
        animation.timeOffset = 0.8 * Double(slot)
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(animation, forKey: "travel")
    }
}

/// Taps outside a text field dismiss the keyboard without taking the tap away from buttons.
private struct MacKeyboardDismissInstaller: UIViewRepresentable {
    var onDismiss: () -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onDismiss = onDismiss
        DispatchQueue.main.async {
            context.coordinator.install(on: uiView)
        }
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.remove()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onDismiss: () -> Void = {}
        private weak var host: UIView?
        private var tap: UITapGestureRecognizer?

        func install(on marker: UIView) {
            let host = sheetHost(from: marker)
            guard self.host !== host else { return }
            remove()
            let tap = UITapGestureRecognizer(target: self, action: #selector(dismiss))
            tap.name = "mixtube.dismiss-keyboard"
            tap.cancelsTouchesInView = false
            tap.delegate = self
            host.addGestureRecognizer(tap)
            self.host = host
            self.tap = tap
        }

        /// The sheet controller's view sits above both the fields and the empty area, so one recognizer sees every tap.
        private func sheetHost(from marker: UIView) -> UIView {
            var responder: UIResponder? = marker
            while let current = responder {
                if let controller = current as? UIViewController {
                    return controller.view
                }
                responder = current.next
            }
            return marker.superview ?? marker
        }

        func remove() {
            if let tap, let host {
                host.removeGestureRecognizer(tap)
            }
            tap = nil
            host = nil
        }

        @objc private func dismiss() {
            onDismiss()
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            var view = touch.view
            while let current = view {
                if current is UITextField || current is UITextView { return false }
                view = current.superview
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }
}
#endif

/// Phone-side transfer meter. Socket callbacks publish through this object.
/// Writing `@State` from those callbacks captured a view copy that stayed at 0%.
final class MacSaveImportProgress: ObservableObject, @unchecked Sendable {
    @MainActor @Published private(set) var fraction: Double = 0
    @MainActor @Published private(set) var title = ""
    @MainActor var percent: Int { Int((fraction * 100).rounded()) }

    private let lock = NSLock()
    private var latestReceived: Int64 = 0
    private var latestTotal: Int64 = 0

    @MainActor
    func begin(title: String) {
        self.title = title
        fraction = 0
        lock.lock()
        latestReceived = 0
        latestTotal = 0
        lock.unlock()
        MacSaveProbe.reset("cb")
        MacSaveProbe.reset("ui")
        MacSaveProbe.reset("ui-flush")
        MacSaveProbe.log("ui-reset", "title=\(title)")
    }

    /// Called from the socket queue. The sample is stored immediately and published on the main queue.
    func note(received: Int64, total: Int64) {
        lock.lock()
        latestReceived = received
        latestTotal = total
        lock.unlock()
        MacSaveProbe.logProgress("cb", received: received, total: total)
        DispatchQueue.main.async { [weak self] in
            self?.publish(received: received, total: total, stage: "ui")
        }
    }

    /// Paint the latest sample before the main actor starts the slow local save.
    @MainActor
    func flush() {
        lock.lock()
        let received = latestReceived
        let total = latestTotal
        lock.unlock()
        guard total > 0 else {
            MacSaveProbe.log("ui-flush", "no samples — callback never reported a length")
            return
        }
        publish(received: received, total: total, stage: "ui-flush")
    }

    @MainActor
    private func publish(received: Int64, total: Int64, stage: String) {
        let next = total > 0 ? min(1, Double(received) / Double(total)) : 0
        fraction = next
        MacSaveProbe.logProgress(stage, received: received, total: total)
    }
}

#if !targetEnvironment(macCatalyst)
private struct MacSaveQRScanner: UIViewControllerRepresentable {
    var onCode: (String) -> Bool

    func makeUIViewController(context: Context) -> MacSaveQRScannerController {
        let controller = MacSaveQRScannerController()
        controller.onCode = onCode
        return controller
    }

    func updateUIViewController(_ controller: MacSaveQRScannerController, context: Context) {
        controller.onCode = onCode
    }
}

private final class MacSaveQRScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Bool)?
    private let session = AVCaptureSession()
    private let preview = AVCaptureVideoPreviewLayer()
    private var didEmit = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        preview.session = session
        preview.videoGravity = .resizeAspectFill
        view.layer.addSublayer(preview)
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input)
        else { return }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { return }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]
        DispatchQueue.global(qos: .userInitiated).async { [session] in
            session.startRunning()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if session.isRunning {
            session.stopRunning()
        }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !didEmit,
              let value = metadataObjects.compactMap({ $0 as? AVMetadataMachineReadableCodeObject }).first?.stringValue,
              onCode?(value) == true
        else { return }
        didEmit = true
        session.stopRunning()
    }
}
#endif
