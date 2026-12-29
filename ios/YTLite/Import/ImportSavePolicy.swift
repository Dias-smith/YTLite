import Foundation

/// Budget for NAS/cloud auto-save copies (`saveEligible == true`). User file imports are never LRU-evicted.
enum ImportSavePolicy {
    private static let budgetKey = "import.save.budget.bytes"
    private static let legacyBudgetKey = "import.cache.budget.bytes"
    private static let wifiOnlyKey = "import.save.wifiOnly"
    private static let legacyWifiOnlyKey = "import.cache.wifiOnly"
    /// Default 2 GiB.
    static var budgetBytes: Int64 {
        get {
            migrateDefaultsIfNeeded()
            let stored = UserDefaults.standard.object(forKey: budgetKey) as? NSNumber
            return stored?.int64Value ?? (2 * 1024 * 1024 * 1024)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: budgetKey)
        }
    }

    static var wifiOnlyAutoSave: Bool {
        get {
            migrateDefaultsIfNeeded()
            return UserDefaults.standard.object(forKey: wifiOnlyKey) as? Bool ?? true
        }
        set { UserDefaults.standard.set(newValue, forKey: wifiOnlyKey) }
    }

    private static func migrateDefaultsIfNeeded() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: budgetKey) == nil, let legacy = defaults.object(forKey: legacyBudgetKey) {
            defaults.set(legacy, forKey: budgetKey)
        }
        if defaults.object(forKey: wifiOnlyKey) == nil, let legacy = defaults.object(forKey: legacyWifiOnlyKey) {
            defaults.set(legacy, forKey: wifiOnlyKey)
        }
    }
}

enum SaveFolderMigration {
    static func migrateDirectory(from legacy: URL, to current: URL) {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: legacy.path),
              !fileManager.fileExists(atPath: current.path)
        else { return }
        try? fileManager.moveItem(at: legacy, to: current)
    }
}
