import SwiftUI

/// Temporary probe for home pull-to-refresh (filter Console: `YTLite.HomeFeed`).
enum HomeFeedProbe {
    static let tag = "YTLite.HomeFeed"

    static func log(_ stage: String, _ detail: String = "") {
        let detailPart = detail.isEmpty ? "" : " | \(detail)"
        print("[\(tag)] [\(stage)]\(detailPart)")
    }
}

enum HomeCategorySource: Hashable {
    case homeBrowse
    case musicNewReleaseAlbums
    /// YouTube Music weekly top songs for the content region.
    case musicCharts
    /// Data API mostPopular music videos for the content region.
    case trendingMusic
    case search(String)
    case innerTube(HomeChipEndpoint)
    case live
    case catalogNews
    case podcasts
    case gaming
}

/// Search queries for static Home chips. Content language follows the region's official language.
enum HomeLocalizedQuery {
    static func resolve(_ chipId: String, region gl: String, language hl: String = CatalogConstants.hl) -> String {
        let code = gl.uppercased()
        let lang = hl.lowercased()

        if lang.hasPrefix("zh") {
            if let query = localizedQuery(chipId, table: chineseQueries) {
                return regionQuery(chipId, region: code, language: "zh") ?? query
            }
        } else if lang.hasPrefix("ja") {
            if let query = localizedQuery(chipId, table: japaneseQueries) {
                return regionQuery(chipId, region: code, language: "ja") ?? query
            }
        } else if lang.hasPrefix("ko") {
            if let query = localizedQuery(chipId, table: koreanQueries) {
                return regionQuery(chipId, region: code, language: "ko") ?? query
            }
        } else if lang.hasPrefix("pt") {
            if let query = localizedQuery(chipId, table: portugueseQueries) {
                return regionQuery(chipId, region: code, language: "pt") ?? query
            }
        } else if lang.hasPrefix("es") {
            if let query = localizedQuery(chipId, table: spanishQueries) {
                return regionQuery(chipId, region: code, language: "es") ?? query
            }
        } else if lang.hasPrefix("fr") {
            if let query = localizedQuery(chipId, table: frenchQueries) {
                return query
            }
        } else if lang.hasPrefix("hi") {
            if let query = localizedQuery(chipId, table: hindiQueries) {
                return query
            }
        } else if lang.hasPrefix("ar") {
            if let query = localizedQuery(chipId, table: arabicQueries) {
                return query
            }
        }

        let english = englishQueries[chipId] ?? chipId
        return regionQuery(chipId, region: code, language: "en") ?? english
    }

    /// Live, news, gaming, and podcasts need the region in the query. `gl` alone still returns global English results.
    private static func regionQuery(_ chipId: String, region: String, language: String) -> String? {
        switch (language, region, chipId) {
        case ("zh", "HK", "live"): return "香港 直播"
        case ("zh", "HK", "news"): return "香港新聞"
        case ("zh", "HK", "gaming"): return "香港遊戲"
        case ("zh", "HK", "podcasts"): return "香港 podcast"
        case ("zh", "HK", "new_release"): return "最新專輯"
        case ("zh", "HK", "albums"): return "最新專輯"
        case ("zh", "TW", "live"): return "台灣 直播"
        case ("zh", "TW", "news"): return "台灣新聞"
        case ("zh", "TW", "gaming"): return "台灣 遊戲"
        case ("zh", "TW", "podcasts"): return "台灣 podcast"
        case ("zh", "TW", "new_release"): return "最新專輯"
        case ("zh", "TW", "albums"): return "最新專輯"
        case ("zh", "CN", "live"): return "直播"
        case ("zh", "CN", "news"): return "新闻"
        case ("zh", "CN", "gaming"): return "游戏"
        case ("zh", "CN", "podcasts"): return "播客"
        case ("ja", "JP", "live"): return "ライブ配信"
        case ("ja", "JP", "news"): return "日本 ニュース"
        case ("ja", "JP", "gaming"): return "ゲーム実況"
        case ("ja", "JP", "podcasts"): return "ポッドキャスト"
        case ("ko", "KR", "live"): return "실시간 방송"
        case ("ko", "KR", "news"): return "한국 뉴스"
        case ("ko", "KR", "gaming"): return "게임"
        case ("ko", "KR", "podcasts"): return "팟캐스트"
        case ("en", "HK", "live"): return "Hong Kong live"
        case ("en", "HK", "news"): return "Hong Kong news"
        case ("en", "HK", "gaming"): return "Hong Kong gaming"
        case ("en", "HK", "podcasts"): return "Hong Kong podcast"
        case ("en", "TW", "live"): return "Taiwan live"
        case ("en", "TW", "news"): return "Taiwan news"
        case ("en", "JP", "live"): return "Japan live"
        case ("en", "JP", "news"): return "Japan news"
        case ("en", "KR", "live"): return "Korea live"
        case ("en", "KR", "news"): return "Korea news"
        case ("en", "GB", "news"): return "UK news"
        case ("en", "US", "news"): return "US news"
        case ("pt", "BR", "music"): return "música brasileira"
        case ("pt", "BR", "live"): return "ao vivo"
        case ("pt", "BR", "news"): return "notícias Brasil"
        case ("pt", "BR", "gaming"): return "jogos de videogame"
        case ("pt", "BR", "podcasts"): return "podcast Brasil"
        case ("pt", "BR", "new_release"): return "novo álbum"
        case ("pt", "BR", "albums"): return "novo álbum"
        case ("pt", "PT", "music"): return "música portuguesa"
        case ("pt", "PT", "live"): return "em direto"
        case ("pt", "PT", "news"): return "notícias Portugal"
        case ("pt", "PT", "gaming"): return "jogos de vídeo"
        case ("pt", "PT", "podcasts"): return "podcast Portugal"
        case ("pt", "PT", "new_release"): return "novo álbum"
        case ("pt", "PT", "albums"): return "novo álbum"
        case ("es", "MX", "news"): return "noticias México"
        case ("es", "MX", "live"): return "en vivo México"
        case ("es", "ES", "news"): return "noticias España"
        case ("es", "ES", "live"): return "en directo"
        default: return nil
        }
    }

    private static func localizedQuery(_ chipId: String, table: [String: String]) -> String? {
        table[chipId]
    }

    private static let chineseQueries: [String: String] = [
        "music": "华语流行",
        "mixes": "华语歌单",
        "albums": "华语专辑",
        "rnb": "R&B 中文",
        "mandopop": "华语流行",
        "electropop": "电子流行",
        "energize": "动感音乐",
        "feel_good": "轻松音乐",
        "workout": "健身音乐",
        "chill": "轻音乐",
        "party": "派对音乐",
        "romance": "情歌",
        "commute": "通勤音乐",
        "focus": "专注音乐",
        "sad": "伤感歌曲",
        "sleep": "助眠音乐",
        "live": "直播",
        "news": "新闻",
        "gaming": "游戏",
        "podcasts": "播客",
        "new_release": "最新专辑",
    ]

    private static let japaneseQueries: [String: String] = [
        "music": "J-POP",
        "mixes": "プレイリスト",
        "albums": "アルバム",
        "mandopop": "C-POP",
        "energize": "元気が出る曲",
        "feel_good": "気分が上がる曲",
        "workout": "ワークアウトミュージック",
        "chill": "チルミュージック",
        "party": "パーティーミュージック",
        "romance": "ラブソング",
        "commute": "通勤 BGM",
        "focus": "集中ミュージック",
        "sad": "悲しい曲",
        "sleep": "睡眠ミュージック",
        "live": "ライブ配信",
        "news": "ニュース",
        "gaming": "ゲーム実況",
        "podcasts": "ポッドキャスト",
        "new_release": "最新アルバム",
    ]

    private static let koreanQueries: [String: String] = [
        "music": "K-POP",
        "mixes": "플레이리스트",
        "albums": "앨범",
        "mandopop": "C-POP",
        "energize": "신나는 음악",
        "feel_good": "기분 좋은 음악",
        "workout": "운동 음악",
        "chill": "힐링 음악",
        "party": "파티 음악",
        "romance": "사랑 노래",
        "commute": "출퇴근 음악",
        "focus": "집중 음악",
        "sad": "슬픈 노래",
        "sleep": "수면 음악",
        "live": "실시간 방송",
        "news": "뉴스",
        "gaming": "게임",
        "podcasts": "팟캐스트",
        "new_release": "최신 앨범",
    ]

    private static let englishQueries: [String: String] = [
        "music": "music",
        "mixes": "music mixes",
        "albums": "music albums",
        "rnb": "contemporary r&b",
        "mandopop": "mandopop",
        "electropop": "electropop",
        "energize": "energize music",
        "feel_good": "feel good music",
        "workout": "workout music",
        "chill": "chill music",
        "party": "party music",
        "romance": "romance music",
        "commute": "commute music",
        "focus": "focus music",
        "sad": "sad music",
        "sleep": "sleep music",
        "live": "live",
        "news": "news",
        "gaming": "gaming",
        "podcasts": "podcasts",
        "new_release": "new albums",
    ]

    private static let portugueseQueries: [String: String] = [
        "music": "música",
        "mixes": "playlist de música",
        "albums": "álbum de música",
        "rnb": "r&b",
        "mandopop": "mandopop",
        "electropop": "electropop",
        "energize": "música animada",
        "feel_good": "música alegre",
        "workout": "música para treino",
        "chill": "música relaxante",
        "party": "música para festa",
        "romance": "música romântica",
        "commute": "música para viagem",
        "focus": "música para concentrar",
        "sad": "música triste",
        "sleep": "música para dormir",
        "live": "ao vivo",
        "news": "notícias",
        "gaming": "jogos de videogame",
        "podcasts": "podcast",
        "new_release": "novo álbum",
    ]

    private static let spanishQueries: [String: String] = [
        "music": "música",
        "mixes": "playlist de música",
        "albums": "álbum de música",
        "rnb": "r&b",
        "mandopop": "mandopop",
        "electropop": "electropop",
        "energize": "música energética",
        "feel_good": "música alegre",
        "workout": "música para entrenar",
        "chill": "música relajante",
        "party": "música para fiesta",
        "romance": "música romántica",
        "commute": "música para el camino",
        "focus": "música para concentrarse",
        "sad": "música triste",
        "sleep": "música para dormir",
        "live": "en vivo",
        "news": "noticias",
        "gaming": "videojuegos",
        "podcasts": "podcast",
        "new_release": "nuevos álbumes",
    ]

