//
// Copyright 2022 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import XCTest
@testable import SignalServiceKit

class SubscriptionChargeFailureTest: XCTestCase {
    typealias ChargeFailure = Subscription.ChargeFailure

    func testDecodeResponseBody() {
        let chargeFailure = ChargeFailure.decode(responseBody: Data(#"{"chargeFailure": {"code": "foo"}}"#.utf8))
        XCTAssertEqual(chargeFailure?.code, "foo")

        let strangeInputs = [#"{}"#, #"{"no code": "missing"}"#, #"{"code": 123}"#]
        for chargeFailureJson in strangeInputs {
            let chargeFailure = ChargeFailure.decode(responseBody: Data(#"{"chargeFailure": \#(chargeFailureJson)}"#.utf8))
            XCTAssertNotNil(chargeFailure)
            XCTAssertNil(chargeFailure?.code)
        }

        let missingInputs: [Data?] = [nil, Data(), Data(#"{}"#.utf8), Data(#"{"chargeFailure": null}"#.utf8)]
        for responseBody in missingInputs {
            XCTAssertNil(ChargeFailure.decode(responseBody: responseBody))
        }
    }
}

class SubscriptionTest: XCTestCase {
    let subscriptionDict: [String: Any] = {
        return [
            "level": 123,
            "currency": "USD",
            "amount": 500,
            "endOfCurrentPeriod": TimeInterval(1618881836),
            "active": true,
            "cancelAtPeriodEnd": false,
            "status": "active",
            "processor": "STRIPE",
            "paymentMethod": "CARD",
            "paymentProcessing": false,
        ]
    }()

    func testJsonInit() throws {
        let subscription = try Subscription(
            subscriptionDict: subscriptionDict,
            chargeFailure: nil,
        )

        XCTAssertEqual(subscription.level, 123)
        XCTAssertEqual(subscription.amount, FiatMoney(currencyCode: "USD", value: 5))
        XCTAssertEqual(subscription.endOfCurrentPeriod, Date(timeIntervalSince1970: 1618881836))
        XCTAssertTrue(subscription.active)
        XCTAssertFalse(subscription.cancelAtEndOfPeriod)
        XCTAssertEqual(subscription.status, .active)
        XCTAssertNil(subscription.chargeFailure)
    }

    func testJsonInitWithUnexpectedStatus() throws {
        var subscriptionDictWithUnexpectedStatus = subscriptionDict
        subscriptionDictWithUnexpectedStatus["status"] = "unexpected!!"

        let subscription = try Subscription(
            subscriptionDict: subscriptionDictWithUnexpectedStatus,
            chargeFailure: nil,
        )

        XCTAssertEqual(subscription.status, .unrecognized(rawValue: "unexpected!!"))
        XCTAssertNil(subscription.chargeFailure)
    }

    func testChargeFailure() throws {
        let subscription = try Subscription(
            subscriptionDict: subscriptionDict,
            chargeFailure: .decode(responseBody: Data(#"{"chargeFailure": {"code": "foo bar"}}"#.utf8)),
        )
        XCTAssertEqual(subscription.chargeFailure?.code, "foo bar")
    }
}

class BadgeIdsTest: XCTestCase {
    func testSubscriptionContains() {
        let testCases: [(String, Bool)] = [
            ("R_LOW", true),
            ("R_MED", true),
            ("R_HIGH", true),
            ("BOOST", false),
            ("GIFT", false),
            ("OTHER", false),
            ("", false),
        ]
        for (badgeId, shouldMatch) in testCases {
            XCTAssertEqual(SubscriptionBadgeIds.contains(badgeId), shouldMatch, "\(badgeId)")
        }
    }

    func testBoostContains() {
        let testCases: [(String, Bool)] = [
            ("R_LOW", false),
            ("R_MED", false),
            ("R_HIGH", false),
            ("BOOST", true),
            ("GIFT", false),
            ("OTHER", false),
            ("", false),
        ]
        for (badgeId, shouldMatch) in testCases {
            XCTAssertEqual(BoostBadgeIds.contains(badgeId), shouldMatch, "\(badgeId)")
        }
    }
}

// MARK: -

class DonationSubscriptionConfigurationTest: XCTestCase {
    private typealias CachedConfig = SubscriptionConfigManager.CachedConfig

    /// Amounts are in USD minor units.
    private enum CurrencyFixtures {
        static let minimumAmount: UInt64 = 500

        static let giftPresetAmount: UInt64 = 1000
        static let boostPresetAmounts: [UInt64] = [100, 200, 300]
        static let levelOneAmount: UInt64 = 500
        static let levelTwoAmount: UInt64 = 500

        static let supportedPaymentMethods: [CachedConfig.PaymentMethod] = [.card, .payPal]

        static func withDefaultValues(
            giftLevel: UInt? = LevelFixtures.giftLevel,
            boostLevel: UInt? = LevelFixtures.boostLevel,
            levelOne: UInt? = LevelFixtures.levelOne,
            levelTwo: UInt? = LevelFixtures.levelTwo,
        ) -> CachedConfig.CurrencyConfig {
            var oneTimeAmounts = [UInt64: [UInt64]]()
            if let giftLevel {
                oneTimeAmounts[UInt64(giftLevel)] = [giftPresetAmount]
            }
            if let boostLevel {
                oneTimeAmounts[UInt64(boostLevel)] = boostPresetAmounts
            }

            var subscriptionAmounts = [UInt64: UInt64]()
            if let levelOne {
                subscriptionAmounts[UInt64(levelOne)] = levelOneAmount
            }
            if let levelTwo {
                subscriptionAmounts[UInt64(levelTwo)] = levelTwoAmount
            }

            return CachedConfig.CurrencyConfig(
                minimum: minimumAmount,
                oneTimeAmounts: oneTimeAmounts,
                subscriptionAmounts: subscriptionAmounts,
                supportedPaymentMethods: supportedPaymentMethods,
            )
        }
    }

    private enum LevelFixtures {
        private static let badgeJson: [String: Any] = [
            "id": "test-badge-1",
            "category": "donor",
            "name": "Test Badge 1",
            "description": "First test badge",
            "sprites6": ["ldpi.png", "mdpi.png", "hdpi.png", "xhdpi.png", "xxhdpi.png", "xxxhdpi.png"],
        ]

        static let badge: ProfileBadge = try! ProfileBadge(jsonDictionary: badgeJson)

        static let giftLevel: UInt = 100
        static let boostLevel: UInt = 1
        static let levelOne: UInt = 500
        static let levelTwo: UInt = 1000

        static func withDefaultValues(
            levels: [UInt] = [
                giftLevel,
                boostLevel,
                levelOne,
                levelTwo,
            ],
        ) -> [UInt64: ProfileBadge] {
            levels.reduce(into: [:]) { partialResult, level in
                partialResult[UInt64(level)] = badge
            }
        }
    }

    private enum CachedConfigFixtures {
        static func withDefaultValues(
            currencyConfig: CachedConfig.CurrencyConfig = CurrencyFixtures.withDefaultValues(),
            badgesByLevel: [UInt64: ProfileBadge] = LevelFixtures.withDefaultValues(),
        ) -> CachedConfig {
            CachedConfig(
                currencies: ["USD": currencyConfig],
                badgesByLevel: badgesByLevel,
                sepaMaximumEuros: 1_000_000,
                backupStorageAllowanceBytesByLevel: [201: 100_000_000_000],
                backupFreeTierMediaDays: 45,
            )
        }
    }

    func testParseValidDonationConfig() throws {
        let config = try DonationSubscriptionConfiguration.from(
            cachedConfig: CachedConfigFixtures.withDefaultValues(),
        )

        XCTAssertEqual(config.boost.level, LevelFixtures.boostLevel)
        XCTAssertEqual(config.boost.badge, LevelFixtures.badge)
        XCTAssertEqual(config.boost.minimumAmountsByCurrency.usd, CurrencyFixtures.minimumAmount.asUsd)
        XCTAssertEqual(config.boost.presetAmounts.usd.amounts, CurrencyFixtures.boostPresetAmounts.map { $0.asUsd })
        XCTAssertEqual(config.boost.maximumAmountViaSepa, FiatMoney(currencyCode: "EUR", value: 10_000))

        XCTAssertEqual(config.gift.level, LevelFixtures.giftLevel)
        XCTAssertEqual(config.gift.badge, LevelFixtures.badge)
        XCTAssertEqual(config.gift.presetAmount.usd, CurrencyFixtures.giftPresetAmount.asUsd)

        let firstSubscriptionLevel = config.subscription.levels.first!
        XCTAssertEqual(firstSubscriptionLevel.level, LevelFixtures.levelOne)
        XCTAssertEqual(firstSubscriptionLevel.badge, LevelFixtures.badge)
        XCTAssertEqual(firstSubscriptionLevel.amounts.usd, CurrencyFixtures.levelOneAmount.asUsd)

        let secondSubscriptionLevel = config.subscription.levels.last!
        XCTAssertEqual(secondSubscriptionLevel.level, LevelFixtures.levelTwo)
        XCTAssertEqual(secondSubscriptionLevel.badge, LevelFixtures.badge)
        XCTAssertEqual(secondSubscriptionLevel.amounts.usd, CurrencyFixtures.levelTwoAmount.asUsd)

        XCTAssertEqual(config.paymentMethods.supportedPaymentMethodsByCurrency["USD"], [.paypal, .applePay, .creditOrDebitCard])
    }

    func testParseZeroDecimalCurrency() throws {
        let config = try DonationSubscriptionConfiguration.from(
            cachedConfig: CachedConfig(
                currencies: ["JPY": CurrencyFixtures.withDefaultValues()],
                badgesByLevel: LevelFixtures.withDefaultValues(),
                sepaMaximumEuros: 1_000_000,
                backupStorageAllowanceBytesByLevel: [:],
                backupFreeTierMediaDays: 45,
            ),
        )

        XCTAssertEqual(
            config.boost.minimumAmountsByCurrency["JPY"],
            FiatMoney(currencyCode: "JPY", value: Decimal(CurrencyFixtures.minimumAmount)),
        )
    }

    func testParseConfigMissingThings() {
        let missingBoost = CachedConfigFixtures.withDefaultValues(
            badgesByLevel: LevelFixtures.withDefaultValues(
                levels: [LevelFixtures.giftLevel, LevelFixtures.levelOne, LevelFixtures.levelTwo],
            ),
        )

        let missingGift = CachedConfigFixtures.withDefaultValues(
            badgesByLevel: LevelFixtures.withDefaultValues(
                levels: [LevelFixtures.boostLevel, LevelFixtures.levelOne, LevelFixtures.levelTwo],
            ),
        )

        let missingBoostLevel = CachedConfigFixtures.withDefaultValues(
            currencyConfig: CurrencyFixtures.withDefaultValues(
                boostLevel: nil,
            ),
        )

        let missingGiftLevel = CachedConfigFixtures.withDefaultValues(
            currencyConfig: CurrencyFixtures.withDefaultValues(
                giftLevel: nil,
            ),
        )

        let missingSubscriptionLevel = CachedConfigFixtures.withDefaultValues(
            currencyConfig: CurrencyFixtures.withDefaultValues(
                levelOne: nil,
            ),
        )

        XCTAssertThrowsError(try DonationSubscriptionConfiguration.from(cachedConfig: missingBoost))
        XCTAssertThrowsError(try DonationSubscriptionConfiguration.from(cachedConfig: missingGift))
        XCTAssertThrowsError(try DonationSubscriptionConfiguration.from(cachedConfig: missingBoostLevel))
        XCTAssertThrowsError(try DonationSubscriptionConfiguration.from(cachedConfig: missingGiftLevel))
        XCTAssertThrowsError(try DonationSubscriptionConfiguration.from(cachedConfig: missingSubscriptionLevel))
    }

    func testCachedConfigRoundTrip() throws {
        let cachedConfig = CachedConfigFixtures.withDefaultValues()
        let decoded = try JSONDecoder().decode(
            CachedConfig.self,
            from: try JSONEncoder().encode(cachedConfig),
        )

        let config = try DonationSubscriptionConfiguration.from(cachedConfig: decoded)
        XCTAssertEqual(config.boost.badge, LevelFixtures.badge)
        XCTAssertEqual(config.subscription.levels.count, 2)

        let backupConfig = try BackupSubscriptionConfiguration.from(cachedConfig: decoded)
        XCTAssertEqual(
            backupConfig,
            BackupSubscriptionConfiguration(storageAllowanceBytes: 100_000_000_000, freeTierMediaDays: 45),
        )
    }
}

private extension Dictionary where Key == Currency.Code {
    var usd: Value {
        self["USD"]!
    }
}

private extension UInt64 {
    /// Interprets `self` as USD minor units.
    var asUsd: FiatMoney {
        FiatMoney(currencyCode: "USD", value: Decimal(self) / 100)
    }
}
