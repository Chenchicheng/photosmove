import Foundation
import StoreKit
import SwiftUI

enum AppLanguage: String, CaseIterable, Identifiable {
    case system, chinese = "zh-Hans", english = "en"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: return AppLocalization.text("language_system", comment: "")
        case .chinese: return "简体中文"
        case .english: return "English"
        }
    }
}

enum AppLocalization {
    static let preferenceKey = "cleannnn.language"
    static let defaultLanguage = AppLanguage.english.rawValue

    static func resolve(_ preference: String?, preferred: [String]) -> String {
        switch preference.flatMap(AppLanguage.init(rawValue:)) {
        case .some(.system):
            return preferred.first?.lowercased().hasPrefix("zh") == true ? AppLanguage.chinese.rawValue : defaultLanguage
        case .some(let language):
            return language.rawValue
        case .none:
            return defaultLanguage
        }
    }

    static var languageID: String {
        resolve(UserDefaults.standard.string(forKey: preferenceKey),
                preferred: Locale.preferredLanguages)
    }
    static var locale: Locale { Locale(identifier: languageID) }

    static func text(_ key: String, comment: String) -> String {
        let bundle = Bundle.main.path(forResource: languageID, ofType: "lproj")
            .flatMap { Bundle(path: $0) } ?? Bundle.main
        return bundle.localizedString(forKey: key, value: nil, table: nil)
    }
}

enum TidyStyle {
    static let background = Color(red: 0.075, green: 0.073, blue: 0.065)
    static let surface = Color(red: 0.12, green: 0.115, blue: 0.10)
    static let cream = Color(red: 0.96, green: 0.93, blue: 0.86)
    static let gold = Color(red: 0.79, green: 0.60, blue: 0.24)
}

struct TidySheetHeader: View {
    let title: String
    let close: () -> Void
    var body: some View {
        HStack {
            Text(title).font(.headline).tracking(1)
            Spacer()
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .background(TidyStyle.cream.opacity(0.07), in: Circle())
            }
            .accessibilityLabel(AppLocalization.text("stats_done", comment: ""))
        }
        .foregroundStyle(TidyStyle.cream)
    }
}

struct TidyPrimaryButton: ButtonStyle {
    var prominent = true
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18)
        configuration.label
            .font(.system(size: 16, weight: .semibold))
            .frame(maxWidth: .infinity).padding(.vertical, 17)
            .foregroundStyle(prominent ? TidyStyle.background : TidyStyle.cream)
            .background(prominent ? TidyStyle.gold : TidyStyle.surface, in: shape)
            .overlay { shape.strokeBorder(TidyStyle.gold.opacity(prominent ? 0 : 0.45)) }
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.35)
    }
}

struct ReviewAllowance: Codable {
    static let dailyLimit = 30
    var dayKey = ""
    var seen: Set<String> = []
    var restored: Set<String> = []

    private func key(for date: Date, calendar: Calendar) -> String {
        String(Int64(calendar.startOfDay(for: date).timeIntervalSince1970))
    }

    mutating func refresh(at date: Date = Date(), calendar: Calendar = .current) {
        let today = key(for: date, calendar: calendar)
        if dayKey != today { dayKey = today; seen = []; restored = [] }
    }

    func remaining(at date: Date = Date(), calendar: Calendar = .current) -> Int {
        dayKey == key(for: date, calendar: calendar) ? max(0, Self.dailyLimit - seen.count) : Self.dailyLimit
    }

    func canReview(_ id: String, at date: Date = Date(), calendar: Calendar = .current) -> Bool {
        dayKey != key(for: date, calendar: calendar) || seen.contains(id) || restored.contains(id) || remaining(at: date, calendar: calendar) > 0
    }

    mutating func record(_ id: String, at date: Date = Date(), calendar: Calendar = .current) -> Bool {
        refresh(at: date, calendar: calendar)
        if seen.contains(id) || restored.contains(id) { return true }
        guard seen.count < Self.dailyLimit else { return false }
        seen.insert(id)
        return true
    }
}

enum ProPlan: String, CaseIterable {
    case weekly, yearly, lifetime
    static let purchaseOptions: [ProPlan] = [.lifetime]
    var productID: String { "com.ccc.tidysync.pro.\(rawValue)" }
    var titleKey: String { "pro_\(rawValue)" }
    var periodKey: String { "pro_period_\(rawValue)" }
}