    private static let frenchQueries: [String: String] = [
        "music": "musique",
        "mixes": "playlist musique",
        "albums": "album musique",
        "rnb": "r&b",
        "mandopop": "mandopop",
        "electropop": "electropop",
        "energize": "musique énergie",
        "feel_good": "musique joyeuse",
        "workout": "musique sport",
        "chill": "musique détente",
        "party": "musique fête",
        "romance": "musique romantique",
        "commute": "musique trajet",
        "focus": "musique concentration",
        "sad": "musique triste",
        "sleep": "musique pour dormir",
        "live": "en direct",
        "news": "actualités",
        "gaming": "jeux vidéo",
        "podcasts": "podcast",
        "new_release": "nouveaux albums",
    ]

    private static let hindiQueries: [String: String] = [
        "music": "हिंदी गाने",
        "mixes": "हिंदी प्लेलिस्ट",
        "albums": "हिंदी एल्बम",
        "rnb": "r&b",
        "mandopop": "mandopop",
        "electropop": "electropop",
        "energize": "एनर्जेटिक गाने",
        "feel_good": "खुश करने वाले गाने",
        "workout": "वर्कआउट गाने",
        "chill": "आराम के गाने",
        "party": "पार्टी गाने",
        "romance": "रोमांटिक गाने",
        "commute": "सफर के गाने",
        "focus": "पढ़ाई के गाने",
        "sad": "दर्द भरे गाने",
        "sleep": "सोने के गाने",
        "live": "लाइव",
        "news": "समाचार",
        "gaming": "गेमिंग",
        "podcasts": "पॉडकास्ट",
        "new_release": "नए एल्बम",
    ]

    private static let arabicQueries: [String: String] = [
        "music": "أغاني",
        "mixes": "قائمة أغاني",
        "albums": "ألبوم",
        "rnb": "r&b",
        "mandopop": "mandopop",
        "electropop": "electropop",
        "energize": "أغاني حماسية",
        "feel_good": "أغاني مبهجة",
        "workout": "أغاني رياضة",
        "chill": "أغاني هادئة",
        "party": "أغاني حفلات",
        "romance": "أغاني رومانسية",
        "commute": "أغاني الطريق",
        "focus": "أغاني تركيز",
        "sad": "أغاني حزينة",
        "sleep": "أغاني للنوم",
        "live": "بث مباشر",
        "news": "أخبار",
        "gaming": "ألعاب",
        "podcasts": "بودكاست",
        "new_release": "ألبومات جديدة",
    ]
}

struct HomeCategory: Identifiable, Hashable {
    let id: String
    let source: HomeCategorySource
    var customTitle: String? = nil

    /// Podcasts, news, live, and gaming keep the full feed even when duration / view filters are on.
    var ignoresFeedFilter: Bool {
        switch source {
        case .live, .catalogNews, .podcasts, .gaming:
            return true
        case .homeBrowse, .musicNewReleaseAlbums, .musicCharts, .trendingMusic, .search, .innerTube:
            return false
        }
    }

    var title: String {
        if let customTitle, !customTitle.isEmpty { return customTitle }
        switch id {
        case "all": return L("home.category.all")
        case "music": return L("home.category.music")
        case "new_release": return L("home.category.new_release")
        case "podcasts": return L("home.category.podcasts")
        case "gaming": return L("home.category.gaming")
        case "news": return L("home.category.news")
        case "live": return L("home.category.live")
        case "charts": return L("home.category.charts")
        case "trending": return L("home.category.trending")
        case "mixes": return L("home.category.mixes")
        case "albums": return L("home.category.albums")
        case "rnb": return L("home.category.rnb")
        case "mandopop": return L("home.category.mandopop")
        case "electropop": return L("home.category.electropop")
        case "energize": return L("home.category.energize")
        case "feel_good": return L("home.category.feel_good")
        case "workout": return L("home.category.workout")
        case "chill": return L("home.category.chill")
        case "party": return L("home.category.party")
        case "romance": return L("home.category.romance")
        case "commute": return L("home.category.commute")
        case "focus": return L("home.category.focus")
        case "sad": return L("home.category.sad")
        case "sleep": return L("home.category.sleep")
        default: return id
        }
    }

    static var catalog: [HomeCategory] {
        let gl = CatalogConstants.gl
        return [
            HomeCategory(id: "all", source: .homeBrowse),
            HomeCategory(id: "music", source: .search(HomeLocalizedQuery.resolve("music", region: gl))),
            HomeCategory(id: "charts", source: .musicCharts),
            HomeCategory(id: "trending", source: .trendingMusic),
            HomeCategory(id: "new_release", source: .musicNewReleaseAlbums),
            HomeCategory(id: "podcasts", source: .podcasts),
            HomeCategory(id: "gaming", source: .gaming),
            HomeCategory(id: "news", source: .catalogNews),
            HomeCategory(id: "live", source: .live),
            HomeCategory(id: "mixes", source: .search(HomeLocalizedQuery.resolve("mixes", region: gl))),
            HomeCategory(id: "albums", source: .musicNewReleaseAlbums),
            HomeCategory(id: "rnb", source: .search(HomeLocalizedQuery.resolve("rnb", region: gl))),
            HomeCategory(id: "mandopop", source: .search(HomeLocalizedQuery.resolve("mandopop", region: gl))),
            HomeCategory(id: "electropop", source: .search(HomeLocalizedQuery.resolve("electropop", region: gl))),
            HomeCategory(id: "energize", source: .search(HomeLocalizedQuery.resolve("energize", region: gl))),
            HomeCategory(id: "feel_good", source: .search(HomeLocalizedQuery.resolve("feel_good", region: gl))),
            HomeCategory(id: "workout", source: .search(HomeLocalizedQuery.resolve("workout", region: gl))),
            HomeCategory(id: "chill", source: .search(HomeLocalizedQuery.resolve("chill", region: gl))),
            HomeCategory(id: "party", source: .search(HomeLocalizedQuery.resolve("party", region: gl))),
            HomeCategory(id: "romance", source: .search(HomeLocalizedQuery.resolve("romance", region: gl))),
            HomeCategory(id: "commute", source: .search(HomeLocalizedQuery.resolve("commute", region: gl))),
            HomeCategory(id: "focus", source: .search(HomeLocalizedQuery.resolve("focus", region: gl))),
            HomeCategory(id: "sad", source: .search(HomeLocalizedQuery.resolve("sad", region: gl))),
            HomeCategory(id: "sleep", source: .search(HomeLocalizedQuery.resolve("sleep", region: gl))),
        ]
    }

    static func merged(with dynamic: [HomeDynamicChip]) -> [HomeCategory] {
        var result = [catalog[0]]
        var seen = Set(["all"])

        for chip in dynamic {
            let key = categoryAlias(normalizedTitle(chip.title))
            guard !key.isEmpty, key != "all", seen.insert(key).inserted else { continue }
            let matchingStatic = catalog.dropFirst().first {
                categoryAlias($0.id.replacingOccurrences(of: "_", with: "")) == key
            }
            let source: HomeCategorySource
            if let matchingStatic,
               matchingStatic.id == "charts"
                || matchingStatic.id == "trending"
                || matchingStatic.id == "new_release"
            {
                source = matchingStatic.source
            } else {
                switch key {
                case "live": source = .live
                case "news": source = .catalogNews
                case "podcasts": source = .podcasts
                case "gaming": source = .gaming
                default: source = .innerTube(chip.endpoint)
                }
            }
            result.append(
                HomeCategory(
                    id: matchingStatic?.id ?? chip.id,
                    source: source,
                    customTitle: chip.title
                )
            )
        }
        for category in catalog.dropFirst() {
            let key = categoryAlias(category.id.replacingOccurrences(of: "_", with: ""))
            guard seen.insert(key).inserted else { continue }
            result.append(category)
        }
        return placingChartsBesideMusic(result)
    }

    /// Charts and Trending stay immediately after Music, including when YouTube supplies its own chip order.
    private static func placingChartsBesideMusic(_ categories: [HomeCategory]) -> [HomeCategory] {
        let pinnedIds = ["charts", "trending"]
        let pinned = pinnedIds.compactMap { id in categories.first { $0.id == id } }
        guard !pinned.isEmpty else { return categories }
        var rest = categories.filter { !pinnedIds.contains($0.id) }
        guard let music = rest.firstIndex(where: { $0.id == "music" }) else { return categories }
        rest.insert(contentsOf: pinned, at: music + 1)
        return rest
    }

    static func applyingSavedOrder(to categories: [HomeCategory]) -> [HomeCategory] {
        guard let all = categories.first(where: { $0.id == "all" }) else { return categories }
        let rest = categories.filter { $0.id != "all" }
        let positions = Dictionary(
            uniqueKeysWithValues: HomeFeedStore.loadCategoryOrder().enumerated().map { ($0.element, $0.offset) }
        )
        let original = Dictionary(uniqueKeysWithValues: rest.enumerated().map { ($0.element.id, $0.offset) })
        let ordered = rest.sorted {
            let lhs = positions[$0.id] ?? (positions.count + (original[$0.id] ?? 0))
            let rhs = positions[$1.id] ?? (positions.count + (original[$1.id] ?? 0))
            return lhs < rhs
        }
        return [all] + ordered
    }

