//
// Copyright 2022 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import LibSignalClient

public class SubscriptionConfigManager {
    public struct SubscriptionConfig {
        public let donation: DonationSubscriptionConfiguration
        public let backup: BackupSubscriptionConfiguration
    }

    /// The combined, persistable result of fetching product configuration and
    /// badges from the service.
    struct CachedConfig: Codable {
        enum PaymentMethod: String, Codable {
            case card
            case sepaDebit
            case ideal
            case payPal
        }

        /// Amounts are in the currency's minor units.
        struct CurrencyConfig: Codable {
            let minimum: UInt64
            let oneTimeAmounts: [UInt64: [UInt64]]
            let subscriptionAmounts: [UInt64: UInt64]
            let supportedPaymentMethods: [PaymentMethod]
        }

        /// Keyed by upper-cased currency code.
        let currencies: [Currency.Code: CurrencyConfig]
        let badgesByLevel: [UInt64: ProfileBadge]
        /// In EUR minor units.
        let sepaMaximumEuros: UInt64
        let backupStorageAllowanceBytesByLevel: [UInt64: UInt64]
        let backupFreeTierMediaDays: UInt32

        static func from(
            productConfig: PurchaseProductConfiguration,
            badges: [String: LibSignalClient.Badge],
        ) throws -> CachedConfig {
            var badgesByLevel = [UInt64: ProfileBadge]()
            for (level, levelConfig) in productConfig.badgeLevels {
                guard let badge = badges[levelConfig.badgeId] else {
                    Logger.warn("Missing badge \(levelConfig.badgeId) for level \(level)")
                    continue
                }
                badgesByLevel[level] = try ProfileBadge(
                    libSignalBadge: badge,
                    duration: levelConfig.badgeDuration,
                )
            }

            var currencies = [Currency.Code: CurrencyConfig]()
            for (currencyCode, currencyConfig) in productConfig.currencies {
                currencies[currencyCode.uppercased()] = CurrencyConfig(
                    minimum: currencyConfig.minimum,
                    oneTimeAmounts: currencyConfig.oneTimeDonationAmounts,
                    subscriptionAmounts: currencyConfig.subscriptionAmounts,
                    supportedPaymentMethods: currencyConfig.supportedPaymentMethods.compactMap {
                        paymentMethod -> CachedConfig.PaymentMethod? in
                        switch paymentMethod {
                        case .card: return .card
                        case .sepaDebit: return .sepaDebit
                        case .ideal: return .ideal
                        case .payPal: return .payPal
                        case .googlePlayBilling,
                             .appleAppStore:
                            return nil
                        }
                    },
                )
            }

            return CachedConfig(
                currencies: currencies,
                badgesByLevel: badgesByLevel,
                sepaMaximumEuros: productConfig.sepaMaximumEuros,
                backupStorageAllowanceBytesByLevel: productConfig.backup.levels.mapValues {
                    $0.storageAllowanceBytes
                },
                backupFreeTierMediaDays: productConfig.backup.freeTierMediaDays,
            )
        }
    }

    private enum StoreKeys {
        static let cachedConfig = "cachedConfig"
        static let lastFetchDate = "lastFetchDate"
    }

    private let dateProvider: DateProvider
    private let db: DB
    private let kvStore: NewKeyValueStore
    private let serviceProvider: any ServiceProvider
    private let taskQueue: ConcurrentTaskQueue = ConcurrentTaskQueue(concurrentLimit: 1)

    init(
        dateProvider: @escaping DateProvider,
        db: DB,
        serviceProvider: any ServiceProvider,
    ) {
        self.dateProvider = dateProvider
        self.db = db
        self.kvStore = NewKeyValueStore(collection: "SubscriptionConfiguration")
        self.serviceProvider = serviceProvider
    }

    public func refresh() async throws -> SubscriptionConfig {
        return try await taskQueue.runWithThrowingTask {
            return try await _refresh()
        }
    }

    private func _refresh() async throws -> SubscriptionConfig {
        let productConfig = try await Retry.performWithBackoff(
            maxAttempts: 3,
            isRetryable: { $0.isNetworkFailureOrTimeout },
            block: {
                try await serviceProvider.withUnauthService(.subscriptions) {
                    try await $0.getPurchaseProductConfiguration()
                }
            },
        )

        let taggedBadges = try await Retry.performWithBackoff(
            maxAttempts: 3,
            isRetryable: { $0.isNetworkFailureOrTimeout },
            block: {
                try await serviceProvider.withAuthService(.remoteConfiguration) {
                    try await $0.getBadges(etag: nil)
                }
            },
        )

        guard let taggedBadges else {
            throw OWSAssertionError("Missing badges despite no etag!")
        }

        let cachedConfig = try CachedConfig.from(
            productConfig: productConfig,
            badges: taggedBadges.badges,
        )
        let donationConfig = try DonationSubscriptionConfiguration.from(cachedConfig: cachedConfig)
        let backupConfig = try BackupSubscriptionConfiguration.from(cachedConfig: cachedConfig)

        await db.awaitableWrite { tx in
            kvStore.writeValue(dateProvider(), forKey: StoreKeys.lastFetchDate, tx: tx)
            kvStore.writeValueAsJSON(cachedConfig, forKey: StoreKeys.cachedConfig, tx: tx)
        }

        return SubscriptionConfig(
            donation: donationConfig,
            backup: backupConfig,
        )
    }

