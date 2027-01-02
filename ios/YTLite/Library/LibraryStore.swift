import Foundation
import SwiftData
import Observation
import UIKit

@MainActor
@Observable
final class LibraryStore {
    private let modelContext: ModelContext
    /// Active account bucket (`guest:…` / `user:…`).
    private(set) var ownerKey: String
    var onMutate: (() -> Void)?
    /// Fired after a channel is removed locally so sync can delete the remote row.
    var onUnsubscribeChannel: ((String) -> Void)?
    /// Fired after tracks leave a playlist so an active queue from that playlist can prune itself.
    var onTracksRemovedFromPlaylist: ((String, [String]) -> Void)?
    /// Newest songs kept on the History list. Older last-played rows are dropped.
    static let historyLimit = 500

    /// Bumps when History rows change (order / membership) so History UI can refresh.
    private(set) var historyEpoch: Int = 0
    /// Progress ticks must not walk the library or start a cloud sync.
    var onLastPlayedProgressSync: (() -> Void)?
    private var progressDirtyTrackId: String?
    private var savedLiveTracks: [PersistentIdentifier: LibraryTrack]?
    private var savedMetadata: [UserTrackMetadata]?
    private var savedSavedSongCount: Int?
    private var savedSongsBySort: [LibrarySongSort: [VideoItem]] = [:]
    private var savedHistorySongCount: Int?
    private var savedOfflineSongCount: Int?
    /// Video ids that have a local audio file, including Mac-save sidecars keyed by the remote id.
    private var savedLocalAudioIds: Set<String>?
    /// Bumps only when a local audio file is added or removed.
    private(set) var localAudioEpoch: Int = 0
    /// Fired when offline-playlist membership changes so Library can refresh without a cloud sync.
    var onOfflinePlaylistChanged: (() -> Void)?
    /// Byte sizes of playback-saved streams, keyed by video id.
    private var offlineSavedBytes: [String: Int64] = [:]

    private func noteHistoryChanged() {
        historyEpoch &+= 1
        savedHistorySongCount = nil
    }

    init(
        modelContext: ModelContext,
        ownerKey: String = OwnerKeyStore.stableGuestOwnerKey
    ) {
        self.modelContext = modelContext
        self.ownerKey = ownerKey
        MusicModeQuota.shared.setOwnerKey(ownerKey)
        migrateUnscopedRowsIfNeeded(to: ownerKey)
        backfillListenStatsIfNeeded()
        ensureSystemPlaylists()
        migrateLegacyPlaylistCovers()
        restoreAccountLibrarySaveIfNeeded()
        trimHistoryIfNeeded()
        pruneMissingImportedTracks()
        Task { await refreshPhoneOnlineSaveRetention() }
    }

    /// Switch active bucket without deleting other owners' data.
    func setOwnerKey(_ key: String) {
        guard key != ownerKey else {
            ensureSystemPlaylists()
            return
        }
        ownerKey = key
        MusicModeQuota.shared.setOwnerKey(key)
        invalidateLibrarySaves()
        noteSongListChanged()
        savedHistorySongCount = nil
        savedOfflineSongCount = nil
        backfillListenStatsIfNeeded()
        ensureSystemPlaylists()
        restoreAccountLibrarySaveIfNeeded()
        trimHistoryIfNeeded()
        pruneMissingImportedTracks()
        Task { await refreshPhoneOnlineSaveRetention() }
    }

    func ensureSystemPlaylists() {
        ensureSystemPlaylists(for: ownerKey)
    }

    func ensureSystemPlaylists(for key: String) {
        ensureSystemPlaylist(for: key, name: "Liked videos", systemType: SystemPlaylistType.favorites)
        ensureSystemPlaylist(for: key, name: "Imported", systemType: SystemPlaylistType.imported)
        try? modelContext.save()
    }

    private func ensureSystemPlaylist(for key: String, name: String, systemType: String) {
        var descriptor = FetchDescriptor<LibraryPlaylist>(
            predicate: #Predicate { $0.ownerKey == key && $0.systemType == systemType }
        )
        descriptor.fetchLimit = 1
        if (try? modelContext.fetch(descriptor))?.first != nil { return }
        modelContext.insert(
            LibraryPlaylist(ownerKey: key, name: name, systemType: systemType, isPinned: true)
        )
    }

    // MARK: - Owner migration / guest merge

