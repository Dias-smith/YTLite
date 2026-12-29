import Foundation
import StoreKit

/// App Store / Play product identifiers (create matching products in App Store Connect / Play Console).
enum VipProductID {
    static let monthly = "youlite.premium.month"
    static let yearly = "youlite.premium.year"
    static let lifetime = "Mixtube.lifetime.vip"
    static let all: [String] = [monthly, yearly, lifetime]
    /// Shown when StoreKit has not returned the lifetime product yet.
    static let lifetimePriceUSD: Decimal = Decimal(string: "19.99") ?? Decimal(1999) / Decimal(100)

    static func rank(_ id: String) -> Int {
        switch id {
        case yearly: return 0
        case monthly: return 1
        case lifetime: return 2
        default: return 99
        }
    }
}

/// StoreKit 2 VIP entitlement. Primary benefit today: ad-free.
@MainActor
final class VipStore: ObservableObject {
    static let shared = VipStore()

    @Published private(set) var isVipActive = false
    @Published private(set) var products: [Product] = []
    @Published private(set) var activeProductID: String?
    @Published private(set) var expirationDate: Date?
    @Published private(set) var isLoadingProducts = false
    @Published private(set) var isPurchasing = false
    @Published var lastErrorMessage: String?
    @Published private(set) var revision = 0
    /// First entitlement read of this process has finished.
    @Published private(set) var hasResolvedEntitlement = false
    /// Per-product intro eligibility (App Store introductory offers).
    @Published private(set) var introEligibleByProductID: [String: Bool] = [:]

    private var transactionListener: Task<Void, Never>?
    private var storefrontListener: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var loadProductsTask: Task<Void, Never>?
    private let debugForceKey = "debug_force_vip"
    private var lastLoggedStatusKey: String?
    private static let savedActiveKey = "vip.saved.active"
    private static let savedProductKey = "vip.saved.product"
    private static let savedExpiryKey = "vip.saved.expiry"
    private static let legacyActiveKey = "vip.cached.active"
    private static let legacyProductKey = "vip.cached.product"
    private static let legacyExpiryKey = "vip.cached.expiry"

    private init() {
        VipProbe.log("init")
        #if targetEnvironment(macCatalyst)
        // Website DMG Mac build: all VIP features unlocked; no StoreKit / ads.
        isVipActive = true
        hasResolvedEntitlement = true
        VipProbe.log("init.mac", "vip_forced=1 ads=off")
        #else
        restoreSavedEntitlement()
        transactionListener = Task { await listenForTransactions() }
        storefrontListener = Task { await listenForStorefront() }
        Task {
            await refresh()
            await loadProducts()
        }
        #endif
    }

    deinit {
        transactionListener?.cancel()
        storefrontListener?.cancel()
    }

    #if DEBUG
    var debugForceVip: Bool {
        get { UserDefaults.standard.bool(forKey: debugForceKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: debugForceKey)
            VipProbe.log("debug_force", "enabled=\(newValue)")
            applyEntitlementState()
        }
    }
    #endif

    func loadProducts() async {
        await loadProducts(forceRefresh: false)
    }

    /// `forceRefresh` waits out an in-flight fetch, then asks the App Store again.
    /// Paywall opens use this so a launch preload cannot leave yesterday's prices on screen.
    func loadProducts(forceRefresh: Bool) async {
        #if targetEnvironment(macCatalyst)
        products = []
        return
        #endif
        if let loadProductsTask {
            await loadProductsTask.value
            if !forceRefresh { return }
        }
        let task = Task { await self.performLoadProducts() }
        loadProductsTask = task
        await task.value
        if loadProductsTask == task {
            loadProductsTask = nil
        }
    }

    /// Re-fetch App Store prices / offers whenever the VIP paywall is shown.
    /// Saved entitlement and any preloaded products stay on screen while this runs.
    func reloadPricing() async {
        VipProbe.log("paywall.open")
        AppAnalytics.vipPaywallOpen()
        async let productsLoad: Void = loadProducts(forceRefresh: true)
        async let entitlement: Void = refresh()
        _ = await (productsLoad, entitlement)
    }