@MainActor
final class MembershipStore: ObservableObject {
    @Published private var entitlements: [String: StoreKit.Transaction] = [:]
    @Published private(set) var entitlementsLoaded = false
    private var entitlementRevision: UInt64 = 0
    private var entitlementRefresh: Task<Void, Never>?
    private var latestTransactions: [String: StoreKit.Transaction] = [:]
    private let diagnosticsQueue = DispatchQueue(label: "com.ccc.tidysync.entitlement-diagnostics", qos: .utility)
    @Published private(set) var allowance = ReviewAllowance()
    @Published private(set) var products: [Product] = []
    @Published private(set) var loadingProducts = false
    @Published private(set) var purchasing = false
    @Published var purchaseMessage = ""
    private var updates: Task<Void, Never>?
    private let allowanceKey = "tidysync.dailyReviewAllowance"

    init() {
        if let data = UserDefaults.standard.data(forKey: allowanceKey),
           let saved = try? JSONDecoder().decode(ReviewAllowance.self, from: data) {
            allowance = saved
        } else { allowance = ReviewAllowance() }
        refreshAllowance()
        updates = Task { [weak self] in
            await self?.refreshEntitlements()
            for await result in StoreKit.Transaction.updates {
                guard !Task.isCancelled else { break }
                if case .verified(let transaction) = result,
                   ProPlan.allCases.contains(where: { $0.productID == transaction.productID }) {
                    self?.accept(transaction)
                    await transaction.finish()
                    await self?.refreshEntitlements()
                }
            }
        }
    }

    deinit { updates?.cancel() }

    var remaining: Int { allowance.remaining() }
    var hasLegacySubscription: Bool {
        entitlements.values.contains { transaction in
            transaction.productID != ProPlan.lifetime.productID &&
            transaction.revocationDate == nil && !transaction.isUpgraded &&
            (transaction.expirationDate.map { $0 > Date() } ?? false)
        }
    }
    var hasPro: Bool {
        entitlements.values.contains { transaction in
            guard transaction.revocationDate == nil, !transaction.isUpgraded else { return false }
            if transaction.productID == ProPlan.lifetime.productID { return true }
            return transaction.expirationDate.map { $0 > Date() } ?? false
        }
    }

    private func accept(_ transaction: StoreKit.Transaction) {
        guard ProPlan.allCases.contains(where: { $0.productID == transaction.productID }) else { return }
        entitlementRevision &+= 1
        entitlements[transaction.productID] = transaction
        if hasPro { entitlementsLoaded = true }
        saveEntitlementDiagnostics(reason: "verified-transaction")
    }

    func recordUndo(_ id: String) {
        var next = allowance
        next.refresh()
        next.restored.insert(id)
        allowance = next
        saveAllowance()
    }

    func refreshAllowance() {
        var next = allowance
        next.refresh()
        allowance = next
        saveAllowance()
    }

    func canReview(_ id: String) -> Bool { hasPro || allowance.canReview(id) }

    @discardableResult
    func recordReview(_ id: String) -> Bool {
        if hasPro { return true }
        var next = allowance
        guard next.record(id) else { return false }
        if next.dayKey != allowance.dayKey || next.seen != allowance.seen {
            allowance = next
            saveAllowance()
        }
        return true
    }

    private func saveAllowance() {
        if let data = try? JSONEncoder().encode(allowance) {
            UserDefaults.standard.set(data, forKey: allowanceKey)
        }
    }

    func refreshEntitlements() async {
        if let pending = entitlementRefresh {
            await pending.value
            return
        }
        let pending = Task { [weak self] in
            guard let self else { return }
            await self.readEntitlements()
        }
        entitlementRefresh = pending
        await pending.value
        entitlementRefresh = nil
    }

    private func readEntitlements() async {
        while !Task.isCancelled {
            let revision = entitlementRevision
            var current: [String: StoreKit.Transaction] = [:]
            for await result in StoreKit.Transaction.currentEntitlements {
                guard case .verified(let transaction) = result,
                      ProPlan.allCases.contains(where: { $0.productID == transaction.productID }) else { continue }
                current[transaction.productID] = transaction
            }
            var latest: [String: StoreKit.Transaction] = [:]
            if current.isEmpty {
                for plan in ProPlan.allCases {
                    if let result = await StoreKit.Transaction.latest(for: plan.productID),
                       case .verified(let transaction) = result {
                        latest[plan.productID] = transaction
                    }
                }
            }
            guard revision == entitlementRevision else { continue }
            entitlements = current
            latestTransactions = latest
            entitlementsLoaded = true
            saveEntitlementDiagnostics(reason: "entitlements-refreshed")
            return
        }
    }