    /// Rows created before ownerKey existed (or wiped empty) inherit the boot owner.
    private func migrateUnscopedRowsIfNeeded(to key: String) {
        // A store opened without this entity throws NSException, which `try?` cannot catch.
        let entityNames = Set(modelContext.container.schema.entities.map(\.name))
        guard entityNames.contains("LibraryPlaylist") else { return }
        let empty = ""
        var changed = false

        let playlists = (try? modelContext.fetch(
            FetchDescriptor<LibraryPlaylist>(predicate: #Predicate { $0.ownerKey == empty })
        )) ?? []
        for row in playlists {
            row.ownerKey = key
            changed = true
        }

        let history = (try? modelContext.fetch(
            FetchDescriptor<PlaybackHistoryItem>(predicate: #Predicate { $0.ownerKey == empty })
        )) ?? []
        for row in history {
            row.ownerKey = key
            changed = true
        }

        let lastPlayed = (try? modelContext.fetch(
            FetchDescriptor<UserTrackLastPlayed>(predicate: #Predicate { $0.ownerKey == empty })
        )) ?? []
        for row in lastPlayed {
            row.ownerKey = key
            changed = true
        }

        let listenStats = (try? modelContext.fetch(
            FetchDescriptor<UserTrackListenStats>(predicate: #Predicate { $0.ownerKey == empty })
        )) ?? []
        for row in listenStats {
            row.ownerKey = key
            changed = true
        }

        let metadata = (try? modelContext.fetch(
            FetchDescriptor<UserTrackMetadata>(predicate: #Predicate { $0.ownerKey == empty })
        )) ?? []
        for row in metadata {
            row.ownerKey = key
            changed = true
        }

        let channels = (try? modelContext.fetch(
            FetchDescriptor<UserSubscribedChannel>(predicate: #Predicate { $0.ownerKey == empty })
        )) ?? []
        for row in channels {
            row.ownerKey = key
            changed = true
        }

        let notInterested = (try? modelContext.fetch(
            FetchDescriptor<NotInterestedItem>(predicate: #Predicate { $0.ownerKey == empty })
        )) ?? []
        for row in notInterested {
            row.ownerKey = key
            changed = true
        }

        if changed {
            try? modelContext.save()
        }
    }

    /// Re-home guest bucket into `userKey`, merging system playlists; conflict prefers existing user rows.
    func mergeGuestIntoUser(guestKey: String, userKey: String) {
        guard guestKey != userKey else { return }
        let previousMutate = onMutate
        onMutate = nil
        defer { onMutate = previousMutate }

        let t0 = SyncProbe.now()
        let guestPlaylists = fetchPlaylists(ownerKey: guestKey)
        let guestTrackCount = guestPlaylists.reduce(0) { $0 + $1.entries.count }
        SyncProbe.logTrace(
            "store.merge.begin",
            "guest=\(guestKey.prefix(12)) user=\(userKey.prefix(12)) playlists=\(guestPlaylists.count) entries=\(guestTrackCount)"
        )

        ensureSystemPlaylists(for: guestKey)

        let guestSystem = fetchPlaylists(ownerKey: guestKey).filter { $0.systemType != nil }
        for playlist in guestSystem {
            playlist.ownerKey = userKey
            playlist.isSynced = false
            playlist.updatedAt = .now
        }

        ensureSystemPlaylists(for: userKey)
        deduplicateSystemPlaylists(for: userKey)

        mergeLastPlayed(from: guestKey, to: userKey)
        backfillListenStatsIfNeeded(for: userKey)
        mergeListenStats(from: guestKey, to: userKey)
        mergeHistory(from: guestKey, to: userKey)
        mergeMetadata(from: guestKey, to: userKey)
        mergeChannels(from: guestKey, to: userKey)
        mergeNotInterested(from: guestKey, to: userKey)

        let guestCustom = guestPlaylists.filter { $0.systemType == nil }
        var userById: [String: LibraryPlaylist] = [:]
        for playlist in fetchPlaylists(ownerKey: userKey) where userById[playlist.playlistId] == nil {
            userById[playlist.playlistId] = playlist
        }
        for playlist in guestCustom {
            if let userPlaylist = userById[playlist.playlistId] {
                mergeEntries(from: playlist, into: userPlaylist)
                modelContext.delete(playlist)
            } else {
                playlist.ownerKey = userKey
                playlist.isSynced = false
                playlist.updatedAt = .now
                userById[playlist.playlistId] = playlist
            }
        }

        ownerKey = userKey
        deduplicateSystemPlaylists(for: userKey)
        _ = deduplicateCustomPlaylists(for: userKey)
        trimHistoryIfNeeded(persist: false)
        invalidateLibrarySaves()
        noteSongListChanged()
        savedHistorySongCount = nil
        savedOfflineSongCount = nil
        try? modelContext.save()
        SyncProbe.logTrace("store.merge.end", "ms=\(SyncProbe.ms(since: t0))")
    }

    private func mergeLastPlayed(from guestKey: String, to userKey: String) {
        let guestRows = (try? modelContext.fetch(
            FetchDescriptor<UserTrackLastPlayed>(predicate: #Predicate { $0.ownerKey == guestKey })
        )) ?? []
        let userRows = (try? modelContext.fetch(
            FetchDescriptor<UserTrackLastPlayed>(predicate: #Predicate { $0.ownerKey == userKey })
        )) ?? []
        // The same track can already exist more than once. uniqueKeysWithValues traps on that.
        var userById: [String: UserTrackLastPlayed] = [:]
        for row in userRows {
            if let kept = userById[row.trackId] {
                absorbLastPlayed(row, into: kept)
                modelContext.delete(row)
            } else {
                userById[row.trackId] = row
            }
        }
        for guest in guestRows {
            if let user = userById[guest.trackId] {
                absorbLastPlayed(guest, into: user)
                modelContext.delete(guest)
            } else {
                guest.ownerKey = userKey
                guest.isSynced = false
                userById[guest.trackId] = guest
            }
        }
    }

    private func absorbLastPlayed(_ incoming: UserTrackLastPlayed, into kept: UserTrackLastPlayed) {
        if incoming.lastPlayedAt > kept.lastPlayedAt {
            kept.lastPlayedAt = incoming.lastPlayedAt
            kept.progressMs = incoming.progressMs
            kept.isSynced = false
        }
        if let incomingFirst = incoming.firstSuccessfulPlayAt {
            if kept.firstSuccessfulPlayAt == nil || kept.firstSuccessfulPlayAt! > incomingFirst {
                kept.firstSuccessfulPlayAt = incomingFirst
                kept.isSynced = false
            }
        }
    }

    private func mergeListenStats(from guestKey: String, to userKey: String) {
        let guestRows = (try? modelContext.fetch(
            FetchDescriptor<UserTrackListenStats>(predicate: #Predicate { $0.ownerKey == guestKey })
        )) ?? []
        let userRows = (try? modelContext.fetch(
            FetchDescriptor<UserTrackListenStats>(predicate: #Predicate { $0.ownerKey == userKey })
        )) ?? []
        var userById: [String: UserTrackListenStats] = [:]
        for row in userRows {
            if let kept = userById[row.trackId] {
                absorbListenStats(row, into: kept)
                modelContext.delete(row)
            } else {
                userById[row.trackId] = row
            }
        }
        for guest in guestRows {
            if let user = userById[guest.trackId] {
                absorbListenStats(guest, into: user)
                modelContext.delete(guest)
            } else {
                guest.ownerKey = userKey
                userById[guest.trackId] = guest
            }
        }
    }

    private func absorbListenStats(_ incoming: UserTrackListenStats, into kept: UserTrackListenStats) {
        kept.playCount += incoming.playCount
        kept.completeCount += incoming.completeCount
        kept.earlySkipCount += incoming.earlySkipCount
        kept.totalListenMs += incoming.totalListenMs
        if incoming.lastPlayedAt >= kept.lastPlayedAt {
            kept.lastPlayedAt = incoming.lastPlayedAt
            kept.lastCompletionRatio = incoming.lastCompletionRatio
            kept.sourceKind = incoming.sourceKind
        }
    }

    private func mergeHistory(from guestKey: String, to userKey: String) {
        let rows = (try? modelContext.fetch(
            FetchDescriptor<PlaybackHistoryItem>(predicate: #Predicate { $0.ownerKey == guestKey })
        )) ?? []
        for row in rows {
            row.ownerKey = userKey
            row.isSynced = false
        }
    }

    private func mergeMetadata(from guestKey: String, to userKey: String) {
        let guestRows = (try? modelContext.fetch(
            FetchDescriptor<UserTrackMetadata>(predicate: #Predicate { $0.ownerKey == guestKey })
        )) ?? []
        let userRows = (try? modelContext.fetch(
            FetchDescriptor<UserTrackMetadata>(predicate: #Predicate { $0.ownerKey == userKey })
        )) ?? []
        var userById: [String: UserTrackMetadata] = [:]
        for row in userRows {
            if userById[row.trackId] != nil {
                modelContext.delete(row)
            } else {
                userById[row.trackId] = row
            }
        }
        for guest in guestRows {
            if userById[guest.trackId] != nil {
                modelContext.delete(guest)
            } else {
                guest.ownerKey = userKey
                guest.isSynced = false
                userById[guest.trackId] = guest
            }
        }
    }

    private func mergeChannels(from guestKey: String, to userKey: String) {
        let guestRows = (try? modelContext.fetch(
            FetchDescriptor<UserSubscribedChannel>(predicate: #Predicate { $0.ownerKey == guestKey })
        )) ?? []
        let userRows = (try? modelContext.fetch(
            FetchDescriptor<UserSubscribedChannel>(predicate: #Predicate { $0.ownerKey == userKey })
        )) ?? []
        var userById: [String: UserSubscribedChannel] = [:]
        for row in userRows {
            if userById[row.channelId] != nil {
                modelContext.delete(row)
            } else {
                userById[row.channelId] = row
            }
        }
        for guest in guestRows {
            if userById[guest.channelId] != nil {
                modelContext.delete(guest)
            } else {
                guest.ownerKey = userKey
                guest.isSynced = false
                userById[guest.channelId] = guest
            }
        }
    }

    private func mergeNotInterested(from guestKey: String, to userKey: String) {
        let guestRows = (try? modelContext.fetch(
            FetchDescriptor<NotInterestedItem>(predicate: #Predicate { $0.ownerKey == guestKey })
        )) ?? []
        let userRows = (try? modelContext.fetch(
            FetchDescriptor<NotInterestedItem>(predicate: #Predicate { $0.ownerKey == userKey })
        )) ?? []
        var userById: [String: NotInterestedItem] = [:]
        for row in userRows {
            if userById[row.videoId] != nil {
                modelContext.delete(row)
            } else {
                userById[row.videoId] = row
            }
        }
        for guest in guestRows {
            if userById[guest.videoId] != nil {
                modelContext.delete(guest)
            } else {
                guest.ownerKey = userKey
                userById[guest.videoId] = guest
            }
        }
    }

    private func deduplicateSystemPlaylists(for key: String) {
        for systemType in [SystemPlaylistType.favorites, SystemPlaylistType.watchLater] {
            let duplicates = fetchPlaylists(ownerKey: key).filter { $0.systemType == systemType }
            guard duplicates.count > 1 else { continue }
            let canonical = duplicates.max { a, b in
                if a.isSynced != b.isSynced { return !a.isSynced && b.isSynced }
                if a.entries.count != b.entries.count { return a.entries.count < b.entries.count }
                return a.updatedAt < b.updatedAt
            }!
            for dup in duplicates where dup.playlistId != canonical.playlistId {
                mergeEntries(from: dup, into: canonical)
                modelContext.delete(dup)
            }
            canonical.isSynced = false
            canonical.updatedAt = .now
        }
    }

    /// Merge custom playlists that share the same normalized name; returns deleted playlistIds (remote orphans).
    @discardableResult
    func deduplicateCustomPlaylists(for key: String? = nil) -> [String] {
        let owner = key ?? ownerKey
        let custom = fetchPlaylists(ownerKey: owner).filter { $0.systemType == nil }
        let groups = Dictionary(grouping: custom) { Self.normalizedPlaylistName($0.name) }
        var orphanIds: [String] = []
        for (nameKey, dups) in groups {
            guard !nameKey.isEmpty, dups.count > 1 else { continue }
            let canonical = dups.max { a, b in
                if a.isSynced != b.isSynced { return !a.isSynced && b.isSynced }
                if a.entries.count != b.entries.count { return a.entries.count < b.entries.count }
                return a.updatedAt < b.updatedAt
            }!
            for dup in dups where dup.playlistId != canonical.playlistId {
                orphanIds.append(dup.playlistId)
                mergeEntries(from: dup, into: canonical)
                modelContext.delete(dup)
            }
            canonical.isSynced = false
            canonical.updatedAt = .now
        }
        return orphanIds
    }

    static func normalizedPlaylistName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func mergeEntries(from source: LibraryPlaylist, into target: LibraryPlaylist) {
        let live = liveTracksByIdentifier()
        let existingIds = Set(target.entries.compactMap { storedTrack(for: $0, live: live)?.trackId })
        var nextPos = target.entries.count
        for entry in source.entries.sorted(by: { $0.position < $1.position }) {
            guard let track = storedTrack(for: entry, live: live), !existingIds.contains(track.trackId) else { continue }
            let copy = LibraryPlaylistEntry(
                position: nextPos,
                track: track,
                createdAt: entry.createdAt,
                isSynced: false
            )
            target.entries.append(copy)
            nextPos += 1
        }
    }

    private func fetchPlaylists(ownerKey key: String) -> [LibraryPlaylist] {
        (try? modelContext.fetch(
            FetchDescriptor<LibraryPlaylist>(predicate: #Predicate { $0.ownerKey == key })
        )) ?? []
    }

    // MARK: - Tracks (global catalogue)

    func upsertTrack(from item: VideoItem, durationSeconds: Int = 0) -> LibraryTrack {
        let resolvedDuration = durationSeconds > 0
            ? durationSeconds
            : DurationFormat.seconds(from: item.durationText)
        let durationText = item.durationText ?? DurationFormat.text(seconds: resolvedDuration)
        let trackId = item.videoId
        var descriptor = FetchDescriptor<LibraryTrack>(
            predicate: #Predicate { $0.trackId == trackId }
        )
        descriptor.fetchLimit = 1
        let thumb = item.thumbnailURL?.absoluteString
        if let existing = try? modelContext.fetch(descriptor).first {
            // Stream resolve / sync often falls back to title == videoId; never wipe a real title.
            if TrackTitle.shouldReplace(existing: existing.title, with: item.title, videoId: trackId) {
                existing.setCatalogueTitle(item.title)
                noteSongListChanged()
            } else {
                existing.titleIsPlaceholder = TrackTitle.isPlaceholder(existing.title, videoId: trackId)
            }
            let artist = item.channelName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !artist.isEmpty {
                existing.primaryArtistName = artist
            }
            if let thumb, shouldReplaceThumbnail(existing.thumbnailHigh, with: thumb) {
                existing.thumbnailHigh = thumb
                noteSongListChanged()
            }
            if resolvedDuration > 0, existing.durationSeconds != resolvedDuration {
                existing.durationSeconds = resolvedDuration
                existing.durationText = durationText
                noteSongListChanged()
            } else if let durationText, existing.durationText != durationText {
                existing.durationText = durationText
                noteSongListChanged()
            }
            existing.updatedAt = .now
            return existing
        }
        let track = LibraryTrack(
            trackId: item.videoId,
            title: TrackTitle.preferred(item.title, videoId: item.videoId),
            durationSeconds: resolvedDuration,
            durationText: durationText,
            thumbnailHigh: thumb,
            primaryArtistName: item.channelName.nilIfEmpty
        )
        modelContext.insert(track)
        noteTrackInserted(track)
        noteSongListChanged()
        return track
    }

    /// A downloaded cover file stays. A later remote poster must not replace it.
    private func shouldReplaceThumbnail(_ existing: String?, with incoming: String) -> Bool {
        guard let existing, existing.hasPrefix("file:") else { return true }
        if incoming.hasPrefix("file:") { return true }
        // A purged save path must not keep blocking the remote poster.
        guard let url = URL(string: existing) else { return true }
        return !FileManager.default.fileExists(atPath: url.path)
    }

    @discardableResult
    func upsertTrackEntity(_ track: LibraryTrack) -> LibraryTrack {
        let trackId = track.trackId
        var descriptor = FetchDescriptor<LibraryTrack>(
            predicate: #Predicate { $0.trackId == trackId }
        )
        descriptor.fetchLimit = 1
        if let existing = try? modelContext.fetch(descriptor).first {
            if TrackTitle.shouldReplace(existing: existing.title, with: track.title, videoId: trackId) {
                existing.setCatalogueTitle(track.title)
                noteSongListChanged()
            } else {
                existing.titleIsPlaceholder = TrackTitle.isPlaceholder(existing.title, videoId: trackId)
            }
            if track.durationSeconds > 0 { existing.durationSeconds = track.durationSeconds }
            if let text = track.durationText { existing.durationText = text }
            if let v = track.thumbnailLow { existing.thumbnailLow = v }
            if let v = track.thumbnailMedium { existing.thumbnailMedium = v }
            if let v = track.thumbnailHigh, shouldReplaceThumbnail(existing.thumbnailHigh, with: v) {
                existing.thumbnailHigh = v
                noteSongListChanged()
            }
            if track.viewCount > 0 { existing.viewCount = track.viewCount }
            if let v = track.viewCountText { existing.viewCountText = v }
            if let v = track.publishedText { existing.publishedText = v }
            if let v = track.primaryArtistId { existing.primaryArtistId = v }
            if let v = track.primaryArtistName?.nilIfEmpty { existing.primaryArtistName = v }
            existing.updatedAt = .now
            return existing
        }
        track.titleIsPlaceholder = TrackTitle.isPlaceholder(track.title, videoId: track.trackId)
        modelContext.insert(track)
        noteTrackInserted(track)
        noteSongListChanged()
        return track
    }

    func track(id trackId: String) -> LibraryTrack? {
        var descriptor = FetchDescriptor<LibraryTrack>(
            predicate: #Predicate { $0.trackId == trackId }
        )
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    func favoritesPlaylist() -> LibraryPlaylist? {
        fetchPlaylist(systemType: SystemPlaylistType.favorites)
    }

    func allPlaylists() -> [LibraryPlaylist] {
        playlistsInLibraryOrder()
    }

    /// Library tab / Save-to-library picker: Liked → custom (oldest → newest).
    /// Watch later is no longer shown or offered.
    func playlistsInLibraryOrder() -> [LibraryPlaylist] {
        let key = ownerKey
        let all = (try? modelContext.fetch(
            FetchDescriptor<LibraryPlaylist>(predicate: #Predicate { $0.ownerKey == key })
        )) ?? []
        let liked = all.first { $0.systemType == SystemPlaylistType.favorites }
        let custom = all
            .filter { $0.systemType == nil }
            .sorted { $0.sortCreatedAt < $1.sortCreatedAt }
        return [liked].compactMap { $0 } + custom
    }

    func historyVideos(limit: Int? = nil) -> [VideoItem] {
        historyDisplayItems(limit: limit).map(\.item)
    }

    /// History rows with last-played progress for the History screen.
    /// The list never exceeds `historyLimit`. Pass a smaller limit for a preview.
    func historyDisplayItems(limit: Int? = nil) -> [HistoryDisplayItem] {
        let capped = min(limit ?? Self.historyLimit, Self.historyLimit)
        let rows = lastPlayed(limit: capped)
        guard !rows.isEmpty else { return [] }
        let ids = rows.map(\.trackId)
        let tracksById = Dictionary(
            uniqueKeysWithValues: tracks(ids: ids).map { ($0.trackId, $0) }
        )
        let metaById = Dictionary(
            uniqueKeysWithValues: allMetadata().map { ($0.trackId, $0) }
        )
        return rows.compactMap { row in
            guard let track = tracksById[row.trackId] else { return nil }
            return HistoryDisplayItem(
                item: displayItem(for: track.asVideoItem, metaById: metaById),
                progressMs: row.progressMs,
                durationSeconds: track.durationSeconds,
                lastPlayedAt: row.lastPlayedAt
            )
        }
    }

    /// Persist listen position without reshuffling History order (`lastPlayedAt` unchanged).
    func updateLastPlayedProgress(trackId: String, progressMs: Int64) {
        let trimmed = trackId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, progressMs >= 0 else { return }
        let key = ownerKey
        var descriptor = FetchDescriptor<UserTrackLastPlayed>(
            predicate: #Predicate { $0.ownerKey == key && $0.trackId == trimmed }
        )
        descriptor.fetchLimit = 1
        guard let existing = try? modelContext.fetch(descriptor).first else { return }
        if existing.progressMs == progressMs { return }
        existing.progressMs = progressMs
        try? modelContext.save()
        progressDirtyTrackId = trimmed
    }

    /// Pause, skip, background, or the end of a song. Marks one row dirty and uploads only that table.
    func flushLastPlayedProgressForSync() {
        guard let id = progressDirtyTrackId else { return }
        progressDirtyTrackId = nil
        let key = ownerKey
        var descriptor = FetchDescriptor<UserTrackLastPlayed>(
            predicate: #Predicate { $0.ownerKey == key && $0.trackId == id }
        )
        descriptor.fetchLimit = 1
        if let row = try? modelContext.fetch(descriptor).first {
            row.isSynced = false
            try? modelContext.save()
        }
        onLastPlayedProgressSync?()
    }

    func unsyncedPlaylists() -> [LibraryPlaylist] {
        let key = ownerKey
        return (try? modelContext.fetch(
            FetchDescriptor<LibraryPlaylist>(
                predicate: #Predicate { $0.ownerKey == key && $0.isSynced == false }
            )
        )) ?? []
    }

    /// Entries still waiting to upload. Caller skips imported playlists and local files.
    func unsyncedPlaylistEntries() -> [LibraryPlaylistEntry] {
        let rows = (try? modelContext.fetch(
            FetchDescriptor<LibraryPlaylistEntry>(
                predicate: #Predicate { $0.isSynced == false }
            )
        )) ?? []
        let key = ownerKey
        return rows.filter { entry in
            guard let playlist = entry.playlist else { return false }
            return playlist.ownerKey == key
        }
    }

    func unsyncedHistory() -> [PlaybackHistoryItem] {
        let key = ownerKey
        return (try? modelContext.fetch(
            FetchDescriptor<PlaybackHistoryItem>(
                predicate: #Predicate { $0.ownerKey == key && $0.isSynced == false }
            )
        )) ?? []
    }

    func unsyncedMetadata() -> [UserTrackMetadata] {
        let key = ownerKey
        return (try? modelContext.fetch(
            FetchDescriptor<UserTrackMetadata>(
                predicate: #Predicate { $0.ownerKey == key && $0.isSynced == false }
            )
        )) ?? []
    }

    func unsyncedChannels() -> [UserSubscribedChannel] {
        let key = ownerKey
        return (try? modelContext.fetch(
            FetchDescriptor<UserSubscribedChannel>(
                predicate: #Predicate { $0.ownerKey == key && $0.isSynced == false }
            )
        )) ?? []
    }

    func unsyncedLastPlayedRows() -> [UserTrackLastPlayed] {
        let key = ownerKey
        return (try? modelContext.fetch(
            FetchDescriptor<UserTrackLastPlayed>(
                predicate: #Predicate { $0.ownerKey == key && $0.isSynced == false }
            )
        )) ?? []
    }

    /// Distinct tracks with at least one confirmed successful playback (not resolve-only / failed open).
    func successfullyPlayedSongs(limit: Int = 500) -> [VideoItem] {
        let key = ownerKey
        var descriptor = FetchDescriptor<UserTrackLastPlayed>(
            predicate: #Predicate {
                $0.ownerKey == key && $0.firstSuccessfulPlayAt != nil
            },
            sortBy: [SortDescriptor(\.lastPlayedAt, order: .reverse)]
        )
        descriptor.fetchLimit = limit
        let rows = (try? modelContext.fetch(descriptor)) ?? []
        guard !rows.isEmpty else { return [] }
        let ids = rows.map(\.trackId)
        let tracksById = Dictionary(
            uniqueKeysWithValues: tracks(ids: ids).map { ($0.trackId, $0) }
        )
        let imported = tracksById.values.contains { $0.isImportedLocally }
        let metaById: [String: UserTrackMetadata] = imported
            ? Dictionary(uniqueKeysWithValues: allMetadata().map { ($0.trackId, $0) })
            : [:]
        return rows.compactMap { row in
            guard let track = tracksById[row.trackId] else { return nil }
            let item = track.asVideoItem
            guard track.isImportedLocally else { return item }
            return displayItem(for: item, metaById: metaById)
        }
    }

    func successfullyPlayedSongCount() -> Int {
        let key = ownerKey
        return (try? modelContext.fetchCount(FetchDescriptor<UserTrackLastPlayed>(
            predicate: #Predicate {
                $0.ownerKey == key && $0.firstSuccessfulPlayAt != nil
            }
        ))) ?? 0
    }

    /// Rows still in the store. A playlist entry can keep a deleted track; reading it traps.
    func liveTracksByIdentifier() -> [PersistentIdentifier: LibraryTrack] {
        if let savedLiveTracks { return savedLiveTracks }
        let stored = (try? modelContext.fetch(FetchDescriptor<LibraryTrack>())) ?? []
        var live: [PersistentIdentifier: LibraryTrack] = [:]
        live.reserveCapacity(stored.count)
        for track in stored {
            live[track.persistentModelID] = track
        }
        savedLiveTracks = live
        return live
    }

    func storedTrack(
        for entry: LibraryPlaylistEntry,
        live: [PersistentIdentifier: LibraryTrack]
    ) -> LibraryTrack? {
        guard let related = entry.track else { return nil }
        return live[related.persistentModelID]
    }

    /// Songs the playlist detail page can actually show. Dangling entries are left out.
    func resolvedTrackCount(for playlist: LibraryPlaylist) -> Int {
        let live = liveTracksByIdentifier()
        return playlist.entries.reduce(0) { count, entry in
            storedTrack(for: entry, live: live) == nil ? count : count + 1
        }
    }

    /// Drop this owner's entries whose track row is already gone, without reading the dead row.
    @discardableResult
    func discardEntriesPointingAtMissingTracks() -> Int {
        let live = liveTracksByIdentifier()
        let key = ownerKey
        let playlists = (try? modelContext.fetch(
            FetchDescriptor<LibraryPlaylist>(predicate: #Predicate { $0.ownerKey == key })
        )) ?? []
        var removed = 0
        for playlist in playlists {
            for entry in Array(playlist.entries) {
                if let related = entry.track, live[related.persistentModelID] != nil {
                    continue
                }
                modelContext.delete(entry)
                removed += 1
            }
        }
        if removed > 0 {
            saveLocalOnly()
        }
        return removed
    }

    /// Distinct tracks saved in this account's library playlists (liked, custom, imported, watch later).
    func savedLibrarySongCount() -> Int {
        if let savedSavedSongCount { return savedSavedSongCount }
        let live = liveTracksByIdentifier()
        var ids = Set<String>()
        for playlist in fetchPlaylists(ownerKey: ownerKey) {
            for entry in playlist.entries {
                guard let id = storedTrack(for: entry, live: live)?.trackId, !id.isEmpty else { continue }
                ids.insert(id)
            }
        }
        savedSavedSongCount = ids.count
        return ids.count
    }

    private func tracks(ids: [String]) -> [LibraryTrack] {
        guard !ids.isEmpty else { return [] }
        let wanted = ids
        return (try? modelContext.fetch(
            FetchDescriptor<LibraryTrack>(predicate: #Predicate { wanted.contains($0.trackId) })
        )) ?? []
    }

    enum LibrarySongSort: Hashable {
        case recentActivity
        case recentlySaved
        case title
        case duration
    }

    func librarySongs(sort: LibrarySongSort = .recentlySaved) -> [VideoItem] {
        if let saved = savedSongsBySort[sort] { return saved }
        let built = assembleLibrarySongs(sort: sort)
        savedSongsBySort[sort] = built
        return built
    }

    private func assembleLibrarySongs(sort: LibrarySongSort) -> [VideoItem] {
        struct Acc {
            var item: VideoItem
            var activity: Date
            var saved: Date
        }

        // One metadata fetch for the whole library — avoids N+1 SwiftData hits at 1000+ tracks.
        let metaById = Dictionary(
            uniqueKeysWithValues: allMetadata().map { ($0.trackId, $0) }
        )
        var byId: [String: Acc] = [:]
        let recentPlays = lastPlayed(limit: 500)
        let playedAtById = Dictionary(
            recentPlays.map { ($0.trackId, $0.lastPlayedAt) },
            uniquingKeysWith: { a, b in max(a, b) }
        )

        let live = liveTracksByIdentifier()
        var liveByTrackId: [String: LibraryTrack] = [:]
        liveByTrackId.reserveCapacity(live.count)
        for track in live.values where liveByTrackId[track.trackId] == nil {
            liveByTrackId[track.trackId] = track
        }
        var songPlaylists = allPlaylists()
        if let watchLater = fetchPlaylist(systemType: SystemPlaylistType.watchLater) {
            songPlaylists.append(watchLater)
        }
        for playlist in songPlaylists {
            for entry in playlist.entries {
                guard let track = storedTrack(for: entry, live: live) else { continue }
                let id = track.trackId
                let item = displayItem(for: track.asVideoItem, metaById: metaById)
                let saved = entry.createdAt
                let activity = max(playedAtById[id] ?? .distantPast, saved)
                if let prev = byId[id] {
                    byId[id] = Acc(
                        item: item,
                        activity: max(prev.activity, activity),
                        saved: max(prev.saved, saved)
                    )
                } else {
                    byId[id] = Acc(item: item, activity: activity, saved: saved)
                }
            }
        }

        // Imported / local-only tracks live in the Imported system playlist, which is
        // intentionally hidden from the Playlists tab — still surface them in Songs.
        for track in importedTracks() {
            let id = track.trackId
            let item = displayItem(for: track.asVideoItem, metaById: metaById)
            let saved = track.updatedAt
            let activity = max(playedAtById[id] ?? .distantPast, saved)
            if let prev = byId[id] {
                byId[id] = Acc(
                    item: item,
                    activity: max(prev.activity, activity),
                    saved: max(prev.saved, saved)
                )
            } else {
                byId[id] = Acc(item: item, activity: activity, saved: saved)
            }
        }

        for row in recentPlays.prefix(200) {
            let id = row.trackId
            guard byId[id] == nil, let track = liveByTrackId[id] else { continue }
            let at = playedAtById[id] ?? row.lastPlayedAt
            byId[id] = Acc(
                item: displayItem(for: track.asVideoItem, metaById: metaById),
                activity: at,
                saved: at
            )
        }

        let values = Array(byId.values)
        switch sort {
        case .recentActivity:
            return values.sorted { $0.activity > $1.activity }.map(\.item)
        case .recentlySaved:
            return values.sorted { $0.saved > $1.saved }.map(\.item)
        case .title:
            return values.sorted {
                $0.item.title.localizedCaseInsensitiveCompare($1.item.title) == .orderedAscending
            }.map(\.item)
        case .duration:
            // Precompute seconds once — avoid O(n log n) repeated string parses.
            return values
                .map { ($0, DurationFormat.seconds(from: $0.item.durationText)) }
                .sorted {
                    if $0.1 != $1.1 { return $0.1 > $1.1 }
                    return $0.0.item.title.localizedCaseInsensitiveCompare($1.0.item.title) == .orderedAscending
                }
                .map(\.0.item)
        }
    }

    /// Video IDs marked not-interested for the current owner (single fetch).
    func notInterestedVideoIds() -> Set<String> {
        let key = ownerKey
        let rows = (try? modelContext.fetch(
            FetchDescriptor<NotInterestedItem>(predicate: #Predicate { $0.ownerKey == key })
        )) ?? []
        return Set(rows.map(\.videoId))
    }

    func removeTracksFromLocalLibrary(trackIds: [String]) {
        let ids = Set(trackIds)
        guard !ids.isEmpty else { return }
        #if targetEnvironment(macCatalyst)
        for id in ids {
            MacSongSaveDownloads.cancel(videoId: id)
        }
        #endif
        let key = ownerKey
        var removedByPlaylist: [String: [String]] = [:]
        var localAudioChanged = false
        // Include Imported system playlist (excluded from `allPlaylists()` / Playlists tab).
        var playlistsToScan = allPlaylists()
        if let imported = importedPlaylist(),
           !playlistsToScan.contains(where: { $0.playlistId == imported.playlistId })
        {
            playlistsToScan.append(imported)
        }
        if let watchLater = fetchPlaylist(systemType: SystemPlaylistType.watchLater),
           !playlistsToScan.contains(where: { $0.playlistId == watchLater.playlistId })
        {
            playlistsToScan.append(watchLater)
        }
        let live = liveTracksByIdentifier()
        for playlist in playlistsToScan {
            let doomed = playlist.entries.filter { entry in
                guard let tid = storedTrack(for: entry, live: live)?.trackId else { return false }
                return ids.contains(tid)
            }
            guard !doomed.isEmpty else { continue }
            let removedIds = doomed.compactMap { storedTrack(for: $0, live: live)?.trackId }
            for entry in doomed {
                modelContext.delete(entry)
            }
            for (index, remaining) in playlist.entries.sorted(by: { $0.position < $1.position }).enumerated() {
                remaining.position = index
            }
            playlist.updatedAt = .now
            if playlist.systemType != SystemPlaylistType.imported {
                playlist.isSynced = false
            }
            if !removedIds.isEmpty {
                removedByPlaylist[playlist.playlistId] = removedIds
            }
        }
        for id in ids {
            clearSavedCoverReference(trackId: id)
            var lastPlayedDescriptor = FetchDescriptor<UserTrackLastPlayed>(
                predicate: #Predicate { $0.ownerKey == key && $0.trackId == id }
            )
            lastPlayedDescriptor.fetchLimit = 1
            if let row = try? modelContext.fetch(lastPlayedDescriptor).first {
                modelContext.delete(row)
            }

            let historyDescriptor = FetchDescriptor<PlaybackHistoryItem>(
                predicate: #Predicate { $0.ownerKey == key && $0.trackId == id }
            )
            if let rows = try? modelContext.fetch(historyDescriptor) {
                for row in rows {
                    modelContext.delete(row)
                }
            }

            var metaDescriptor = FetchDescriptor<UserTrackMetadata>(
                predicate: #Predicate { $0.ownerKey == key && $0.trackId == id }
            )
            metaDescriptor.fetchLimit = 1
            if let meta = try? modelContext.fetch(metaDescriptor).first {
                if let thumb = meta.customThumbnailUrl {
                    TrackThumbnailStorage.deleteIfLocal(thumb)
                }
                TrackThumbnailStorage.deleteFile(for: id)
                modelContext.delete(meta)
            } else {
                TrackThumbnailStorage.deleteFile(for: id)
            }

            // Drop sandboxed import media + LibraryTrack row for local imports.
            if LocalTrackID.isLocal(id) || track(id: id)?.isImportedLocally == true {
                LocalMediaStore.shared.remove(trackId: id)
                if let row = track(id: id) {
                    noteTrackDeleted(row)
                    modelContext.delete(row)
                    localAudioChanged = true
                }
            }
        }
        if localAudioChanged {
            noteLocalAudioChanged()
            discardEntriesPointingAtMissingTracks()
        }
        noteSongListChanged()
        save()
        Task { await refreshPhoneOnlineSaveRetention() }
        for (playlistId, removedIds) in removedByPlaylist {
            onTracksRemovedFromPlaylist?(playlistId, removedIds)
        }
        let purgeIds = Array(ids)
        Task {
            for videoId in purgeIds {
                await PlaybackMediaStore.shared.remove(videoId: videoId)
            }
        }
    }

    func playbackHistory(limit: Int? = nil) -> [PlaybackHistoryItem] {
        let key = ownerKey
        var descriptor = FetchDescriptor<PlaybackHistoryItem>(
            predicate: #Predicate { $0.ownerKey == key },
            sortBy: [SortDescriptor(\.playedAt, order: .reverse)]
        )
        if let limit {
            descriptor.fetchLimit = limit
        }
        return (try? modelContext.fetch(descriptor)) ?? []
    }

    func history(limit: Int? = nil) -> [PlaybackHistoryItem] {
        playbackHistory(limit: limit)
    }

    func lastPlayed(limit: Int? = nil) -> [UserTrackLastPlayed] {
        let key = ownerKey
        var descriptor = FetchDescriptor<UserTrackLastPlayed>(
            predicate: #Predicate { $0.ownerKey == key },
            sortBy: [SortDescriptor(\.lastPlayedAt, order: .reverse)]
        )
        if let limit {
            descriptor.fetchLimit = limit
        }
        return (try? modelContext.fetch(descriptor)) ?? []
    }

    /// Keep phone replay files for playlist songs. History keeps only the newest plays.
    func refreshPhoneOnlineSaveRetention() async {
        #if targetEnvironment(macCatalyst)
        return
        #else
        let playlistProtected = phoneOnlineSavePlaylistProtectedIds()
        let historyIds = lastPlayed().map(\.trackId)
        let keepCount = PlaybackStorePolicy.phoneOnlineSaveHistoryKeepCount
        let recentHistory = Set(historyIds.prefix(keepCount))
        let staleHistory = Set(historyIds.dropFirst(keepCount))
        await PlaybackMediaStore.shared.applyPhoneOnlineSaveRetention(
            playlistProtected: playlistProtected,
            recentHistory: recentHistory,
            staleHistory: staleHistory
        )
        #endif
    }

    /// True when the song is in Liked, Watch Later, or a custom playlist. History does not count.
    func isInPhoneOnlineSavePlaylist(videoId: String) -> Bool {
        let id = videoId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return false }
        return phoneOnlineSavePlaylistProtectedIds().contains(id)
    }

    /// Liked, Watch Later, and custom playlists keep their phone replay save.
    private func phoneOnlineSavePlaylistProtectedIds() -> Set<String> {
        let live = liveTracksByIdentifier()
        var ids = Set<String>()
        var playlists = allPlaylists()
        if let watchLater = fetchPlaylist(systemType: SystemPlaylistType.watchLater),
           !playlists.contains(where: { $0.playlistId == watchLater.playlistId })
        {
            playlists.append(watchLater)
        }
        for playlist in playlists {
            if playlist.systemType == SystemPlaylistType.imported { continue }
            for entry in playlist.entries {
                guard let trackId = storedTrack(for: entry, live: live)?.trackId, !trackId.isEmpty else { continue }
                ids.insert(trackId)
            }
        }
        return ids
    }

    func allMetadata() -> [UserTrackMetadata] {
        if let savedMetadata { return savedMetadata }
        let key = ownerKey
        let rows = (try? modelContext.fetch(
            FetchDescriptor<UserTrackMetadata>(predicate: #Predicate { $0.ownerKey == key })
        )) ?? []
        savedMetadata = rows
        return rows
    }

    func allSubscribedChannels() -> [UserSubscribedChannel] {
        let key = ownerKey
        let descriptor = FetchDescriptor<UserSubscribedChannel>(
            predicate: #Predicate { $0.ownerKey == key },
            sortBy: [SortDescriptor(\.subscribedAt, order: .reverse)]
        )
        return (try? modelContext.fetch(descriptor)) ?? []
    }

    func isSubscribed(channelId: String) -> Bool {
        guard ChannelID.isBrowsable(channelId) else { return false }
        return subscribedChannel(id: channelId) != nil
    }

    func subscribedChannel(id channelId: String) -> UserSubscribedChannel? {
        let id = channelId.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = ownerKey
        var descriptor = FetchDescriptor<UserSubscribedChannel>(
            predicate: #Predicate { $0.ownerKey == key && $0.channelId == id }
        )
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    @discardableResult
    func toggleSubscribeChannel(
        channelId: String,
        title: String,
        avatarUrl: String? = nil,
        handle: String? = nil,
        subscriberCountText: String? = nil,
        descriptionText: String? = nil
    ) -> Bool {
        guard ChannelID.isBrowsable(channelId) else { return false }
        let id = channelId.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existing = subscribedChannel(id: id) {
            modelContext.delete(existing)
            save()
            onUnsubscribeChannel?(id)
            AppAnalytics.libraryRemove(action: "subscribe")
            return false
        }
        let channel = UserSubscribedChannel(
            ownerKey: ownerKey,
            channelId: id,
            title: title.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? id,
            handle: handle,
            avatarUrl: avatarUrl,
            subscriberCountText: subscriberCountText,
            descriptionText: descriptionText,
            subscribedAt: .now,
            isSynced: false
        )
        modelContext.insert(channel)
        save()
        AppAnalytics.libraryAdd(action: "subscribe")
        return true
    }

    func isFavorite(videoId: String) -> Bool {
        guard let fav = favoritesPlaylist(), let live = track(id: videoId) else { return false }
        let identifier = live.persistentModelID
        return fav.entries.contains { $0.track?.persistentModelID == identifier }
    }

    func toggleFavorite(item: VideoItem) {
        guard let fav = favoritesPlaylist() else { return }
        if let live = track(id: item.videoId),
           let entry = fav.entries.first(where: { $0.track?.persistentModelID == live.persistentModelID }) {
            modelContext.delete(entry)
            AppAnalytics.libraryRemove(action: "like")
            noteSongListChanged()
        } else {
            let track = upsertTrack(from: item)
            let entry = LibraryPlaylistEntry(position: fav.entries.count, track: track)
            fav.entries.append(entry)
            fav.updatedAt = .now
            fav.isSynced = false
            ReviewPromptCoordinator.shared.recordPositiveAction()
            AppAnalytics.libraryAdd(action: "like")
            noteSongListChanged()
        }
        save()
        Task { await refreshPhoneOnlineSaveRetention() }
    }

    func createPlaylist(name: String, playlistId: String = UUID().uuidString) -> LibraryPlaylist {
        let playlist = LibraryPlaylist(
            ownerKey: ownerKey,
            playlistId: playlistId,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        modelContext.insert(playlist)
        save()
        ReviewPromptCoordinator.shared.recordPositiveAction()
        return playlist
    }

    func insertImportedPlaylist(_ playlist: LibraryPlaylist, persist: Bool = true) {
        if playlist.ownerKey.isEmpty {
            playlist.ownerKey = ownerKey
        }
        if allPlaylists().contains(where: { $0.playlistId == playlist.playlistId }) { return }
        modelContext.insert(playlist)
        if persist { save() }
    }

    /// - Parameters:
    ///   - persist: when false, skips save/onMutate (used by bulk sync pull).
    ///   - markDirty: when false, keeps playlist sync flags (remote pull).
    @discardableResult
    func add(
        item: VideoItem,
        to playlist: LibraryPlaylist,
        persist: Bool = true,
        markDirty: Bool = true
    ) -> Bool {
        let target = self.playlist(id: playlist.playlistId) ?? playlist
        let live = liveTracksByIdentifier()
        let alreadySaved = target.entries.contains { entry in
            storedTrack(for: entry, live: live)?.trackId == item.videoId
        }
        if alreadySaved { return false }
        let track = upsertTrack(from: item)
        if target.entries.contains(where: { storedTrack(for: $0, live: live)?.trackId == track.trackId }) {
            return false
        }
        let entry = LibraryPlaylistEntry(
            position: target.entries.count,
            track: track,
            isSynced: !markDirty
        )
        target.entries.append(entry)
        noteSongListChanged()
        if markDirty {
            target.updatedAt = .now
            target.isSynced = false
        }
        if persist {
            save()
            if markDirty {
                AppAnalytics.libraryAdd(action: "save")
            }
            Task { await refreshPhoneOnlineSaveRetention() }
        }
        return true
    }

    func recordPlayback(_ item: NowPlayingItem, durationSeconds: Int = 0, progressMs: Int64 = 0) {
        let resolvedDuration = durationSeconds > 0
            ? durationSeconds
            : DurationFormat.seconds(from: item.durationText)
        let video = VideoItem(
            videoId: item.videoId,
            title: item.title,
            channelName: item.channelName,
            thumbnailURL: item.thumbnailURL,
            channelAvatarURL: item.channelAvatarURL,
            durationText: DurationFormat.text(seconds: resolvedDuration) ?? item.durationText
        )
        let track = upsertTrack(from: video, durationSeconds: resolvedDuration)
        if let channelId = item.channelId, ChannelID.isBrowsable(channelId) {
            track.primaryArtistId = channelId
            track.primaryArtistName = item.channelName
        }

        let key = ownerKey
        let now = Date.now
        let history = PlaybackHistoryItem(
            ownerKey: key,
            trackId: item.videoId,
            playedAt: now,
            progressMs: progressMs,
            isSynced: false
        )
        modelContext.insert(history)

        let trackId = item.videoId
        var descriptor = FetchDescriptor<UserTrackLastPlayed>(
            predicate: #Predicate { $0.ownerKey == key && $0.trackId == trackId }
        )
        descriptor.fetchLimit = 1
        if let existing = try? modelContext.fetch(descriptor).first {
            existing.lastPlayedAt = now
            existing.progressMs = progressMs
            if existing.firstSuccessfulPlayAt == nil {
                existing.firstSuccessfulPlayAt = now
            }
            existing.isSynced = false
            noteSongListChanged(sorts: [.recentActivity])
        } else {
            modelContext.insert(
                UserTrackLastPlayed(
                    ownerKey: key,
                    trackId: trackId,
                    lastPlayedAt: now,
                    progressMs: progressMs,
                    firstSuccessfulPlayAt: now,
                    isSynced: false
                )
            )
            noteSongListChanged()
        }
        trimHistoryIfNeeded(persist: false)
        save()
        noteHistoryChanged()
        Task { await refreshPhoneOnlineSaveRetention() }
    }

    /// Count one confirmed audible start. History trimming does not delete these totals.
    func beginListenSession(trackId: String, sourceKind: String, lastPlayedAt: Date = .now) {
        let trimmed = trackId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let row = listenStatsRow(for: trimmed, createIfMissing: true)
        row.playCount += 1
        row.lastPlayedAt = lastPlayedAt
        if !sourceKind.isEmpty {
            row.sourceKind = sourceKind
        }
        save()
    }

    /// Close one listen. Completion is a natural end or at least 80% heard.
    /// An early skip is a manual leave before 30 seconds and under 30% heard.
    func finishListenSession(
        trackId: String,
        listenedMs: Int64,
        completionRatio: Double,
        completed: Bool,
        skipped: Bool,
        sourceKind: String
    ) {
        let trimmed = trackId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let row = listenStats(for: trimmed) else { return }
        let heardMs = max(0, listenedMs)
        let ratio = min(max(completionRatio, 0), 1)
        row.totalListenMs += heardMs
        row.lastCompletionRatio = ratio
        if !sourceKind.isEmpty {
            row.sourceKind = sourceKind
        }
        if completed || ratio >= 0.8 {
            row.completeCount += 1
        } else if skipped, heardMs < 30_000, ratio < 0.3 {
            row.earlySkipCount += 1
        }
        save()
    }

    func listenStats(for trackId: String) -> UserTrackListenStats? {
        let trimmed = trackId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let key = ownerKey
        var descriptor = FetchDescriptor<UserTrackListenStats>(
            predicate: #Predicate { $0.ownerKey == key && $0.trackId == trimmed }
        )
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    func allListenStats() -> [UserTrackListenStats] {
        let key = ownerKey
        let descriptor = FetchDescriptor<UserTrackListenStats>(
            predicate: #Predicate { $0.ownerKey == key },
            sortBy: [SortDescriptor(\.lastPlayedAt, order: .reverse)]
        )
        return (try? modelContext.fetch(descriptor)) ?? []
    }

    private func listenStatsRow(for trackId: String, createIfMissing: Bool) -> UserTrackListenStats {
        let key = ownerKey
        var descriptor = FetchDescriptor<UserTrackListenStats>(
            predicate: #Predicate { $0.ownerKey == key && $0.trackId == trackId }
        )
        descriptor.fetchLimit = 1
        if let existing = try? modelContext.fetch(descriptor).first {
            return existing
        }
        let created = UserTrackListenStats(ownerKey: key, trackId: trackId)
        if createIfMissing {
            modelContext.insert(created)
        }
        return created
    }

    /// Seed play counts from existing play events. Past completions stay unknown.
    private func backfillListenStatsIfNeeded() {
        backfillListenStatsIfNeeded(for: ownerKey)
    }

    private func backfillListenStatsIfNeeded(for key: String) {
        let flag = "ytlite.library.listenStatsBackfill.v1.\(key)"
        guard !UserDefaults.standard.bool(forKey: flag) else { return }
        let events = (try? modelContext.fetch(
            FetchDescriptor<PlaybackHistoryItem>(predicate: #Predicate { $0.ownerKey == key })
        )) ?? []
        var counts: [String: Int] = [:]
        var latest: [String: Date] = [:]
        for event in events {
            counts[event.trackId, default: 0] += 1
            if let current = latest[event.trackId] {
                if event.playedAt > current { latest[event.trackId] = event.playedAt }
            } else {
                latest[event.trackId] = event.playedAt
            }
        }
        let lastPlayed = (try? modelContext.fetch(
            FetchDescriptor<UserTrackLastPlayed>(predicate: #Predicate { $0.ownerKey == key })
        )) ?? []
        for row in lastPlayed {
            if counts[row.trackId] == nil {
                counts[row.trackId] = 1
            }
            if let current = latest[row.trackId] {
                if row.lastPlayedAt > current { latest[row.trackId] = row.lastPlayedAt }
            } else {
                latest[row.trackId] = row.lastPlayedAt
            }
        }
        let tracksById = Dictionary(
            uniqueKeysWithValues: tracks(ids: Array(counts.keys)).map { ($0.trackId, $0) }
        )
        for (trackId, count) in counts {
            var descriptor = FetchDescriptor<UserTrackListenStats>(
                predicate: #Predicate { $0.ownerKey == key && $0.trackId == trackId }
            )
            descriptor.fetchLimit = 1
            let row: UserTrackListenStats
            if let existing = try? modelContext.fetch(descriptor).first {
                row = existing
            } else {
                row = UserTrackListenStats(ownerKey: key, trackId: trackId, lastPlayedAt: latest[trackId] ?? .now)
                modelContext.insert(row)
            }
            if row.playCount == 0 {
                row.playCount = count
            }
            if let playedAt = latest[trackId] {
                row.lastPlayedAt = playedAt
            }
            if let source = tracksById[trackId]?.sourceKind, !source.isEmpty {
                row.sourceKind = source
            } else if LocalTrackID.isLocal(trackId) {
                row.sourceKind = ImportSourceKind.local.rawValue
            }
        }
        save()
        UserDefaults.standard.set(true, forKey: flag)
    }

    /// Drop History songs past `historyLimit`, oldest first.
    func trimHistoryIfNeeded(persist: Bool = true) {
        let key = ownerKey
        var descriptor = FetchDescriptor<UserTrackLastPlayed>(
            predicate: #Predicate { $0.ownerKey == key },
            sortBy: [SortDescriptor(\.lastPlayedAt, order: .reverse)]
        )
        guard let rows = try? modelContext.fetch(descriptor),
              rows.count > Self.historyLimit
        else { return }
        for row in rows.dropFirst(Self.historyLimit) {
            modelContext.delete(row)
        }
        if persist {
            save()
            noteHistoryChanged()
            Task { await refreshPhoneOnlineSaveRetention() }
        }
    }

    func upsertLastPlayedRemote(
        trackId: String,
        lastPlayedAt: Date,
        progressMs: Int64
    ) {
        let key = ownerKey
        var descriptor = FetchDescriptor<UserTrackLastPlayed>(
            predicate: #Predicate { $0.ownerKey == key && $0.trackId == trackId }
        )
        descriptor.fetchLimit = 1
        var changed = false
        if let existing = try? modelContext.fetch(descriptor).first {
            if lastPlayedAt > existing.lastPlayedAt {
                existing.lastPlayedAt = lastPlayedAt
                existing.progressMs = progressMs
                changed = true
            } else if existing.progressMs != progressMs {
                existing.progressMs = progressMs
                changed = true
            }
            existing.isSynced = true
        } else {
            modelContext.insert(
                UserTrackLastPlayed(
                    ownerKey: key,
                    trackId: trackId,
                    lastPlayedAt: lastPlayedAt,
                    progressMs: progressMs,
                    isSynced: true
                )
            )
            changed = true
        }
        if changed {
            noteHistoryChanged()
        }
    }

    func upsertMetadata(_ meta: UserTrackMetadata) {
        if meta.ownerKey.isEmpty {
            meta.ownerKey = ownerKey
        }
        let key = meta.ownerKey
        let trackId = meta.trackId
        var descriptor = FetchDescriptor<UserTrackMetadata>(
            predicate: #Predicate { $0.ownerKey == key && $0.trackId == trackId }
        )
        descriptor.fetchLimit = 1
        if let existing = try? modelContext.fetch(descriptor).first {
            existing.customTitle = meta.customTitle
            existing.customArtistName = meta.customArtistName
            existing.customThumbnailUrl = meta.customThumbnailUrl
            existing.customAlbum = meta.customAlbum
            existing.customYear = meta.customYear
            existing.updatedAt = meta.updatedAt
            existing.isSynced = meta.isSynced
        } else {
            modelContext.insert(meta)
        }
    }

    func upsertSubscribedChannel(_ channel: UserSubscribedChannel) {
        if channel.ownerKey.isEmpty {
            channel.ownerKey = ownerKey
        }
        let key = channel.ownerKey
        let channelId = channel.channelId
        var descriptor = FetchDescriptor<UserSubscribedChannel>(
            predicate: #Predicate { $0.ownerKey == key && $0.channelId == channelId }
        )
        descriptor.fetchLimit = 1
        if let existing = try? modelContext.fetch(descriptor).first {
            existing.title = channel.title
            existing.handle = channel.handle
            existing.avatarUrl = channel.avatarUrl
            existing.subscriberCountText = channel.subscriberCountText
            existing.descriptionText = channel.descriptionText
            existing.subscribedAt = channel.subscribedAt
            existing.isSynced = channel.isSynced
        } else {
            modelContext.insert(channel)
        }
    }

    func removeSubscribedChannelLocally(channelId: String) {
        guard let existing = subscribedChannel(id: channelId) else { return }
        modelContext.delete(existing)
    }

    func deletePlaylist(_ playlist: LibraryPlaylist) {
        guard playlist.systemType == nil else { return }
        modelContext.delete(playlist)
        save()
        Task { await refreshPhoneOnlineSaveRetention() }
    }

    /// Delete by id within the current owner bucket (safe from sheet/action capture).
    @discardableResult
    func deletePlaylist(id playlistId: String) -> Bool {
        let key = ownerKey
        var descriptor = FetchDescriptor<LibraryPlaylist>(
            predicate: #Predicate { $0.ownerKey == key && $0.playlistId == playlistId }
        )
        descriptor.fetchLimit = 1
        guard let playlist = try? modelContext.fetch(descriptor).first,
              playlist.systemType == nil
        else { return false }
        modelContext.delete(playlist)
        save()
        Task { await refreshPhoneOnlineSaveRetention() }
        return true
    }

    func setPlaylistPinned(_ playlist: LibraryPlaylist, pinned: Bool) {
        guard playlist.systemType != SystemPlaylistType.favorites else { return }
        // History is not a LibraryPlaylist system type here; Watch later may pin.
        playlist.isPinned = pinned
        playlist.updatedAt = .now
        playlist.isSynced = false
        save()
    }

    func renamePlaylist(_ playlist: LibraryPlaylist, name: String) {
        guard playlist.systemType == nil else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        playlist.name = trimmed
        playlist.updatedAt = .now
        playlist.isSynced = false
        save()
    }

    /// Same artwork rule as the playlist detail header: a chosen cover, otherwise
    /// up to four track pictures in playlist order (a collage once there are four).
    func playlistArtworkURLs(_ playlist: LibraryPlaylist) -> [URL] {
        if let url = PlaylistCoverStorage.resolveURL(playlist.coverUrlOrPath) {
            return [url]
        }
        guard playlist.systemType == nil else { return [] }
        let live = liveTracksByIdentifier()
        let metaById = Dictionary(uniqueKeysWithValues: allMetadata().map { ($0.trackId, $0) })
        return Array(
            playlist.entries
                .sorted { $0.position < $1.position }
                .compactMap { entry -> URL? in
                    guard let track = storedTrack(for: entry, live: live) else { return nil }
                    return displayItem(for: track.asVideoItem, metaById: metaById).thumbnailURL
                }
                .prefix(4)
        )
    }

    func updatePlaylistCover(_ playlist: LibraryPlaylist, coverUrlOrPath: String?) {
        guard playlist.systemType == nil else { return }
        let previous = playlist.coverUrlOrPath
        if let previous, previous != coverUrlOrPath {
            PlaylistCoverStorage.deleteIfLocal(previous)
        }
        playlist.coverUrlOrPath = coverUrlOrPath
        playlist.updatedAt = .now
        playlist.isSynced = false
        save()
    }

    func setPlaylistCoverImage(_ playlist: LibraryPlaylist, image: UIImage) {
        guard playlist.systemType == nil else { return }
        guard let token = PlaylistCoverStorage.save(image, playlistId: playlist.playlistId) else { return }
        updatePlaylistCover(playlist, coverUrlOrPath: token)
    }

    func reorderPlaylistTracks(_ playlist: LibraryPlaylist, orderedTrackIds: [String]) {
        let live = liveTracksByIdentifier()
        let byId = Dictionary(
            uniqueKeysWithValues: playlist.entries.compactMap { entry -> (String, LibraryPlaylistEntry)? in
                guard let id = storedTrack(for: entry, live: live)?.trackId else { return nil }
                return (id, entry)
            }
        )
        for (index, trackId) in orderedTrackIds.enumerated() {
            guard let entry = byId[trackId] else { continue }
            entry.position = index
            entry.isSynced = false
        }
        playlist.updatedAt = .now
        playlist.isSynced = false
        save()
    }

    func removeLastPlayed(trackIds: [String]) {
        guard !trackIds.isEmpty else { return }
        let key = ownerKey
        let wanted = Set(trackIds)
        for id in trackIds {
            var descriptor = FetchDescriptor<UserTrackLastPlayed>(
                predicate: #Predicate { $0.ownerKey == key && $0.trackId == id }
            )
            descriptor.fetchLimit = 1
            if let row = try? modelContext.fetch(descriptor).first {
                modelContext.delete(row)
            }
        }
        // Drop matching event rows so History stays consistent with last-played.
        if let events = try? modelContext.fetch(
            FetchDescriptor<PlaybackHistoryItem>(predicate: #Predicate { $0.ownerKey == key })
        ) {
            for row in events where wanted.contains(row.trackId) {
                modelContext.delete(row)
            }
        }
        noteSongListChanged()
        save()
        noteHistoryChanged()
        Task { await refreshPhoneOnlineSaveRetention() }
    }

    func remove(trackId: String, from playlist: LibraryPlaylist) {
        guard let liveTrack = track(id: trackId),
              let entry = playlist.entries.first(where: { $0.track?.persistentModelID == liveTrack.persistentModelID })
        else { return }
        let playlistId = playlist.playlistId
        modelContext.delete(entry)
        for (index, remaining) in playlist.entries.sorted(by: { $0.position < $1.position }).enumerated() {
            remaining.position = index
        }
        playlist.updatedAt = .now
        playlist.isSynced = false
        noteSongListChanged()
        save()
        AppAnalytics.libraryRemove(action: "save")
        onTracksRemovedFromPlaylist?(playlistId, [trackId])
        Task { await refreshPhoneOnlineSaveRetention() }
    }

    func playlist(id playlistId: String) -> LibraryPlaylist? {
        let key = ownerKey
        let id = playlistId
        var descriptor = FetchDescriptor<LibraryPlaylist>(
            predicate: #Predicate { $0.ownerKey == key && $0.playlistId == id }
        )
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    // MARK: - Not interested

    func isNotInterested(videoId: String) -> Bool {
        let key = ownerKey
        var descriptor = FetchDescriptor<NotInterestedItem>(
            predicate: #Predicate { $0.ownerKey == key && $0.videoId == videoId }
        )
        descriptor.fetchLimit = 1
        return (try? modelContext.fetch(descriptor))?.first != nil
    }

    @discardableResult
    func toggleNotInterested(videoId: String) -> Bool {
        let key = ownerKey
        var descriptor = FetchDescriptor<NotInterestedItem>(
            predicate: #Predicate { $0.ownerKey == key && $0.videoId == videoId }
        )
        descriptor.fetchLimit = 1
        if let existing = try? modelContext.fetch(descriptor).first {
            modelContext.delete(existing)
            savedHistorySongCount = nil
            save()
            return false
        }
        modelContext.insert(NotInterestedItem(ownerKey: key, videoId: videoId))
        savedHistorySongCount = nil
        save()
        return true
    }

    func removeNotInterested(videoId: String) {
        let key = ownerKey
        var descriptor = FetchDescriptor<NotInterestedItem>(
            predicate: #Predicate { $0.ownerKey == key && $0.videoId == videoId }
        )
        descriptor.fetchLimit = 1
        if let existing = try? modelContext.fetch(descriptor).first {
            modelContext.delete(existing)
            savedHistorySongCount = nil
            save()
        }
    }

    // MARK: - Metadata

    func metadata(for trackId: String) -> UserTrackMetadata? {
        let key = ownerKey
        var descriptor = FetchDescriptor<UserTrackMetadata>(
            predicate: #Predicate { $0.ownerKey == key && $0.trackId == trackId }
        )
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    func saveMetadata(
        trackId: String,
        customTitle: String?,
        customArtistName: String?,
        customThumbnailUrl: String?,
        customAlbum: String?,
        customYear: String?
    ) {
        let cleanedTitle = customTitle?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let cleanedArtist = customArtistName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let cleanedThumb = customThumbnailUrl?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let cleanedAlbum = customAlbum?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let cleanedYear = customYear?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        upsertMetadata(
            UserTrackMetadata(
                ownerKey: ownerKey,
                trackId: trackId,
                customTitle: cleanedTitle,
                customArtistName: cleanedArtist,
                customThumbnailUrl: cleanedThumb,
                customAlbum: cleanedAlbum,
                customYear: cleanedYear,
                updatedAt: .now,
                isSynced: false
            )
        )
        noteSongListChanged()
        save()
    }

    func displayItem(for item: VideoItem) -> VideoItem {
        guard let meta = metadata(for: item.videoId) else { return item }
        return applyMetadata(meta, to: item)
    }

    /// Batch path — pass a preloaded `metaById` from `allMetadata()` to avoid N+1 fetches.
    func displayItem(for item: VideoItem, metaById: [String: UserTrackMetadata]) -> VideoItem {
        guard let meta = metaById[item.videoId] else { return item }
        return applyMetadata(meta, to: item)
    }

    private func applyMetadata(_ meta: UserTrackMetadata, to item: VideoItem) -> VideoItem {
        VideoItem(
            videoId: item.videoId,
            title: meta.customTitle ?? item.title,
            channelName: meta.customArtistName ?? item.channelName,
            subtitle: item.subtitle,
            thumbnailURL: TrackThumbnailStorage.resolveURL(meta.customThumbnailUrl)
                ?? ImportCoverStorage.resolveURL(
                    trackId: item.videoId,
                    stored: item.thumbnailURL?.absoluteString
                )
                ?? PlaybackSavedCover.resolvedThumbnail(
                    videoId: item.videoId,
                    remote: item.thumbnailURL
                ),
            channelAvatarURL: item.channelAvatarURL,
            durationText: item.durationText,
            viewCountText: item.viewCountText,
            publishedTimeText: item.publishedTimeText
        )
    }

    func filterNotInterested(_ items: [VideoItem]) -> [VideoItem] {
        guard !items.isEmpty else { return [] }
        let blocked = notInterestedVideoIds()
        let metaById = Dictionary(
            uniqueKeysWithValues: allMetadata().map { ($0.trackId, $0) }
        )
        return items.compactMap { item in
            guard !blocked.contains(item.videoId) else { return nil }
            return displayItem(for: item, metaById: metaById)
        }
    }

    /// Drop not-interested ids without re-applying metadata (items already enriched).
    func excludingNotInterested(_ items: [VideoItem]) -> [VideoItem] {
        guard !items.isEmpty else { return [] }
        let blocked = notInterestedVideoIds()
        guard !blocked.isEmpty else { return items }
        return items.filter { !blocked.contains($0.videoId) }
    }

    func save() {
        invalidateLibrarySaves()
        try? modelContext.save()
        // Save replaces temporary identifiers. A save keyed by the old ids
        // would hide every track that was just inserted.
        savedLiveTracks = nil
        onMutate?()
    }

    func saveLocalOnly() {
        invalidateLibrarySaves()
        try? modelContext.save()
        savedLiveTracks = nil
    }

    private func invalidateLibrarySaves() {
        pruneDeletedLiveTracks()
        savedMetadata = nil
        savedSavedSongCount = nil
    }

    /// Drop assembled song lists after membership, titles, or covers change.
    private func noteSongListChanged(sorts: Set<LibrarySongSort>? = nil) {
        if let sorts {
            for sort in sorts {
                savedSongsBySort[sort] = nil
            }
        } else {
            savedSongsBySort.removeAll()
        }
    }

    func historySongCount() -> Int {
        if let savedHistorySongCount { return savedHistorySongCount }
        let blocked = notInterestedVideoIds()
        // Same rows the History screen shows: last-played entries whose song still exists.
        let count = historyDisplayItems().reduce(into: 0) { total, item in
            if !blocked.contains(item.item.videoId) { total += 1 }
        }
        savedHistorySongCount = count
        return count
    }

    func offlineSongCount() -> Int {
        if let savedOfflineSongCount { return savedOfflineSongCount }
        let count = offlinePlaylistTracks().count
        savedOfflineSongCount = count
        return count
    }

    private func noteTrackInserted(_ track: LibraryTrack) {
        guard savedLiveTracks != nil else { return }
        savedLiveTracks?[track.persistentModelID] = track
    }

    private func noteTrackDeleted(_ track: LibraryTrack) {
        savedLiveTracks?.removeValue(forKey: track.persistentModelID)
    }

    private func pruneDeletedLiveTracks() {
        guard var live = savedLiveTracks else { return }
        let dead = live.keys.filter { live[$0]?.isDeleted == true }
        guard !dead.isEmpty else { return }
        for id in dead {
            live.removeValue(forKey: id)
        }
        savedLiveTracks = live
    }

    // MARK: - Imported / local-only music

    func importedPlaylist() -> LibraryPlaylist? {
        fetchPlaylist(systemType: SystemPlaylistType.imported)
    }

    /// Imported files plus YouTube tracks that already have a finished offline copy.
    /// Newest added to this list first. Imported rows and saved rows share one timeline.
    func offlinePlaylistTracks() -> [LibraryTrack] {
        let live = liveTracksByIdentifier()
        var byId: [String: (track: LibraryTrack, addedAt: Date)] = [:]
        for entry in importedPlaylist()?.entries ?? [] {
            guard let track = storedTrack(for: entry, live: live) else { continue }
            if track.isImportedLocally, !hasLocalImportFile(track) { continue }
            let added = entry.createdAt
            if let existing = byId[track.trackId] {
                if added > existing.addedAt {
                    byId[track.trackId] = (track, added)
                }
            } else {
                byId[track.trackId] = (track, added)
            }
        }
        for track in live.values where track.isImportedLocally && byId[track.trackId] == nil {
            guard hasLocalImportFile(track) else { continue }
            byId[track.trackId] = (track, track.updatedAt)
        }
        return byId.values
            .sorted { lhs, rhs in
                if lhs.addedAt != rhs.addedAt { return lhs.addedAt > rhs.addedAt }
                return lhs.track.title.localizedCaseInsensitiveCompare(rhs.track.title) == .orderedAscending
            }
            .map(\.track)
    }

    func offlineSavedByteCount(trackId: String) -> Int64? {
        offlineSavedBytes[trackId]
    }

    /// Pull the current playback save into this playlist, and drop save-only rows whose file is gone.
    func refreshOfflinePlaylistFromSave() async {
        let saved = await PlaybackMediaStore.shared.savedSnapshots()
        #if targetEnvironment(macCatalyst)
        for snapshot in saved {
            let cover = PlaybackSavedCover.fileURL(videoId: snapshot.videoId)
            if FileManager.default.fileExists(atPath: cover.path) { continue }
            let remote = httpThumbnailURL(for: snapshot.videoId)
            _ = await PlaybackMediaStore.shared.ensureCover(videoId: snapshot.videoId, thumbnailURL: remote)
        }
        #endif
        syncOfflinePlaylist(saved: saved)
    }

    #if targetEnvironment(macCatalyst)
    private func httpThumbnailURL(for videoId: String) -> URL? {
        if let stored = track(id: videoId)?.thumbnailURLString,
           stored.hasPrefix("http://") || stored.hasPrefix("https://"),
           let url = URL(string: stored) {
            return url
        }
        let session = PlaybackSessionStore.load()
        let items = (session?.items ?? []) + (session?.originalOrder ?? [])
        if let raw = items.first(where: { $0.videoId == videoId })?.thumbnailURL,
           raw.hasPrefix("http://") || raw.hasPrefix("https://"),
           let url = URL(string: raw) {
            return url
        }
        return nil
    }
    #endif

    func syncOfflinePlaylist(saved: [(videoId: String, fileSize: Int64)]) {
        ensureSystemPlaylists()
        guard let playlist = importedPlaylist() else { return }
        let newSizes = Dictionary(saved.map { ($0.videoId, $0.fileSize) }, uniquingKeysWith: { first, _ in first })
        let sizesChanged = newSizes != offlineSavedBytes
        offlineSavedBytes = newSizes
        let savedIds = Set(newSizes.keys)
        var changed = false

        #if targetEnvironment(macCatalyst)
        let feedHints = HomeFeedStore.titleHintsByVideoId()
        let session = PlaybackSessionStore.load()
        let sessionItems = (session?.items ?? []) + (session?.originalOrder ?? [])
        #endif
        for videoId in savedIds {
            #if targetEnvironment(macCatalyst)
            let track = track(id: videoId) ?? ensureSavedOfflineTrack(
                videoId: videoId,
                feedHints: feedHints,
                sessionItems: sessionItems
            )
            if rememberSavedCover(on: track) {
                changed = true
            }
            #else
            guard let track = track(id: videoId) else { continue }
            #endif
            if playlist.entries.contains(where: { $0.track?.persistentModelID == track.persistentModelID }) {
                continue
            }
            let entry = LibraryPlaylistEntry(position: playlist.entries.count, track: track, isSynced: true)
            playlist.entries.append(entry)
            changed = true
        }

        let live = liveTracksByIdentifier()
        let stale = playlist.entries.filter { entry in
            guard let id = storedTrack(for: entry, live: live)?.trackId else { return false }
            if isImportedLocalTrack(id) { return false }
            return !savedIds.contains(id)
        }
        if !stale.isEmpty {
            for entry in stale {
                modelContext.delete(entry)
            }
            changed = true
        }

        if changed {
            let live = playlist.entries.filter { !$0.isDeleted }
            for (index, entry) in live.sorted(by: { $0.position < $1.position }).enumerated() {
                entry.position = index
            }
            playlist.updatedAt = .now
            playlist.isSynced = true
            noteSongListChanged()
            saveLocalOnly()
            noteLocalAudioChanged()
        }
        if changed || sizesChanged {
            onOfflinePlaylistChanged?()
        }
    }

    /// Keep the row pointed at the JPEG saved beside this song.
    private func rememberSavedCover(on track: LibraryTrack) -> Bool {
        let cover = PlaybackSavedCover.fileURL(videoId: track.trackId)
        guard FileManager.default.fileExists(atPath: cover.path) else { return false }
        let stored = cover.absoluteString
        guard track.thumbnailHigh != stored else { return false }
        track.thumbnailHigh = stored
        track.updatedAt = .now
        PlaybackSavedCover.invalidateCoverLookup(videoId: track.trackId)
        return true
    }

    /// Point catalogue rows at cover JPEGs that were just saved for these songs.
    func applySavedCovers(videoIds: [String]) {
        var changed = false
        for videoId in videoIds {
            guard let track = track(id: videoId) else { continue }
            if rememberSavedCover(on: track) {
                changed = true
            }
        }
        if changed {
            noteSongListChanged()
            saveLocalOnly()
        }
    }

    /// The song is gone, so a library row must not keep pointing at its cover file.
    private func clearSavedCoverReference(trackId: String) {
        guard let track = track(id: trackId) else { return }
        guard let high = track.thumbnailHigh, high.hasPrefix("file:") else { return }
        guard high.contains("/\(trackId)/\(PlaybackSavedCover.fileName)") else { return }
        track.thumbnailHigh = nil
        track.updatedAt = .now
        PlaybackSavedCover.invalidateCoverLookup(videoId: trackId)
        noteSongListChanged()
    }

    #if targetEnvironment(macCatalyst)
    /// A finished download with no catalogue row still belongs in Offline.
    private func ensureSavedOfflineTrack(
        videoId: String,
        feedHints: [String: (title: String, channelName: String)],
        sessionItems: [PersistedQueueItem]
    ) -> LibraryTrack {
        if let item = sessionItems.first(where: {
            $0.videoId == videoId && !TrackTitle.isPlaceholder($0.title, videoId: videoId)
        }) {
            return upsertTrack(
                from: item.toVideoItem(),
                durationSeconds: DurationFormat.seconds(from: item.durationText)
            )
        }
        if let hint = feedHints[videoId] {
            return upsertTrack(
                from: VideoItem(
                    videoId: videoId,
                    title: hint.title,
                    channelName: hint.channelName,
                    thumbnailURL: PlaybackSavedCover.resolveURL(videoId: videoId)
                )
            )
        }
        // Keep the video id so a later lookup can replace it. A display label would stick.
        return upsertTrack(
            from: VideoItem(
                videoId: videoId,
                title: videoId,
                channelName: "",
                thumbnailURL: PlaybackSavedCover.resolveURL(videoId: videoId)
            )
        )
    }
    #endif

    /// Drops the offline copy only. Songs stay in Liked and every other playlist.
    func removeFromOfflinePlaylist(trackId: String) async {
        let id = trackId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        let row = track(id: id)
        let keptInPlaylist = playlistMemberships(of: id)
            .contains { $0.systemType != SystemPlaylistType.imported }
        detachFromImportedPlaylist(row: row)
        var deletedCatalogRow = false
        if let row, isImportedLocalTrack(id) {
            LocalMediaStore.shared.remove(trackId: id)
            if keptInPlaylist {
                row.localRelativePath = nil
                row.contentHash = nil
                if MacSaveLink.isTransferURI(row.remoteURI) {
                    row.remoteURI = nil
                }
                row.updatedAt = .now
            } else {
                noteTrackDeleted(row)
                modelContext.delete(row)
                deletedCatalogRow = true
            }
        }
        offlineSavedBytes.removeValue(forKey: id)
        if deletedCatalogRow {
            discardEntriesPointingAtMissingTracks()
        } else {
            clearSavedCoverReference(trackId: id)
        }
        saveLocalOnly()
        noteLocalAudioChanged()
        await PlaybackMediaStore.shared.remove(videoId: id)
        onOfflinePlaylistChanged?()
    }

    /// Drops the offline-file lookup. The next subtitle read rebuilds it once.
    func noteLocalAudioChanged() {
        savedLocalAudioIds = nil
        savedOfflineSongCount = nil
        localAudioEpoch &+= 1
    }

    private func localAudioIds() -> Set<String> {
        if let savedLocalAudioIds { return savedLocalAudioIds }
        var ids = Set<String>()
        for track in liveTracksByIdentifier().values {
            let hasPath = !(track.localRelativePath?.isEmpty ?? true)
            let macSave = MacSaveLink.isTransferURI(track.remoteURI)
            guard track.isImportedLocally || hasPath || macSave else { continue }
            guard hasLocalImportFile(track) else { continue }
            ids.insert(track.trackId)
            if let remoteId = MacSaveLink.remoteId(from: track.remoteURI) {
                ids.insert(remoteId)
            }
        }
        savedLocalAudioIds = ids
        return ids
    }

    private func hasLocalImportFile(_ track: LibraryTrack) -> Bool {
        LocalMediaStore.shared.audioURL(
            trackId: track.trackId,
            relativePath: track.localRelativePath
        ) != nil
    }

    /// A real audio file is on this phone, either as this id or as a Mac-save sidecar.
    func hasLocalAudioFile(videoId: String) -> Bool {
        let id = videoId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return false }
        return localAudioIds().contains(id)
    }

    /// Playlists other than Offline that still contain this song.
    private func playlistMemberships(of trackId: String) -> [LibraryPlaylist] {
        guard track(id: trackId) != nil else { return [] }
        let live = liveTracksByIdentifier()
        return fetchPlaylists(ownerKey: ownerKey).filter { playlist in
            playlist.entries.contains { storedTrack(for: $0, live: live)?.trackId == trackId }
        }
    }

    private func detachFromImportedPlaylist(row: LibraryTrack?) {
        guard let playlist = importedPlaylist(), let row else { return }
        let doomed = playlist.entries.filter { $0.track?.persistentModelID == row.persistentModelID }
        guard !doomed.isEmpty else { return }
        for entry in doomed {
            modelContext.delete(entry)
        }
        let remaining = playlist.entries.filter { !$0.isDeleted }
        for (index, entry) in remaining.sorted(by: { $0.position < $1.position }).enumerated() {
            entry.position = index
        }
        playlist.updatedAt = .now
        playlist.isSynced = true
    }

    private func isImportedLocalTrack(_ id: String) -> Bool {
        LocalTrackID.isLocal(id) || track(id: id)?.isImportedLocally == true
    }

    /// Imported songs that still have a local audio file. Catalogue stubs without a file stay out of this list.
    func importedTracks() -> [LibraryTrack] {
        liveTracksByIdentifier().values
            .filter { $0.isImportedLocally && hasLocalImportFile($0) }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Drops imported catalogue rows whose audio file is gone and that cannot be fetched again.
    /// Rows kept in another playlist, or still tied to a remote save source, stay in the catalogue.
    @discardableResult
    func pruneMissingImportedTracks() -> Int {
        var removed = discardEntriesPointingAtMissingTracks()
        let candidates = liveTracksByIdentifier().values.filter { track in
            (track.isImportedLocally || LocalTrackID.isLocal(track.trackId)) && !hasLocalImportFile(track)
        }
        guard !candidates.isEmpty else {
            if removed > 0 {
                noteSongListChanged()
                noteHistoryChanged()
                saveLocalOnly()
            }
            return removed
        }

        var deletedTrackIds: [String] = []
        for track in candidates {
            let keptInPlaylist = playlistMemberships(of: track.trackId)
                .contains { $0.systemType != SystemPlaylistType.imported }
            let canRefetch = track.saveEligible || !(track.remoteURI?.isEmpty ?? true)
            detachFromImportedPlaylist(row: track)
            if keptInPlaylist || canRefetch {
                if track.localRelativePath != nil || track.contentHash != nil {
                    track.localRelativePath = nil
                    track.contentHash = nil
                    track.updatedAt = .now
                }
                continue
            }
            deletedTrackIds.append(track.trackId)
            noteTrackDeleted(track)
            modelContext.delete(track)
            LocalMediaStore.shared.remove(trackId: track.trackId)
            removed += 1
        }

        if !deletedTrackIds.isEmpty {
            removeLastPlayedRows(trackIds: deletedTrackIds)
        }
        removed += discardEntriesPointingAtMissingTracks()
        noteSongListChanged()
        noteHistoryChanged()
        saveLocalOnly()
        noteLocalAudioChanged()
        return removed
    }

    /// Drop History rows for songs that are no longer in the catalogue.
    private func removeLastPlayedRows(trackIds: [String]) {
        let key = ownerKey
        let wanted = Set(trackIds)
        for id in trackIds {
            var descriptor = FetchDescriptor<UserTrackLastPlayed>(
                predicate: #Predicate { $0.ownerKey == key && $0.trackId == id }
            )
            descriptor.fetchLimit = 1
            if let row = try? modelContext.fetch(descriptor).first {
                modelContext.delete(row)
            }
        }
        if let events = try? modelContext.fetch(
            FetchDescriptor<PlaybackHistoryItem>(predicate: #Predicate { $0.ownerKey == key })
        ) {
            for row in events where wanted.contains(row.trackId) {
                modelContext.delete(row)
            }
        }
    }

    func importedTrack(remoteURI: String) -> LibraryTrack? {
        guard !remoteURI.isEmpty else { return nil }
        if let row = fetchImportedTrack(remoteURI: remoteURI) { return row }
        guard let remoteId = MacSaveLink.remoteId(from: remoteURI),
              remoteURI.hasPrefix(MacSaveLink.uriPrefix)
        else { return nil }
        let legacy = MacSaveLink.legacyURIPrefix + remoteId
        guard let row = fetchImportedTrack(remoteURI: legacy) else { return nil }
        row.remoteURI = remoteURI
        saveLocalOnly()
        return row
    }

    private func fetchImportedTrack(remoteURI: String) -> LibraryTrack? {
        let uri = remoteURI
        var descriptor = FetchDescriptor<LibraryTrack>(
            predicate: #Predicate { $0.remoteURI == uri }
        )
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    func importedTrack(contentHash: String) -> LibraryTrack? {
        guard !contentHash.isEmpty else { return nil }
        let hash = contentHash
        var descriptor = FetchDescriptor<LibraryTrack>(
            predicate: #Predicate { $0.contentHash == hash }
        )
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    @discardableResult
    func upsertImportedTrack(
        item: VideoItem,
        sourceKind: ImportSourceKind,
        localRelativePath: String?,
        contentHash: String?,
        remoteURI: String?,
        saveEligible: Bool,
        durationSeconds: Int
    ) -> LibraryTrack {
        let track = upsertTrack(from: item, durationSeconds: durationSeconds)
        track.sourceKind = sourceKind.rawValue
        track.localRelativePath = localRelativePath
        track.contentHash = contentHash
        track.remoteURI = remoteURI
        track.saveEligible = saveEligible
        track.updatedAt = .now
        saveLocalOnly()
        noteLocalAudioChanged()
        return track
    }

    func ensureImportedPlaylistEntry(trackId: String) {
        ensureSystemPlaylists()
        guard let playlist = importedPlaylist(),
              let track = track(id: trackId)
        else { return }
        if playlist.entries.contains(where: { $0.track?.persistentModelID == track.persistentModelID }) {
            return
        }
        let entry = LibraryPlaylistEntry(position: playlist.entries.count, track: track)
        // Never sync imported playlist rows.
        entry.isSynced = true
        playlist.entries.append(entry)
        playlist.updatedAt = .now
        playlist.isSynced = true
        saveLocalOnly()
    }

    func removeImportedTrack(trackId: String) {
        guard LocalTrackID.isLocal(trackId) || track(id: trackId)?.isImportedLocally == true else {
            return
        }
        // Drop playlist entries referencing this track.
        let playlists = (try? modelContext.fetch(FetchDescriptor<LibraryPlaylist>(
            predicate: #Predicate { $0.ownerKey == ownerKey }
        ))) ?? []
        let live = liveTracksByIdentifier()
        for playlist in playlists {
            for entry in playlist.entries.filter({ storedTrack(for: $0, live: live)?.trackId == trackId }) {
                modelContext.delete(entry)
            }
        }
        if let row = track(id: trackId) {
            noteTrackDeleted(row)
            modelContext.delete(row)
            discardEntriesPointingAtMissingTracks()
        }
        removeLastPlayedRows(trackIds: [trackId])
        LocalMediaStore.shared.remove(trackId: trackId)
        noteSongListChanged()
        noteHistoryChanged()
        saveLocalOnly()
        noteLocalAudioChanged()
    }

    /// Evict oldest save-eligible import files when over budget.
    func trimImportSaveIfNeeded() {
        let budget = ImportSavePolicy.budgetBytes
        let total = LocalMediaStore.shared.totalByteCount()
        guard total > budget else { return }
        let candidates = importedTracks()
            .filter { $0.saveEligible }
            .sorted { $0.updatedAt < $1.updatedAt }
        var used = total
        for track in candidates {
            guard used > budget else { break }
            if let rel = track.localRelativePath,
               let url = LocalMediaStore.shared.audioURL(trackId: track.trackId, relativePath: rel),
               let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
            {
                used -= Int64(size)
            }
            LocalMediaStore.shared.remove(trackId: track.trackId)
            track.localRelativePath = nil
            track.updatedAt = .now
        }
        saveLocalOnly()
        noteLocalAudioChanged()
    }

    /// Remove all user-scoped rows for `key`. Does not delete global `LibraryTrack` rows.
    func clearOwnerBucket(_ key: String) {
        let previousMutate = onMutate
        onMutate = nil
        defer { onMutate = previousMutate }

        for playlist in fetchPlaylists(ownerKey: key) {
            if let cover = playlist.coverUrlOrPath {
                PlaylistCoverStorage.deleteIfLocal(cover)
            }
            modelContext.delete(playlist)
        }
        if let userId = Self.accountUserId(from: key) {
            AccountLibrarySave.remove(userId: userId)
        }

        let history = (try? modelContext.fetch(
            FetchDescriptor<PlaybackHistoryItem>(predicate: #Predicate { $0.ownerKey == key })
        )) ?? []
        for row in history { modelContext.delete(row) }

        let lastPlayed = (try? modelContext.fetch(
            FetchDescriptor<UserTrackLastPlayed>(predicate: #Predicate { $0.ownerKey == key })
        )) ?? []
        for row in lastPlayed { modelContext.delete(row) }

        let listenStats = (try? modelContext.fetch(
            FetchDescriptor<UserTrackListenStats>(predicate: #Predicate { $0.ownerKey == key })
        )) ?? []
        for row in listenStats { modelContext.delete(row) }

        let metadata = (try? modelContext.fetch(
            FetchDescriptor<UserTrackMetadata>(predicate: #Predicate { $0.ownerKey == key })
        )) ?? []
        for row in metadata { modelContext.delete(row) }

        let channels = (try? modelContext.fetch(
            FetchDescriptor<UserSubscribedChannel>(predicate: #Predicate { $0.ownerKey == key })
        )) ?? []
        for row in channels { modelContext.delete(row) }

        let notInterested = (try? modelContext.fetch(
            FetchDescriptor<NotInterestedItem>(predicate: #Predicate { $0.ownerKey == key })
        )) ?? []
        for row in notInterested { modelContext.delete(row) }

        try? modelContext.save()
    }

    private func fetchPlaylist(systemType: String) -> LibraryPlaylist? {
        let key = ownerKey
        var descriptor = FetchDescriptor<LibraryPlaylist>(
            predicate: #Predicate { $0.ownerKey == key && $0.systemType == systemType }
        )
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    private func migrateLegacyPlaylistCovers() {
        let key = ownerKey
        let all = (try? modelContext.fetch(
            FetchDescriptor<LibraryPlaylist>(predicate: #Predicate { $0.ownerKey == key })
        )) ?? []
        var changed = false
        for playlist in all where playlist.systemType == nil {
            let before = playlist.coverUrlOrPath
            PlaylistCoverStorage.migrateLegacyIfNeeded(playlist)
            if playlist.coverUrlOrPath != before { changed = true }
        }
        if changed {
            try? modelContext.save()
        }
    }

    // MARK: - Placeholder title repair (title was overwritten with videoId)

    /// One pass over existing rows so later launches can query the flag alone.
    func backfillPlaceholderTitleFlagsIfNeeded() {
        let key = "ytlite.library.titlePlaceholderBackfill.v2"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        let all = (try? modelContext.fetch(FetchDescriptor<LibraryTrack>())) ?? []
        var changed = false
        for track in all {
            let flag = TrackTitle.isPlaceholder(track.title, videoId: track.trackId)
            if track.titleIsPlaceholder != flag {
                track.titleIsPlaceholder = flag
                changed = true
            }
        }
        if changed {
            do {
                try modelContext.save()
            } catch {
                return
            }
        }
        UserDefaults.standard.set(true, forKey: key)
    }

    /// Tracks whose catalogue title collapsed to the video id (or blank).
    func tracksWithPlaceholderTitles() -> [LibraryTrack] {
        backfillPlaceholderTitleFlagsIfNeeded()
        return (try? modelContext.fetch(
            FetchDescriptor<LibraryTrack>(
                predicate: #Predicate { $0.titleIsPlaceholder == true }
            )
        )) ?? []
    }

    /// ***
    /// - Returns: number of rows repaired.
    @discardableResult
    func repairPlaceholderTitlesLocally() -> Int {
        let broken = tracksWithPlaceholderTitles()
        guard !broken.isEmpty else { return 0 }

        var hints: [String: (title: String, channelName: String)] = [:]

        let metadata = (try? modelContext.fetch(FetchDescriptor<UserTrackMetadata>())) ?? []
        for meta in metadata {
            guard let custom = meta.customTitle,
                  !TrackTitle.isPlaceholder(custom, videoId: meta.trackId)
            else { continue }
            if hints[meta.trackId] == nil {
                hints[meta.trackId] = (custom, meta.customArtistName ?? "")
            }
        }

        if let session = PlaybackSessionStore.load() {
            for item in session.items + (session.originalOrder ?? []) {
                guard !TrackTitle.isPlaceholder(item.title, videoId: item.videoId) else { continue }
                if hints[item.videoId] == nil {
                    hints[item.videoId] = (item.title, item.channelName)
                }
            }
        }

        for (videoId, hint) in HomeFeedStore.titleHintsByVideoId() {
            if hints[videoId] == nil {
                hints[videoId] = hint
            }
        }

        var repaired = 0
        for track in broken {
            guard let hint = hints[track.trackId] else { continue }
            if applyPlaceholderTitleRepair(
                track: track,
                title: hint.title,
                channelName: hint.channelName
            ) {
                repaired += 1
            }
        }
        if repaired > 0 {
            repairPlaybackSessionTitles()
            save()
        }
        return repaired
    }

    /// Fetch remaining placeholders from the Data API and write real titles back.
    /// - Returns: number of rows repaired.
    @discardableResult
    func repairPlaceholderTitlesFromNetwork() async -> Int {
        let broken = tracksWithPlaceholderTitles()
        guard !broken.isEmpty else { return 0 }
        let ids = broken.map(\.trackId).filter { !LocalTrackID.isLocal($0) }
        guard !ids.isEmpty else { return 0 }
        let fetched = await InnerTubeClient.fetchVideoSnippets(ids: ids)
        guard !fetched.isEmpty else { return 0 }

        let byId = Dictionary(uniqueKeysWithValues: fetched.map { ($0.videoId, $0) })
        var repaired = 0
        for track in broken {
            guard let item = byId[track.trackId] else { continue }
            if applyPlaceholderTitleRepair(
                track: track,
                title: item.title,
                channelName: item.channelName,
                thumbnailURL: item.thumbnailURL?.absoluteString,
                durationText: item.durationText
            ) {
                repaired += 1
            }
        }
        if repaired > 0 {
            repairPlaybackSessionTitles()
            save()
        }
        return repaired
    }

    @discardableResult
    private func applyPlaceholderTitleRepair(
        track: LibraryTrack,
        title: String,
        channelName: String,
        thumbnailURL: String? = nil,
        durationText: String? = nil
    ) -> Bool {
        let trackId = track.trackId
        guard TrackTitle.isPlaceholder(track.title, videoId: trackId) else { return false }
        guard !TrackTitle.isPlaceholder(title, videoId: trackId) else { return false }
        track.setCatalogueTitle(title)
        let artist = channelName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !artist.isEmpty {
            track.primaryArtistName = artist
        }
        if let thumbnailURL, !thumbnailURL.isEmpty, track.thumbnailHigh == nil {
            track.thumbnailHigh = thumbnailURL
        }
        if let durationText, !durationText.isEmpty {
            track.durationText = durationText
            let seconds = DurationFormat.seconds(from: durationText)
            if seconds > 0 { track.durationSeconds = seconds }
        }
        track.updatedAt = .now
        noteSongListChanged()
        return true
    }

    /// Patch persisted queue so cold start does not revive videoId titles.
    private func repairPlaybackSessionTitles() {
        guard var snapshot = PlaybackSessionStore.load() else { return }
        var changed = false
        func patch(_ items: inout [PersistedQueueItem]) {
            for index in items.indices {
                let videoId = items[index].videoId
                guard TrackTitle.isPlaceholder(items[index].title, videoId: videoId),
                      let track = track(id: videoId),
                      !TrackTitle.isPlaceholder(track.title, videoId: videoId)
                else { continue }
                items[index].title = track.title
                if items[index].channelName.isEmpty, let artist = track.primaryArtistName {
                    items[index].channelName = artist
                }
                changed = true
            }
        }
        patch(&snapshot.items)
        if var original = snapshot.originalOrder {
            patch(&original)
            snapshot.originalOrder = original
        }
        if changed {
            PlaybackSessionStore.save(snapshot)
        }
    }

    /// Write the signed-in account's playlists and their songs after a successful sync.
    func persistAccountLibrarySave(userId: String) {
        guard Self.accountUserId(from: ownerKey) == userId.lowercased() else { return }
        AccountLibrarySave.save(makeAccountLibrarySave(), userId: userId)
    }

    private func restoreAccountLibrarySaveIfNeeded() {
        guard let userId = Self.accountUserId(from: ownerKey) else { return }
        guard !hasAccountPlaylistContent() else { return }
        guard let snapshot = AccountLibrarySave.load(userId: userId) else { return }
        applyAccountLibrarySave(snapshot)
    }

    private static func accountUserId(from ownerKey: String) -> String? {
        let prefix = "user:"
        guard ownerKey.hasPrefix(prefix) else { return nil }
        let id = String(ownerKey.dropFirst(prefix.count))
        return id.isEmpty ? nil : id
    }

    /// Liked songs or any custom playlist. Imported files stay on device and do not count.
    private func hasAccountPlaylistContent() -> Bool {
        for playlist in fetchPlaylists(ownerKey: ownerKey) {
            if playlist.systemType == SystemPlaylistType.imported { continue }
            if playlist.systemType == nil { return true }
            if !playlist.entries.isEmpty { return true }
        }
        return false
    }

    private func makeAccountLibrarySave() -> AccountLibrarySave {
        let live = liveTracksByIdentifier()
        let playlists = fetchPlaylists(ownerKey: ownerKey).compactMap { playlist -> AccountLibrarySave.Playlist? in
            if playlist.systemType == SystemPlaylistType.imported { return nil }
            let tracks = playlist.entries.compactMap { entry -> AccountLibrarySave.Track? in
                guard let track = storedTrack(for: entry, live: live) else { return nil }
                return AccountLibrarySave.Track(
                    trackId: track.trackId,
                    title: track.title,
                    artist: track.primaryArtistName,
                    durationSeconds: track.durationSeconds,
                    durationText: track.durationText,
                    thumbnailURL: track.thumbnailURLString,
                    position: entry.position,
                    addedAt: entry.createdAt
                )
            }.sorted { $0.position < $1.position }
            return AccountLibrarySave.Playlist(
                playlistId: playlist.playlistId,
                name: playlist.name,
                coverUrlOrPath: playlist.coverUrlOrPath,
                descriptionText: playlist.descriptionText,
                systemType: playlist.systemType,
                isPinned: playlist.isPinned,
                createdAt: playlist.createdAt,
                updatedAt: playlist.updatedAt,
                tracks: tracks
            )
        }
        return AccountLibrarySave(savedAt: Date(), playlists: playlists)
    }

    private func applyAccountLibrarySave(_ save: AccountLibrarySave) {
        for saved in save.playlists {
            if saved.systemType == SystemPlaylistType.imported { continue }
            let playlist = ownedPlaylist(for: saved) ?? insertSavedPlaylist(saved)
            playlist.name = saved.name
            if playlist.coverUrlOrPath == nil {
                playlist.coverUrlOrPath = saved.coverUrlOrPath
            }
            playlist.descriptionText = saved.descriptionText
            playlist.isPinned = saved.isPinned
            playlist.isSynced = true
            for track in saved.tracks.sorted(by: { $0.position < $1.position }) {
                let item = VideoItem(
                    videoId: track.trackId,
                    title: track.title,
                    channelName: track.artist ?? "",
                    thumbnailURL: track.thumbnailURL.flatMap(URL.init(string:)),
                    durationText: track.durationText
                )
                _ = upsertTrack(from: item, durationSeconds: track.durationSeconds)
                add(item: item, to: playlist, persist: false, markDirty: false)
            }
        }
        saveLocalOnly()
    }

    private func ownedPlaylist(for saved: AccountLibrarySave.Playlist) -> LibraryPlaylist? {
        if let system = saved.systemType, let existing = fetchPlaylist(systemType: system) {
            return existing
        }
        return fetchPlaylists(ownerKey: ownerKey).first { $0.playlistId == saved.playlistId }
    }

    private func insertSavedPlaylist(_ saved: AccountLibrarySave.Playlist) -> LibraryPlaylist {
        let playlist = LibraryPlaylist(
            ownerKey: ownerKey,
            playlistId: saved.playlistId,
            name: saved.name,
            coverUrlOrPath: saved.coverUrlOrPath,
            descriptionText: saved.descriptionText,
            systemType: saved.systemType,
            isPinned: saved.isPinned,
            isSynced: true,
            createdAt: saved.createdAt,
            updatedAt: saved.updatedAt
        )
        modelContext.insert(playlist)
        return playlist
    }
}

/// Last successful sync for one signed-in account. Survives an offline launch.
private struct AccountLibrarySave: Codable {
    var savedAt: Date
    var playlists: [Playlist]

    struct Playlist: Codable {
        var playlistId: String
        var name: String
        var coverUrlOrPath: String?
        var descriptionText: String?
        var systemType: String?
        var isPinned: Bool
        var createdAt: Date?
        var updatedAt: Date
        var tracks: [Track]
    }

    struct Track: Codable {
        var trackId: String
        var title: String
        var artist: String?
        var durationSeconds: Int
        var durationText: String?
        var thumbnailURL: String?
        var position: Int
        var addedAt: Date
    }

    static func save(_ save: AccountLibrarySave, userId: String) {
        guard let url = fileURL(userId: userId) else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(save) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func load(userId: String) -> AccountLibrarySave? {
        guard let url = fileURL(userId: userId),
              let data = try? Data(contentsOf: url)
        else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(AccountLibrarySave.self, from: data)
    }

    static func remove(userId: String) {
        guard let url = fileURL(userId: userId) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private static func fileURL(userId: String) -> URL? {
        let safe = userId.lowercased()
        guard !safe.isEmpty, safe.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { return nil }
        let directory = saveDirectory()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("\(safe).json")
    }

    private static func saveDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL.applicationSupportDirectory
        let root = base.appendingPathComponent("MixtubeLibrary/account-save", isDirectory: true)
        let legacy = base.appendingPathComponent("MixtubeLibrary/account-cache", isDirectory: true)
        SaveFolderMigration.migrateDirectory(from: legacy, to: root)
        return root
    }
}

/// Local playlist cover files under Application Support.
enum PlaylistCoverStorage {
    private static let tokenPrefix = "localcover:"

    static func token(for playlistId: String) -> String {
        "\(tokenPrefix)\(playlistId)"
    }

    static func resolveURL(_ raw: String?) -> URL? {
        guard let raw, !raw.isEmpty else { return nil }
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            return URL(string: raw)
        }
        if let playlistId = playlistId(fromLocalToken: raw) {
            return existingFileURL(for: playlistId)
        }
        if raw.hasPrefix("file://"), let url = URL(string: raw) {
            if FileManager.default.fileExists(atPath: url.path) { return url }
            return existingFileURL(for: url.deletingPathExtension().lastPathComponent)
        }
        if raw.hasPrefix("/") {
            if FileManager.default.fileExists(atPath: raw) {
                return URL(fileURLWithPath: raw)
            }
            let name = URL(fileURLWithPath: raw).deletingPathExtension().lastPathComponent
            return existingFileURL(for: name)
        }
        return nil
    }

    static func isLocalPath(_ raw: String) -> Bool {
        raw.hasPrefix(tokenPrefix) || raw.hasPrefix("/") || raw.hasPrefix("file://")
    }

    static func syncableCover(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") { return raw }
        return nil
    }

    static func save(_ image: UIImage, playlistId: String) -> String? {
        guard let data = image.jpegData(compressionQuality: 0.88) else { return nil }
        let dir = coversDirectory()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = fileURL(for: playlistId)
            try data.write(to: file, options: .atomic)
            return token(for: playlistId)
        } catch {
            return nil
        }
    }

    static func deleteIfLocal(_ raw: String) {
        guard isLocalPath(raw) else { return }
        if let playlistId = playlistId(fromLocalToken: raw) {
            try? FileManager.default.removeItem(at: fileURL(for: playlistId))
            return
        }
        if raw.hasPrefix("file://"), let url = URL(string: raw) {
            try? FileManager.default.removeItem(at: url)
            return
        }
        if raw.hasPrefix("/") {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: raw))
        }
    }

    static func migrateLegacyIfNeeded(_ playlist: LibraryPlaylist) {
        guard let raw = playlist.coverUrlOrPath, !raw.isEmpty else { return }
        if playlistId(fromLocalToken: raw) != nil { return }
        guard isLocalPath(raw) else { return }
        let playlistId = playlist.playlistId
        let destination = fileURL(for: playlistId)
        if let url = resolveURL(raw), url.path != destination.path,
           FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(
                at: coversDirectory(),
                withIntermediateDirectories: true
            )
            try? FileManager.default.copyItem(at: url, to: destination)
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            playlist.coverUrlOrPath = token(for: playlistId)
        }
    }

    private static func playlistId(fromLocalToken raw: String) -> String? {
        guard raw.hasPrefix(tokenPrefix) else { return nil }
        let id = String(raw.dropFirst(tokenPrefix.count))
        return id.isEmpty ? nil : id
    }

    private static func fileURL(for playlistId: String) -> URL {
        coversDirectory().appendingPathComponent("\(playlistId).jpg")
    }

    private static func existingFileURL(for playlistId: String) -> URL? {
        guard !playlistId.isEmpty else { return nil }
        let file = fileURL(for: playlistId)
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    private static func coversDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("playlist_covers", isDirectory: true)
    }
}

enum ChannelID {
    static func isBrowsable(_ channelId: String?) -> Bool {
        guard let channelId else { return false }
        let trimmed = channelId.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && !trimmed.hasPrefix("name:")
    }
}

private extension String {
    var nilIfEmpty: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
