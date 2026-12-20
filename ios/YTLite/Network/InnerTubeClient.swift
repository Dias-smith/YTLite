import Foundation

struct HomeChipEndpoint: Codable, Hashable, Sendable {
    let browseId: String?
    let params: String?
    let continuation: String?

    var canonicalKey: String {
        [browseId ?? "", params ?? "", continuation ?? ""].joined(separator: "|")
    }

}

struct HomeDynamicChip: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let title: String
    let endpoint: HomeChipEndpoint
}

/// One row in the YouTube Music charts country menu. `ZZ` is Global.
struct MusicChartCountry: Identifiable, Equatable, Sendable {
    var code: String
    var name: String
    var id: String { code }
}

struct MusicChartPage: Sendable {
    var songs: [VideoItem]
    var countries: [MusicChartCountry]
}

struct HomeBrowsePage: Sendable {
    let videos: [VideoItem]
    let chips: [HomeDynamicChip]
    let continuation: String?
    /// True when the first page fell back to video search — continuations must use search, not browse.
    let paginationUsesSearchFallback: Bool
}

/// Generic home-category page (videos + next-page token).
struct HomeFeedPageResult: Sendable {
    let videos: [VideoItem]
    let continuation: String?
}

enum InnerTubeClient {
    static var browseURL: String {
        "\(CatalogConstants.baseURL)\(SaltedLiteral.pathBrowse)\(CatalogConstants.apiKey)"
    }
    static let homeBrowseId = "FEwhat_to_watch"
    /// Android `NetworkConfig.HOME_SEARCH_QUERY` — browse empty fallback for All tab.
    static var homeSearchFallbackQuery: String {
        HomeLocalizedQuery.resolve("music", region: CatalogConstants.gl)
    }
    static func searchVideos(query: String) async throws -> [VideoItem] {
        try await searchVideosPage(query: query).videos
    }

    /// Video search page with continuation (for home mood chips / pull-to-refresh).
    static func searchVideosPage(
        query: String,
        continuation: String? = nil
    ) async throws -> HomeFeedPageResult {
        var body: [String: Any] = ["context": clientContext()]
        if let continuation, !continuation.isEmpty {
            body["continuation"] = continuation
        } else {
            body["query"] = query
            if let params = SearchResultTab.videos.innerTubeParams {
                body["params"] = params
            }
        }
        let json = try await postJSON(
            url: CatalogConstants.searchURL,
            body: body,
            label: continuation == nil ? "search_videos" : "search_videos_cont"
        )
        nonisolated(unsafe) let payload = json
        return await parseOffMain {
            let videos = VideoJSONParser.parseVideos(from: payload)
            let token = VideoJSONParser.parseContinuation(from: payload)
            HomeFeedProbe.log(
                "net.search",
                "q=\(query) cont=\(continuation != nil) videos=\(videos.count) nextCont=\(token != nil)"
            )
            return HomeFeedPageResult(videos: videos, continuation: token)
        }
    }

    /// Current catalog live streams. The opaque params value is catalog's "Live" feature filter.
    static func fetchLiveVideos() async throws -> [VideoItem] {
        try await fetchLiveVideosPage().videos
    }

    static func fetchLiveVideosPage(continuation: String? = nil) async throws -> HomeFeedPageResult {
        var body: [String: Any] = ["context": clientContext()]
        if let continuation, !continuation.isEmpty {
            body["continuation"] = continuation
        } else {
            body["query"] = HomeLocalizedQuery.resolve("live", region: CatalogConstants.gl)
            body["params"] = "EgJAAQ%3D%3D"
        }
        let json = try await postJSON(
            url: CatalogConstants.searchURL,
            body: body,
            label: continuation == nil ? "search_live" : "search_live_cont"
        )
        nonisolated(unsafe) let payload = json
        return await parseOffMain {
            let videos = VideoJSONParser.parseVideos(from: payload).filter(\.isLive)
            let token = VideoJSONParser.parseContinuation(from: payload)
            return HomeFeedPageResult(videos: videos, continuation: token)
        }
    }

    /// News for the current language and region.
    static func fetchNewsVideos() async throws -> [VideoItem] {
        try await fetchNewsVideosPage().videos
    }

    static func fetchNewsVideosPage(continuation: String? = nil) async throws -> HomeFeedPageResult {
        // The global News channel stays English. Search uses the current language and region.
        let query = HomeLocalizedQuery.resolve("news", region: CatalogConstants.gl)
        let page = try await searchVideosPage(query: query, continuation: continuation)
        HomeFeedProbe.log(
            "net.news.search",
            "q=\(query) cont=\(continuation != nil) videos=\(page.videos.count) nextCont=\(page.continuation != nil)"
        )
        return page
    }

    /// Podcasts destination page (`/podcasts`). The browse id on that page is rejected by InnerTube.
    static var podcastsPageURL: String { catalogDestinationURL(path: "podcasts") }

    static func fetchPodcastsVideosPage(continuation: String? = nil) async throws -> HomeFeedPageResult {
        try await fetchLocalizedCatalogPage(
            url: podcastsPageURL,
            label: "podcasts",
            queryChip: "podcasts",
            continuation: continuation
        )
    }

    static func fetchGamingVideosPage(continuation: String? = nil) async throws -> HomeFeedPageResult {
        // The gaming HTML shelf stays global. Search follows the current language and region.
        let query = HomeLocalizedQuery.resolve("gaming", region: CatalogConstants.gl)
        return try await searchVideosPage(query: query, continuation: continuation)
    }

    /// Destination HTML when it loads for this locale; otherwise a localized search page.
    private static func fetchLocalizedCatalogPage(
        url: String,
        label: String,
        queryChip: String,
        continuation: String?
    ) async throws -> HomeFeedPageResult {
        let query = HomeLocalizedQuery.resolve(queryChip, region: CatalogConstants.gl)
        if let continuation, !continuation.isEmpty {
            if let htmlPage = try? await fetchCatalogHTMLPage(
                url: url,
                label: label,
                continuation: continuation
            ), !htmlPage.videos.isEmpty {
                return htmlPage
            }
            return try await searchVideosPage(query: query, continuation: continuation)
        }
        if let htmlPage = try? await fetchCatalogHTMLPage(
            url: url,
            label: label,
            continuation: nil
        ), !htmlPage.videos.isEmpty {
            return htmlPage
        }
        HomeFeedProbe.log("net.\(label).search", "q=\(query)")
        return try await searchVideosPage(query: query)
    }

    private static func catalogDestinationURL(path: String) -> String {
        let hl = CatalogConstants.hl.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "en"
        let gl = CatalogConstants.gl.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "US"
        return "\(SaltedLiteral.hostWWW)/\(path)?hl=\(hl)&gl=\(gl)"
    }

    /// First page comes from the public HTML document. A later page uses the continuation token.
    private static func fetchCatalogHTMLPage(
        url: String,
        label: String,
        continuation: String?
    ) async throws -> HomeFeedPageResult {
        if let continuation, !continuation.isEmpty {
            let body: [String: Any] = [
                "context": clientContext(),
                "continuation": continuation,
            ]
            let json = try await postJSON(url: browseURL, body: body, label: "\(label)_cont")
            nonisolated(unsafe) let payload = json
            return await parseOffMain {
                HomeFeedPageResult(
                    videos: VideoJSONParser.parseVideos(from: payload),
                    continuation: VideoJSONParser.parseContinuation(from: payload)
                )
            }
        }
        let result = await CatalogHTTPClient.shared.request(
            url: url,
            method: "GET",
            headers: [
                "User-Agent": CatalogConstants.userAgent,
                "Referer": SaltedLiteral.refererSlash,
                "Accept-Language": "\(CatalogConstants.hl),en;q=0.9",
                "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                // URLSession is otherwise redirected to the consent page, which has no video list.
                "Cookie": "CONSENT=YES+1",
            ],
            body: nil
        )
        if result.isCancellation {
            throw CancellationError()
        }
        guard result.success, !result.body.isEmpty,
              let root = Self.extractInitialData(from: result.body)
        else {
            throw StreamResolver.StreamResolverError.resolveFailed(
                result.errMsg.isEmpty ? "\(label) page failed" : result.errMsg
            )
        }
        nonisolated(unsafe) let payload = root
        return await parseOffMain {
            let videos = VideoJSONParser.parseVideos(from: payload)
            let token = VideoJSONParser.parseContinuation(from: payload)
            HomeFeedProbe.log(
                "net.\(label)",
                "videos=\(videos.count) nextCont=\(token != nil)"
            )
            return HomeFeedPageResult(videos: videos, continuation: token)
        }
    }

    /// `ytInitialData` from a catalog HTML page, either a raw object or a JS-escaped string.
    private static func extractInitialData(from html: String) -> [String: Any]? {
        let marker = "ytInitialData"
        var searchStart = html.startIndex
        while let markerRange = html.range(of: marker, range: searchStart..<html.endIndex) {
            let afterMarker = html[markerRange.upperBound...]
            guard let eq = afterMarker.firstIndex(of: "=") else { break }
            let afterEq = html[html.index(after: eq)...].drop(while: { $0.isWhitespace })
            if afterEq.first == "{" ,
               let jsonText = extractBalancedObject(from: html, startingAt: afterEq.startIndex),
               let obj = jsonObject(from: jsonText)
            {
                return obj
            }
            if let quote = afterEq.first, quote == "'" || quote == "\"",
               let decoded = decodeJSString(from: html, openingQuoteAt: afterEq.startIndex),
               let obj = jsonObject(from: decoded)
            {
                return obj
            }
            searchStart = markerRange.upperBound
        }
        return nil
    }

    private static func jsonObject(from text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// Decodes a single- or double-quoted JS string, including `\xHH` escapes.
    private static func decodeJSString(from text: String, openingQuoteAt start: String.Index) -> String? {
        let quote = text[start]
        var index = text.index(after: start)
        var output = ""
        while index < text.endIndex {
            let ch = text[index]
            if ch == "\\" {
                let next = text.index(after: index)
                guard next < text.endIndex else { return nil }
                let escaped = text[next]
                if escaped == "x" {
                    let hexStart = text.index(after: next)
                    guard let hexEnd = text.index(hexStart, offsetBy: 2, limitedBy: text.endIndex),
                          let value = UInt32(text[hexStart..<hexEnd], radix: 16),
                          let scalar = Unicode.Scalar(value)
                    else { return nil }
                    output.append(Character(scalar))
                    index = hexEnd
                    continue
                }
                if escaped == "u" {
                    let hexStart = text.index(after: next)
                    guard let hexEnd = text.index(hexStart, offsetBy: 4, limitedBy: text.endIndex),
                          let value = UInt32(text[hexStart..<hexEnd], radix: 16),
                          let scalar = Unicode.Scalar(value)
                    else { return nil }
                    output.append(Character(scalar))
                    index = hexEnd
                    continue
                }
                switch escaped {
                case "n": output.append("\n")
                case "r": output.append("\r")
                case "t": output.append("\t")
                case "\\", "'", "\"": output.append(escaped)
                default: output.append(escaped)
                }
                index = text.index(after: next)
                continue
            }
            if ch == quote {
                return output
            }
            output.append(ch)
            index = text.index(after: index)
        }
        return nil
    }

    private static func extractBalancedObject(from text: String, startingAt start: String.Index) -> String? {
        var depth = 0
        var inString = false
        var escaped = false
        var index = start
        while index < text.endIndex {
            let ch = text[index]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                switch ch {
                case "\"":
                    inString = true
                case "{":
                    depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 {
                        return String(text[start...index])
                    }
                default:
                    break
                }
            }
            index = text.index(after: index)
        }
        return nil
    }