    private static func normalizedTitle(_ title: String) -> String {
        var value = title.lowercased()
            .folding(options: [.diacriticInsensitive, .widthInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if value != "music", value.hasSuffix(" music") {
            value.removeLast(" music".count)
        }
        value = value
            .replacingOccurrences(of: "[^a-z0-9\\p{Han}]", with: "", options: .regularExpression)
        if value == "romantic" { value = "romance" }
        if value == "contemporaryrb" { value = "rb" }
        return value
    }

    private static func categoryAlias(_ value: String) -> String {
        switch value {
        case "newreleases", "recentlyuploaded", "latest": return "newrelease"
        case "livenow": return "live"
        case "mixesforyou", "yourmixes": return "mixes"
        case "contemporaryrb", "rnb": return "rb"
        case "romantic": return "romance"
        default: return value
        }
    }
}

@MainActor
final class HomeViewModel: ObservableObject {
    @Published var entries: [HomeFeedEntry] = []
    @Published var isRefreshing = false
    @Published private(set) var isLoadingMore = false
    @Published var errorMessage: String?
    @Published var selectedCategoryId: String = "all"
    @Published private(set) var orderedCategories: [HomeCategory]
    /// Bumped after a successful pull-to-refresh so the list can scroll to top.
    @Published private(set) var scrollToTopToken = 0
    /// Playable tracks for queue play — updated with `entries`, not recomputed per row.
    @Published private(set) var playableVideos: [VideoItem] = []
    @Published private(set) var feedFilter: HomeFeedFilter
    /// Charts country. `ZZ` is Global. Separate from the app content region.
    @Published var chartCountryCode: String = ""
    @Published private(set) var chartCountries: [MusicChartCountry] = []

    private var loadGeneration = 0
    private var rawEntries: [HomeFeedEntry] = []
    private var playableIndexById: [String: Int] = [:]
    private var dynamicChips: [HomeDynamicChip]
    private var didRequestDynamicChips = false
    private var continuation: String?
    /// All tab: browse home vs search fallback pagination (Android `feedSearchQuery == null`).
    private var allFeedUsesSearchPagination = false
    /// Re-entrancy guard — not @Published. Publishing `isRefreshing` during pull-to-refresh
    /// rebuilds the ScrollView and cancels SwiftUI's `.refreshable` task mid-request.
    private var isRefreshInFlight = false
    /// Country changed while a charts request was already running.
    private var chartCountryReloadPending = false
    weak var libraryStore: LibraryStore?

    init() {
        feedFilter = HomeFeedFilterStore.load()
        Self.migrateChartsBesideMusicIfNeeded()
        dynamicChips = HomeFeedStore.loadDynamicChips()
        orderedCategories = HomeCategory.applyingSavedOrder(
            to: HomeCategory.merged(with: dynamicChips)
        )
        if let saved = HomeFeedStore.loadSelectedCategoryId(),
           orderedCategories.contains(where: { $0.id == saved }) {
            selectedCategoryId = saved
        }
        if let saved = UserDefaults.standard.string(forKey: Self.chartCountryKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased(),
           saved.count == 2,
           saved.allSatisfy(\.isLetter)
        {
            chartCountryCode = saved
        } else {
            chartCountryCode = CatalogConstants.gl
        }
        chartCountries = Self.loadChartCountries()
        applyStoredFeed(for: selectedCategoryId)
    }

    var selectedCategory: HomeCategory {
        orderedCategories.first { $0.id == selectedCategoryId }
            ?? orderedCategories.first
            ?? HomeCategory.catalog[0]
    }

    /// Playable tracks currently listed (album cards excluded).
    var videos: [VideoItem] { playableVideos }

    var hasMore: Bool {
        !(continuation ?? "").isEmpty
    }

    func playIndex(for item: VideoItem) -> Int {
        playableIndexById[item.videoId] ?? 0
    }

    func selectCategory(_ category: HomeCategory) {
        guard category.id != selectedCategoryId else { return }
        selectedCategoryId = category.id
        HomeFeedStore.saveSelectedCategoryId(category.id)
        errorMessage = nil
        // Align Android: show disk/memory store immediately; network only if empty.
        applyStoredFeed(for: category.id)
        refreshIfNeeded()
    }

    /// Disk key for a chip. Charts are stored per country so Hong Kong does not replace Global.
    func feedSaveId(for categoryId: String) -> String {
        if categoryId == "charts" {
            return "charts_\(chartCountryCode)"
        }
        // Drop feeds saved before chip queries followed the selected language.
        if categoryId == "new_release" || categoryId == "albums" {
            return "\(categoryId)_q4"
        }
        return "\(categoryId)_q2"
    }

    var chartCountryName: String {
        if let match = chartCountries.first(where: { $0.code == chartCountryCode }) {
            return match.name
        }
        if chartCountryCode == "ZZ" {
            return L("home.charts.global")
        }
        return AppLocalization.locale.localizedString(forRegionCode: chartCountryCode) ?? chartCountryCode
    }

    /// Pinned rows match YouTube Music: the current country, then Global, then the rest.
    var chartCountryMenu: (pinned: [MusicChartCountry], rest: [MusicChartCountry]) {
        let selected = chartCountries.first { $0.code == chartCountryCode }
        let global = chartCountries.first { $0.code == "ZZ" }
        var pinned: [MusicChartCountry] = []
        if let selected { pinned.append(selected) }
        if let global, global.code != selected?.code { pinned.append(global) }
        let pinnedCodes = Set(pinned.map(\.code))
        let rest = chartCountries.filter { !pinnedCodes.contains($0.code) }
        return (pinned, rest)
    }

    func selectChartCountry(_ code: String) {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard normalized.count == 2, normalized.allSatisfy(\.isLetter), normalized != chartCountryCode else { return }
        chartCountryCode = normalized
        UserDefaults.standard.set(normalized, forKey: Self.chartCountryKey)
        guard selectedCategoryId == "charts" else { return }
        if isRefreshInFlight {
            chartCountryReloadPending = true
            loadGeneration += 1
            applyStoredFeed(for: "charts")
            return
        }
        applyStoredFeed(for: "charts")
        Task { await refresh(force: entries.isEmpty) }
    }

    /// Swipe between top chips: negative delta = previous, positive = next.
    @discardableResult
    func selectAdjacentCategory(delta: Int) -> Bool {
        guard delta != 0 else { return false }
        guard let index = orderedCategories.firstIndex(where: { $0.id == selectedCategoryId })
        else { return false }
        let next = index + delta
        guard orderedCategories.indices.contains(next) else { return false }
        selectCategory(orderedCategories[next])
        return true
    }

    func appear() {
        Self.migrateAlbumsChipSourceIfNeeded()
        Self.migratePodcastsChipSourceIfNeeded()
        Self.migrateChartsChipSourceIfNeeded()
        Self.migrateTrendingChipSourceIfNeeded()
        Self.migrateTrendingDetailsIfNeeded()
        Self.migrateNewReleaseAvatarsIfNeeded()
        applyStoredFeed(for: selectedCategoryId)
        refreshIfNeeded()
        refreshDynamicChipsIfNeeded()
    }

    /// Albums chip used to search a keyword; wipe stale video rows once after switching to album browse.
    private static func migrateAlbumsChipSourceIfNeeded() {
        let key = "home.albums.source.music_new_release.v1"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        HomeFeedStore.clearCategory("albums")
        UserDefaults.standard.set(true, forKey: key)
    }

    /// Move Charts and Trending to sit beside Music in any chip order the user already saved.
    private static func migrateChartsBesideMusicIfNeeded() {
        let key = "home.chips.charts_trending_beside_music.v1"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        HomeFeedStore.moveCategories(["charts", "trending"], after: "music")
        UserDefaults.standard.set(true, forKey: key)
    }

    /// Charts chip used to search a keyword; wipe those rows once after switching to the music chart.
    private static func migrateChartsChipSourceIfNeeded() {
        let key = "home.charts.source.music_charts.v1"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        HomeFeedStore.clearCategory("charts")
        UserDefaults.standard.set(true, forKey: key)
    }

    /// Trending used the global most-popular chart. Drop that list once so the localized page can load.
    private static func migrateTrendingChipSourceIfNeeded() {
        let key = "home.trending.source.locale.v1"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        HomeFeedStore.clearCategory("trending")
        UserDefaults.standard.set(true, forKey: key)
    }

    /// Older trending rows were saved without a length or channel picture.
    private static func migrateTrendingDetailsIfNeeded() {
        let key = "home.trending.details.v1"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        HomeFeedStore.clearCategory("trending")
        UserDefaults.standard.set(true, forKey: key)
    }

    /// Older new-release rows were saved without the artist picture.
    private static func migrateNewReleaseAvatarsIfNeeded() {
        let key = "home.new_release.avatars.v1"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        HomeFeedStore.clearCategory("new_release")
        HomeFeedStore.clearCategory("albums")
        UserDefaults.standard.set(true, forKey: key)
    }

    /// Podcasts chip used to search a keyword; wipe stale rows once after switching to the podcasts page.
    private static func migratePodcastsChipSourceIfNeeded() {
        let key = "home.podcasts.source.page.v1"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        HomeFeedStore.clearCategory("podcasts")
        UserDefaults.standard.set(true, forKey: key)
    }

    private static let chartCountryKey = "home.charts.country"
    private static let chartCountriesKey = "home.charts.countries.v1"

    private static func loadChartCountries() -> [MusicChartCountry] {
        guard let data = UserDefaults.standard.data(forKey: chartCountriesKey),
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return [] }
        return rows.compactMap { row in
            guard let code = (row["code"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !code.isEmpty,
                  let name = (row["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty
            else { return nil }
            return MusicChartCountry(code: code, name: name)
        }
    }

    private static func saveChartCountries(_ countries: [MusicChartCountry]) {
        guard !countries.isEmpty else {
            UserDefaults.standard.removeObject(forKey: chartCountriesKey)
            return
        }
        let rows = countries.map { ["code": $0.code, "name": $0.name] }
        if let data = try? JSONSerialization.data(withJSONObject: rows) {
            UserDefaults.standard.set(data, forKey: chartCountriesKey)
        }
    }

    func handleContentLocaleChange() {
        loadGeneration += 1
        rawEntries = []
        entries = []
        playableVideos = []
        continuation = nil
        allFeedUsesSearchPagination = false
        errorMessage = nil
        didRequestDynamicChips = false
        chartCountries = []
        Self.saveChartCountries([])
        if UserDefaults.standard.string(forKey: Self.chartCountryKey) == nil {
            chartCountryCode = CatalogConstants.gl
        }
        dynamicChips = HomeFeedStore.loadDynamicChips()
        // Rebuild static chip search queries for the new `gl`.
        orderedCategories = HomeCategory.applyingSavedOrder(
            to: HomeCategory.merged(with: dynamicChips)
        )
        if !orderedCategories.contains(where: { $0.id == selectedCategoryId }) {
            selectedCategoryId = "all"
            HomeFeedStore.saveSelectedCategoryId("all")
        }
        Task { await refresh(force: true) }
    }

    func applyCategoryOrder(_ categories: [HomeCategory]) {
        let all = orderedCategories.first(where: { $0.id == "all" }) ?? HomeCategory.catalog[0]
        orderedCategories = [all] + categories.filter { $0.id != "all" }
        HomeFeedStore.saveCategoryOrder(orderedCategories.map(\.id))
    }

    func refilter() {
        entries = applyDisplayFilters(rawEntries)
        rebuildPlayableIndex(from: entries)
    }

    func applyFeedFilter(_ filter: HomeFeedFilter) {
        feedFilter = filter
        HomeFeedFilterStore.save(filter)
        refilter()
    }

    /// Infinite scroll — append the next InnerTube page when near the list bottom.
    func loadMoreIfNeeded() {
        guard hasMore, !isLoadingMore, !isRefreshInFlight else { return }
        Task { await loadMore() }
    }

    private func loadMore() async {
        guard let token = continuation, !token.isEmpty else { return }
        guard !isLoadingMore, !isRefreshInFlight else { return }

        let category = selectedCategory
        let requestId = category.id
        isLoadingMore = true
        defer { isLoadingMore = false }

        HomeFeedProbe.log(
            "loadMore.start",
            "category=\(requestId) contPrefix=\(continuationPrefix(token)) count=\(rawEntries.count)"
        )

        do {
            let page = try await fetchPage(for: category, continuation: token)
            guard requestId == selectedCategoryId else {
                HomeFeedProbe.log(
                    "loadMore.stale",
                    "req=\(requestId) selected=\(selectedCategoryId)"
                )
                return
            }
            let merged = mergeEntries(rawEntries, page.entries)
            rawEntries = merged
            entries = applyDisplayFilters(merged)
            rebuildPlayableIndex(from: entries)
            if page.entries.isEmpty, page.continuation == token {
                continuation = nil
            } else {
                continuation = page.continuation
            }
            HomeFeedStore.save(
                categoryId: feedSaveId(for: requestId),
                entries: merged,
                continuation: page.continuation,
                allFeedUsesSearchPagination: requestId == "all" ? allFeedUsesSearchPagination : false
            )
            HomeFeedProbe.log(
                "loadMore.ok",
                "added=\(page.entries.count) total=\(merged.count) hasNext=\(!(page.continuation ?? "").isEmpty)"
            )
        } catch is CancellationError {
            HomeFeedProbe.log("loadMore.cancelled", "category=\(requestId)")
        } catch {
            if Task.isCancelled { return }
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled { return }
            HomeFeedProbe.log(
                "loadMore.error",
                "category=\(requestId) err=\(error.localizedDescription)"
            )
        }
    }

    private func mergeEntries(_ existing: [HomeFeedEntry], _ incoming: [HomeFeedEntry]) -> [HomeFeedEntry] {
        var seen = Set(existing.map(\.id))
        var merged = existing
        merged.reserveCapacity(existing.count + incoming.count)
        for entry in incoming where seen.insert(entry.id).inserted {
            merged.append(entry)
        }
        return merged
    }

    private func rebuildPlayableIndex(from items: [HomeFeedEntry]) {
        let videos = items.compactMap(\.asVideoItem)
        playableVideos = videos
        var map: [String: Int] = [:]
        map.reserveCapacity(videos.count)
        for (i, v) in videos.enumerated() {
            map[v.videoId] = i
        }
        playableIndexById = map
    }

    /// Network only when this category has no stored content (Android preferStore).
    /// Charts also fetch once when the country menu has not been saved yet.
    private func refreshIfNeeded() {
        if selectedCategoryId == "charts", chartCountries.isEmpty {
            Task { await refresh(force: true) }
            return
        }
        guard entries.isEmpty else { return }
        Task { await refresh(force: false) }
    }

    private func refreshDynamicChipsIfNeeded() {
        guard !didRequestDynamicChips else { return }
        didRequestDynamicChips = true
        if selectedCategoryId == "all", entries.isEmpty { return }
        Task {
            guard let page = try? await InnerTubeClient.fetchHomeFeedPage() else { return }
            acceptDynamicChips(page.chips)
        }
    }

    private func acceptDynamicChips(_ chips: [HomeDynamicChip]) {
        guard !chips.isEmpty else { return }
        dynamicChips = chips
        HomeFeedStore.saveDynamicChips(chips)
        orderedCategories = HomeCategory.applyingSavedOrder(
            to: HomeCategory.merged(with: chips)
        )
        if !orderedCategories.contains(where: { $0.id == selectedCategoryId }) {
            selectedCategoryId = "all"
            HomeFeedStore.saveSelectedCategoryId("all")
            applyStoredFeed(for: "all")
        }
    }

    /// Pull-to-refresh entry. Detach from SwiftUI cancellation so gesture/view
    /// teardown cannot abort the in-flight InnerTube request.
    func refresh() async {
        HomeFeedProbe.log("refresh.public", "category=\(selectedCategoryId)")
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Task { @MainActor in
                await self.refresh(force: true)
                continuation.resume()
            }
        }
    }

    private func refresh(force: Bool) async {
        if isRefreshInFlight {
            HomeFeedProbe.log(
                "refresh.skip",
                "reason=already_refreshing force=\(force) category=\(selectedCategoryId)"
            )
            return
        }
        let category = selectedCategory
        let requestId = category.id
        let requestCountry = chartCountryCode
        // Non-force with existing UI content is a no-op (store already shown).
        if !force, !entries.isEmpty {
            HomeFeedProbe.log(
                "refresh.skip",
                "reason=store_hit force=false count=\(entries.count) category=\(requestId)"
            )
            return
        }

        let previousIds = entries.map(\.id)
        let hadContinuation = !(continuation ?? "").isEmpty
        loadGeneration += 1
        let generation = loadGeneration

        HomeFeedProbe.log(
            "refresh.start",
            "force=\(force) gen=\(generation) category=\(requestId) source=\(String(describing: category.source)) prevCount=\(previousIds.count) hasCont=\(hadContinuation) contPrefix=\(continuationPrefix(continuation))"
        )

        isRefreshInFlight = true
        // Only publish loading for empty-state ProgressView. Publishing during pull-to-refresh
        // with existing rows cancels the `.refreshable` task (see refresh.cancelled logs).
        let publishLoading = entries.isEmpty
        if publishLoading {
            isRefreshing = true
        }
        // Avoid no-op @Published writes — they still rebuild the view and cancel refreshable.
        if errorMessage != nil {
            errorMessage = nil
        }
        defer {
            isRefreshInFlight = false
            if generation == loadGeneration {
                if publishLoading {
                    isRefreshing = false
                }
                HomeFeedProbe.log("refresh.end", "gen=\(generation) category=\(requestId)")
            }
            if chartCountryReloadPending {
                chartCountryReloadPending = false
                Task { await self.refresh(force: self.entries.isEmpty) }
            }
        }

        do {
            let page = try await fetchPage(for: category, preferContinuation: force)
            guard generation == loadGeneration,
                  requestId == selectedCategoryId,
                  requestId != "charts" || requestCountry == chartCountryCode
            else {
                HomeFeedProbe.log(
                    "refresh.stale",
                    "gen=\(generation)/\(loadGeneration) req=\(requestId) selected=\(selectedCategoryId)"
                )
                return
            }
            if requestId == "charts", !page.chartCountries.isEmpty {
                chartCountries = page.chartCountries
                Self.saveChartCountries(page.chartCountries)
            }
            let newIds = page.entries.map(\.id)
            let overlap = Set(previousIds).intersection(newIds).count
            let sameOrder = previousIds == newIds
            HomeFeedProbe.log(
                "refresh.result",
                "count=\(page.entries.count) overlap=\(overlap)/\(previousIds.count) sameOrder=\(sameOrder) newCont=\(!(page.continuation ?? "").isEmpty) contPrefix=\(continuationPrefix(page.continuation)) first=\(newIds.prefix(3).joined(separator: ","))"
            )
            rawEntries = page.entries
            entries = applyDisplayFilters(page.entries)
            rebuildPlayableIndex(from: entries)
            continuation = page.continuation
            if requestId == "all" {
                allFeedUsesSearchPagination = page.allFeedUsesSearchPagination
            }
            if let chips = page.chips {
                acceptDynamicChips(chips)
            }
            if page.entries.isEmpty {
                errorMessage = "No videos in feed"
                HomeFeedProbe.log("refresh.empty", "category=\(requestId)")
                AppAnalytics.homeFeedLoad(ok: false, count: 0, category: requestId)
            } else {
                errorMessage = nil
                HomeFeedStore.save(
                    categoryId: feedSaveId(for: requestId),
                    entries: page.entries,
                    continuation: page.continuation,
                    allFeedUsesSearchPagination: requestId == "all" ? allFeedUsesSearchPagination : false
                )
                AppAnalytics.homeFeedLoad(ok: true, count: page.entries.count, category: requestId)
                if force {
                    scrollToTopToken += 1
                    HomeFeedProbe.log("refresh.scrollTop", "token=\(scrollToTopToken)")
                }
            }
        } catch is CancellationError {
            HomeFeedProbe.log("refresh.cancelled", "gen=\(generation) category=\(requestId)")
            return
        } catch {
            guard generation == loadGeneration,
                  requestId == selectedCategoryId,
                  requestId != "charts" || requestCountry == chartCountryCode
            else { return }
            if Task.isCancelled {
                HomeFeedProbe.log("refresh.taskCancelled", "gen=\(generation)")
                return
            }
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled {
                HomeFeedProbe.log("refresh.urlCancelled", "gen=\(generation)")
                return
            }
            HomeFeedProbe.log(
                "refresh.error",
                "category=\(requestId) err=\(error.localizedDescription)"
            )
            errorMessage = error.localizedDescription
            AppAnalytics.homeFeedLoad(ok: false, count: entries.count, category: requestId)
            if entries.isEmpty {
                applyStoredFeed(for: requestId)
            }
        }
    }

    private func continuationPrefix(_ token: String?) -> String {
        guard let token, !token.isEmpty else { return "nil" }
        return String(token.prefix(16))
    }

    private struct FeedPage {
        let entries: [HomeFeedEntry]
        let continuation: String?
        var chips: [HomeDynamicChip]? = nil
        var allFeedUsesSearchPagination: Bool = false
        var chartCountries: [MusicChartCountry] = []
    }

    private func fetchPage(
        for category: HomeCategory,
        preferContinuation: Bool
    ) async throws -> FeedPage {
        let token = preferContinuation ? continuation : nil
        if let token, !token.isEmpty {
            HomeFeedProbe.log(
                "fetch.tryCont",
                "category=\(category.id) contPrefix=\(continuationPrefix(token))"
            )
            if let page = try? await fetchPage(for: category, continuation: token),
               !page.entries.isEmpty
            {
                HomeFeedProbe.log(
                    "fetch.cont.ok",
                    "category=\(category.id) count=\(page.entries.count) nextCont=\(!(page.continuation ?? "").isEmpty)"
                )
                return page
            }
            HomeFeedProbe.log(
                "fetch.cont.fallback",
                "category=\(category.id) reason=empty_or_error → cold"
            )
        } else {
            HomeFeedProbe.log(
                "fetch.cold",
                "category=\(category.id) preferCont=\(preferContinuation)"
            )
        }
        return try await fetchPage(for: category, continuation: nil)
    }

    private func fetchPage(
        for category: HomeCategory,
        continuation token: String?
    ) async throws -> FeedPage {
        let page = try await fetchPageOnce(for: category, continuation: token)
        guard token == nil else { return page }
        return await appendingSecondaryOfficialLanguages(page, category: category)
    }

    /// Other official languages follow the preferred language. Charts and trending stay regional charts.
    private func appendingSecondaryOfficialLanguages(
        _ page: FeedPage,
        category: HomeCategory
    ) async -> FeedPage {
        switch category.source {
        case .musicCharts, .trendingMusic:
            return page
        default:
            break
        }
        let secondary = CatalogContentLocale.secondaryHLs
        guard !secondary.isEmpty else { return page }

        var entries = page.entries
        var seen = Set(entries.map(\.id))
        for hl in secondary {
            let extra = try? await CatalogContentLocale.withHL(hl) {
                try await fetchPageOnce(for: category, continuation: nil)
            }
            guard let extra else { continue }
            for entry in extra.entries where seen.insert(entry.id).inserted {
                entries.append(entry)
            }
        }
        return FeedPage(
            entries: entries,
            continuation: page.continuation,
            chips: page.chips,
            allFeedUsesSearchPagination: page.allFeedUsesSearchPagination,
            chartCountries: page.chartCountries
        )
    }

    private func fetchPageOnce(
        for category: HomeCategory,
        continuation token: String?
    ) async throws -> FeedPage {
        switch category.source {
        case .homeBrowse:
            if allFeedUsesSearchPagination {
                let page = try await InnerTubeClient.searchVideosPage(
                    query: InnerTubeClient.homeSearchFallbackQuery,
                    continuation: token
                )
                return FeedPage(
                    entries: page.videos.map { .track($0) },
                    continuation: page.continuation,
                    allFeedUsesSearchPagination: true
                )
            }
            let page = try await InnerTubeClient.fetchHomeFeedPage(continuation: token)
            return FeedPage(
                entries: page.videos.map { .track($0) },
                continuation: page.continuation,
                chips: token == nil ? page.chips : nil,
                allFeedUsesSearchPagination: page.paginationUsesSearchFallback
            )
        case .search:
            let page = try await InnerTubeClient.searchVideosPage(
                query: HomeLocalizedQuery.resolve(category.id, region: CatalogConstants.gl),
                continuation: token
            )
            return FeedPage(
                entries: page.videos.map { .track($0) },
                continuation: page.continuation
            )
        case .musicNewReleaseAlbums:
            let page = try await InnerTubeClient.fetchMusicNewReleaseFeed(
                continuation: token
            )
            return FeedPage(entries: page.entries, continuation: page.continuation)
        case .musicCharts:
            let chart = try await InnerTubeClient.fetchMusicChartSongs(country: chartCountryCode)
            return FeedPage(
                entries: chart.songs.map { .track($0) },
                continuation: nil,
                chartCountries: chart.countries
            )
        case .trendingMusic:
            let videos = try await InnerTubeClient.fetchTrendingMusic()
            return FeedPage(entries: videos.map { .track($0) }, continuation: nil)
        case .innerTube(let endpoint):
            let page = try await InnerTubeClient.fetchHomeFeedPage(
                endpoint: endpoint,
                continuation: token
            )
            return FeedPage(
                entries: page.videos.map { .track($0) },
                continuation: page.continuation
            )
        case .live:
            let page = try await InnerTubeClient.fetchLiveVideosPage(continuation: token)
            return FeedPage(
                entries: page.videos.map { .track($0) },
                continuation: page.continuation
            )
        case .catalogNews:
            let page = try await InnerTubeClient.fetchNewsVideosPage(continuation: token)
            return FeedPage(
                entries: page.videos.map { .track($0) },
                continuation: page.continuation
            )
        case .podcasts:
            let page = try await InnerTubeClient.fetchPodcastsVideosPage(continuation: token)
            return FeedPage(
                entries: page.videos.map { .track($0) },
                continuation: page.continuation
            )
        case .gaming:
            let page = try await InnerTubeClient.fetchGamingVideosPage(continuation: token)
            return FeedPage(
                entries: page.videos.map { .track($0) },
                continuation: page.continuation
            )
        }
    }

    private func applyStoredFeed(for categoryId: String) {
        if let stored = HomeFeedStore.loadFeed(categoryId: feedSaveId(for: categoryId)) {
            rawEntries = stored.entries
            continuation = stored.continuation
            allFeedUsesSearchPagination = stored.allFeedUsesSearchPagination
            HomeFeedProbe.log(
                "store.load",
                "category=\(categoryId) count=\(stored.entries.count) hasCont=\(!(stored.continuation ?? "").isEmpty) searchPag=\(stored.allFeedUsesSearchPagination)"
            )
        } else {
            rawEntries = []
            continuation = nil
            allFeedUsesSearchPagination = false
            HomeFeedProbe.log("store.miss", "category=\(categoryId)")
        }
        entries = applyDisplayFilters(rawEntries)
        rebuildPlayableIndex(from: entries)
    }

    private func applyDisplayFilters(_ items: [HomeFeedEntry]) -> [HomeFeedEntry] {
        let skipFeedFilter = selectedCategory.ignoresFeedFilter
        return items.compactMap { entry in
            switch entry {
            case .album:
                return skipFeedFilter || feedFilter.matches(entry) ? entry : nil
            case .track(let video):
                if let libraryStore {
                    let kept = libraryStore.filterNotInterested([video])
                    guard !kept.isEmpty else { return nil }
                }
                return skipFeedFilter || feedFilter.matches(video) ? .track(video) : nil
            }
        }
    }
}

struct HomeView: View {
    @StateObject private var viewModel = HomeViewModel()
    @EnvironmentObject private var appModel: AppModel
    @Environment(\.playbackCatalog) private var playbackCatalog
    @EnvironmentObject private var trackActions: TrackActionPresenter
    @Environment(\.libraryStore) private var libraryStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var showCategoryReorder = false
    @State private var showFeedFilter = false
    /// Drives horizontal page scroll; kept in sync with `selectedCategoryId`.
    @State private var pagerScrollId: String?
    @EnvironmentObject private var playerPresentation: PlayerPresentation

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                categoryChips
                categoryPager
            }
            .coordinateSpace(name: BubbleGuideStore.coordinateSpaceName)
            // Floating tip under the filter chip — does not take chips-row space.
            // tipXFromLeading: chip leading padding (6) + half filter-icon width (15).
            .bubbleGuideLayer(
                .homeFilter,
                text: L("guide.home_filter"),
                tipXFromLeading: 6 + 15
            )
            .ytLiteContentWidth(enabled: YTLiteAdaptive.isRegularWidth(horizontalSizeClass))
            .ytLiteAppBackground()
            .toolbar(.hidden, for: .navigationBar)
            .onAppear {
                if pagerScrollId == nil {
                    pagerScrollId = viewModel.selectedCategoryId
                }
                AppAnalytics.homeSeen(category: viewModel.selectedCategoryId)
            }
            .onChange(of: viewModel.selectedCategoryId) { _, id in
                AppAnalytics.homeChip(category: id)
            }
            .task {
                viewModel.libraryStore = libraryStore
                guard !appModel.isAwaitingLocaleSetup else { return }
                viewModel.appear()
            }
            .onChange(of: appModel.isAwaitingLocaleSetup) { _, awaiting in
                guard !awaiting else { return }
                viewModel.handleContentLocaleChange()
            }
            .onChange(of: libraryStore != nil) { _, _ in
                viewModel.libraryStore = libraryStore
                viewModel.refilter()
            }
            .onChange(of: trackActions.listEpoch) { _, _ in
                viewModel.refilter()
            }
            .onChange(of: appModel.contentLocaleRevision) { _, _ in
                viewModel.handleContentLocaleChange()
            }
            .sheet(isPresented: $showCategoryReorder) {
                CategoryReorderSheet(
                    categories: viewModel.orderedCategories,
                    onDone: { ordered in
                        viewModel.applyCategoryOrder(ordered)
                        showCategoryReorder = false
                    },
                    onCancel: {
                        showCategoryReorder = false
                    }
                )
            }
            .sheet(isPresented: $showFeedFilter) {
                HomeFeedFilterSheet(
                    filter: viewModel.feedFilter,
                    onApply: { next in
                        viewModel.applyFeedFilter(next)
                        showFeedFilter = false
                    },
                    onCancel: {
                        showFeedFilter = false
                    }
                )
            }
        }
    }

    private var categoryChips: some View {
        ScrollViewReader { proxy in
            HStack(alignment: .center, spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: YTLiteLayout.stackDefault) {
                        ForEach(viewModel.orderedCategories) { cat in
                            YTLiteChip(
                                title: cat.title,
                                selected: viewModel.selectedCategoryId == cat.id
                            ) {
                                viewModel.selectCategory(cat)
                            }
                            .id(cat.id)
                        }
                    }
                    .padding(.leading, YTLiteLayout.screenPadding)
                    .padding(.trailing, YTLiteLayout.stackTight)
                    .padding(.vertical, YTLiteLayout.stackLoose)
                }

                HStack(spacing: 0) {
                    Button {
                        BubbleGuideStore.shared.dismiss(.homeFilter)
                        showFeedFilter = true
                    } label: {
                        Image(systemName: viewModel.feedFilter.isActive
                              ? "line.3.horizontal.decrease.circle.fill"
                              : "line.3.horizontal.decrease.circle")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(
                                viewModel.feedFilter.isActive
                                    ? YTLiteColor.accent
                                    : YTLiteColor.onSurface
                            )
                            .frame(width: 30, height: 30)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("home.filter.title"))

                    Button {
                        BubbleGuideStore.shared.dismiss(.homeFilter)
                        showCategoryReorder = true
                    } label: {
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(YTLiteColor.onSurface)
                            .frame(width: 30, height: 30)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("home.category.reorder"))
                }
                // One chip shell — matches YTLiteChip height / fill.
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(YTLiteColor.surfaceChip, in: Capsule())
                // Report the chip capsule frame; caret tip uses tipXFromLeading on the layer.
                .bubbleGuideTarget(.homeFilter)
                .padding(.vertical, YTLiteLayout.stackLoose)
                .padding(.leading, YTLiteLayout.stackLoose)
                .padding(.trailing, YTLiteLayout.screenPadding)
            }
            .onAppear {
                proxy.scrollTo(viewModel.selectedCategoryId, anchor: .center)
            }
            .onChange(of: viewModel.selectedCategoryId) { _, id in
                withAnimation(.easeInOut(duration: 0.2)) {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
        }
    }

    /// Interactive page swipe between chips — content tracks the finger.
    /// Uses a paging `ScrollView` (not page-`TabView`) so UIKit chrome cannot paint an opaque black plate over the wallpaper.
    private var categoryPager: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(viewModel.orderedCategories) { category in
                    categoryPage(for: category)
                        .containerRelativeFrame(.horizontal)
                        .id(category.id)
                        .allowsHitTesting(viewModel.selectedCategoryId == category.id)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollIndicators(.hidden)
        .scrollPosition(id: $pagerScrollId)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: viewModel.selectedCategoryId) { _, id in
            guard pagerScrollId != id else { return }
            pagerScrollId = id
        }
        .onChange(of: pagerScrollId) { _, id in
            guard let id,
                  id != viewModel.selectedCategoryId,
                  let category = viewModel.orderedCategories.first(where: { $0.id == id })
            else { return }
            viewModel.selectCategory(category)
        }
    }

    @ViewBuilder
    private func categoryPage(for category: HomeCategory) -> some View {
        let selected = viewModel.selectedCategoryId == category.id
        if selected {
            selectedCategoryContent
        } else {
            previewCategoryPage(categoryId: category.id)
        }
    }

    @ViewBuilder
    private var selectedCategoryContent: some View {
        if viewModel.isRefreshing && viewModel.entries.isEmpty {
            VStack(spacing: 0) {
                chartCountryPicker
                ProgressView()
                    .tint(YTLiteColor.accent)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if viewModel.entries.isEmpty {
            ScrollView {
                chartCountryPicker
                Group {
                    #if targetEnvironment(macCatalyst)
                    ContentUnavailableView(
                        L("home.empty_reload_or_filter"),
                        systemImage: "house",
                        description: viewModel.errorMessage.map { Text($0) }
                    )
                    #else
                    ContentUnavailableView(
                        L("home.empty_title"),
                        systemImage: "house",
                        description: Text(viewModel.errorMessage ?? L("home.pull_to_refresh"))
                    )
                    #endif
                }
                .foregroundStyle(YTLiteColor.onSurface)
                .frame(maxWidth: .infinity, minHeight: 420)
            }
            .refreshable {
                HomeFeedProbe.log("ui.refreshable", "path=empty category=\(viewModel.selectedCategoryId)")
                await viewModel.refresh()
            }
            .ytLiteMiniPlayerScrollInset()
        } else {
            ScrollViewReader { proxy in
                GeometryReader { geo in
                    let preferEven = YTLiteAdaptive.prefersEvenColumns(
                        in: geo,
                        sizeClass: horizontalSizeClass
                    )
                    let columns = YTLiteAdaptive.feedColumns(
                        for: geo.size.width,
                        sizeClass: horizontalSizeClass,
                        preferEvenColumns: preferEven
                    )
                    let compact = columns > 1
                    ScrollView {
                        // Keep the scroll-to-top anchor *outside* the grid — a zero-height
                        // cell inside LazyVGrid still shares row height with neighbors and
                        // leaves a blank “black card” on multi-column layouts.
                        Color.clear
                            .frame(height: 0)
                            .id("home_feed_top")
                        chartCountryPicker
                        // Isolate from PlaybackController publish storms while flinging the feed.
                        HomeFeedGridPane(
                            token: homeFeedToken(for: viewModel.selectedCategoryId, entries: viewModel.entries),
                            entries: viewModel.entries,
                            columns: columns,
                            compact: compact,
                            ranked: viewModel.selectedCategoryId == "charts",
                            horizontalPadding: compact
                                ? YTLiteAdaptive.screenPadding(for: geo.size.width, sizeClass: horizontalSizeClass) - 4
                                : 0,
                            errorMessage: viewModel.errorMessage,
                            isLoadingMore: viewModel.isLoadingMore,
                            onPlayTrack: { item in
                                let queue = viewModel.playableVideos
                                let playIndex = viewModel.playIndex(for: item)
                                playbackCatalog.play(
                                    items: queue.isEmpty ? [item] : queue,
                                    startAt: playIndex,
                                    analyticsSource: "home"
                                )
                                playerPresentation.present()
                            },
                            onMore: { trackActions.present(item: $0) },
                            onNearEnd: { index in
                                if index >= max(0, viewModel.entries.count - 3) {
                                    viewModel.loadMoreIfNeeded()
                                }
                            }
                        )
                        .equatable()
                    }
                    .refreshable {
                        HomeFeedProbe.log(
                            "ui.refreshable",
                            "path=list category=\(viewModel.selectedCategoryId) count=\(viewModel.entries.count)"
                        )
                        await viewModel.refresh()
                    }
                    .ytLiteMiniPlayerScrollInset()
                    .onChange(of: viewModel.scrollToTopToken) { _, token in
                        HomeFeedProbe.log("ui.scrollTop", "token=\(token)")
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo("home_feed_top", anchor: .top)
                        }
                    }
                }
            }
        }
    }

    /// ***
    @ViewBuilder
    private func previewCategoryPage(categoryId: String) -> some View {
        let entries = previewEntries(for: categoryId)
        if entries.isEmpty {
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            GeometryReader { geo in
                let columns = YTLiteAdaptive.feedColumns(
                    for: geo.size.width,
                    sizeClass: horizontalSizeClass,
                    preferEvenColumns: YTLiteAdaptive.prefersEvenColumns(
                        in: geo,
                        sizeClass: horizontalSizeClass
                    )
                )
                let compact = columns > 1
                ScrollView {
                    HomeFeedGridPane(
                        token: homeFeedToken(for: categoryId, entries: entries),
                        entries: entries,
                        columns: columns,
                        compact: compact,
                        ranked: categoryId == "charts",
                        horizontalPadding: compact
                            ? YTLiteAdaptive.screenPadding(for: geo.size.width, sizeClass: horizontalSizeClass) - 4
                            : 0,
                        errorMessage: nil,
                        isLoadingMore: false,
                        onPlayTrack: { _ in },
                        onMore: { _ in },
                        onNearEnd: { _ in }
                    )
                    .equatable()
                }
                .scrollDisabled(true)
                .ytLiteMiniPlayerScrollInset()
            }
        }
    }

    @ViewBuilder
    private var chartCountryPicker: some View {
        if viewModel.selectedCategoryId == "charts" {
            let menu = viewModel.chartCountryMenu
            Menu {
                ForEach(menu.pinned) { country in
                    chartCountryButton(country)
                }
                if !menu.pinned.isEmpty, !menu.rest.isEmpty {
                    Divider()
                }
                ForEach(menu.rest) { country in
                    chartCountryButton(country)
                }
            } label: {
                HStack(spacing: 0) {
                    Text(L("home.charts.select_country"))
                        .font(YTLiteType.label)
                        .foregroundStyle(YTLiteColor.onSurfaceVariant)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .padding(.leading, 14)
                        .padding(.trailing, 10)
                    Rectangle()
                        .fill(YTLiteColor.chromeDivider)
                        .frame(width: 1, height: 14)
                    HStack(spacing: 6) {
                        Text(viewModel.chartCountryName)
                            .font(YTLiteType.labelEmphasized)
                            .foregroundStyle(YTLiteColor.onSurface)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(YTLiteColor.onSurfaceVariant)
                    }
                    .padding(.leading, 10)
                    .padding(.trailing, 12)
                }
                .padding(.vertical, 8)
                .background(YTLiteColor.surfaceChip, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(L("home.charts.select_country")), \(viewModel.chartCountryName)")
            .padding(.horizontal, YTLiteLayout.screenPadding)
            .padding(.top, YTLiteLayout.stackTight)
            .padding(.bottom, YTLiteLayout.stackLoose)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func chartCountryButton(_ country: MusicChartCountry) -> some View {
        Button {
            viewModel.selectChartCountry(country.code)
        } label: {
            if country.code == viewModel.chartCountryCode {
                Label(country.name, systemImage: "checkmark")
            } else {
                Text(country.name)
            }
        }
    }

    private func previewEntries(for categoryId: String) -> [HomeFeedEntry] {
        let raw = HomeFeedStore.loadFeed(categoryId: viewModel.feedSaveId(for: categoryId))?.entries ?? []
        let skipFeedFilter = viewModel.orderedCategories.first { $0.id == categoryId }?.ignoresFeedFilter ?? false
        return raw.compactMap { entry in
            switch entry {
            case .album:
                return skipFeedFilter || viewModel.feedFilter.matches(entry) ? entry : nil
            case .track(let video):
                if let libraryStore,
                   libraryStore.filterNotInterested([video]).isEmpty
                {
                    return nil
                }
                return skipFeedFilter || viewModel.feedFilter.matches(video) ? entry : nil
            }
        }
    }

    /// Cheap identity for Equatable feed grid (avoids comparing full entry arrays each tick).
    private func homeFeedToken(for categoryId: String, entries: [HomeFeedEntry]) -> Int {
        var hasher = Hasher()
        hasher.combine(categoryId)
        hasher.combine(entries.count)
        hasher.combine(entries.first?.id)
        hasher.combine(entries.last?.id)
        hasher.combine(viewModel.isLoadingMore && categoryId == viewModel.selectedCategoryId)
        hasher.combine(categoryId == viewModel.selectedCategoryId ? viewModel.errorMessage : nil)
        hasher.combine(viewModel.feedFilter.durations.map(\.rawValue).sorted())
        hasher.combine(viewModel.feedFilter.viewCounts.map(\.rawValue).sorted())
        return hasher.finalize()
    }
}

/// Home feed cells — skips body when only playback publishes.
private struct HomeFeedGridPane: View, Equatable {
    let token: Int
    let entries: [HomeFeedEntry]
    let columns: Int
    let compact: Bool
    /// Charts use a ranked list row instead of the video grid.
    var ranked: Bool = false
    let horizontalPadding: CGFloat
    let errorMessage: String?
    let isLoadingMore: Bool
    let onPlayTrack: (VideoItem) -> Void
    let onMore: (VideoItem) -> Void
    let onNearEnd: (Int) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.token == rhs.token
            && lhs.columns == rhs.columns
            && lhs.compact == rhs.compact
            && lhs.ranked == rhs.ranked
            && lhs.horizontalPadding == rhs.horizontalPadding
    }

    var body: some View {
        if ranked {
            rankedList
        } else {
            grid
        }
    }

    private var rankedList: some View {
        LazyVStack(spacing: 0) {
            if let err = errorMessage {
                Text(err)
                    .font(YTLiteType.meta)
                    .foregroundStyle(YTLiteColor.danger)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, YTLiteLayout.stackDefault)
            }
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                switch entry {
                case .track(let item):
                    ChartTrackRow(
                        rank: index + 1,
                        item: item,
                        onPlay: { onPlayTrack(item) },
                        onMore: { onMore(item) }
                    )
                    .onAppear { onNearEnd(index) }
                case .album(let album):
                    NavigationLink {
                        AlbumTracksView(album: album)
                    } label: {
                        HomeAlbumCard(album: album)
                    }
                    .buttonStyle(.plain)
                    .onAppear { onNearEnd(index) }
                }
            }
            if isLoadingMore {
                ProgressView()
                    .tint(YTLiteColor.accent)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
            }
        }
        .padding(.horizontal, YTLiteLayout.screenPadding)
        .padding(.bottom, YTLiteLayout.rowVertical)
    }

    private var grid: some View {
        LazyVGrid(
            columns: YTLiteAdaptive.gridItems(count: columns, spacing: compact ? 12 : 0),
            spacing: compact ? 16 : 0
        ) {
            if let err = errorMessage {
                Text(err)
                    .font(YTLiteType.meta)
                    .foregroundStyle(YTLiteColor.danger)
                    .padding(.horizontal, YTLiteLayout.screenPadding)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .gridCellColumns(columns)
            }
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                switch entry {
                case .track(let item):
                    FeedVideoCard(
                        item: item,
                        onTap: { onPlayTrack(item) },
                        onMore: { onMore(item) },
                        compact: compact
                    )
                    .onAppear { onNearEnd(index) }
                case .album(let album):
                    NavigationLink {
                        AlbumTracksView(album: album)
                    } label: {
                        HomeAlbumCard(album: album)
                    }
                    .buttonStyle(.plain)
                    .gridCellColumns(columns)
                    .onAppear { onNearEnd(index) }
                }
            }
            if isLoadingMore {
                ProgressView()
                    .tint(YTLiteColor.accent)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .gridCellColumns(columns)
            }
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.bottom, YTLiteLayout.rowVertical)
    }
}

/// Ranked chart row: cover, place, title, artist and duration.
private struct ChartTrackRow: View {
    let rank: Int
    let item: VideoItem
    let onPlay: () -> Void
    let onMore: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onPlay) {
                HStack(spacing: 12) {
                    VideoThumbnail(
                        url: item.thumbnailURL,
                        durationText: nil,
                        width: 48,
                        height: 48,
                        cornerRadius: 4,
                        badgePadding: 0
                    )
                    Text("\(rank)")
                        .font(YTLiteType.rowTitleMedium)
                        .foregroundStyle(YTLiteColor.onSurface)
                        .monospacedDigit()
                        .frame(width: 32, alignment: .leading)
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

            Button(action: onMore) {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(YTLiteColor.onSurfaceVariant)
                    .rotationEffect(.degrees(90))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(L("common.more"))
        }
        .padding(.vertical, 8)
    }

    private var subtitle: String {
        let artist = item.channelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let duration = item.durationText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !artist.isEmpty, !duration.isEmpty { return "\(artist) • \(duration)" }
        if !artist.isEmpty { return artist }
        return duration
    }
}

/// Duration / view-count filter sheet (Home feed + Search results).
struct HomeFeedFilterSheet: View {
    @State private var draft: HomeFeedFilter
    let onApply: (HomeFeedFilter) -> Void
    let onCancel: () -> Void

    init(
        filter: HomeFeedFilter,
        onApply: @escaping (HomeFeedFilter) -> Void,
        onCancel: @escaping () -> Void
    ) {
        _draft = State(initialValue: filter)
        self.onApply = onApply
        self.onCancel = onCancel
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: YTLiteLayout.sectionGap) {
                    filterSection(title: L("home.filter.duration")) {
                        durationOptions
                    }
                    filterSection(title: L("home.filter.views")) {
                        viewCountOptions
                    }
                }
                .padding(.horizontal, YTLiteLayout.screenPadding)
                .padding(.top, YTLiteLayout.stackLoose)
                .padding(.bottom, YTLiteLayout.sectionGap)
            }
            .background(YTLiteColor.surfaceElevated)
            .navigationTitle(L("home.filter.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("common.cancel"), action: onCancel)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("home.filter.reset")) {
                        draft = .default
                    }
                    .disabled(!draft.isActive)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("common.done")) {
                        onApply(draft)
                    }
                    .font(YTLiteType.labelEmphasized)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(YTLiteColor.surfaceElevated)
    }

