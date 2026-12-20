import Foundation
import SwiftUI

/// Runtime language override. Catalog lookup must use the matching `.lproj` bundle —
/// `String(localized:locale:)` still follows system preferred languages.
enum AppLocalization {
    /// BCP-47 code used for `xx.lproj` lookup (`en`, `zh-Hans`, `pt-BR`, …).
    nonisolated(unsafe) static var languageCode: String = "en"

    nonisolated(unsafe) static var locale: Locale = Locale(identifier: "en")

    static var stringsBundle: Bundle {
        if let path = Bundle.main.path(forResource: languageCode, ofType: "lproj"),
           let bundle = Bundle(path: path)
        {
            return bundle
        }
        // Fallback: try language without region (e.g. `pt` if `pt-BR` missing).
        let base = languageCode.split(separator: "-").first.map(String.init) ?? languageCode
        if base != languageCode,
           let path = Bundle.main.path(forResource: base, ofType: "lproj"),
           let bundle = Bundle(path: path)
        {
            return bundle
        }
        return .main
    }

    static func apply(_ language: AppLanguage) {
        let resolved = language.locale
        locale = resolved
        let code: String
        switch language {
        case .system:
            // `Locale.identifier` may use underscores (`zh_Hans`); lproj uses hyphens.
            code = resolved.identifier.replacingOccurrences(of: "_", with: "-")
        default:
            code = language.rawValue
        }
        languageCode = Self.normalizeLanguageCode(code)
    }

    /// Map locale identifiers onto folder names that exist in the app bundle.
    private static func normalizeLanguageCode(_ code: String) -> String {
        let lowered = code.replacingOccurrences(of: "_", with: "-")
        if lowered.lowercased().hasPrefix("zh-hant")
            || lowered.lowercased().hasPrefix("zh-tw")
            || lowered.lowercased().hasPrefix("zh-hk")
            || lowered.lowercased().hasPrefix("zh-mo")
        {
            return "zh-Hant"
        }
        if lowered.lowercased().hasPrefix("zh") { return "zh-Hans" }
        if lowered.lowercased().hasPrefix("pt") { return "pt-BR" }
        for supported in ["en", "es", "ar", "fr", "hi", "pt-BR", "zh-Hans", "zh-Hant"] {
            if lowered.caseInsensitiveCompare(supported) == .orderedSame {
                return supported
            }
        }
        let base = lowered.split(separator: "-").first.map(String.init) ?? lowered
        for supported in ["en", "es", "ar", "fr", "hi"] {
            if base.caseInsensitiveCompare(supported) == .orderedSame {
                return supported
            }
        }
        return "en"
    }
}

/// App language preference tags (Settings). `system` follows the device.
enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case en
    case ptBR = "pt-BR"
    case es
    case ar
    case fr
    case hi
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"

    var id: String { rawValue }

    /// Native / endonym label for the Settings picker (not localized via Catalog).
    var displayName: String {
        switch self {
        case .system: return L("lang.system")
        case .en: return "English"
        case .ptBR: return "Português (Brasil)"
        case .es: return "Español"
        case .ar: return "العربية"
        case .fr: return "Français"
        case .hi: return "हिन्दी"
        case .zhHans: return "中文（简体）"
        case .zhHant: return "中文（繁體）"
        }
    }

    var isRTL: Bool { self == .ar }

    var locale: Locale {
        switch self {
        case .system:
            return Self.resolveSystemLocale()
        case .en:
            return Locale(identifier: "en")
        case .ptBR:
            return Locale(identifier: "pt-BR")
        case .es:
            return Locale(identifier: "es")
        case .ar:
            return Locale(identifier: "ar")
        case .fr:
            return Locale(identifier: "fr")
        case .hi:
            return Locale(identifier: "hi")
        case .zhHans:
            return Locale(identifier: "zh-Hans")
        case .zhHant:
            return Locale(identifier: "zh-Hant")
        }
    }

    static func migrateStoredCode(_ raw: String) -> String {
        switch raw {
        case "zh": return AppLanguage.zhHans.rawValue
        case "pt": return AppLanguage.ptBR.rawValue
        default: return raw
        }
    }

    static func fromStored(_ raw: String) -> AppLanguage {
        let migrated = migrateStoredCode(raw)
        return AppLanguage(rawValue: migrated) ?? .system
    }

    /// Map device preferred language → a supported app language (fallback `en`).
    static func resolveSystemLocale() -> Locale {
        for preferred in Locale.preferredLanguages {
            let id = preferred.lowercased()
            if id.hasPrefix("zh-hant") || id.hasPrefix("zh-tw") || id.hasPrefix("zh-hk") || id.hasPrefix("zh-mo") {
                return Locale(identifier: "zh-Hant")
            }
            if id.hasPrefix("zh") {
                return Locale(identifier: "zh-Hans")
            }
            if id.hasPrefix("pt") {
                return Locale(identifier: "pt-BR")
            }
            if id.hasPrefix("es") { return Locale(identifier: "es") }
            if id.hasPrefix("ar") { return Locale(identifier: "ar") }
            if id.hasPrefix("fr") { return Locale(identifier: "fr") }
            if id.hasPrefix("hi") { return Locale(identifier: "hi") }
            if id.hasPrefix("en") { return Locale(identifier: "en") }
        }
        return Locale(identifier: "en")
    }
}