    // MARK: Donations

    /// Returns a `DonationSubscriptionConfiguration` either fetched live from
    /// the service or cached on disk from a recent fetch.
    public func donationConfiguration() async throws -> DonationSubscriptionConfiguration {
        if
            let cachedConfig = db.read(block: { _cachedConfig(tx: $0) }),
            let donationConfig: DonationSubscriptionConfiguration = try? .from(cachedConfig: cachedConfig)
        {
            return donationConfig
        }

        return try await refresh().donation
    }

    // MARK: Backups

    /// Returns a `BackupSubscriptionConfiguration` either fetched live from
    /// the service or cached on disk from a recent fetch.
    public func backupConfiguration() async throws -> BackupSubscriptionConfiguration {
        if
            let cachedConfig = db.read(block: { _cachedConfig(tx: $0) }),
            let backupConfig: BackupSubscriptionConfiguration = try? .from(cachedConfig: cachedConfig)
        {
            return backupConfig
        }

        return try await refresh().backup
    }

    /// Returns a recently-fetched-and-cached `BackupSubscriptionConfiguration`
    /// if available, and default values otherwise.
    ///
    /// Useful for callers who need a synchronous, non-optional value. Callers
    /// may also call ``backupConfiguration()`` once out of the critical
    /// synchronous region, preferring that returned value if different.
    public func backupConfigurationOrDefault(tx: DBReadTransaction) -> BackupSubscriptionConfiguration {
        // It's always better to fall back on our last-fetched value than the
        // defaults, so check the cache ignoring TTL.
        if
            let cachedConfig = _cachedConfig(ttl: nil, tx: tx),
            let backupConfig: BackupSubscriptionConfiguration = try? .from(cachedConfig: cachedConfig)
        {
            return backupConfig
        }

        return BackupSubscriptionConfiguration(
            storageAllowanceBytes: 100_000_000_000,
            freeTierMediaDays: 45,
        )
    }

    /// The cached result of a previous configuration fetch.
    /// - Parameter ttl
    /// An optional "max age" of the cached value, after which it is ignored.
    private func _cachedConfig(
        ttl: TimeInterval? = .week,
        tx: DBReadTransaction,
    ) -> CachedConfig? {
        if
            let ttl,
            let lastFetchDate = kvStore.fetchValue(Date.self, forKey: StoreKeys.lastFetchDate, tx: tx),
            dateProvider().timeIntervalSince(lastFetchDate) > ttl
        {
            return nil
        }

        return try? kvStore.fetchJSONAsValue(CachedConfig.self, forKey: StoreKeys.cachedConfig, tx: tx)
    }
}

// MARK: -

/// Represents Backup subscription configuration fetched from the service.
public struct BackupSubscriptionConfiguration: Equatable {
    public let storageAllowanceBytes: UInt64
    public let freeTierMediaDays: UInt64

    public init(storageAllowanceBytes: UInt64, freeTierMediaDays: UInt64) {
        self.storageAllowanceBytes = storageAllowanceBytes
        self.freeTierMediaDays = freeTierMediaDays
    }

    static func from(
        cachedConfig: SubscriptionConfigManager.CachedConfig,
    ) throws -> BackupSubscriptionConfiguration {
        guard let storageAllowanceBytes = cachedConfig.backupStorageAllowanceBytesByLevel[201] else {
            throw OWSAssertionError("Missing Backup config for level 201!")
        }

        return BackupSubscriptionConfiguration(
            storageAllowanceBytes: storageAllowanceBytes,
            freeTierMediaDays: UInt64(cachedConfig.backupFreeTierMediaDays),
        )
    }
}

// MARK: -

/// Represents donation configuration information fetched from the service,
/// such as preset donation levels and badge information.
public struct DonationSubscriptionConfiguration {
    public struct BoostConfiguration {
        public let level: UInt
        public let badge: ProfileBadge
        public let presetAmounts: [Currency.Code: DonationUtilities.Preset]
        public let minimumAmountsByCurrency: [Currency.Code: FiatMoney]

        /// The maximum donation amount allowed for SEPA debit transfers.
        public let maximumAmountViaSepa: FiatMoney
    }