    private func filterSection<Content: View>(
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: YTLiteLayout.stackLoose) {
            Text(title)
                .font(YTLiteType.sectionTitle)
                .foregroundStyle(YTLiteColor.onSurface)
            content()
        }
    }

    private var durationOptions: some View {
        HomeFilterFlowLayout(spacing: YTLiteLayout.stackDefault) {
            filterChip(
                title: L("home.filter.duration.any"),
                selected: draft.durations.isEmpty
            ) {
                draft.durations = []
            }
            ForEach(HomeDurationFilter.allCases) { option in
                filterChip(
                    title: option.title,
                    selected: draft.durations.contains(option)
                ) {
                    toggleDuration(option)
                }
            }
        }
    }

    private var viewCountOptions: some View {
        HomeFilterFlowLayout(spacing: YTLiteLayout.stackDefault) {
            ForEach(HomeViewCountFilter.allCases) { option in
                filterChip(
                    title: option.title,
                    selected: draft.viewCounts.contains(option)
                ) {
                    toggleViewCount(option)
                }
            }
        }
    }

    private func filterChip(
        title: String,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(selected ? YTLiteType.labelEmphasized : YTLiteType.label)
                .foregroundStyle(selected ? YTLiteColor.onAccent : YTLiteColor.onSurface)
                .padding(.horizontal, YTLiteLayout.chipHorizontal)
                .padding(.vertical, YTLiteLayout.chipVertical)
                .background(
                    selected ? YTLiteColor.accent : YTLiteColor.surfaceChip,
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
    }

    private func toggleDuration(_ option: HomeDurationFilter) {
        if draft.durations.contains(option) {
            draft.durations.remove(option)
        } else {
            draft.durations.insert(option)
        }
    }

    private func toggleViewCount(_ option: HomeViewCountFilter) {
        if draft.viewCounts.contains(option) {
            draft.viewCounts.remove(option)
        } else {
            draft.viewCounts.insert(option)
        }
    }
}