    func purchase(productID: String) async {
        if let product = products.first(where: { $0.id == productID }) {
            await purchase(product)
            return
        }
        await loadProducts()
        if let product = products.first(where: { $0.id == productID }) {
            await purchase(product)
            return
        }
        lastErrorMessage = L("vip.products_unavailable")
        VipProbe.log("purchase.miss", "product=\(productID)")
    }

    func purchase(_ product: Product) async {
        #if targetEnvironment(macCatalyst)
        return
        #endif
        isPurchasing = true
        defer { isPurchasing = false }
        VipProbe.log("purchase.start", "product=\(product.id)")
        AppAnalytics.vipPurchaseStart(productId: product.id)
        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                let transaction = try checkVerified(verification)
                VipProbe.log(
                    "purchase.success",
                    "product=\(transaction.productID) " +
                        "expires=\(transaction.expirationDate.map { ISO8601DateFormatter().string(from: $0) } ?? "nil")"
                )
                AppAnalytics.vipPurchaseSuccess(productId: transaction.productID)
                await transaction.finish()
                await refresh()
                lastErrorMessage = nil
            case .userCancelled:
                VipProbe.log("purchase.cancel", "product=\(product.id)")
                AppAnalytics.vipPurchaseCancel(productId: product.id)
            case .pending:
                lastErrorMessage = L("vip.purchase_pending")
                VipProbe.log("purchase.pending", "product=\(product.id)")
                AppAnalytics.vipPurchasePending(productId: product.id)
            @unknown default:
                VipProbe.log("purchase.unknown", "product=\(product.id)")
            }
        } catch {
            lastErrorMessage = error.localizedDescription
            VipProbe.log("purchase.fail", "product=\(product.id) error=\(error.localizedDescription)")
            AppAnalytics.vipPurchaseFail(productId: product.id, error: error.localizedDescription)
        }
    }

    func restorePurchases() async {
        #if targetEnvironment(macCatalyst)
        isVipActive = true
        hasResolvedEntitlement = true
        return
        #endif
        isPurchasing = true
        defer { isPurchasing = false }
        VipProbe.log("restore.start")
        do {
            try await AppStore.sync()
            await refresh()
            lastErrorMessage = nil
            VipProbe.log(
                "restore.ok",
                "active=\(isVipActive) product=\(activeProductID ?? "nil")"
            )
            AppAnalytics.vipRestore(ok: true)
        } catch {
            lastErrorMessage = error.localizedDescription
            VipProbe.log("restore.fail", error.localizedDescription)
            AppAnalytics.vipRestore(ok: false, error: error.localizedDescription)
        }
    }

    func refresh() async {
        #if targetEnvironment(macCatalyst)
        isVipActive = true
        hasResolvedEntitlement = true
        activeProductID = nil
        expirationDate = nil
        revision += 1
        VipProbe.log("entitlement.refresh.ok", "mac_forced_vip=1")
        return
        #endif
        if let refreshTask {
            await refreshTask.value
            return
        }
        let task = Task { await self.performRefresh() }
        refreshTask = task
        await task.value
        refreshTask = nil
    }

    private func performLoadProducts() async {
        isLoadingProducts = products.isEmpty
        defer { isLoadingProducts = false }
        VipProbe.log("products.load.start", "ids=\(VipProductID.all.joined(separator: ","))")
        do {
            let loaded = try await Product.products(for: VipProductID.all)
            // An empty reply is usually a transient StoreKit miss. Keep the last prices.
            if loaded.isEmpty, !products.isEmpty {
                VipProbe.log("products.load.empty", "keeping=\(products.count)")
                return
            }
            products = loaded.sorted { VipProductID.rank($0.id) < VipProductID.rank($1.id) }
            revision += 1
            lastErrorMessage = nil
            introEligibleByProductID = await Self.introEligibility(for: products)
            revision += 1
            let missing = VipProductID.all.filter { id in !products.contains(where: { $0.id == id }) }
            VipProbe.log(
                "products.load.ok",
                "count=\(products.count)" +
                    (missing.isEmpty ? "" : " missing=\(missing.joined(separator: ","))")
            )
        } catch {
            lastErrorMessage = error.localizedDescription
            VipProbe.log("products.load.fail", error.localizedDescription)
        }
    }

    private func performRefresh() async {
        VipProbe.log("entitlement.refresh.start")
        var activeID: String?
        var expiry: Date?
        var active = false

        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result else {
                VipProbe.log("entitlement.skip", "unverified")
                continue
            }
            guard VipProductID.all.contains(transaction.productID) else { continue }
            if transaction.productID == VipProductID.lifetime || transaction.expirationDate == nil {
                // Lifetime is a non-consumable. Keep it even if a subscription is also active.
                active = true
                activeID = transaction.productID
                expiry = nil
                continue
            }
            if activeID == VipProductID.lifetime { continue }
            if let expiration = transaction.expirationDate {
                if expiration > Date() {
                    active = true
                    activeID = transaction.productID
                    expiry = expiration
                } else {
                    VipProbe.log(
                        "entitlement.expired",
                        "product=\(transaction.productID) " +
                            "at=\(ISO8601DateFormatter().string(from: expiration))"
                    )
                }
            }
        }

        activeProductID = activeID
        expirationDate = expiry
        #if DEBUG
        let forced = debugForceVip
        isVipActive = active || forced
        #else
        let forced = false
        isVipActive = active
        #endif
        revision += 1
        let statusKey =
            "\(isVipActive)|\(activeID ?? "-")|\(expiry.map { Int($0.timeIntervalSince1970) } ?? 0)|forced=\(forced)"
        if statusKey != lastLoggedStatusKey {
            lastLoggedStatusKey = statusKey
            VipProbe.log(
                "entitlement.refresh.ok",
                "active=\(isVipActive) product=\(activeID ?? "nil") " +
                    "expires=\(expiry.map { ISO8601DateFormatter().string(from: $0) } ?? "nil")" +
                    (forced ? " debugForce=1" : "")
            )
            AppAnalytics.vipStatus(active: isVipActive, productId: activeID)
        } else {
            VipProbe.log("entitlement.refresh.ok", "unchanged active=\(isVipActive)")
        }
        hasResolvedEntitlement = true
        persistSavedEntitlement(active: active, productID: activeID, expiry: expiry)
        AdEligibility.refreshInventoryIfEligible()
        // VIP → free: start ads SDK if it was skipped at launch.
        if !isVipActive {
            Task { await AdBootstrap.startIfNeeded() }
        }
        ColdStartVipOffer.shared.consider()
    }

    /// Show the last StoreKit result immediately. Expiry is checked locally.
    private func restoreSavedEntitlement() {
        let defaults = UserDefaults.standard
        migrateSavedEntitlementKeysIfNeeded(defaults)
        guard defaults.object(forKey: Self.savedActiveKey) != nil else { return }
        let expiryInterval = defaults.double(forKey: Self.savedExpiryKey)
        let expiry = expiryInterval > 0 ? Date(timeIntervalSince1970: expiryInterval) : nil
        let savedActive = defaults.bool(forKey: Self.savedActiveKey)
        let stillActive = savedActive && (expiry == nil || expiry! > Date())
        isVipActive = stillActive
        activeProductID = stillActive ? defaults.string(forKey: Self.savedProductKey) : nil
        expirationDate = stillActive ? expiry : nil
        #if DEBUG
        if debugForceVip { isVipActive = true }
        #endif
        hasResolvedEntitlement = true
        revision += 1
        VipProbe.log(
            "entitlement.save",
            "active=\(isVipActive) product=\(activeProductID ?? "nil")"
        )
    }

    private func persistSavedEntitlement(active: Bool, productID: String?, expiry: Date?) {
        let defaults = UserDefaults.standard
        defaults.set(active, forKey: Self.savedActiveKey)
        defaults.set(productID, forKey: Self.savedProductKey)
        defaults.set(expiry?.timeIntervalSince1970 ?? 0, forKey: Self.savedExpiryKey)
    }

    private func migrateSavedEntitlementKeysIfNeeded(_ defaults: UserDefaults) {
        if defaults.object(forKey: Self.savedActiveKey) == nil,
           let legacy = defaults.object(forKey: Self.legacyActiveKey) {
            defaults.set(legacy, forKey: Self.savedActiveKey)
        }
        if defaults.object(forKey: Self.savedProductKey) == nil,
           let legacy = defaults.object(forKey: Self.legacyProductKey) {
            defaults.set(legacy, forKey: Self.savedProductKey)
        }
        if defaults.object(forKey: Self.savedExpiryKey) == nil,
           let legacy = defaults.object(forKey: Self.legacyExpiryKey) {
            defaults.set(legacy, forKey: Self.savedExpiryKey)
        }
    }

    private static func introEligibility(for products: [Product]) async -> [String: Bool] {
        await withTaskGroup(of: (String, Bool, String).self) { group in
            for product in products {
                group.addTask {
                    guard let subscription = product.subscription else {
                        return (product.id, false, "id=\(product.id) price=\(product.displayPrice) subscription=nil")
                    }
                    let eligible = await Product.SubscriptionInfo.isEligibleForIntroOffer(
                        for: subscription.subscriptionGroupID
                    )
                    let intro = subscription.introductoryOffer
                    let detail =
                        "id=\(product.id) price=\(product.displayPrice) " +
                        "intro=\(intro.map { "\($0.displayPrice)/\($0.paymentMode)" } ?? "nil") " +
                        "eligible=\(eligible)"
                    return (product.id, eligible, detail)
                }
            }
            var eligibility: [String: Bool] = [:]
            for await (id, eligible, detail) in group {
                eligibility[id] = eligible
                VipProbe.log("products.item", detail)
            }
            return eligibility
        }
    }

    private func applyEntitlementState() {
        Task { await refresh() }
    }

    private func listenForStorefront() async {
        var lastID = await Storefront.current?.id
        for await storefront in Storefront.updates {
            guard storefront.id != lastID else { continue }
            lastID = storefront.id
            VipProbe.log("storefront.change", "id=\(storefront.id)")
            await loadProducts(forceRefresh: true)
        }
    }

    private func listenForTransactions() async {
        VipProbe.log("transactions.listen")
        for await result in Transaction.updates {
            guard case .verified(let transaction) = result else {
                VipProbe.log("transactions.update", "unverified")
                continue
            }
            VipProbe.log(
                "transactions.update",
                "product=\(transaction.productID) " +
                    "expires=\(transaction.expirationDate.map { ISO8601DateFormatter().string(from: $0) } ?? "nil")"
            )
            await transaction.finish()
            await refresh()
        }
    }

    private func checkVerified<T>(_ result: VerificationResult<T>) throws -> T {
        switch result {
        case .unverified:
            VipProbe.log("verification.fail")
            throw StoreError.failedVerification
        case .verified(let safe):
            return safe
        }
    }

    private enum StoreError: Error {
        case failedVerification
    }
}

/// Local daily entitlements granted only after the rewarded callback fires.
@MainActor
final class RewardUnlockStore: ObservableObject {
    enum Feature: String {
        case editInfo = "edit_info"
        case themes
    }

    static let shared = RewardUnlockStore()

    @Published private(set) var revision = 0

    private init() {}

    func isUnlockedToday(_ feature: Feature) -> Bool {
        if VipStore.shared.isVipActive { return true }
        guard let date = UserDefaults.standard.object(forKey: key(for: feature)) as? Date else {
            return false
        }
        return Calendar.current.isDateInToday(date)
    }

    func unlockToday(_ feature: Feature) {
        UserDefaults.standard.set(Date(), forKey: key(for: feature))
        revision += 1
        AdProbe.log("reward.unlock", "feature=\(feature.rawValue) scope=today")
    }

    private func key(for feature: Feature) -> String {
        "ad_reward_unlock_\(feature.rawValue)_date"
    }
}