    public struct GiftConfiguration {
        public let level: UInt
        public let badge: ProfileBadge
        public let presetAmount: [Currency.Code: FiatMoney]
    }

    public struct SubscriptionConfiguration {
        public let levels: [DonationSubscriptionLevel]
    }

    public struct PaymentMethodsConfiguration {
        public let supportedPaymentMethodsByCurrency: [Currency.Code: Set<DonationPaymentMethod>]
    }

    public let boost: BoostConfiguration
    public let gift: GiftConfiguration
    public let subscription: SubscriptionConfiguration
    public let paymentMethods: PaymentMethodsConfiguration

    private init(
        boost: BoostConfiguration,
        gift: GiftConfiguration,
        subscription: SubscriptionConfiguration,
        paymentMethods: PaymentMethodsConfiguration,
    ) {
        self.boost = boost
        self.gift = gift
        self.subscription = subscription
        self.paymentMethods = paymentMethods
    }

    public var allProfileBadges: [ProfileBadge] {
        var result = [ProfileBadge]()
        result.append(boost.badge)
        result.append(gift.badge)
        result.append(contentsOf: subscription.levels.map { $0.badge })
        return result
    }

    /// Returns the subscription level matching the given raw level, if any.
    public func subscriptionLevel(forRawLevel rawLevel: UInt) -> DonationSubscriptionLevel? {
        return subscription.levels.first { $0.level == rawLevel }
    }

    // MARK: -

    static func from(cachedConfig: SubscriptionConfigManager.CachedConfig) throws -> Self {
        let levels: BadgedLevels = try parseLevels(cachedConfig: cachedConfig)
        let presetsByCurrency: PresetsByCurrency = try parsePresets(
            cachedConfig: cachedConfig,
            levels: levels,
        )
        let sepaBoostMaximum = makeMoney(minorUnits: cachedConfig.sepaMaximumEuros, currencyCode: "EUR")

        let boostConfig: BoostConfiguration = {
            let minimumAmountsByCurrency: [Currency.Code: FiatMoney] = presetsByCurrency.mapValues { $0.boost.minimum }
            let presetAmounts: [Currency.Code: DonationUtilities.Preset] = presetsByCurrency.reduce(
                into: [:],
                { partialResult, kv in
                    let (code, presets) = kv
                    partialResult[code] = DonationUtilities.Preset(
                        currencyCode: code,
                        amounts: presets.boost.presets,
                    )
                },
            )

            return BoostConfiguration(
                level: levels.boost.value,
                badge: levels.boost.badge,
                presetAmounts: presetAmounts,
                minimumAmountsByCurrency: minimumAmountsByCurrency,
                maximumAmountViaSepa: sepaBoostMaximum,
            )
        }()

        let giftConfig: GiftConfiguration = {
            let presetAmounts: [Currency.Code: FiatMoney] = presetsByCurrency.mapValues {
                $0.gift.preset
            }

            return GiftConfiguration(
                level: levels.gift.value,
                badge: levels.gift.badge,
                presetAmount: presetAmounts,
            )
        }()

        let subscriptionConfig: SubscriptionConfiguration = try {
            /// Query for the preset donation amounts for the given badged
            /// level. Throws if amounts are missing for this level.
            func makeSubscriptionLevel(fromBadgedLevel level: BadgedLevel) throws -> DonationSubscriptionLevel {
                let presetsByCurrencyForLevel: [Currency.Code: FiatMoney] = try presetsByCurrency.mapValues { presets in
                    guard let amountForLevel = presets.subscription.presetsByLevel[level.value] else {
                        throw OWSGenericError("Missing amount for subscription level \(level.value)!")
                    }

                    return amountForLevel
                }

                return DonationSubscriptionLevel(
                    level: level.value,
                    badge: level.badge,
                    amounts: presetsByCurrencyForLevel,
                )
            }

            let subscriptionLevels: [DonationSubscriptionLevel] = try levels.subscription
                .map { try makeSubscriptionLevel(fromBadgedLevel: $0) }
                .sorted()

            return SubscriptionConfiguration(levels: subscriptionLevels)
        }()

        let paymentMethodsConfig: PaymentMethodsConfiguration = {
            let supportedPaymentMethodsByCurrency: [Currency.Code: Set<DonationPaymentMethod>] = presetsByCurrency
                .mapValues { presets in
                    presets.supportedPaymentMethods
                }

            return PaymentMethodsConfiguration(supportedPaymentMethodsByCurrency: supportedPaymentMethodsByCurrency)
        }()

        return Self(
            boost: boostConfig,
            gift: giftConfig,
            subscription: subscriptionConfig,
            paymentMethods: paymentMethodsConfig,
        )
    }