/// Simple wrapping chip row (shared by feed filter sheet).
struct HomeFilterFlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var widthUsed: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            rowHeight = max(rowHeight, size.height)
            x += size.width + spacing
            widthUsed = max(widthUsed, x - spacing)
        }
        return CGSize(
            width: maxWidth.isFinite ? maxWidth : widthUsed,
            height: y + rowHeight
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: x, y: y),
                proposal: ProposedViewSize(width: size.width, height: size.height)
            )
            rowHeight = max(rowHeight, size.height)
            x += size.width + spacing
        }
    }
}

/// Standalone sheet so `@State` is seeded from current categories at presentation time
/// (parent `@State` + `isPresented` often opened with an empty list).
private struct CategoryReorderSheet: View {
    @State private var categories: [HomeCategory]
    let onDone: ([HomeCategory]) -> Void
    let onCancel: () -> Void

    init(
        categories: [HomeCategory],
        onDone: @escaping ([HomeCategory]) -> Void,
        onCancel: @escaping () -> Void
    ) {
        _categories = State(initialValue: categories)
        self.onDone = onDone
        self.onCancel = onCancel
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(categories) { category in
                    HStack(spacing: YTLiteLayout.stackDefault) {
                        Image(systemName: category.id == "all" ? "pin.fill" : "line.3.horizontal")
                            .foregroundStyle(YTLiteColor.onSurfaceVariant)
                            .frame(width: 24)
                        Text(category.title)
                            .font(YTLiteType.body)
                            .foregroundStyle(YTLiteColor.onSurface)
                    }
                    .listRowBackground(YTLiteColor.surface)
                    .moveDisabled(category.id == "all")
                }
                .onMove { source, destination in
                    let movable = IndexSet(source.filter { $0 != 0 })
                    guard !movable.isEmpty else { return }
                    categories.move(
                        fromOffsets: movable,
                        toOffset: max(1, destination)
                    )
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(YTLiteColor.surfaceElevated)
            .environment(\.editMode, .constant(.active))
            .navigationTitle(L("home.category.reorder"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("common.done")) {
                        onDone(categories)
                    }
                    .font(YTLiteType.labelEmphasized)
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("common.cancel"), action: onCancel)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(YTLiteColor.surfaceElevated)
    }
}

private struct HomeAlbumCard: View {
    let album: MusicAlbumRelease
    @State private var loadedCount: String?