    /// Tabbed search.
    /// - All: videos from catalog Music songs; channels / playlists from www
    /// - Videos: www catalog video search
    /// - Channels / Playlists: www
    static func search(
        query: String,
        tab: SearchResultTab,
        continuation: String? = nil
    ) async throws -> SearchHitsPage {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return SearchHitsPage(hits: [], continuation: nil)
        }
        switch tab {
        case .videos, .channels, .playlists:
            return try await searchCatalog(
                query: trimmed,
                tab: tab,
                continuation: continuation
            )
        case .all:
            // Continuations only continue catalog search (Android parity).
            if let continuation, !continuation.isEmpty {
                return try await searchCatalog(
                    query: trimmed,
                    tab: .all,
                    continuation: continuation
                )
            }
            async let songsTask = searchMusicSongs(query: trimmed)
            async let webTask = searchCatalog(query: trimmed, tab: .all, continuation: nil)
            let songs = try await songsTask
            let webPage = try await webTask
            var hits: [SearchHit] = songs.map { .video($0) }
            for hit in webPage.hits {
                switch hit {
                case .video:
                    continue
                case .channel, .playlist:
                    hits.append(hit)
                }
            }
            return SearchHitsPage(hits: hits, continuation: webPage.continuation)
        }
    }

    /// catalog Music song search (`WEB_REMIX` + songs filter).
    static func searchMusicSongs(query: String) async throws -> [VideoItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let body: [String: Any] = [
            "context": musicClientContext(),
            "query": trimmed,
            "params": CatalogConstants.musicSearchParamsSongs,
        ]
        let json = try await postJSON(
            url: CatalogConstants.musicSearchURL,
            body: body,
            label: "music_search_songs",
            clientNameHeader: CatalogConstants.musicClientNameHeader,
            clientVersion: CatalogConstants.musicClientVersion,
            origin: CatalogConstants.musicBaseURL
        )
        nonisolated(unsafe) let payload = json
        return await parseOffMain {
            VideoJSONParser.parseMusicSongs(from: payload)
        }
    }

    private static func searchCatalog(
        query: String,
        tab: SearchResultTab,
        continuation: String? = nil
    ) async throws -> SearchHitsPage {
        let body: [String: Any]
        if let continuation, !continuation.isEmpty {
            // Continuation payloads omit query/params (Android InnerTubeApi.search).
            body = [
                "context": clientContext(),
                "continuation": continuation,
            ]
        } else {
            var initial: [String: Any] = [
                "context": clientContext(),
                "query": query,
            ]
            if let params = tab.innerTubeParams {
                initial["params"] = params
            }
            body = initial
        }
        let json = try await postJSON(
            url: CatalogConstants.searchURL,
            body: body,
            label: continuation == nil ? "search_\(tab.rawValue)" : "search_\(tab.rawValue)_cont"
        )
        nonisolated(unsafe) let payload = json
        return await parseOffMain {
            SearchHitsPage(
                hits: VideoJSONParser.parseSearchHits(from: payload, tab: tab),
                continuation: VideoJSONParser.parseContinuation(from: payload)
            )
        }
    }

    /// Google Suggest autocomplete for catalog (`ds=yt`), same as Android `fetchSuggestQueries`.
    static func fetchSuggestQueries(query: String) async -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: ":#[]@!$&'()*+,;=")
        let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: allowed) ?? trimmed
        let url =
            "https://suggestqueries.google.com/complete/search?client=firefox&ds=yt&q=\(encoded)"
        let result = await CatalogHTTPClient.shared.request(
            url: url,
            method: "GET",
            headers: [
                "User-Agent": CatalogConstants.userAgent,
                "Accept": "application/json",
            ],
            body: nil
        )
        guard result.success,
              let data = result.body.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [Any],
              root.count > 1
        else { return [] }

        let items: [Any]
        if let arr = root[1] as? [Any] {
            items = arr
        } else {
            return []
        }

        return items.compactMap { entry -> String? in
            if let s = entry as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : t
            }
            // Some payloads nest [query, rank, ...]
            if let arr = entry as? [Any], let s = arr.first as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : t
            }
            return nil
        }
    }

    static func fetchHomeFeedPage(continuation: String? = nil) async throws -> HomeBrowsePage {
        var body: [String: Any] = ["context": clientContext()]
        if let continuation, !continuation.isEmpty {
            body["continuation"] = continuation
        } else {
            body["browseId"] = homeBrowseId
        }
        let json = try await postJSON(
            url: browseURL,
            body: body,
            label: continuation == nil ? "home" : "home_cont"
        )
        nonisolated(unsafe) let payload = json
        async let videosTask = parseOffMain {
            VideoJSONParser.parseVideos(from: payload)
        }
        async let chipsTask = parseOffMain {
            parseHomeChips(from: payload)
        }
        async let tokenTask = parseOffMain {
            VideoJSONParser.parseContinuation(from: payload)
        }
        let videos = await videosTask
        let chips = await chipsTask
        let token = await tokenTask
        HomeFeedProbe.log(
            "net.home",
            "cont=\(continuation != nil) videos=\(videos.count) chips=\(chips.count) nextCont=\(token != nil)"
        )
        if !videos.isEmpty {
            return HomeBrowsePage(
                videos: videos,
                chips: chips,
                continuation: token,
                paginationUsesSearchFallback: false
            )
        }
        if continuation != nil {
            return HomeBrowsePage(
                videos: [],
                chips: chips,
                continuation: nil,
                paginationUsesSearchFallback: false
            )
        }
        let fallback = try await searchVideosPage(query: homeSearchFallbackQuery)
        return HomeBrowsePage(
            videos: fallback.videos,
            chips: chips,
            continuation: fallback.continuation,
            paginationUsesSearchFallback: true
        )
    }

    static func fetchHomeFeed() async throws -> [VideoItem] {
        try await fetchHomeFeedPage().videos
    }

    static func fetchHomeFeed(endpoint: HomeChipEndpoint) async throws -> [VideoItem] {
        try await fetchHomeFeedPage(endpoint: endpoint).videos
    }

    static func fetchHomeFeedPage(
        endpoint: HomeChipEndpoint,
        continuation: String? = nil
    ) async throws -> HomeFeedPageResult {
        var body: [String: Any] = ["context": clientContext()]
        let token = continuation ?? endpoint.continuation
        if let token, !token.isEmpty {
            body["continuation"] = token
        } else {
            body["browseId"] = endpoint.browseId ?? homeBrowseId
            if let params = endpoint.params, !params.isEmpty {
                body["params"] = params
            }
        }
        let json = try await postJSON(
            url: browseURL,
            body: body,
            label: token == nil ? "home_chip" : "home_chip_cont"
        )
        nonisolated(unsafe) let payload = json
        return await parseOffMain {
            let videos = VideoJSONParser.parseVideos(from: payload)
            let next = VideoJSONParser.parseContinuation(from: payload)
            return HomeFeedPageResult(videos: videos, continuation: next)
        }
    }

    /// catalog Music radio queue (`RDAMVM…`) for Related tab — same as Android `fetchMusicRadioNext`.
    static func fetchMusicRelatedVideos(videoId: String) async throws -> [VideoItem] {
        let id = videoId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return [] }
        let body: [String: Any] = [
            "context": musicClientContext(),
            "videoId": id,
            "playlistId": "RDAMVM\(id)",
            "racyCheckOk": true,
            "contentCheckOk": true,
        ]
        let json = try await postJSON(
            url: CatalogConstants.musicNextURL,
            body: body,
            label: "music_radio_next",
            clientNameHeader: CatalogConstants.musicClientNameHeader,
            clientVersion: CatalogConstants.musicClientVersion,
            origin: CatalogConstants.musicBaseURL
        )
        nonisolated(unsafe) let payload = json
        return await parseOffMain {
            VideoJSONParser.parseMusicRelated(from: payload, excludeVideoId: id)
        }
    }

    /// catalog Music browse (`WEB_REMIX`).
    /// `formValues` is the charts country menu (`selectedValues`), for example `["HK"]`.
    static func browseMusic(
        browseId: String,
        params: String? = nil,
        formValues: [String]? = nil
    ) async throws -> Any {
        var body: [String: Any] = [
            "context": musicClientContext(),
            "browseId": browseId,
        ]
        if let params, !params.isEmpty {
            body["params"] = params
        }
        if let formValues, !formValues.isEmpty {
            body["formData"] = ["selectedValues": formValues]
        }
        return try await postJSON(
            url: CatalogConstants.musicBrowseURL,
            body: body,
            label: "music_browse",
            clientNameHeader: CatalogConstants.musicClientNameHeader,
            clientVersion: CatalogConstants.musicClientVersion,
            origin: CatalogConstants.musicBaseURL
        )
    }

    /// Chart for one country. `country` is an ISO code, or `ZZ` for Global.
    /// Countries without an inline song list link out to chart playlists (for example Top 100).
    static func fetchMusicChartSongs(country: String) async throws -> MusicChartPage {
        let code = country.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let json = try await browseMusic(
            browseId: CatalogConstants.musicBrowseIdCharts,
            formValues: code.isEmpty ? nil : [code]
        )
        nonisolated(unsafe) let payload = json
        let parsed = await parseOffMain {
            (
                VideoJSONParser.parseMusicChartShelf(from: payload),
                VideoJSONParser.parseChartCountries(from: payload)
            )
        }
        return MusicChartPage(
            songs: await songs(from: parsed.0),
            countries: parsed.1
        )
    }

    private static func songs(from shelf: VideoJSONParser.MusicChartShelf) async -> [VideoItem] {
        if !shelf.songs.isEmpty {
            if let playlistId = shelf.playlistId {
                let listed = try? await fetchMusicPlaylistSongs(playlistId: playlistId)
                if let listed, listed.count > shelf.songs.count {
                    return listed
                }
            }
            return shelf.songs
        }
        for playlist in shelf.playlists {
            let listed = try? await fetchMusicPlaylistSongs(playlistId: playlist.browseId)
            if let listed, !listed.isEmpty {
                return listed
            }
        }
        return []
    }

    /// Songs on a Music playlist page, in chart order.
    static func fetchMusicPlaylistSongs(playlistId: String) async throws -> [VideoItem] {
        let trimmed = playlistId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let browseId = trimmed.hasPrefix("VL") ? trimmed : "VL\(trimmed)"
        let json = try await browseMusic(browseId: browseId)
        nonisolated(unsafe) let payload = json
        return await parseOffMain {
            VideoJSONParser.parseMusicSongsInOrder(from: payload)
        }
    }

    /// New-release album/EP/single cards. The Music new-releases shelf stays global, so search follows `hl` / `gl`.
    static func fetchMusicNewReleaseAlbums() async throws -> [MusicAlbumRelease] {
        let query = HomeLocalizedQuery.resolve("new_release", region: CatalogConstants.gl)
        if let searched = try? await searchMusicAlbums(query: query), !searched.isEmpty {
            return searched
        }
        let json = try await browseMusic(browseId: CatalogConstants.musicBrowseIdNewReleaseAlbums)
        nonisolated(unsafe) let payload = json
        return await parseOffMain {
            VideoJSONParser.parseMusicAlbumReleases(from: payload)
        }
    }

    /// catalog Music album search (`WEB_REMIX` + albums filter).
    static func searchMusicAlbums(query: String) async throws -> [MusicAlbumRelease] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let body: [String: Any] = [
            "context": musicClientContext(),
            "query": trimmed,
            "params": CatalogConstants.musicSearchParamsAlbums,
        ]
        let json = try await postJSON(
            url: CatalogConstants.musicSearchURL,
            body: body,
            label: "music_search_albums",
            clientNameHeader: CatalogConstants.musicClientNameHeader,
            clientVersion: CatalogConstants.musicClientVersion,
            origin: CatalogConstants.musicBaseURL
        )
        nonisolated(unsafe) let payload = json
        return await parseOffMain {
            VideoJSONParser.parseMusicAlbumReleases(from: payload)
        }
    }

    /// Tracks inside a Music album browse page (`MPRE…`).
    static func fetchMusicAlbumTracks(
        browseId: String,
        albumTitle: String = "",
        artistFallback: String = "",
        thumbnailFallback: URL? = nil
    ) async throws -> [VideoItem] {
        let json = try await browseMusic(browseId: browseId)
        nonisolated(unsafe) let payload = json
        return await parseOffMain {
            VideoJSONParser.parseMusicAlbumTracks(
                from: payload,
                albumTitle: albumTitle,
                artistFallback: artistFallback,
                thumbnailFallback: thumbnailFallback
            )
        }
    }

    /// Offset token for new-release paging (`nr_offset:20`).
    static let newReleaseContinuationPrefix = "nr_offset:"

    static func parseNewReleaseOffset(_ continuation: String?) -> Int {
        guard let continuation,
              continuation.hasPrefix(newReleaseContinuationPrefix),
              let value = Int(continuation.dropFirst(newReleaseContinuationPrefix.count))
        else { return 0 }
        return max(0, value)
    }

    struct HomeEntriesPage: Sendable {
        let entries: [HomeFeedEntry]
        let continuation: String?
    }

    /// Android `fetchMusicNewReleaseAlbumsFeed`: singles → track, albums → album card.
    static func fetchMusicNewReleaseFeed(
        limit: Int = 20,
        continuation: String? = nil
    ) async throws -> HomeEntriesPage {
        let offset = parseNewReleaseOffset(continuation)
        let albums = try await fetchMusicNewReleaseAlbums()
        let page = await attachArtistAvatars(
            Array(albums.dropFirst(offset).prefix(max(limit, 0)))
        )
        let maxConcurrent = 4
        let entries: [HomeFeedEntry] = await withTaskGroup(of: (Int, HomeFeedEntry?).self) { group in
            var nextIndex = 0
            var inFlight = 0
            var paired: [(Int, HomeFeedEntry)] = []

            func enqueue() {
                while inFlight < maxConcurrent && nextIndex < page.count {
                    let index = nextIndex
                    let release = page[index]
                    nextIndex += 1
                    inFlight += 1
                    group.addTask {
                        if release.isSingle {
                            let tracks = try? await fetchMusicAlbumTracks(
                                browseId: release.browseId,
                                albumTitle: release.title,
                                artistFallback: release.artistName,
                                thumbnailFallback: release.thumbnailURL
                            )
                            guard var track = tracks?.first else { return (index, nil) }
                            track = VideoItem(
                                videoId: track.videoId,
                                title: track.title,
                                channelName: release.artistName.isEmpty ? track.channelName : release.artistName,
                                thumbnailURL: release.thumbnailURL ?? track.thumbnailURL,
                                channelAvatarURL: track.channelAvatarURL ?? release.artistAvatarURL,
                                durationText: track.durationText,
                                viewCountText: track.viewCountText,
                                publishedTimeText: release.releaseType.isEmpty ? "Single" : release.releaseType
                            )
                            return (index, .track(track))
                        }
                        return (index, .album(release))
                    }
                }
            }

            enqueue()
            for await (index, entry) in group {
                inFlight -= 1
                if let entry { paired.append((index, entry)) }
                enqueue()
            }
            return paired.sorted { $0.0 < $1.0 }.map(\.1)
        }
        let nextOffset = offset + page.count
        let nextToken = nextOffset < albums.count
            ? "\(newReleaseContinuationPrefix)\(nextOffset)"
            : nil
        return HomeEntriesPage(entries: entries, continuation: nextToken)
    }

    /// The new-release card names the artist, but the picture is a separate channel lookup.
    private static func attachArtistAvatars(_ releases: [MusicAlbumRelease]) async -> [MusicAlbumRelease] {
        let ids = Array(Set(releases.compactMap(\.artistChannelId)))
        let avatars = await fetchChannelAvatarMap(ids: ids)
        guard !avatars.isEmpty else { return releases }
        return releases.map { release in
            guard let id = release.artistChannelId, let url = avatars[id] else { return release }
            var copy = release
            copy.artistAvatarURL = url
            return copy
        }
    }

    static func searchChannels(query: String) async throws -> [ChannelItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let body: [String: Any] = [
            "context": clientContext(),
            "query": trimmed,
            "params": "EgIQAg%3D%3D",
        ]
        let json = try await postJSON(url: CatalogConstants.searchURL, body: body, label: "search_channels")
        return VideoJSONParser.parseChannels(from: json)
    }

    static func searchPlaylists(query: String) async throws -> [PlaylistPreview] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let body: [String: Any] = [
            "context": clientContext(),
            "query": trimmed,
            "params": "EgIQAw%3D%3D",
        ]
        let json = try await postJSON(url: CatalogConstants.searchURL, body: body, label: "search_playlists")
        return VideoJSONParser.parsePlaylists(from: json)
    }

    /// Channel videos via public InnerTube.
    /// Prefer UC→UU uploads playlist; for Music Topic / artist channels (often album-only),
    /// fall back to browsing the channel and expanding albums/playlists.
    static func fetchChannelUploads(channelId: String) async throws -> [VideoItem] {
        let id = channelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return [] }

        var byId: [String: VideoItem] = [:]
        func absorb(_ items: [VideoItem]) {
            for item in items {
                byId[item.videoId] = item
            }
        }

        if id.hasPrefix("UC"), id.count > 2 {
            let uploadsId = "UU" + id.dropFirst(2)
            absorb(try await fetchPlaylistVideos(playlistId: String(uploadsId)))
        }

        // Music Topic / artist channels often expose albums on Home instead of a Videos tab.
        // Expand those when uploads are missing or very thin.
        if byId.count < 5 {
            let shelf = try await fetchChannelShelf(channelId: id)
            absorb(shelf.videos)
            let playlistIds = Array(shelf.playlistIds.prefix(12))
            let maxConcurrent = 3
            await withTaskGroup(of: [VideoItem].self) { group in
                var next = 0
                var inFlight = 0
                func enqueue() {
                    while inFlight < maxConcurrent && next < playlistIds.count {
                        let playlistId = playlistIds[next]
                        next += 1
                        inFlight += 1
                        group.addTask {
                            (try? await fetchPlaylistVideos(playlistId: playlistId)) ?? []
                        }
                    }
                }
                enqueue()
                for await items in group {
                    inFlight -= 1
                    absorb(items)
                    enqueue()
                }
            }
        }

        return Array(byId.values)
    }

    /// Raw channel browse: inline videos + related album/playlist ids.
    private static func fetchChannelShelf(channelId: String) async throws -> (videos: [VideoItem], playlistIds: [String]) {
        let body: [String: Any] = [
            "context": clientContext(),
            "browseId": channelId,
        ]
        let json = try await postJSON(url: browseURL, body: body, label: "channel")
        return VideoJSONParser.parseChannelShelf(from: json)
    }

    static func fetchPlaylistVideos(playlistId: String) async throws -> [VideoItem] {
        let trimmed = playlistId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let browseId = trimmed.hasPrefix("VL") ? trimmed : "VL\(trimmed)"
        let body: [String: Any] = [
            "context": clientContext(),
            "browseId": browseId,
        ]
        let json = try await postJSON(url: browseURL, body: body, label: "playlist")
        return VideoJSONParser.parseVideos(from: json)
    }

    /// Every page of a playlist. Stops when a page adds nothing new or the continuation repeats.
    static func fetchAllPlaylistVideos(playlistId: String, maxPages: Int = 30) async throws -> [VideoItem] {
        let trimmed = playlistId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var videos: [VideoItem] = []
        var seen = Set<String>()
        var continuation: String?
        for page in 0..<maxPages {
            let body: [String: Any]
            if let continuation, !continuation.isEmpty {
                body = [
                    "context": clientContext(),
                    "continuation": continuation,
                ]
            } else {
                let browseId = trimmed.hasPrefix("VL") ? trimmed : "VL\(trimmed)"
                body = [
                    "context": clientContext(),
                    "browseId": browseId,
                ]
            }
            let json = try await postJSON(
                url: browseURL,
                body: body,
                label: page == 0 ? "playlist_all" : "playlist_all_cont"
            )
            let pageVideos = VideoJSONParser.parseVideos(from: json)
            var added = 0
            for item in pageVideos where seen.insert(item.videoId).inserted {
                videos.append(item)
                added += 1
            }
            let next = VideoJSONParser.parseContinuation(from: json)
            guard added > 0, let next, !next.isEmpty, next != continuation else { break }
            continuation = next
        }
        return videos
    }

    /// Library playlists via InnerTube `FEmy_catalog` (+ Music liked playlists), using OAuth Bearer.
    static func browseLibraryPlaylists(oauthAccessToken: String) async -> [CatalogDataApiClient.PlaylistPreview] {
        var collected: [String: CatalogDataApiClient.PlaylistPreview] = [:]

        if let www = try? await browseAuthenticated(
            browseId: SaltedLiteral.browseLibraryId,
            oauthAccessToken: oauthAccessToken,
            label: "library_playlists",
            music: false
        ) {
            for item in VideoJSONParser.parsePlaylists(from: www) {
                collected[item.playlistId] = CatalogDataApiClient.PlaylistPreview(
                    playlistId: item.playlistId,
                    title: item.title,
                    thumbnailUrl: item.thumbnailURL?.absoluteString,
                    itemCount: nil
                )
            }
        }

        if collected.isEmpty,
           let music = try? await browseAuthenticated(
            browseId: "FEmusic_liked_playlists",
            oauthAccessToken: oauthAccessToken,
            label: "music_library_playlists",
            music: true
           )
        {
            for item in VideoJSONParser.parsePlaylists(from: music) {
                collected[item.playlistId] = CatalogDataApiClient.PlaylistPreview(
                    playlistId: item.playlistId,
                    title: item.title,
                    thumbnailUrl: item.thumbnailURL?.absoluteString,
                    itemCount: nil
                )
            }
        }

        return Array(collected.values.filter {
            $0.playlistId != "LL" && $0.playlistId != "WL" && $0.playlistId != "HL"
                && !$0.playlistId.hasPrefix("UU")
        }.prefix(12))
    }

    /// Liked videos via InnerTube `VLLL` with OAuth Bearer.
    static func browseLikedVideos(oauthAccessToken: String) async -> [VideoItem] {
        guard let json = try? await browseAuthenticated(
            browseId: "VLLL",
            oauthAccessToken: oauthAccessToken,
            label: "liked_videos",
            music: false
        ) else { return [] }
        return Array(VideoJSONParser.parseVideos(from: json).prefix(50))
    }

    private static func browseAuthenticated(
        browseId: String,
        oauthAccessToken: String,
        label: String,
        music: Bool,
        depth: Int = 0
    ) async throws -> Any {
        let body: [String: Any] = [
            "context": music ? musicClientContext() : clientContext(),
            "browseId": browseId,
        ]
        let json = try await postJSON(
            url: music ? CatalogConstants.musicBrowseURL : browseURL,
            body: body,
            label: label,
            clientNameHeader: music ? CatalogConstants.musicClientNameHeader : CatalogConstants.webClientNameHeader,
            clientVersion: music ? CatalogConstants.musicClientVersion : CatalogConstants.webClientVersion,
            origin: music ? CatalogConstants.musicBaseURL : CatalogConstants.baseURL,
            authorizationBearer: oauthAccessToken
        )
        guard depth < 3,
              let dict = json as? [String: Any],
              let actions = dict["onResponseReceivedActions"] as? [[String: Any]]
        else { return json }

        for action in actions {
            guard let navigate = action["navigateAction"] as? [String: Any],
                  let endpoint = navigate["endpoint"] as? [String: Any],
                  let browse = endpoint["browseEndpoint"] as? [String: Any],
                  let nextId = browse["browseId"] as? String,
                  !nextId.isEmpty
            else { continue }
            return try await browseAuthenticated(
                browseId: nextId,
                oauthAccessToken: oauthAccessToken,
                label: "\(label)_nav",
                music: music,
                depth: depth + 1
            )
        }
        return json
    }

    /// Batch `videos.list` snippets — restores catalogue titles wiped to videoId.
    static func fetchVideoSnippets(ids: [String]) async -> [VideoItem] {
        let key = CatalogConstants.hotKeywordsApiKey
        guard !key.isEmpty, !ids.isEmpty else { return [] }
        var collected: [VideoItem] = []
        collected.reserveCapacity(ids.count)
        for chunk in ids.chunked(into: 50) {
            let idParam = chunk.joined(separator: ",")
                .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? chunk.joined(separator: ",")
            let url =
                "\(SaltedLiteral.dataApiVideos)?part=snippet,contentDetails"
                + "&id=\(idParam)"
                + "&key=\(key)"
            let result = await CatalogHTTPClient.shared.request(
                url: url,
                method: "GET",
                headers: ["Accept": "application/json"],
                body: nil
            )
            guard result.success,
                  let data = result.body.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = root["items"] as? [[String: Any]]
            else { continue }
            for item in items {
                guard let id = item["id"] as? String,
                      let snippet = item["snippet"] as? [String: Any],
                      let title = snippet["title"] as? String,
                      !TrackTitle.isPlaceholder(title, videoId: id)
                else { continue }
                let channel = snippet["channelTitle"] as? String ?? ""
                let thumbs = snippet["thumbnails"] as? [String: Any]
                let high = (thumbs?["high"] as? [String: Any])?["url"] as? String
                    ?? (thumbs?["medium"] as? [String: Any])?["url"] as? String
                let iso = (item["contentDetails"] as? [String: Any])?["duration"] as? String
                collected.append(
                    VideoItem(
                        videoId: id,
                        title: title,
                        channelName: channel,
                        thumbnailURL: high.flatMap(URL.init(string:)),
                        durationText: DurationFormat.text(fromISO8601: iso),
                        publishedTimeText: snippet["publishedAt"] as? String
                    )
                )
            }
        }
        return collected
    }

    /// Songs trending now for the content region (`gl`). The Music explore shelf stays global.
    static func fetchTrendingMusic() async throws -> [VideoItem] {
        let songs: [VideoItem]
        let regional = try await fetchMostPopularMusicVideos()
        if !regional.isEmpty {
            songs = regional
        } else if let localized = try? await fetchLocalizedTrendingMusic(), !localized.isEmpty {
            songs = localized
        } else {
            songs = []
        }
        return await attachDurationAndChannelAvatars(songs)
    }

    /// The Music trending shelf has the song and artist, but not the length or channel picture.
    private static func attachDurationAndChannelAvatars(_ items: [VideoItem]) async -> [VideoItem] {
        let missing = items.filter { item in
            item.durationText?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty == nil
                || item.channelAvatarURL == nil
        }
        guard !missing.isEmpty else { return items }
        let details = await fetchVideoListDetails(ids: missing.map(\.videoId))
        guard !details.isEmpty else { return items }
        let channelIds = Array(Set(details.values.compactMap(\.channelId)))
        let avatars = await fetchChannelAvatarMap(ids: channelIds)
        return items.map { item in
            guard let detail = details[item.videoId] else { return item }
            let duration = item.durationText?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? detail.durationText
            let avatar = item.channelAvatarURL ?? detail.channelId.flatMap { avatars[$0] }
            guard duration != item.durationText || avatar != item.channelAvatarURL else { return item }
            return VideoItem(
                videoId: item.videoId,
                title: item.title,
                channelName: item.channelName,
                subtitle: item.subtitle,
                thumbnailURL: item.thumbnailURL,
                channelAvatarURL: avatar,
                durationText: duration,
                viewCountText: item.viewCountText,
                publishedTimeText: item.publishedTimeText,
                isLive: item.isLive
            )
        }
    }

    private struct VideoListDetail {
        var durationText: String?
        var channelId: String?
    }

    private static func fetchVideoListDetails(ids: [String]) async -> [String: VideoListDetail] {
        let key = CatalogConstants.hotKeywordsApiKey
        guard !key.isEmpty, !ids.isEmpty else { return [:] }
        var map: [String: VideoListDetail] = [:]
        for chunk in ids.chunked(into: 50) {
            let idParam = chunk.joined(separator: ",")
                .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? chunk.joined(separator: ",")
            let url =
                "\(SaltedLiteral.dataApiVideos)?part=snippet,contentDetails"
                + "&id=\(idParam)"
                + "&key=\(key)"
            let result = await CatalogHTTPClient.shared.request(
                url: url,
                method: "GET",
                headers: ["Accept": "application/json"],
                body: nil
            )
            guard result.success,
                  let data = result.body.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let listed = root["items"] as? [[String: Any]]
            else { continue }
            for item in listed {
                guard let id = item["id"] as? String else { continue }
                let snippet = item["snippet"] as? [String: Any]
                let iso = (item["contentDetails"] as? [String: Any])?["duration"] as? String
                map[id] = VideoListDetail(
                    durationText: DurationFormat.text(fromISO8601: iso),
                    channelId: (snippet?["channelId"] as? String)?.nilIfEmpty
                )
            }
        }
        return map
    }

    private static func fetchChannelAvatarMap(ids: [String]) async -> [String: URL] {
        let key = CatalogConstants.hotKeywordsApiKey
        guard !key.isEmpty, !ids.isEmpty else { return [:] }
        var map: [String: URL] = [:]
        for chunk in ids.chunked(into: 50) {
            let idParam = chunk.joined(separator: ",")
                .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? chunk.joined(separator: ",")
            let url =
                "\(SaltedLiteral.dataApiChannels)?part=snippet"
                + "&id=\(idParam)"
                + "&key=\(key)"
            let result = await CatalogHTTPClient.shared.request(
                url: url,
                method: "GET",
                headers: ["Accept": "application/json"],
                body: nil
            )
            guard result.success,
                  let data = result.body.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let listed = root["items"] as? [[String: Any]]
            else { continue }
            for item in listed {
                guard let id = item["id"] as? String,
                      let thumbs = (item["snippet"] as? [String: Any])?["thumbnails"] as? [String: Any]
                else { continue }
                for size in ["high", "medium", "default"] {
                    if let thumb = thumbs[size] as? [String: Any],
                       let raw = thumb["url"] as? String,
                       let avatar = URL(string: raw)
                    {
                        map[id] = avatar
                        break
                    }
                }
            }
        }
        return map
    }

    /// YouTube Music explore shelf, then the Music tab of Trending. Both use `hl` and `gl`.
    private static func fetchLocalizedTrendingMusic() async throws -> [VideoItem] {
        let explore = try await browseMusic(browseId: "FEmusic_explore")
        nonisolated(unsafe) let explorePayload = explore
        let fromExplore = await parseOffMain {
            VideoJSONParser.parseTrendingMusicShelf(from: explorePayload)
        }
        if !fromExplore.isEmpty {
            return fromExplore
        }

        let body: [String: Any] = [
            "context": clientContext(),
            "browseId": "FEtrending",
            // Music tab of Trending. The page is built for this request's hl/gl.
            "params": "4gINGgt5dG1hX2NoYXJ0cw==",
        ]
        let trending = try await postJSON(url: browseURL, body: body, label: "trending_music")
        nonisolated(unsafe) let trendingPayload = trending
        return await parseOffMain {
            VideoJSONParser.parseVideos(from: trendingPayload)
        }
    }

    /// Data API most-popular music videos. Region only; used when the localized page is empty.
    private static func fetchMostPopularMusicVideos() async throws -> [VideoItem] {
        let apiKey = CatalogConstants.hotKeywordsApiKey
        guard !apiKey.isEmpty else { return [] }
        let region = CatalogConstants.gl.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "US"
        let url =
            "\(SaltedLiteral.dataApiVideos)?part=snippet,contentDetails"
            + "&chart=mostPopular"
            + "&videoCategoryId=10"
            + "&regionCode=\(region)"
            + "&maxResults=20"
            + "&key=\(apiKey)"
        let result = await CatalogHTTPClient.shared.request(
            url: url,
            method: "GET",
            headers: ["Accept": "application/json"],
            body: nil
        )
        guard result.success,
              let data = result.body.data(using: .utf8),
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = root["items"] as? [[String: Any]]
        else {
            throw URLError(.badServerResponse)
        }
        return items.compactMap { item in
            guard let id = item["id"] as? String,
                  let snippet = item["snippet"] as? [String: Any]
            else { return nil }
            let title = snippet["title"] as? String ?? id
            let channel = snippet["channelTitle"] as? String ?? ""
            let thumbs = snippet["thumbnails"] as? [String: Any]
            let high = (thumbs?["high"] as? [String: Any])?["url"] as? String
            let iso = (item["contentDetails"] as? [String: Any])?["duration"] as? String
            return VideoItem(
                videoId: id,
                title: title,
                channelName: channel,
                thumbnailURL: high.flatMap(URL.init(string:)),
                durationText: DurationFormat.text(fromISO8601: iso)
            )
        }
    }

    /// Hot keywords from Data API `videos.list` mostPopular Music titles — Android `SearchRepository.fetchHotKeywords`.
    static func fetchHotKeywords(limit: Int = CatalogConstants.hotKeywordsLimit) async -> [String] {
        await HotKeywordsCache.shared.keywords(limit: limit)
    }

    /// Drop all locale buckets (call when Content Region / app language changes).
    static func invalidateHotKeywordsCache() {
        Task { await HotKeywordsCache.shared.invalidate() }
    }

    private static func fetchCatalogMostPopularMusicTitles(limit: Int) async -> [String] {
        let key = CatalogConstants.hotKeywordsApiKey
        guard !key.isEmpty, limit > 0 else { return [] }
        // Request extra rows so parenthesis/noise stripping still fills `limit` after dedupe.
        let maxResults = min(50, max(limit * 3, limit))
        let region = CatalogConstants.gl.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "US"
        let url =
            "\(SaltedLiteral.dataApiVideos)?part=snippet"
            + "&chart=mostPopular"
            + "&videoCategoryId=10"
            + "&regionCode=\(region)"
            + "&maxResults=\(maxResults)"
            + "&key=\(key)"
        let result = await CatalogHTTPClient.shared.request(
            url: url,
            method: "GET",
            headers: ["Accept": "application/json"],
            body: nil
        )
        guard result.success,
              let data = result.body.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = root["items"] as? [[String: Any]]
        else {
            return []
        }
        var titles: [String] = []
        var seen = Set<String>()
        for item in items {
            guard titles.count < limit else { break }
            guard let snippet = item["snippet"] as? [String: Any],
                  let raw = snippet["title"] as? String,
                  let title = HotKeywordTitle.clean(raw)
            else { continue }
            let keyLower = title.lowercased()
            guard seen.insert(keyLower).inserted else { continue }
            titles.append(title)
        }
        return titles
    }

    /// One disk bucket per content locale. Refreshed on the first Search open of each local day.
    private actor HotKeywordsCache {
        static let shared = HotKeywordsCache()
        private let defaultsKey = "search.hotKeywords.daily.v1"
        private var buckets: [String: Bucket] = [:]
        private var didLoadDisk = false

        private struct Bucket: Codable {
            var keywords: [String]
            var day: String
        }

        private struct DiskStore: Codable {
            var buckets: [String: Bucket]
        }

        private var localeKey: String {
            "\(CatalogConstants.hl)_\(CatalogConstants.gl)"
        }

        func invalidate() {
            buckets.removeAll()
            didLoadDisk = false
        }

        func keywords(limit: Int) async -> [String] {
            loadDiskIfNeeded()
            let key = localeKey
            let today = Self.todayStamp()
            if let bucket = buckets[key], bucket.day == today, !bucket.keywords.isEmpty {
                return Array(bucket.keywords.prefix(limit))
            }
            let stale = buckets[key]?.keywords ?? []
            let derived = await InnerTubeClient.fetchCatalogMostPopularMusicTitles(limit: limit)
            if !derived.isEmpty {
                buckets[key] = Bucket(keywords: derived, day: today)
                saveDisk()
                return Array(derived.prefix(limit))
            }
            return Array(stale.prefix(limit))
        }

        private func loadDiskIfNeeded() {
            guard !didLoadDisk else { return }
            didLoadDisk = true
            guard let data = UserDefaults.standard.data(forKey: defaultsKey),
                  let store = try? JSONDecoder().decode(DiskStore.self, from: data)
            else { return }
            buckets = store.buckets
        }

        private func saveDisk() {
            let store = DiskStore(buckets: buckets)
            guard let data = try? JSONEncoder().encode(store) else { return }
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }

        private static func todayStamp() -> String {
            let formatter = DateFormatter()
            formatter.calendar = Calendar.current
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .current
            formatter.dateFormat = "yyyy-MM-dd"
            return formatter.string(from: Date())
        }
    }

    /// Normalizes Data API music titles into short search-chip keywords.
    private enum HotKeywordTitle {
        static func clean(_ raw: String) -> String? {
            var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }

            let bracketPatterns = [
                #"\([^)]*\)"#,
                #"\[[^\]]*\]"#,
                #"【[^】]*】"#,
                #"（[^）]*）"#,
            ]
            for _ in 0..<4 {
                var next = text
                for pattern in bracketPatterns {
                    next = next.replacingOccurrences(
                        of: pattern,
                        with: " ",
                        options: .regularExpression
                    )
                }
                next = collapseSpaces(next)
                if next == text { break }
                text = next
            }

            let noiseSegment =
                #"^(?i)(official(\s+(music|lyric|audio))?(\s+video)?|lyrics?(\s+video)?|audio|mv|hd|4k|8k|remaster(ed)?|visualizer|theme\s+song)$"#
            let sepPattern = #"\s*[|\-–—]\s*"#
            while let regex = try? NSRegularExpression(pattern: sepPattern),
                  let match = regex.matches(
                      in: text,
                      range: NSRange(text.startIndex..., in: text)
                  ).last,
                  let fullRange = Range(match.range, in: text)
            {
                let tail = String(text[fullRange.upperBound...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if tail.range(of: noiseSegment, options: .regularExpression) != nil {
                    text = String(text[..<fullRange.lowerBound])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    break
                }
            }

            text = text.replacingOccurrences(
                of: #"[\s|\-–—:·]+$"#,
                with: "",
                options: .regularExpression
            )
            text = collapseSpaces(text)
            guard text.count >= 2 else { return nil }
            return text
        }

        private static func collapseSpaces(_ value: String) -> String {
            value
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func clientContext() -> [String: Any] {
        [
            "client": [
                "clientName": CatalogConstants.webClientName,
                "clientVersion": CatalogConstants.webClientVersion,
                "hl": CatalogConstants.hl,
                "gl": CatalogConstants.gl,
            ],
        ]
    }

    private static func musicClientContext() -> [String: Any] {
        [
            "client": [
                "clientName": CatalogConstants.musicClientName,
                "clientVersion": CatalogConstants.musicClientVersion,
                "hl": CatalogConstants.hl,
                "gl": CatalogConstants.gl,
            ],
        ]
    }

    private static func postJSON(
        url: String,
        body: [String: Any],
        label: String,
        clientNameHeader: String = CatalogConstants.webClientNameHeader,
        clientVersion: String = CatalogConstants.webClientVersion,
        origin: String = CatalogConstants.baseURL,
        authorizationBearer: String? = nil
    ) async throws -> Any {
        let bodyData = try JSONSerialization.data(withJSONObject: body)
        let bodyString = String(data: bodyData, encoding: .utf8) ?? "{}"
        var headers: [String: String] = [
            "User-Agent": CatalogConstants.userAgent,
            "Content-Type": "application/json",
            SaltedLiteral.headerClientName: clientNameHeader,
            SaltedLiteral.headerClientVersion: clientVersion,
            "Origin": origin,
            "Referer": "\(origin)/",
        ]
        if let authorizationBearer, !authorizationBearer.isEmpty {
            headers["Authorization"] = "Bearer \(authorizationBearer)"
        }
        let result = await CatalogHTTPClient.shared.request(
            url: url,
            method: "POST",
            headers: headers,
            body: bodyString
        )
        if result.isCancellation {
            throw CancellationError()
        }
        guard result.success, let data = result.body.data(using: .utf8) else {
            throw StreamResolver.StreamResolverError.resolveFailed(
                result.errMsg.isEmpty ? "\(label) failed" : result.errMsg
            )
        }
        // Decode off the caller's executor (often MainActor via ViewModels).
        return try await Task.detached(priority: .userInitiated) {
            try JSONSerialization.jsonObject(with: data)
        }.value
    }

    private static func parseHomeChips(from root: Any) -> [HomeDynamicChip] {
        var queue: [Any] = [root]
        var head = 0
        var visited = 0
        var result: [HomeDynamicChip] = []
        var seen = Set<String>()

        while head < queue.count, visited < 12_000 {
            let node = queue[head]
            head += 1
            visited += 1

            if let dict = node as? [String: Any] {
                let renderer = (dict["chipCloudChipRenderer"] as? [String: Any])
                    ?? (dict["feedFilterChipBarChipRenderer"] as? [String: Any])
                if let renderer,
                   renderer["isSelected"] as? Bool != true,
                   let title = homeChipText(renderer),
                   let endpoint = homeChipEndpoint(renderer),
                   !endpoint.canonicalKey.replacingOccurrences(of: "|", with: "").isEmpty,
                   seen.insert(homeChipId(title)).inserted
                {
                    result.append(
                        HomeDynamicChip(
                            id: homeChipId(title),
                            title: title,
                            endpoint: endpoint
                        )
                    )
                }
                for value in dict.values where value is [String: Any] || value is [Any] {
                    queue.append(value)
                }
            } else if let array = node as? [Any] {
                for value in array where value is [String: Any] || value is [Any] {
                    queue.append(value)
                }
            }
        }
        return result
    }

    private static func homeChipId(_ title: String) -> String {
        let normalized = title.lowercased()
            .folding(options: [.diacriticInsensitive, .widthInsensitive], locale: .current)
            .replacingOccurrences(of: "[^a-z0-9\\p{Han}]", with: "", options: .regularExpression)
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in normalized.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return "yt_\(String(hash, radix: 16))"
    }

    private static func homeChipEndpoint(_ renderer: [String: Any]) -> HomeChipEndpoint? {
        let navigation = (renderer["navigationEndpoint"] as? [String: Any])
            ?? (renderer["serviceEndpoint"] as? [String: Any])
            ?? renderer
        let browse = navigation["browseEndpoint"] as? [String: Any]
        let continuation = navigation["continuationCommand"] as? [String: Any]
        let endpoint = HomeChipEndpoint(
            browseId: (browse?["browseId"] as? String)?.nilIfEmpty,
            params: (browse?["params"] as? String)?.nilIfEmpty,
            continuation: ((continuation?["token"] as? String)
                ?? (continuation?["continuation"] as? String))?.nilIfEmpty
        )
        return endpoint.browseId != nil || endpoint.params != nil || endpoint.continuation != nil
            ? endpoint
            : nil
    }

    private static func homeChipText(_ renderer: [String: Any]) -> String? {
        for key in ["text", "chipText", "title"] {
            if let value = renderer[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
            if let dict = renderer[key] as? [String: Any] {
                if let simple = dict["simpleText"] as? String {
                    let trimmed = simple.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
                if let runs = dict["runs"] as? [[String: Any]] {
                    let joined = runs.compactMap { $0["text"] as? String }.joined()
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !joined.isEmpty { return joined }
                }
            }
        }
        return nil
    }

    /// Run heavy InnerTube tree walks off the main actor.
    private static func parseOffMain<T: Sendable>(
        _ work: @Sendable @escaping () -> T
    ) async -> T {
        await Task.detached(priority: .userInitiated) {
            work()
        }.value
    }
}

enum VideoJSONParser {
    private static let continuationActionKeys = [
        "appendContinuationItemsAction",
        "reloadContinuationItemsCommand",
    ]
    private static let responseActionKeys = [
        "onResponseReceivedActions",
        "onResponseReceivedCommands",
    ]

    /// Include continuation-append payloads (home browse page 2+).
    private static func feedParseRoots(from root: Any) -> [Any] {
        var roots: [Any] = [root]
        guard let dict = root as? [String: Any] else { return roots }
        for actionsKey in responseActionKeys {
            guard let actions = dict[actionsKey] as? [Any] else { continue }
            for case let action as [String: Any] in actions {
                for commandKey in continuationActionKeys {
                    guard let command = action[commandKey] as? [String: Any],
                          let items = command["continuationItems"] as? [Any]
                    else { continue }
                    roots.append(contentsOf: items)
                }
            }
        }
        return roots
    }

    static func parseVideos(from root: Any) -> [VideoItem] {
        var ordered: [VideoItem] = []
        var indexById: [String: Int] = [:]
        for seed in feedParseRoots(from: root) {
            walk(seed, limit: 20_000) { dict in
                if isAd(dict) { return }
                guard let item = extractAnyVideo(from: dict) else { return }
                if let idx = indexById[item.videoId] {
                    ordered[idx] = mergeVideo(ordered[idx], item)
                } else {
                    indexById[item.videoId] = ordered.count
                    ordered.append(item)
                }
            }
        }
        return ordered
    }

    /// Next-page token from browse/search responses (align Android `FeedParser.extractContinuation`).
    static func parseContinuation(from root: Any) -> String? {
        var fromItemRenderer: String?
        var fromViewModel: String?
        var fromNextData: String?
        var fromEndpoint: String?
        var queue: [Any] = [root]
        var head = 0
        var visited = 0
        while head < queue.count, visited < 12_000 {
            let node = queue[head]
            head += 1
            visited += 1
            if let dict = node as? [String: Any] {
                if fromItemRenderer == nil,
                   let renderer = dict["continuationItemRenderer"] as? [String: Any],
                   let token = continuationToken(from: renderer)
                {
                    fromItemRenderer = token
                }
                if fromViewModel == nil,
                   let viewModel = dict["continuationItemViewModel"] as? [String: Any],
                   let token = continuationToken(from: viewModel)
                {
                    fromViewModel = token
                }
                if fromNextData == nil,
                   let next = dict["nextContinuationData"] as? [String: Any],
                   let token = (next["continuation"] as? String)?.nilIfEmpty
                {
                    fromNextData = token
                }
                if fromEndpoint == nil,
                   dict["continuationItemRenderer"] == nil,
                   dict["continuationItemViewModel"] == nil,
                   let endpoint = dict["continuationEndpoint"] as? [String: Any],
                   let command = endpoint["continuationCommand"] as? [String: Any],
                   let token = (command["token"] as? String)?.nilIfEmpty
                {
                    fromEndpoint = token
                }
                for value in dict.values where value is [String: Any] || value is [Any] {
                    queue.append(value)
                }
            } else if let array = node as? [Any] {
                for value in array where value is [String: Any] || value is [Any] {
                    queue.append(value)
                }
            }
        }
        return fromItemRenderer ?? fromViewModel ?? fromNextData ?? fromEndpoint
    }

    private static func continuationToken(from node: [String: Any]) -> String? {
        if let endpoint = node["continuationEndpoint"] as? [String: Any],
           let command = endpoint["continuationCommand"] as? [String: Any],
           let token = (command["token"] as? String)?.nilIfEmpty
        {
            return token
        }
        if let command = node["continuationCommand"] as? [String: Any] {
            if let token = (command["token"] as? String)?.nilIfEmpty {
                return token
            }
            if let inner = command["innertubeCommand"] as? [String: Any],
               let nested = inner["continuationCommand"] as? [String: Any],
               let token = (nested["token"] as? String)?.nilIfEmpty
            {
                return token
            }
        }
        return nil
    }

    /// catalog Music `musicResponsiveListItemRenderer` song rows (search / shelves).
    static func parseMusicSongs(from root: Any) -> [VideoItem] {
        var ordered: [VideoItem] = []
        var seen = Set<String>()
        walk(root, limit: 20_000) { dict in
            guard let item = extractMusicSong(from: dict), seen.insert(item.videoId).inserted else { return }
            ordered.append(item)
        }
        return ordered
    }

    /// Music `/next` RDAMVM radio queue → Related tab (playlistPanelVideoRenderer).
    static func parseMusicRelated(from root: Any, excludeVideoId: String?) -> [VideoItem] {
        var ordered: [VideoItem] = []
        var seen = Set<String>()
        let seeds = musicRelatedRoots(from: root)
        for seed in seeds {
            walk(seed, limit: 8_000) { dict in
                if isAd(dict) { return }
                guard let item = extractPlaylistPanelVideo(from: dict)
                    ?? extractAnyVideo(from: dict)
                else { return }
                if item.videoId == excludeVideoId { return }
                guard seen.insert(item.videoId).inserted else { return }
                ordered.append(item)
            }
        }
        return ordered
    }

    /// Prefer music queue roots; fall back to full response (mirrors Android RelatedVideoParser).
    private static func musicRelatedRoots(from root: Any) -> [Any] {
        guard let dict = root as? [String: Any] else { return [root] }
        var roots: [Any] = []

        if let tabs = (dict["contents"] as? [String: Any])?
            .nestedDict("singleColumnMusicWatchNextResultsRenderer")?
            .nestedDict("tabbedRenderer")?
            .nestedDict("watchNextTabbedResultsRenderer")?
            .nestedArray("tabs")
        {
            for tab in tabs {
                guard let tabDict = tab as? [String: Any],
                      let contents = tabDict
                        .nestedDict("tabRenderer")?
                        .nestedDict("content")?
                        .nestedDict("musicQueueRenderer")?
                        .nestedDict("content")?
                        .nestedDict("playlistPanelRenderer")?
                        .nestedArray("contents")
                else { continue }
                roots.append(contentsOf: contents)
            }
        }

        if let panelContents = (dict["contents"] as? [String: Any])?
            .nestedDict("playlistPanelRenderer")?
            .nestedArray("contents")
        {
            roots.append(contentsOf: panelContents)
        }

        return roots.isEmpty ? [root] : roots
    }

    static func parseMusicAlbumReleases(from root: Any) -> [MusicAlbumRelease] {
        var ordered: [MusicAlbumRelease] = []
        var seen = Set<String>()
        walk(root, limit: 20_000) { dict in
            guard let album = extractMusicAlbumRelease(from: dict),
                  seen.insert(album.browseId).inserted
            else { return }
            ordered.append(album)
        }
        return ordered
    }

    static func parseMusicAlbumTracks(
        from root: Any,
        albumTitle: String,
        artistFallback: String,
        thumbnailFallback: URL?
    ) -> [VideoItem] {
        var ordered: [VideoItem] = []
        var seen = Set<String>()
        walk(root, limit: 20_000) { dict in
            guard var item = extractMusicSong(from: dict), seen.insert(item.videoId).inserted else { return }
            let artist = item.channelName.isEmpty ? artistFallback : item.channelName
            item = VideoItem(
                videoId: item.videoId,
                title: item.title,
                channelName: artist.isEmpty ? albumTitle : artist,
                thumbnailURL: item.thumbnailURL ?? thumbnailFallback,
                channelAvatarURL: item.channelAvatarURL,
                durationText: item.durationText,
                viewCountText: item.viewCountText,
                publishedTimeText: albumTitle.nilIfEmpty ?? item.publishedTimeText
            )
            ordered.append(item)
        }
        return ordered
    }

    private static func extractMusicAlbumRelease(from node: [String: Any]) -> MusicAlbumRelease? {
        if let album = extractMusicTwoRowAlbumRelease(from: node) {
            return album
        }
        return extractMusicSearchAlbumRelease(from: node)
    }

    private static func extractMusicTwoRowAlbumRelease(from node: [String: Any]) -> MusicAlbumRelease? {
        guard let renderer = node["musicTwoRowItemRenderer"] as? [String: Any] else { return nil }
        guard let nav = renderer["navigationEndpoint"] as? [String: Any],
              let browse = nav["browseEndpoint"] as? [String: Any],
              let browseId = (browse["browseId"] as? String)?.nilIfEmpty,
              browseId.hasPrefix("MPRE")
        else { return nil }
        guard let title = extractText(renderer["title"])?.nilIfEmpty else { return nil }
        let subtitle = renderer["subtitle"] as? [String: Any]
        return MusicAlbumRelease(
            browseId: browseId,
            title: title,
            artistName: extractMusicAlbumArtist(from: subtitle),
            thumbnailURL: pickMusicThumbnail(from: renderer),
            releaseType: extractMusicReleaseType(from: subtitle),
            playlistId: extractMusicPlaylistId(from: renderer),
            songCountText: extractMusicSongCountText(from: subtitle),
            artistChannelId: artistChannelId(from: subtitle)
        )
    }

    /// Album rows from Music search use a responsive list item, not the new-release shelf card.
    private static func extractMusicSearchAlbumRelease(from node: [String: Any]) -> MusicAlbumRelease? {
        guard let renderer = node["musicResponsiveListItemRenderer"] as? [String: Any] else { return nil }
        guard let nav = renderer["navigationEndpoint"] as? [String: Any],
              let browse = nav["browseEndpoint"] as? [String: Any],
              let browseId = (browse["browseId"] as? String)?.nilIfEmpty,
              browseId.hasPrefix("MPRE")
        else { return nil }
        let flex = renderer["flexColumns"] as? [[String: Any]] ?? []
        let titleNode = (flex.first?["musicResponsiveListItemFlexColumnRenderer"] as? [String: Any])?["text"]
        guard let title = extractText(titleNode)?.nilIfEmpty else { return nil }
        let subtitle = flex.count > 1
            ? (flex[1]["musicResponsiveListItemFlexColumnRenderer"] as? [String: Any])?["text"] as? [String: Any]
            : nil
        return MusicAlbumRelease(
            browseId: browseId,
            title: title,
            artistName: extractMusicAlbumArtist(from: subtitle),
            thumbnailURL: pickMusicThumbnail(from: renderer),
            releaseType: extractMusicReleaseType(from: subtitle),
            playlistId: extractMusicPlaylistId(from: renderer),
            songCountText: extractMusicSongCountText(from: subtitle),
            artistChannelId: artistChannelId(from: subtitle)
        )
    }

    private static func artistChannelId(from subtitle: [String: Any]?) -> String? {
        guard let runs = subtitle?["runs"] as? [[String: Any]] else { return nil }
        for run in runs {
            guard let nav = run["navigationEndpoint"] as? [String: Any],
                  let browse = nav["browseEndpoint"] as? [String: Any],
                  let id = (browse["browseId"] as? String)?.nilIfEmpty,
                  id.hasPrefix("UC")
            else { continue }
            return id
        }
        return nil
    }

    private static func extractMusicSongCountText(from subtitle: [String: Any]?) -> String? {
        guard let runs = subtitle?["runs"] as? [[String: Any]] else { return nil }
        for run in runs {
            let text = ((run["text"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let lower = text.lowercased()
            if lower.contains("song") || lower.contains("track") || lower.contains("video")
                || text.contains("首") || text.contains("曲")
            {
                return text
            }
        }
        return nil
    }

    private static func extractMusicAlbumArtist(from subtitle: [String: Any]?) -> String {
        guard let runs = subtitle?["runs"] as? [[String: Any]] else {
            return extractText(subtitle) ?? ""
        }
        var linked: [String] = []
        var artists: [String] = []
        for run in runs {
            let text = ((run["text"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty || text == "•" || isMusicReleaseTypeToken(text) || isMusicReleaseYearToken(text) {
                continue
            }
            let cleaned = text.trimmingCharacters(in: CharacterSet(charactersIn: " •"))
            guard !cleaned.isEmpty, !isMusicArtistJoiner(cleaned) else { continue }
            artists.append(cleaned)
            if let nav = run["navigationEndpoint"] as? [String: Any],
               let browse = nav["browseEndpoint"] as? [String: Any],
               let id = (browse["browseId"] as? String)?.nilIfEmpty,
               id.hasPrefix("UC")
            {
                linked.append(cleaned)
            }
        }
        if !linked.isEmpty { return linked.joined(separator: ", ") }
        if artists.isEmpty { return extractText(subtitle) ?? "" }
        return artists.joined(separator: ", ")
    }

    private static func isMusicArtistJoiner(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower == "e" || lower == "and" || lower == "y" || lower == "&"
            || lower == "feat" || lower == "ft" || lower == "feat." || lower == "ft."
            || text == "和" || text == "与"
    }

    private static func extractMusicReleaseType(from subtitle: [String: Any]?) -> String {
        guard let runs = subtitle?["runs"] as? [[String: Any]],
              let first = runs.first?["text"] as? String
        else { return "" }
        let trimmed = first.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "•" { return "" }
        return trimmed
    }

    private static func isMusicReleaseTypeToken(_ text: String) -> Bool {
        let lower = text.lowercased()
        let tokens: Set<String> = [
            "album", "ep", "single",
            "álbum",
            "专辑", "專輯", "单曲", "單曲", "迷你专辑", "迷你專輯",
            "アルバム", "シングル",
            "앨범", "싱글",
            "ألبوم", "أغنية منفردة",
            "एल्बम", "एल्‍बम", "ईपी",
        ]
        return tokens.contains(lower) || tokens.contains(text)
    }

    private static func isMusicReleaseYearToken(_ text: String) -> Bool {
        let digits = text.filter(\.isNumber)
        return digits.count == 4 && text.count <= 6
    }

    private static func extractMusicPlaylistId(from renderer: [String: Any]) -> String? {
        let overlays = [renderer["thumbnailOverlay"], renderer["overlay"]].compactMap { $0 as? [String: Any] }
        for overlay in overlays {
            if let thumb = overlay["musicItemThumbnailOverlayRenderer"] as? [String: Any],
               let content = thumb["content"] as? [String: Any],
               let play = content["musicPlayButtonRenderer"] as? [String: Any],
               let endpoint = play["playNavigationEndpoint"] as? [String: Any],
               let watch = endpoint["watchPlaylistEndpoint"] as? [String: Any],
               let playlistId = (watch["playlistId"] as? String)?.nilIfEmpty
            {
                return playlistId
            }
        }
        guard let menu = renderer["menu"] as? [String: Any],
              let menuRenderer = menu["menuRenderer"] as? [String: Any],
              let items = menuRenderer["items"] as? [[String: Any]]
        else { return nil }
        for item in items {
            if let nav = item["menuNavigationItemRenderer"] as? [String: Any],
               let endpoint = nav["navigationEndpoint"] as? [String: Any],
               let watch = endpoint["watchPlaylistEndpoint"] as? [String: Any],
               let playlistId = (watch["playlistId"] as? String)?.nilIfEmpty
            {
                return playlistId
            }
        }
        return nil
    }

    /// Channel home/shelves: videos inline + album/playlist lockups to expand.
    static func parseChannelShelf(from root: Any) -> (videos: [VideoItem], playlistIds: [String]) {
        var items: [String: VideoItem] = [:]
        var playlistIds: [String] = []
        var seenPlaylist = Set<String>()
        walk(root, limit: 20_000) { dict in
            if isAd(dict) { return }
            if let item = extractAnyVideo(from: dict) {
                items[item.videoId] = mergeVideo(items[item.videoId], item)
            }
            for pid in extractRelatedPlaylistIds(from: dict) where seenPlaylist.insert(pid).inserted {
                playlistIds.append(pid)
            }
        }
        return (Array(items.values), playlistIds)
    }

    /// Prefer richer fields when the same videoId is seen in multiple renderers.
    private static func mergeVideo(_ existing: VideoItem?, _ incoming: VideoItem) -> VideoItem {
        guard let existing else { return incoming }
        return VideoItem(
            videoId: existing.videoId,
            title: existing.title.count >= incoming.title.count ? existing.title : incoming.title,
            channelName: existing.channelName.isEmpty ? incoming.channelName : existing.channelName,
            thumbnailURL: existing.thumbnailURL ?? incoming.thumbnailURL,
            channelAvatarURL: existing.channelAvatarURL ?? incoming.channelAvatarURL,
            durationText: existing.durationText ?? incoming.durationText,
            viewCountText: existing.viewCountText ?? incoming.viewCountText,
            publishedTimeText: existing.publishedTimeText ?? incoming.publishedTimeText,
            isLive: existing.isLive || incoming.isLive
        )
    }

    private static func extractAnyVideo(from node: [String: Any]) -> VideoItem? {
        if let song = extractMusicSong(from: node) {
            return song
        }
        if let lockup = node["lockupViewModel"] as? [String: Any],
           let item = extractLockupVideo(from: lockup)
        {
            return item
        }
        return extractVideo(from: node)
    }

    struct MusicChartPlaylist {
        var title: String
        var browseId: String
    }

    struct MusicChartShelf {
        var songs: [VideoItem]
        var playlistId: String?
        var playlists: [MusicChartPlaylist] = []
    }

    /// First song shelf on `FEmusic_charts`, plus ranked chart playlists when the page only links out.
    static func parseMusicChartShelf(from root: Any) -> MusicChartShelf {
        var shelves: [MusicChartShelf] = []
        var songShelves: [MusicChartShelf] = []
        walk(root, limit: 20_000) { dict in
            let shelf = (dict["musicCarouselShelfRenderer"] as? [String: Any])
                ?? (dict["musicShelfRenderer"] as? [String: Any])
            guard let shelf else { return }
            let songs = songsInMusicShelf(shelf)
            guard !songs.isEmpty else { return }
            let parsed = MusicChartShelf(songs: songs, playlistId: playlistIdInMusicShelf(shelf))
            shelves.append(parsed)
            if isTopSongsShelf(shelfTitle(shelf)) {
                songShelves.append(parsed)
            }
        }
        var chosen = songShelves.first ?? shelves.first ?? MusicChartShelf(songs: [], playlistId: nil)
        chosen.playlists = chartPlaylists(from: root)
        return chosen
    }

    /// Country menu on `FEmusic_charts`, in the order YouTube returns it.
    static func parseChartCountries(from root: Any) -> [MusicChartCountry] {
        var tokenById: [String: String] = [:]
        var menuItems: [(key: String, name: String)] = []
        func scan(_ node: Any, depth: Int) {
            guard depth < 48 else { return }
            if let dict = node as? [String: Any] {
                if let choice = dict["musicFormBooleanChoice"] as? [String: Any],
                   let id = choice["id"] as? String,
                   let token = (choice["opaqueToken"] as? String)?.nilIfEmpty
                {
                    tokenById[id] = token.uppercased()
                }
                if let item = dict["musicMultiSelectMenuItemRenderer"] as? [String: Any],
                   let key = (item["formItemEntityKey"] as? String)?.nilIfEmpty
                {
                    let name = extractText(item["title"])?.nilIfEmpty ?? ""
                    menuItems.append((key, name))
                }
                for key in chartCountryBranchKeys {
                    if let child = dict[key] {
                        scan(child, depth: depth + 1)
                    }
                }
            } else if let array = node as? [Any] {
                for value in array {
                    scan(value, depth: depth + 1)
                }
            }
        }
        scan(root, depth: 0)
        var countries: [MusicChartCountry] = []
        var seen = Set<String>()
        for item in menuItems {
            guard let code = tokenById[item.key], seen.insert(code).inserted else { continue }
            let name = item.name.isEmpty ? code : item.name
            countries.append(MusicChartCountry(code: code, name: name))
        }
        return countries
    }

    private static let chartCountryBranchKeys = [
        "contents", "tabs", "content", "sectionListRenderer", "subheaders", "startItems",
        "musicShelfRenderer", "musicSideAlignedItemRenderer", "musicSortFilterButtonRenderer",
        "menu", "musicMultiSelectMenuRenderer", "options", "frameworkUpdates",
        "entityBatchUpdate", "mutations", "payload", "singleColumnBrowseResultsRenderer",
        "tabRenderer",
    ]

    /// Explore shelf whose title is the localized “trending” row, not a generic carousel.
    static func parseTrendingMusicShelf(from root: Any) -> [VideoItem] {
        var match: [VideoItem] = []
        walk(root, limit: 20_000) { dict in
            guard match.isEmpty else { return }
            let shelf = (dict["musicCarouselShelfRenderer"] as? [String: Any])
                ?? (dict["musicShelfRenderer"] as? [String: Any])
            guard let shelf else { return }
            guard isTrendingShelf(shelfTitle(shelf)) else { return }
            let songs = songsInMusicShelf(shelf)
            if !songs.isEmpty {
                match = songs
            }
        }
        return match
    }

    private static func isTrendingShelf(_ title: String) -> Bool {
        let value = title.lowercased()
        if value.contains("new release") || value.contains("新发行") || value.contains("新發行") {
            return false
        }
        let keys = [
            "trending", "热门", "熱門", "趋势", "趨勢", "急上昇", "인기",
            "tendencias", "tendances", "em alta", "爆红", "爆紅",
        ]
        return keys.contains { value.contains($0) }
    }

    /// Chart cards such as "Top 100 Music Videos", best match first.
    private static func chartPlaylists(from root: Any) -> [MusicChartPlaylist] {
        var items: [MusicChartPlaylist] = []
        var seen = Set<String>()
        walk(root, limit: 20_000) { dict in
            guard let renderer = dict["musicTwoRowItemRenderer"] as? [String: Any],
                  let browseId = firstChartBrowseId(in: renderer),
                  seen.insert(browseId).inserted
            else { return }
            let title = extractText(renderer["title"]) ?? ""
            guard chartPlaylistRank(title) >= 0 else { return }
            items.append(MusicChartPlaylist(title: title, browseId: browseId))
        }
        return items.sorted { chartPlaylistRank($0.title) > chartPlaylistRank($1.title) }
    }

    /// Higher is a better stand-in for the regional chart. Artists are skipped.
    private static func chartPlaylistRank(_ title: String) -> Int {
        let value = title.lowercased()
        if value.contains("artist") || value.contains("艺人") || value.contains("藝人") || value.contains("歌手") {
            return -1
        }
        var score = 1
        let isVideo = value.contains("video") || value.contains("视频") || value.contains("影片") || value.contains("동영상")
        let isSong = value.contains("song") || value.contains("歌曲") || value.contains("ソング") || value.contains("곡")
        if isSong && !isVideo { score += 80 }
        if value.contains("top 100") || value.contains("top100") || value.contains("百大") || value.contains("100") {
            score += 40
        }
        if value.contains("weekly") || value.contains("每周") || value.contains("每週") { score += 25 }
        if value.contains("daily") || value.contains("每日") { score += 15 }
        if value.contains("trending") { score += 5 }
        if isVideo { score += 10 }
        return score
    }

    private static func firstChartBrowseId(in node: Any) -> String? {
        var found: String?
        walk(node, limit: 80) { dict in
            guard found == nil,
                  let browse = dict["browseEndpoint"] as? [String: Any],
                  let id = (browse["browseId"] as? String)?.nilIfEmpty
            else { return }
            if id.hasPrefix("VL") || id.hasPrefix("PL") {
                found = id
            }
        }
        return found
    }

    static func parseMusicSongsInOrder(from root: Any) -> [VideoItem] {
        var songs: [VideoItem] = []
        var seen = Set<String>()
        walk(root, limit: 40_000) { dict in
            guard let song = extractShelfSong(from: dict), seen.insert(song.videoId).inserted else { return }
            songs.append(song)
        }
        return songs
    }

    private static func songsInMusicShelf(_ shelf: [String: Any]) -> [VideoItem] {
        let contents = shelf["contents"] as? [[String: Any]] ?? []
        var songs: [VideoItem] = []
        var seen = Set<String>()
        for item in contents {
            guard let song = extractShelfSong(from: item), seen.insert(song.videoId).inserted else { continue }
            songs.append(song)
        }
        return songs
    }

    private static func isTopSongsShelf(_ title: String) -> Bool {
        let value = title.lowercased()
        let isVideo = value.contains("video") || value.contains("视频") || value.contains("影片") || value.contains("동영상")
        guard !isVideo else { return false }
        return value.contains("song")
            || value.contains("歌曲")
            || value.contains("ソング")
            || value.contains("곡")
    }

    private static func shelfTitle(_ shelf: [String: Any]) -> String {
        if let header = shelf["header"] as? [String: Any] {
            for key in [
                "musicCarouselShelfBasicHeaderRenderer",
                "musicShelfHeaderRenderer",
                "musicHeaderRenderer",
            ] {
                if let renderer = header[key] as? [String: Any],
                   let title = extractText(renderer["title"]) {
                    return title
                }
            }
            if let title = extractText(header["title"]) { return title }
        }
        return extractText(shelf["title"]) ?? ""
    }

    private static func playlistIdInMusicShelf(_ shelf: [String: Any]) -> String? {
        var found: String?
        walk(shelf, limit: 800) { dict in
            guard found == nil,
                  let browse = dict["browseEndpoint"] as? [String: Any],
                  let id = (browse["browseId"] as? String)?.nilIfEmpty
            else { return }
            if id.hasPrefix("VL") || id.hasPrefix("PL") {
                found = id
            }
        }
        return found
    }

    private static func extractShelfSong(from item: [String: Any]) -> VideoItem? {
        if let song = extractMusicSong(from: item) { return song }
        guard let renderer = item["musicTwoRowItemRenderer"] as? [String: Any] else { return nil }
        guard let videoId = firstWatchVideoId(in: renderer),
              let title = extractText(renderer["title"])?.nilIfEmpty
        else { return nil }
        return VideoItem(
            videoId: videoId,
            title: title,
            channelName: extractText(renderer["subtitle"]) ?? "",
            thumbnailURL: pickMusicThumbnail(from: renderer)
        )
    }

    private static func firstWatchVideoId(in node: Any) -> String? {
        var found: String?
        walk(node, limit: 200) { dict in
            guard found == nil,
                  let watch = dict["watchEndpoint"] as? [String: Any],
                  let id = (watch["videoId"] as? String)?.nilIfEmpty
            else { return }
            found = id
        }
        return found
    }

    private static func extractMusicSong(from node: [String: Any]) -> VideoItem? {
        guard let renderer = node["musicResponsiveListItemRenderer"] as? [String: Any] else { return nil }
        let videoId = ((renderer["playlistItemData"] as? [String: Any])?["videoId"] as? String)?.nilIfEmpty
            ?? musicOverlayVideoId(from: renderer)
        guard let videoId else { return nil }

        let columns = musicFlexColumnTexts(from: renderer)
        guard let title = columns.first?.nilIfEmpty else { return nil }

        var artist = ""
        var duration: String?
        var plays: String?
        for column in columns.dropFirst() {
            let lower = column.lowercased()
            if lower.contains("play") || lower.contains("view") || lower.contains("次") {
                plays = column
                continue
            }
            let parts = column
                .components(separatedBy: "•")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            for part in parts {
                let pLower = part.lowercased()
                if pLower == "song" || pLower == "video" || pLower == "single" || pLower == "album" || pLower == "ep" {
                    continue
                }
                if part.contains(":"), part.count <= 8, duration == nil {
                    duration = part
                    continue
                }
                if artist.isEmpty {
                    artist = part
                }
            }
        }

        return VideoItem(
            videoId: videoId,
            title: title,
            channelName: artist,
            thumbnailURL: pickMusicThumbnail(from: renderer),
            durationText: duration,
            viewCountText: plays,
            publishedTimeText: nil
        )
    }

    private static func musicOverlayVideoId(from renderer: [String: Any]) -> String? {
        guard let overlay = renderer["overlay"] as? [String: Any],
              let thumbOverlay = overlay["musicItemThumbnailOverlayRenderer"] as? [String: Any],
              let content = thumbOverlay["content"] as? [String: Any],
              let play = content["musicPlayButtonRenderer"] as? [String: Any],
              let endpoint = play["playNavigationEndpoint"] as? [String: Any],
              let watch = endpoint["watchEndpoint"] as? [String: Any],
              let videoId = (watch["videoId"] as? String)?.nilIfEmpty
        else { return nil }
        return videoId
    }

    private static func musicFlexColumnTexts(from renderer: [String: Any]) -> [String] {
        var texts: [String] = []
        if let flex = renderer["flexColumns"] as? [[String: Any]] {
            for column in flex {
                let textNode = (column["musicResponsiveListItemFlexColumnRenderer"] as? [String: Any])?["text"]
                if let text = extractText(textNode) {
                    texts.append(text)
                }
            }
        }
        if let fixed = renderer["fixedColumns"] as? [[String: Any]] {
            for column in fixed {
                let textNode = (column["musicResponsiveListItemFixedColumnRenderer"] as? [String: Any])?["text"]
                if let text = extractText(textNode) {
                    texts.append(text)
                }
            }
        }
        return texts
    }

    private static func pickMusicThumbnail(from renderer: [String: Any]) -> URL? {
        if let thumbWrap = renderer["thumbnail"] as? [String: Any],
           let musicThumb = thumbWrap["musicThumbnailRenderer"] as? [String: Any],
           let url = pickThumbnail(musicThumb["thumbnail"] as? [String: Any])
        {
            return url
        }
        if let thumbWrap = renderer["thumbnailRenderer"] as? [String: Any],
           let musicThumb = thumbWrap["musicThumbnailRenderer"] as? [String: Any],
           let url = pickThumbnail(musicThumb["thumbnail"] as? [String: Any])
        {
            return url
        }
        return pickThumbnail(renderer["thumbnail"] as? [String: Any])
    }

    static func parseSearchHits(from root: Any, tab: SearchResultTab) -> [SearchHit] {
        var hits: [SearchHit] = []
        var seen = Set<String>()
        walk(root) { dict in
            if isAd(dict) { return }
            switch tab {
            case .all:
                if let v = extractAnyVideo(from: dict) {
                    let id = "v:\(v.videoId)"
                    if seen.insert(id).inserted { hits.append(.video(v)) }
                } else if let c = extractChannel(from: dict) {
                    let id = "c:\(c.channelId)"
                    if seen.insert(id).inserted { hits.append(.channel(c)) }
                } else if let p = extractPlaylist(from: dict) ?? extractLockupPlaylist(from: dict) {
                    let id = "p:\(p.playlistId)"
                    if seen.insert(id).inserted { hits.append(.playlist(p)) }
                }
            case .videos:
                if let v = extractAnyVideo(from: dict) {
                    let id = "v:\(v.videoId)"
                    if seen.insert(id).inserted { hits.append(.video(v)) }
                }
            case .channels:
                if let c = extractChannel(from: dict) {
                    let id = "c:\(c.channelId)"
                    if seen.insert(id).inserted { hits.append(.channel(c)) }
                }
            case .playlists:
                if let p = extractPlaylist(from: dict) ?? extractLockupPlaylist(from: dict) {
                    let id = "p:\(p.playlistId)"
                    if seen.insert(id).inserted { hits.append(.playlist(p)) }
                }
            }
        }
        return hits
    }

    static func parseChannels(from root: Any) -> [ChannelItem] {
        var items: [String: ChannelItem] = [:]
        walk(root) { dict in
            if let item = extractChannel(from: dict) {
                items[item.channelId] = item
            }
        }
        return Array(items.values)
    }

    static func parsePlaylists(from root: Any) -> [PlaylistPreview] {
        var items: [String: PlaylistPreview] = [:]
        walk(root) { dict in
            if let item = extractPlaylist(from: dict) ?? extractLockupPlaylist(from: dict) {
                items[item.playlistId] = item
            }
        }
        return Array(items.values)
    }

    private static func walk(_ root: Any, limit: Int = 8_000, visit: ([String: Any]) -> Void) {
        var queue: [Any] = [root]
        var head = 0
        var visited = 0
        while head < queue.count && visited < limit {
            let node = queue[head]
            head += 1
            visited += 1
            // Periodically compact to keep memory bounded on huge trees.
            if head > 1_024 && head * 2 > queue.count {
                queue.removeFirst(head)
                head = 0
            }
            if let dict = node as? [String: Any] {
                visit(dict)
                // Prefer content branches so video lockups are reached before chrome noise.
                for key in prioritizedKeys(dict.keys) {
                    let value = dict[key]
                    if value is [String: Any] || value is [Any] {
                        queue.append(value!)
                    }
                }
            } else if let array = node as? [Any] {
                for value in array where value is [String: Any] || value is [Any] {
                    queue.append(value)
                }
            }
        }
    }

    private static let contentPriorityKeys: Set<String> = [
        "contents", "tabs", "content", "richGridRenderer", "sectionListRenderer",
        "itemSectionRenderer", "playlistVideoListRenderer", "continuationItems",
        "lockupViewModel", "videoRenderer", "gridVideoRenderer", "compactVideoRenderer",
        "playlistVideoRenderer", "playlistPanelVideoRenderer", "richItemRenderer",
        "musicQueueRenderer", "playlistPanelRenderer",
    ]

    private static func prioritizedKeys(_ keys: Dictionary<String, Any>.Keys) -> [String] {
        keys.sorted { a, b in
            let pa = contentPriorityKeys.contains(a)
            let pb = contentPriorityKeys.contains(b)
            if pa != pb { return pa && !pb }
            return a < b
        }
    }

    private static func extractRelatedPlaylistIds(from node: [String: Any]) -> [String] {
        var ids: [String] = []
        if let lockup = node["lockupViewModel"] as? [String: Any] {
            let type = lockup["contentType"] as? String ?? ""
            if type == "LOCKUP_CONTENT_TYPE_ALBUM" || type == "LOCKUP_CONTENT_TYPE_PLAYLIST",
               let contentId = (lockup["contentId"] as? String)?.nilIfEmpty
            {
                ids.append(contentId)
            }
            if let watch = nestedWatchEndpoint(in: lockup),
               let playlistId = (watch["playlistId"] as? String)?.nilIfEmpty
            {
                ids.append(playlistId)
            }
        }
        return ids
    }

    private static func nestedWatchEndpoint(in root: [String: Any]) -> [String: Any]? {
        var queue: [Any] = [root]
        var visited = 0
        while !queue.isEmpty && visited < 200 {
            let node = queue.removeFirst()
            visited += 1
            if let dict = node as? [String: Any] {
                if let watch = dict["watchEndpoint"] as? [String: Any] {
                    return watch
                }
                for value in dict.values where value is [String: Any] || value is [Any] {
                    queue.append(value)
                }
            } else if let array = node as? [Any] {
                for value in array where value is [String: Any] || value is [Any] {
                    queue.append(value)
                }
            }
        }
        return nil
    }

    private static func extractChannel(from node: [String: Any]) -> ChannelItem? {
        let renderer = (node["channelRenderer"] as? [String: Any])
            ?? (node["gridChannelRenderer"] as? [String: Any])
        guard let renderer else { return nil }
        let channelId = (renderer["channelId"] as? String)?.nilIfEmpty
            ?? (renderer["browseId"] as? String)?.nilIfEmpty
        guard let channelId else { return nil }
        let title = extractText(renderer["title"]) ?? channelId
        let handle = extractText(renderer["channelHandle"])
            ?? extractText(renderer["subscriberCountText"])
            ?? extractText(renderer["videoCountText"])
            ?? ""
        let subtitle: String = {
            if handle.hasPrefix("@") { return handle }
            if handle.contains("subscriber") || handle.contains("video") { return handle }
            if !handle.isEmpty { return "@\(handle)" }
            return ""
        }()
        let thumb = pickThumbnail(renderer["thumbnail"] as? [String: Any])
        return ChannelItem(
            channelId: channelId,
            title: title,
            subtitle: subtitle,
            thumbnailURL: thumb
        )
    }

    private static func extractPlaylist(from node: [String: Any]) -> PlaylistPreview? {
        let renderer = (node["playlistRenderer"] as? [String: Any])
            ?? (node["gridPlaylistRenderer"] as? [String: Any])
        guard let renderer,
              let playlistId = renderer["playlistId"] as? String,
              !playlistId.isEmpty
        else { return nil }
        let title = extractText(renderer["title"]) ?? playlistId
        let subtitle = extractText(renderer["shortBylineText"])
            ?? extractText(renderer["videoCountText"])
            ?? ""
        let thumb = pickThumbnail(renderer["thumbnails"] as? [String: Any])
            ?? pickThumbnail((renderer["thumbnail"] as? [String: Any]))
        return PlaylistPreview(
            playlistId: playlistId,
            title: title,
            subtitle: subtitle,
            thumbnailURL: thumb,
            videoCountText: playlistCountText(from: renderer)
        )
    }

    private static func playlistCountText(from renderer: [String: Any]) -> String? {
        if let text = extractText(renderer["videoCountText"])?.nilIfEmpty {
            return text
        }
        guard let overlays = renderer["thumbnailOverlays"] as? [[String: Any]] else { return nil }
        for overlay in overlays {
            if let side = overlay["thumbnailOverlaySidePanelRenderer"] as? [String: Any],
               let text = extractText(side["text"])?.nilIfEmpty
            {
                return text
            }
        }
        return nil
    }

    private static func isAd(_ node: [String: Any]) -> Bool {
        let keys = [
            "adVideoRenderer", "promotedSparklesWebRenderer", "displayAdRenderer",
            "promotedVideoRenderer", "compactPromotedVideoRenderer",
        ]
        return keys.contains { node[$0] != nil }
    }

    private static func extractVideo(from node: [String: Any]) -> VideoItem? {
        if let panel = extractPlaylistPanelVideo(from: node) {
            return panel
        }
        let renderer = (node["videoRenderer"] as? [String: Any])
            ?? (node["gridVideoRenderer"] as? [String: Any])
            ?? (node["compactVideoRenderer"] as? [String: Any])
            ?? (node["videoCardRenderer"] as? [String: Any])
            ?? (node["playlistVideoRenderer"] as? [String: Any])
        guard let renderer,
              let videoId = renderer["videoId"] as? String,
              !videoId.isEmpty
        else { return nil }
        let title = extractText(renderer["title"]) ?? videoId
        let channel = extractText(renderer["ownerText"])
            ?? extractText(renderer["shortBylineText"])
            ?? extractText(renderer["longBylineText"])
            ?? extractText(renderer["bylineText"])
            ?? ""
        let views = extractText(renderer["shortViewCountText"])
            ?? extractText(renderer["viewCountText"])
            ?? extractText(renderer["metadataText"])
        let published = extractText(renderer["publishedTimeText"])
        let thumb = pickThumbnail(renderer["thumbnail"] as? [String: Any])
        let avatar = pickChannelAvatar(from: renderer)
        let duration = extractText(renderer["lengthText"])
            ?? lengthFromOverlays(renderer["thumbnailOverlays"] as? [[String: Any]])
        let live = isLiveRenderer(renderer)
        return VideoItem(
            videoId: videoId,
            title: title,
            channelName: channel,
            thumbnailURL: thumb,
            channelAvatarURL: avatar,
            durationText: live ? nil : duration,
            viewCountText: views,
            publishedTimeText: published,
            isLive: live
        )
    }

    /// catalog Music radio / queue row (`playlistPanelVideoRenderer`).
    private static func extractPlaylistPanelVideo(from node: [String: Any]) -> VideoItem? {
        guard let renderer = node["playlistPanelVideoRenderer"] as? [String: Any] else { return nil }
        let videoId = (renderer["videoId"] as? String)?.nilIfEmpty
            ?? ((renderer["navigationEndpoint"] as? [String: Any])?
                .nestedDict("watchEndpoint")?
                .nestedString("videoId"))?.nilIfEmpty
        guard let videoId else { return nil }
        guard let title = extractText(renderer["title"])?.nilIfEmpty else { return nil }
        let channel = extractText(renderer["ownerText"])
            ?? extractText(renderer["shortBylineText"])
            ?? extractFirstRunText(renderer["longBylineText"])
            ?? ""
        let views = extractText(renderer["shortViewCountText"])
            ?? extractText(renderer["viewCountText"])
            ?? viewCountFromByline(renderer["longBylineText"])
        let duration = extractText(renderer["lengthText"])
        let thumb = pickThumbnail(renderer["thumbnail"] as? [String: Any])
        return VideoItem(
            videoId: videoId,
            title: title,
            channelName: channel,
            thumbnailURL: thumb,
            durationText: duration,
            viewCountText: views
        )
    }

    private static func extractFirstRunText(_ any: Any?) -> String? {
        guard let dict = any as? [String: Any],
              let runs = dict["runs"] as? [[String: Any]],
              let text = (runs.first?["text"] as? String)?.nilIfEmpty
        else { return nil }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func viewCountFromByline(_ any: Any?) -> String? {
        guard let dict = any as? [String: Any],
              let runs = dict["runs"] as? [[String: Any]]
        else { return nil }
        for run in runs {
            let text = ((run["text"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if isViewCountText(text) { return text }
        }
        return nil
    }

    private static let videoLockupTypes: Set<String> = [
        "LOCKUP_CONTENT_TYPE_VIDEO",
        "LOCKUP_CONTENT_TYPE_VIDEO_SHORT",
    ]

    private static func extractLockupVideo(from lockup: [String: Any]) -> VideoItem? {
        let contentType = lockup["contentType"] as? String ?? ""
        guard videoLockupTypes.contains(contentType),
              let videoId = (lockup["contentId"] as? String)?.nilIfEmpty
        else { return nil }
        let metadata = lockupMetadataViewModel(from: lockup)
        guard let titleDict = metadata?["title"] as? [String: Any],
              let title = (titleDict["content"] as? String)?.nilIfEmpty
        else { return nil }

        let metaParts = collectLockupMetadataTexts(metadata)
        let channel = metaParts.first(where: isChannelNameCandidate) ?? ""
        let views = metaParts.first(where: isViewCountText)
        let published = metaParts.first(where: isPublishedText)
        let overlayText = extractLockupDuration(from: lockup)
        let live = isLiveText(overlayText) || metaParts.contains(where: isWatchingText)

        return VideoItem(
            videoId: videoId,
            title: title,
            channelName: channel,
            thumbnailURL: pickLockupThumbnail(from: lockup),
            channelAvatarURL: pickLockupAvatar(from: metadata),
            durationText: live ? nil : overlayText,
            viewCountText: views,
            publishedTimeText: published,
            isLive: live
        )
    }

    private static func isLiveRenderer(_ renderer: [String: Any]) -> Bool {
        if isWatchingText(extractText(renderer["viewCountText"]))
            || isWatchingText(extractText(renderer["shortViewCountText"]))
        {
            return true
        }
        if let badges = renderer["badges"] as? [[String: Any]] {
            for badge in badges {
                guard let metadata = badge["metadataBadgeRenderer"] as? [String: Any] else { continue }
                let style = metadata["style"] as? String
                let label = metadata["label"] as? String
                if style?.localizedCaseInsensitiveContains("LIVE") == true || isLiveText(label) {
                    return true
                }
            }
        }
        if let overlays = renderer["thumbnailOverlays"] as? [[String: Any]] {
            for overlay in overlays {
                guard let status = overlay["thumbnailOverlayTimeStatusRenderer"] as? [String: Any] else {
                    continue
                }
                let style = status["style"] as? String
                if style?.localizedCaseInsensitiveContains("LIVE") == true
                    || isLiveText(extractText(status["text"]))
                {
                    return true
                }
            }
        }
        return false
    }

    private static func isLiveText(_ text: String?) -> Bool {
        guard let text else { return false }
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return normalized == "LIVE" || normalized == "LIVE NOW" || normalized == "正在直播"
    }

    private static func isWatchingText(_ text: String?) -> Bool {
        guard let text else { return false }
        let lower = text.lowercased()
        return lower.contains("watching") || lower.contains("正在观看") || lower.contains("人正在看")
    }

    private static func extractLockupPlaylist(from node: [String: Any]) -> PlaylistPreview? {
        guard let lockup = node["lockupViewModel"] as? [String: Any],
              (lockup["contentType"] as? String) == "LOCKUP_CONTENT_TYPE_PLAYLIST",
              let playlistId = (lockup["contentId"] as? String)?.nilIfEmpty
        else { return nil }
        let metadata = lockupMetadataViewModel(from: lockup)
        guard let titleDict = metadata?["title"] as? [String: Any],
              let title = (titleDict["content"] as? String)?.nilIfEmpty
        else { return nil }
        let metaParts = collectLockupMetadataTexts(metadata)
        let owner = metaParts.first(where: isChannelNameCandidate)
        let videoCount = extractLockupPlaylistBadge(from: lockup)
            ?? metaParts.first { $0.localizedCaseInsensitiveContains("video") }
        let subtitle = [owner, videoCount].compactMap { $0 }.joined(separator: " · ")
        return PlaylistPreview(
            playlistId: playlistId,
            title: title,
            subtitle: subtitle,
            thumbnailURL: pickLockupThumbnail(from: lockup),
            videoCountText: videoCount
        )
    }

    private static func extractLockupPlaylistBadge(from lockup: [String: Any]) -> String? {
        guard let contentImage = lockup["contentImage"] as? [String: Any],
              let collection = contentImage["collectionThumbnailViewModel"] as? [String: Any],
              let primary = collection["primaryThumbnail"] as? [String: Any],
              let thumb = primary["thumbnailViewModel"] as? [String: Any],
              let overlays = thumb["overlays"] as? [[String: Any]]
        else { return nil }
        for overlay in overlays {
            guard let badges = (overlay["thumbnailOverlayBadgeViewModel"] as? [String: Any])?["thumbnailBadges"] as? [[String: Any]]
            else { continue }
            for badge in badges {
                if let text = (badge["thumbnailBadgeViewModel"] as? [String: Any])?["text"] as? String {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
        }
        return nil
    }

    private static func lockupMetadataViewModel(from lockup: [String: Any]) -> [String: Any]? {
        guard let wrapper = lockup["metadata"] as? [String: Any] else { return nil }
        return wrapper["lockupMetadataViewModel"] as? [String: Any]
    }

    private static func collectLockupMetadataTexts(_ metadata: [String: Any]?) -> [String] {
        guard let metaInner = metadata?["metadata"] as? [String: Any],
              let container = metaInner["contentMetadataViewModel"] as? [String: Any],
              let rows = container["metadataRows"] as? [[String: Any]]
        else { return [] }
        var texts: [String] = []
        for row in rows {
            guard let parts = row["metadataParts"] as? [[String: Any]] else { continue }
            for part in parts {
                if let content = (part["text"] as? [String: Any])?["content"] as? String {
                    let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { texts.append(trimmed) }
                }
            }
        }
        return texts
    }

    private static func isChannelNameCandidate(_ text: String) -> Bool {
        let lower = text.lowercased()
        return !isViewCountText(text)
            && !isPublishedText(text)
            && !lower.contains("subscriber")
            && !lower.contains("video")
    }

    private static func isViewCountText(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("view") || lower.contains("watching") || lower.contains("次观看")
    }

    private static func isPublishedText(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("ago")
            || lower.contains("streamed")
            || lower.contains("premiered")
            || lower.contains("hour")
            || lower.contains("day")
            || lower.contains("week")
            || lower.contains("month")
            || lower.contains("year")
            || lower.contains("前")
    }

    private static func pickLockupThumbnail(from lockup: [String: Any]) -> URL? {
        guard let contentImage = lockup["contentImage"] as? [String: Any] else { return nil }
        if let thumbVM = contentImage["thumbnailViewModel"] as? [String: Any],
           let image = thumbVM["image"] as? [String: Any],
           let sources = image["sources"] as? [[String: Any]]
        {
            return pickSourceURL(sources)
        }
        if let collection = contentImage["collectionThumbnailViewModel"] as? [String: Any],
           let primary = collection["primaryThumbnail"] as? [String: Any],
           let thumbVM = primary["thumbnailViewModel"] as? [String: Any],
           let image = thumbVM["image"] as? [String: Any],
           let sources = image["sources"] as? [[String: Any]]
        {
            return pickSourceURL(sources)
        }
        return nil
    }

    private static func pickLockupAvatar(from metadata: [String: Any]?) -> URL? {
        pickDecoratedAvatarURL(from: metadata?["image"] as? [String: Any])
    }

    /// Supports both `decoratedAvatarViewModel` wrappers and nested `avatarViewModel.image.sources`.
    private static func pickDecoratedAvatarURL(from container: [String: Any]?) -> URL? {
        guard let container else { return nil }
        let decorated = (container["decoratedAvatarViewModel"] as? [String: Any]) ?? container
        let avatarRoot = (decorated["avatar"] as? [String: Any]) ?? decorated
        if let avatarVM = avatarRoot["avatarViewModel"] as? [String: Any],
           let avatarImage = avatarVM["image"] as? [String: Any],
           let sources = avatarImage["sources"] as? [[String: Any]],
           let url = pickSourceURL(sources)
        {
            return url
        }
        if let avatarVM = container["avatarViewModel"] as? [String: Any],
           let avatarImage = avatarVM["image"] as? [String: Any],
           let sources = avatarImage["sources"] as? [[String: Any]]
        {
            return pickSourceURL(sources)
        }
        return nil
    }

    private static func extractLockupDuration(from lockup: [String: Any]) -> String? {
        guard let contentImage = lockup["contentImage"] as? [String: Any],
              let thumbVM = contentImage["thumbnailViewModel"] as? [String: Any],
              let overlays = thumbVM["overlays"] as? [[String: Any]]
        else { return nil }
        for overlay in overlays {
            guard let bottom = overlay["thumbnailBottomOverlayViewModel"] as? [String: Any],
                  let badges = bottom["badges"] as? [[String: Any]]
            else { continue }
            for badge in badges {
                if let badgeVM = badge["thumbnailBadgeViewModel"] as? [String: Any],
                   let text = (badgeVM["text"] as? String)?.nilIfEmpty
                {
                    return text
                }
            }
        }
        return nil
    }

    private static func pickChannelAvatar(from renderer: [String: Any]) -> URL? {
        if let supported = renderer["channelThumbnailSupportedRenderers"] as? [String: Any] {
            if let link = supported["channelThumbnailWithLinkRenderer"] as? [String: Any],
               let url = pickThumbnail(link["thumbnail"] as? [String: Any])
            {
                return url
            }
            for value in supported.values {
                if let dict = value as? [String: Any],
                   let url = pickThumbnail(dict["thumbnail"] as? [String: Any])
                        ?? pickDecoratedAvatarURL(from: dict)
                {
                    return url
                }
            }
        }
        // Current WEB search: avatar.decoratedAvatarViewModel.avatar.avatarViewModel.image.sources
        if let avatar = renderer["avatar"] as? [String: Any],
           let url = pickDecoratedAvatarURL(from: avatar) ?? pickThumbnail(avatar)
        {
            return url
        }
        if let url = pickThumbnail(renderer["channelThumbnail"] as? [String: Any]) {
            return url
        }
        if let thumbs = renderer["channelThumbnail"] as? [[String: Any]] {
            return pickSourceURL(thumbs)
        }
        return nil
    }

    private static func lengthFromOverlays(_ overlays: [[String: Any]]?) -> String? {
        guard let overlays else { return nil }
        for overlay in overlays {
            if let renderer = overlay["thumbnailOverlayTimeStatusRenderer"] as? [String: Any] {
                return extractText(renderer["text"])
            }
        }
        return nil
    }

    private static func extractText(_ any: Any?) -> String? {
        if let s = any as? String {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard let dict = any as? [String: Any] else { return nil }
        if let simple = dict["simpleText"] as? String {
            let trimmed = simple.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let runs = dict["runs"] as? [[String: Any]] {
            let text = runs.compactMap { $0["text"] as? String }.joined()
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
        if let accessibility = dict["accessibility"] as? [String: Any],
           let data = accessibility["accessibilityData"] as? [String: Any],
           let label = data["label"] as? String
        {
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let content = dict["content"] as? String {
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    private static func pickThumbnail(_ thumb: [String: Any]?) -> URL? {
        guard let thumbs = thumb?["thumbnails"] as? [[String: Any]] else { return nil }
        return pickSourceURL(thumbs)
    }

    private static func pickSourceURL(_ sources: [[String: Any]]) -> URL? {
        let raw = sources.reversed().compactMap { $0["url"] as? String }.first
        guard var urlString = raw, !urlString.isEmpty else { return nil }
        if urlString.hasPrefix("//") {
            urlString = "https:" + urlString
        } else if urlString.hasPrefix("http://") {
            urlString = "https://" + String(urlString.dropFirst("http://".count))
        }
        return URL(string: urlString)
    }
}

private extension Dictionary where Key == String, Value == Any {
    func nestedDict(_ key: String) -> [String: Any]? {
        self[key] as? [String: Any]
    }

    func nestedArray(_ key: String) -> [Any]? {
        self[key] as? [Any]
    }

    func nestedString(_ key: String) -> String? {
        self[key] as? String
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0, !isEmpty else { return isEmpty ? [] : [self] }
        var result: [[Element]] = []
        result.reserveCapacity((count + size - 1) / size)
        var index = startIndex
        while index < endIndex {
            let next = self.index(index, offsetBy: size, limitedBy: endIndex) ?? endIndex
            result.append(Array(self[index..<next]))
            index = next
        }
        return result
    }
}

struct ChannelItem: Identifiable, Hashable, Sendable {
    var id: String { channelId }
    let channelId: String
    let title: String
    let subtitle: String
    let thumbnailURL: URL?
}

struct PlaylistPreview: Identifiable, Hashable, Sendable {
    var id: String { playlistId }
    let playlistId: String
    let title: String
    let subtitle: String
    let thumbnailURL: URL?
    /// Cover badge, such as "98 videos" or "98".
    var videoCountText: String? = nil
}