/// Look up a key in the active language's `Localizable.strings` (compiled from String Catalog).
func L(_ key: String) -> String {
    let bundle = AppLocalization.stringsBundle
    let localized = bundle.localizedString(forKey: key, value: nil, table: "Localizable")
    if !localized.isEmpty, localized != key {
        return localized
    }
    if AppLocalization.languageCode.caseInsensitiveCompare("en") != .orderedSame,
       let path = Bundle.main.path(forResource: "en", ofType: "lproj"),
       let englishBundle = Bundle(path: path)
    {
        let fallback = englishBundle.localizedString(forKey: key, value: nil, table: "Localizable")
        if !fallback.isEmpty, fallback != key {
            return fallback
        }
    }
    return key
}

/// Format strings that use `%d` / `%@` placeholders in the catalog.
func Lf(_ key: String, _ arguments: CVarArg...) -> String {
    let format = L(key)
    return String(format: format, locale: AppLocalization.locale, arguments: arguments)
}

// MARK: - catalog content locale (InnerTube hl / gl)

/// Thread-safe InnerTube `hl` / `gl` applied to all catalog API requests.
enum CatalogContentLocale {
    /// Temporary `hl` for a secondary official-language fetch. Does not change the saved primary language.
    @TaskLocal static var hlOverride: String?

    private static let lock = NSLock()
    private static var _hl = "en"
    private static var _gl = "US"
    private static var _contentHLs = ["en"]

    static var hl: String {
        if let override = hlOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            return override
        }
        lock.lock()
        defer { lock.unlock() }
        return _hl
    }

    static var gl: String {
        lock.lock()
        defer { lock.unlock() }
        return _gl
    }

    /// Official languages after the preferred one, in display order.
    static var secondaryHLs: [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(_contentHLs.dropFirst())
    }

    static func withHL<T>(_ hl: String, operation: () async throws -> T) async rethrows -> T {
        try await $hlOverride.withValue(hl, operation: operation)
    }

    /// Returns whether values changed.
    @discardableResult
    static func apply(hl: String, gl: String, contentHLs: [String] = []) -> Bool {
        let normalizedHL = hl.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedGL = gl.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !normalizedHL.isEmpty, !normalizedGL.isEmpty else { return false }
        let normalizedList = contentHLs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let nextList = normalizedList.isEmpty ? [normalizedHL] : normalizedList

        lock.lock()
        defer { lock.unlock() }
        let changed = _hl != normalizedHL || _gl != normalizedGL || _contentHLs != nextList
        _hl = normalizedHL
        _gl = normalizedGL
        _contentHLs = nextList
        return changed
    }
}

/// Supported catalog content regions (`gl`). Labels follow the active app UI locale.
enum AppContentRegion: String, CaseIterable, Identifiable, Sendable {
    case US, GB, CA, AU, NZ, IE
    case BR, MX, AR, CL, CO, PE
    case ES, PT, FR, DE, IT, NL, BE, CH, AT, SE, NO, DK, FI, PL, GR, TR, RU, UA
    case IN, PK, BD, SG, MY, ID, TH, VN, PH, JP, KR, TW, HK, CN
    case SA, AE, EG, IL, ZA, NG

    var id: String { rawValue }

    var displayName: String {
        let locale = AppLocalization.locale
        return locale.localizedString(forRegionCode: rawValue) ?? rawValue
    }

    static func fromStored(_ raw: String?) -> AppContentRegion {
        guard let raw, let match = AppContentRegion(rawValue: raw.uppercased()) else {
            return defaultForDevice()
        }
        return match
    }

    /// Device region when the user has not chosen a content region. Unsupported regions use US.
    static func defaultForDevice() -> AppContentRegion {
        let code = Locale.autoupdatingCurrent.region?.identifier.uppercased()
            ?? Locale.current.region?.identifier.uppercased()
        guard let code, let match = AppContentRegion(rawValue: code) else {
            return .US
        }
        return match
    }