    var body: some View {
        HStack(alignment: .center, spacing: YTLiteLayout.feedAvatarTextGap) {
            ZStack(alignment: .bottomTrailing) {
                RemoteImage(url: album.thumbnailURL, maxPointSize: 88)
                    .frame(width: 88, height: 88)
                if let label = CollectionCountText.label(from: loadedCount ?? album.songCountText) {
                    CollectionCountBadge(text: label)
                        .padding(4)
                }
            }
            .frame(width: 88, height: 88)
            .clipShape(RoundedRectangle(cornerRadius: YTLiteLayout.thumbRadius, style: .continuous))
            .task(id: album.browseId) {
                guard CollectionCountText.label(from: album.songCountText) == nil else { return }
                guard let count = await AlbumSongCountSave.count(for: album), count > 0 else { return }
                loadedCount = Lf("common.n_songs", count)
            }

            VStack(alignment: .leading, spacing: YTLiteLayout.stackTight) {
                Text(album.title)
                    .font(YTLiteType.feedTitle)
                    .foregroundStyle(YTLiteColor.onSurface)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    if album.artistAvatarURL != nil {
                        FeedChannelAvatar(
                            url: album.artistAvatarURL,
                            channelName: album.artistName,
                            size: 20
                        )
                    }
                    Text(album.artistName)
                        .font(YTLiteType.feedMeta)
                        .foregroundStyle(YTLiteColor.feedMeta)
                        .lineLimit(1)
                }
                if !album.releaseType.isEmpty {
                    Text(album.releaseType)
                        .font(YTLiteType.meta)
                        .foregroundStyle(YTLiteColor.onSurfaceVariant)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(YTLiteColor.onSurfaceVariant)
        }
        .padding(.horizontal, YTLiteLayout.feedInfoHorizontal)
        .padding(.vertical, YTLiteLayout.feedInfoTop)
        .contentShape(Rectangle())
    }
}

/// One album browse per id, shared by every visible album card.
private enum AlbumSongCountSave {
    private static let lock = NSLock()
    private static var values: [String: Int] = [:]
    private static var tasks: [String: Task<Int?, Never>] = [:]