    func saveEntitlementDiagnostics(reason: String) {
        let payload: [String: Any] = [
            "reason": reason, "checkedAt": Date().ISO8601Format(),
            "loaded": entitlementsLoaded, "hasPro": hasPro,
            "products": entitlements.values.map { transaction in
                ["productID": transaction.productID,
                 "expiresAt": transaction.expirationDate?.ISO8601Format() ?? "",
                 "revokedAt": transaction.revocationDate?.ISO8601Format() ?? "",
                 "upgraded": transaction.isUpgraded ? "true" : "false",
                 "environment": String(describing: transaction.environment)]
            },
            "latestTransactions": latestTransactions.values.map { transaction in
                ["productID": transaction.productID,
                 "purchasedAt": transaction.purchaseDate.ISO8601Format(),
                 "expiresAt": transaction.expirationDate?.ISO8601Format() ?? "",
                 "revokedAt": transaction.revocationDate?.ISO8601Format() ?? "",
                 "environment": String(describing: transaction.environment)]
            }
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: .sortedKeys) else { return }
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        diagnosticsQueue.async {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: directory.appendingPathComponent("membership-status.json"), options: .atomic)
        }
    }

    func loadProducts() async {
        guard !loadingProducts else { return }
        loadingProducts = true
        purchaseMessage = ""
        defer { loadingProducts = false }
        do {
            products = try await Product.products(for: ProPlan.purchaseOptions.map(\.productID))
            if products.count != ProPlan.purchaseOptions.count { purchaseMessage = AppLocalization.text("pro_products_unavailable", comment: "") }
        } catch { purchaseMessage = error.localizedDescription }
    }

    func product(for plan: ProPlan) -> Product? { products.first { $0.id == plan.productID } }

    func purchase(_ product: Product) async {
        guard !purchasing, ProPlan.purchaseOptions.contains(where: { $0.productID == product.id }),
              product.type == .nonConsumable else { return }
        purchasing = true
        purchaseMessage = ""
        defer { purchasing = false }
        do {
            switch try await product.purchase() {
            case .success(let result):
                guard case .verified(let transaction) = result else {
                    purchaseMessage = AppLocalization.text("pro_verification_failed", comment: "")
                    return
                }
                accept(transaction)
                await transaction.finish()
                await refreshEntitlements()
            case .pending: purchaseMessage = AppLocalization.text("pro_purchase_pending", comment: "")
            case .userCancelled: break
            @unknown default: purchaseMessage = AppLocalization.text("pro_purchase_unknown", comment: "")
            }
        } catch { purchaseMessage = error.localizedDescription }
    }

    func restore() async {
        guard !purchasing else { return }
        purchasing = true
        purchaseMessage = ""
        defer { purchasing = false }
        do {
            try await AppStore.sync()
            await refreshEntitlements()
            if !hasPro { purchaseMessage = AppLocalization.text("pro_nothing_to_restore", comment: "") }
        } catch { purchaseMessage = error.localizedDescription }
    }
}

struct MembershipSheet: View {
    @ObservedObject var membership: MembershipStore
    @Environment(\.dismiss) private var dismiss
    @State private var showPrivacy = false