    /// Converts an amount in the currency's minor units to a `FiatMoney`.
    private static func makeMoney(minorUnits: UInt64, currencyCode: Currency.Code) -> FiatMoney {
        let value = Decimal(minorUnits)
        if DonationUtilities.zeroDecimalCurrencyCodes.contains(currencyCode) {
            return FiatMoney(currencyCode: currencyCode, value: value)
        } else {
            return FiatMoney(currencyCode: currencyCode, value: value / 100)
        }
    }

    // MARK: - Parse levels

    private struct BadgedLevel {
        let value: UInt
        let badge: ProfileBadge
    }

    private struct BadgedLevels {
        let boost: BadgedLevel
        let gift: BadgedLevel
        let subscription: [BadgedLevel]
    }

    /// Boost and gift one-time donations have well-known levels and are
    /// expected. Any other levels are interpreted as subscription levels.
    private static func parseLevels(
        cachedConfig: SubscriptionConfigManager.CachedConfig,
    ) throws -> BadgedLevels {
        var badgesByLevel: [UInt: BadgedLevel] = [:]
        for (level, badge) in cachedConfig.badgesByLevel {
            badgesByLevel[UInt(level)] = BadgedLevel(value: UInt(level), badge: badge)
        }

        let boostLevel = UInt(OneTimeBadgeLevel.boostBadge.rawValue)
        guard let boostBadge = badgesByLevel.removeValue(forKey: boostLevel) else {
            throw OWSGenericError("Missing boost badge!")
        }

        let giftLevel = UInt(OneTimeBadgeLevel.giftBadge(.signalGift).rawValue)
        guard let giftBadge = badgesByLevel.removeValue(forKey: giftLevel) else {
            throw OWSGenericError("Missing gift badge!")
        }

        // Remaining levels are assumed to be subscriptions
        let subscriptionLevels = badgesByLevel

        return BadgedLevels(
            boost: boostBadge,
            gift: giftBadge,
            subscription: Array(subscriptionLevels.values),
        )
    }

    // MARK: - Parse presets

    private struct BoostPresets {
        let minimum: FiatMoney
        let presets: [FiatMoney]
    }

    private struct GiftPreset {
        let preset: FiatMoney
    }

    private struct SubscriptionPresets {
        let presetsByLevel: [UInt: FiatMoney]
    }

    private struct Presets {
        let boost: BoostPresets
        let gift: GiftPreset
        let subscription: SubscriptionPresets
        let supportedPaymentMethods: Set<DonationPaymentMethod>
    }

    private typealias PresetsByCurrency = [Currency.Code: Presets]

    private static func parsePresets(
        cachedConfig: SubscriptionConfigManager.CachedConfig,
        levels: BadgedLevels,
    ) throws -> PresetsByCurrency {
        var result = PresetsByCurrency()
        for (code, currencyConfig) in cachedConfig.currencies {
            func makeMoney(minorUnits: UInt64) -> FiatMoney {
                return Self.makeMoney(minorUnits: minorUnits, currencyCode: code)
            }

            guard
                let boostPresetAmounts = currencyConfig.oneTimeAmounts[UInt64(levels.boost.value)],
                !boostPresetAmounts.isEmpty
            else {
                throw OWSGenericError("Missing boost preset amounts!")
            }

            guard
                let giftPresetAmount = currencyConfig.oneTimeAmounts[UInt64(levels.gift.value)]?.first
            else {
                throw OWSGenericError("Missing gift preset amount!")
            }

            var subscriptionPresetsByLevel = [UInt: FiatMoney]()
            for (level, amount) in currencyConfig.subscriptionAmounts {
                subscriptionPresetsByLevel[UInt(level)] = makeMoney(minorUnits: amount)
            }

            var supportedPaymentMethods = Set<DonationPaymentMethod>()
            for paymentMethod in currencyConfig.supportedPaymentMethods {
                switch paymentMethod {
                case .card:
                    supportedPaymentMethods.formUnion([.applePay, .creditOrDebitCard])
                case .payPal:
                    supportedPaymentMethods.formUnion([.paypal])
                case .sepaDebit:
                    supportedPaymentMethods.formUnion([.sepa])
                case .ideal:
                    supportedPaymentMethods.formUnion([.ideal])
                }
            }

            result[code] = Presets(
                boost: BoostPresets(
                    minimum: makeMoney(minorUnits: currencyConfig.minimum),
                    presets: boostPresetAmounts.map { makeMoney(minorUnits: $0) },
                ),
                gift: GiftPreset(preset: makeMoney(minorUnits: giftPresetAmount)),
                subscription: SubscriptionPresets(presetsByLevel: subscriptionPresetsByLevel),
                supportedPaymentMethods: supportedPaymentMethods,
            )
        }

        return result
    }
}