    static func count(for album: MusicAlbumRelease) async -> Int? {
        let browseId = album.browseId
        lock.lock()
        if let saved = values[browseId] {
            lock.unlock()
            return saved
        }
        if let existing = tasks[browseId] {
            lock.unlock()
            return await existing.value
        }
        let task = Task<Int?, Never> {
            let tracks = try? await InnerTubeClient.fetchMusicAlbumTracks(
                browseId: browseId,
                albumTitle: album.title,
                artistFallback: album.artistName,
                thumbnailFallback: album.thumbnailURL
            )
            return tracks?.count
        }
        tasks[browseId] = task
        lock.unlock()
        let count = await task.value
        lock.lock()
        if let count {
            values[browseId] = count
        }
        tasks[browseId] = nil
        lock.unlock()
        return count
    }
}

struct AlbumTracksView: View {
    let album: MusicAlbumRelease
    @Environment(\.playbackCatalog) private var playbackCatalog
    @EnvironmentObject private var trackActions: TrackActionPresenter
    @Environment(\.libraryStore) private var libraryStore
    @State private var tracks: [VideoItem] = []
    @State private var tracksVersion: Int = 0
    @State private var isLoading = true
    @State private var errorMessage: String?
    @EnvironmentObject private var playerPresentation: PlayerPresentation