    var body: some View {
        ZStack {
            TidyStyle.background.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    TidySheetHeader(title: "Cleannnn", close: { dismiss() })
                    VStack(alignment: .leading, spacing: 12) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 28, weight: .light))
                            .foregroundStyle(TidyStyle.gold)
                            .padding(.bottom, 8)
                        Text("Cleannnn Pro")
                            .font(.system(size: 36, weight: .light, design: .serif))
                        Text(AppLocalization.text("pro_design_subtitle", comment: ""))
                            .font(.subheadline)
                            .foregroundStyle(TidyStyle.cream.opacity(0.55))
                    }
                    if membership.hasPro {
                        Label(AppLocalization.text("pro_active", comment: ""), systemImage: "checkmark.seal.fill").foregroundStyle(TidyStyle.gold)
                    } else {
                        Text(String(format: AppLocalization.text("pro_free_remaining", comment: ""), membership.remaining))
                            .font(.caption)
                            .foregroundStyle(TidyStyle.cream.opacity(0.55))
                    }
                    VStack(alignment: .leading, spacing: 14) {
                        feature("infinity", "pro_feature_unlimited")
                        feature("line.3.horizontal.decrease.circle", "pro_feature_filters")
                    }
                    VStack(spacing: 12) {
                    ForEach(ProPlan.purchaseOptions, id: \.rawValue) { plan in
                        Button {
                            if let product = membership.product(for: plan) { Task { await membership.purchase(product) } }
                        } label: {
                            ViewThatFits(in: .horizontal) {
                                planLabel(plan, stacked: false)
                                planLabel(plan, stacked: true)
                            }
                            .foregroundStyle(TidyStyle.cream)
                            .padding(20)
                            .background(TidyStyle.gold.opacity(0.10), in: RoundedRectangle(cornerRadius: 22))
                            .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(TidyStyle.gold.opacity(0.5), lineWidth: 1))
                        }
                        .disabled(membership.product(for: plan) == nil || membership.purchasing)
                        .accessibilityIdentifier("purchase-" + plan.rawValue)
                    }
                    }
                    if membership.loadingProducts || membership.purchasing { ProgressView() }
                    if !membership.purchaseMessage.isEmpty {
                        Text(membership.purchaseMessage).font(.footnote).foregroundStyle(.secondary)
                        Button(AppLocalization.text("pro_retry", comment: "")) { Task { await membership.loadProducts() } }
                    }
                    Text(AppLocalization.text("pro_subscription_terms", comment: "")).font(.caption).foregroundStyle(TidyStyle.cream.opacity(0.4)).lineSpacing(4)
                    HStack {
                        Button(AppLocalization.text("pro_restore", comment: "")) { Task { await membership.restore() } }
                            .disabled(membership.purchasing)
                            .accessibilityIdentifier("restore-purchases")
                        Spacer()
                        Button(AppLocalization.text("pro_privacy", comment: "")) { showPrivacy = true }
                    }
                    .font(.footnote)
                    Link(AppLocalization.text("pro_terms", comment: ""), destination: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!)
                        .font(.footnote)
                    if membership.hasLegacySubscription {
                        Text(AppLocalization.text("pro_legacy_subscription_notice", comment: ""))
                            .font(.footnote).foregroundStyle(.secondary)
                        Link(AppLocalization.text("pro_manage", comment: ""), destination: URL(string: "https://apps.apple.com/account/subscriptions")!)
                            .font(.footnote)
                    }
                }
                .padding(26)
                .foregroundStyle(TidyStyle.cream)
            }
        }
        .tint(TidyStyle.gold)
        .preferredColorScheme(.dark)
        .task { await membership.loadProducts() }
        .sheet(isPresented: $showPrivacy) {
            ZStack {
                TidyStyle.background.ignoresSafeArea()
                VStack(spacing: 24) {
                    TidySheetHeader(title: AppLocalization.text("pro_privacy", comment: ""), close: { showPrivacy = false })
                    ScrollView { Text(AppLocalization.text("pro_privacy_text", comment: "")).font(.subheadline).lineSpacing(7).frame(maxWidth: .infinity, alignment: .leading) }
                }.padding(26).foregroundStyle(TidyStyle.cream)
            }
        }
    }

    private func feature(_ symbol: String, _ key: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).foregroundStyle(TidyStyle.gold).frame(width: 22)
            Text(AppLocalization.text(key, comment: "")).foregroundStyle(TidyStyle.cream.opacity(0.75))
        }.font(.subheadline)
    }

    @ViewBuilder
    private func planLabel(_ plan: ProPlan, stacked: Bool) -> some View {
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                             : AnyLayout(HStackLayout(spacing: 16))
        layout {
            HStack(spacing: 16) {
                Image(systemName: plan == .lifetime ? "infinity" : "arrow.triangle.2.circlepath")
                    .font(.system(size: 19, weight: .light))
                    .foregroundStyle(TidyStyle.gold)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 7) {
                    Text(AppLocalization.text(plan.titleKey, comment: ""))
                        .font(.system(size: 17, weight: .medium))
                    Text(AppLocalization.text(plan.periodKey, comment: ""))
                        .font(.caption).foregroundStyle(TidyStyle.cream.opacity(0.5))
                }
            }
            if !stacked { Spacer(minLength: 12) }
            if let product = membership.product(for: plan) {
                Text(product.displayPrice)
                    .font(.system(size: 25, weight: .light, design: .rounded))
                    .foregroundStyle(TidyStyle.gold)
            } else {
                Text(AppLocalization.text("pro_price_unavailable", comment: "")).font(.caption)
            }
        }
        .fixedSize(horizontal: !stacked, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