    static var sortedForPicker: [AppContentRegion] {
        allCases.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    /// Official catalog languages for this region. The first entry is the primary language.
    var officialCatalogLanguages: [String] {
        switch self {
        case .US, .GB, .AU, .NZ, .IE, .ZA, .NG: return ["en"]
        case .CA: return ["en", "fr"]
        case .BR, .PT: return ["pt"]
        case .MX, .AR, .CL, .CO, .PE, .ES: return ["es"]
        case .FR: return ["fr"]
        case .DE, .AT: return ["de"]
        case .IT: return ["it"]
        case .NL: return ["nl"]
        case .BE: return ["nl", "fr", "de"]
        case .CH: return ["de", "fr", "it"]
        case .SE: return ["sv"]
        case .NO: return ["no"]
        case .DK: return ["da"]
        case .FI: return ["fi"]
        case .PL: return ["pl"]
        case .GR: return ["el"]
        case .TR: return ["tr"]
        case .RU: return ["ru"]
        case .UA: return ["uk"]
        case .IN: return ["hi", "en"]
        case .PK: return ["ur", "en"]
        case .BD: return ["bn"]
        case .SG: return ["en", "zh-Hans"]
        case .MY: return ["ms", "en", "zh-Hans"]
        case .ID: return ["id"]
        case .TH: return ["th"]
        case .VN: return ["vi"]
        case .PH: return ["en"]
        case .JP: return ["ja"]
        case .KR: return ["ko"]
        case .TW: return ["zh-Hant"]
        case .HK: return ["zh-Hant", "en"]
        case .CN: return ["zh-Hans"]
        case .SA, .EG: return ["ar"]
        case .AE: return ["ar", "en"]
        case .IL: return ["he", "ar"]
        }
    }
}

enum AppContentLocale {
    static let localeSetupCompletedKey = "locale_setup_completed"
    static let contentRegionKey = "content_region_gl"
    /// Set after the user picks a content region in setup or Settings.
    static let contentRegionExplicitKey = "content_region_explicit"

    /// Saved choice when the user picked a region. Otherwise the device region.
    static func resolvedRegionCode() -> String {
        let defaults = UserDefaults.standard
        let setupDone = defaults.bool(forKey: localeSetupCompletedKey)
        let explicit = defaults.bool(forKey: contentRegionExplicitKey) || setupDone
        if explicit,
           let stored = defaults.string(forKey: contentRegionKey),
           let match = AppContentRegion(rawValue: stored.uppercased())
        {
            if setupDone, !defaults.bool(forKey: contentRegionExplicitKey) {
                defaults.set(true, forKey: contentRegionExplicitKey)
            }
            return match.rawValue
        }
        return AppContentRegion.defaultForDevice().rawValue
    }

    static func markRegionChosen() {
        UserDefaults.standard.set(true, forKey: contentRegionExplicitKey)
    }

    static var shouldPresentLocaleSetupOnLaunch: Bool {
        #if DEBUG
        return false
        #else
        return !UserDefaults.standard.bool(forKey: localeSetupCompletedKey)
        #endif
    }

    static func catalogHL(for language: AppLanguage) -> String {
        catalogHL(from: language.locale)
    }

    static func catalogHL(from locale: Locale) -> String {
        let id = locale.identifier
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()
        if id.hasPrefix("zh-hant") || id.hasPrefix("zh-tw") || id.hasPrefix("zh-hk") || id.hasPrefix("zh-mo") {
            return "zh-Hant"
        }
        if id.hasPrefix("zh") { return "zh-Hans" }
        if id.hasPrefix("pt") { return "pt" }
        if id.hasPrefix("es") { return "es" }
        if id.hasPrefix("ar") { return "ar" }
        if id.hasPrefix("fr") { return "fr" }
        if id.hasPrefix("hi") { return "hi" }
        if id.hasPrefix("en") { return "en" }
        return "en"
    }

    /// Content languages for a region. App language wins when it is official there; otherwise the primary official language comes first.
    static func contentLanguages(regionCode: String, appLanguage: AppLanguage) -> [String] {
        let region = AppContentRegion.fromStored(regionCode)
        let official = region.officialCatalogLanguages
        let appHL = catalogHL(for: appLanguage)
        guard let preferred = official.first(where: { contentLanguage($0, matches: appHL) }) else {
            return official
        }
        return [preferred] + official.filter { $0 != preferred }
    }

    static func syncCatalogFromAppLanguage(_ language: AppLanguage, regionCode: String) -> Bool {
        let languages = contentLanguages(regionCode: regionCode, appLanguage: language)
        let hl = languages.first ?? catalogHL(for: language)
        return CatalogContentLocale.apply(
            hl: hl,
            gl: regionCode.uppercased(),
            contentHLs: languages
        )
    }

    private static func contentLanguage(_ official: String, matches appHL: String) -> Bool {
        if official.caseInsensitiveCompare(appHL) == .orderedSame { return true }
        return official.lowercased().hasPrefix("zh") && appHL.lowercased().hasPrefix("zh")
    }
}