    var body: some View {
        Group {
            #if targetEnvironment(macCatalyst)
            macAlbum
            #else
            if isLoading {
                ProgressView().tint(YTLiteColor.accent)
            } else {
                MediaTracksListPane(
                    tracks: tracks,
                    tracksVersion: tracksVersion,
                    emptyTitle: L("common.no_tracks"),
                    emptySystemImage: "music.note.list",
                    emptyDescription: errorMessage ?? "",
                    onPlay: { index in play(at: index) },
                    onMore: { trackActions.present(item: $0) }
                )
                .equatable()
            }
            #endif
        }
        .ytLiteAppBackground()
        .ytLiteMiniPlayerScrollInset()
        #if targetEnvironment(macCatalyst)
        .navigationTitle("")
        #else
        .navigationTitle(album.title)
        #endif
        .navigationBarTitleDisplayMode(.inline)
        .task {
            isLoading = true
            defer { isLoading = false }
            do {
                let fetched = try await InnerTubeClient.fetchMusicAlbumTracks(
                    browseId: album.browseId,
                    albumTitle: album.title,
                    artistFallback: album.artistName,
                    thumbnailFallback: album.thumbnailURL
                )
                let next = libraryStore?.filterNotInterested(fetched) ?? fetched
                if next.map(\.videoId) != tracks.map(\.videoId) {
                    tracksVersion &+= 1
                }
                tracks = next
                if tracks.isEmpty {
                    errorMessage = "No tracks in album"
                }
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                let ns = error as NSError
                if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    private func play(at index: Int) {
        guard tracks.indices.contains(index) else { return }
        playbackCatalog.play(items: tracks, startAt: index, analyticsSource: "home")
        playerPresentation.present()
    }

    #if targetEnvironment(macCatalyst)
    /// Cover stays a square beside the title so the track list is on screen.
    private var macAlbum: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                macHeader
                    .padding(.bottom, 16)
                if isLoading {
                    ProgressView()
                        .tint(YTLiteColor.accent)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 48)
                } else if tracks.isEmpty {
                    ContentUnavailableView(
                        L("common.no_tracks"),
                        systemImage: "music.note.list",
                        description: (errorMessage ?? "").isEmpty ? nil : Text(errorMessage ?? "")
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.top, 32)
                } else {
                    ForEach(Array(tracks.enumerated()), id: \.element.videoId) { index, item in
                        macTrackRow(index: index, item: item)
                    }
                }
            }
            .padding(.horizontal, YTLiteLayout.screenPadding)
            .padding(.top, 8)
            .padding(.bottom, 24)
            .frame(maxWidth: 880)
            .frame(maxWidth: .infinity)
        }
    }

    private var macHeader: some View {
        HStack(alignment: .center, spacing: 28) {
            VideoThumbnail(
                url: album.thumbnailURL,
                width: 200,
                height: 200,
                cornerRadius: 8,
                badgePadding: 0
            )
            VStack(alignment: .leading, spacing: 8) {
                if !album.releaseType.isEmpty {
                    Text(album.releaseType)
                        .font(YTLiteType.meta)
                        .foregroundStyle(YTLiteColor.onSurfaceVariant)
                }
                Text(album.title)
                    .font(.title.bold())
                    .foregroundStyle(YTLiteColor.onSurface)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if !album.artistName.isEmpty {
                    Text(album.artistName)
                        .font(YTLiteType.sectionTitle)
                        .foregroundStyle(YTLiteColor.onSurfaceVariant)
                        .lineLimit(1)
                }
                if !isLoading {
                    Text(Lf("common.n_songs", Int64(tracks.count)))
                        .font(YTLiteType.meta)
                        .foregroundStyle(YTLiteColor.onSurfaceVariant)
                }
                HStack(spacing: 10) {
                    Button {
                        play(at: 0)
                    } label: {
                        Label(L("common.play"), systemImage: "play.fill")
                            .font(YTLiteType.labelEmphasized)
                            .foregroundStyle(YTLiteColor.onAccent)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 8)
                            .background(YTLiteColor.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(tracks.isEmpty)

                    Button {
                        saveAlbumToLibrary()
                    } label: {
                        Label(L("common.save"), systemImage: "plus.circle")
                            .font(YTLiteType.labelEmphasized)
                            .foregroundStyle(YTLiteColor.onSurface)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 8)
                            .background(YTLiteColor.surfaceVariant, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(tracks.isEmpty)
                }
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func macTrackRow(index: Int, item: VideoItem) -> some View {
        HStack(spacing: 12) {
            Button {
                play(at: index)
            } label: {
                HStack(spacing: 12) {
                    Text("\(index + 1)")
                        .font(YTLiteType.meta)
                        .monospacedDigit()
                        .foregroundStyle(YTLiteColor.onSurfaceVariant)
                        .frame(width: 28, alignment: .trailing)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                            .font(YTLiteType.rowTitleMedium)
                            .foregroundStyle(YTLiteColor.onSurface)
                            .lineLimit(1)
                        SongSubtitleLine(
                            videoId: item.videoId,
                            text: item.channelName,
                            font: YTLiteType.meta,
                            color: YTLiteColor.onSurfaceVariant
                        )
                    }
                    Spacer(minLength: 8)
                    if let duration = item.durationText, !duration.isEmpty {
                        Text(duration)
                            .font(YTLiteType.meta)
                            .monospacedDigit()
                            .foregroundStyle(YTLiteColor.onSurfaceVariant)
                    }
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
                    trackActions.present(item: item)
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
        }
        .padding(.vertical, 8)
    }

    /// Create a Library playlist named after this album, then download its tracks.
    private func saveAlbumToLibrary() {
        guard let libraryStore, !tracks.isEmpty else { return }
        let name = album.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let existing = libraryStore.allPlaylists().first {
            $0.systemType == nil
                && $0.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    .caseInsensitiveCompare(name) == .orderedSame
        }
        let playlist = existing ?? libraryStore.createPlaylist(name: name)
        if existing == nil, let cover = album.thumbnailURL?.absoluteString, !cover.isEmpty {
            playlist.coverUrlOrPath = cover
        }
        for item in tracks {
            libraryStore.add(item: item, to: playlist, persist: false)
        }
        libraryStore.save()
        trackActions.notifyListsChanged()
        playbackCatalog.downloadToMac(items: tracks, libraryStore: libraryStore)
        let coverJobs = tracks.map { (videoId: $0.videoId, thumbnailURL: $0.thumbnailURL ?? album.thumbnailURL) }
        Task {
            await PlaybackMediaStore.shared.allowCovers(videoIds: coverJobs.map(\.videoId))
            var savedIds: [String] = []
            await withTaskGroup(of: String?.self) { group in
                for job in coverJobs {
                    group.addTask {
                        let file = await PlaybackMediaStore.shared.ensureCover(
                            videoId: job.videoId,
                            thumbnailURL: job.thumbnailURL
                        )
                        return file == nil ? nil : job.videoId
                    }
                }
                for await id in group {
                    if let id { savedIds.append(id) }
                }
            }
            await MainActor.run {
                libraryStore.applySavedCovers(videoIds: savedIds)
                trackActions.notifyListsChanged()
            }
        }
        trackActions.showToast(Lf("toast.saved_to", name))
    }
    #endif
}
