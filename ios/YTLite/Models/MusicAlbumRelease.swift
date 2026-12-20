import Foundation

/// catalog Music album / EP / single card from `FEmusic_new_releases_albums`.
struct MusicAlbumRelease: Identifiable, Hashable, Sendable {
    var id: String { browseId }
    let browseId: String
    let title: String
    let artistName: String
    let thumbnailURL: URL?
    let releaseType: String
    let playlistId: String?
    /// Shelf subtitle when it already includes a song count, such as "12 songs".
    var songCountText: String? = nil
    /// Artist channel, used to load the picture next to the name.
    var artistChannelId: String? = nil
    var artistAvatarURL: URL? = nil

    var isSingle: Bool {
        let lower = releaseType.lowercased()
        return lower == "single"
            || releaseType == "单曲"
            || releaseType == "單曲"
            || releaseType == "シングル"
            || releaseType == "싱글"
    }
}

/// Home feed row: playable track or album card (Android `HomeFeedItem` parity).
enum HomeFeedEntry: Identifiable, Hashable, Sendable {
    case track(VideoItem)
    case album(MusicAlbumRelease)

    var id: String {
        switch self {
        case .track(let video): return "t:\(video.videoId)"
        case .album(let album): return "a:\(album.browseId)"
        }
    }

    var asVideoItem: VideoItem? {
        if case .track(let video) = self { return video }
        return nil
    }
}
