//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

/// Stores the result of `ReceiptCredential`-related operations, for donations.
public struct DonationReceiptCredentialResultStore {
    public enum Mode: CaseIterable {
        /// Refers to a one-time boost.
        case oneTimeBoost
        /// Refers to a recurring subscription that was started for the first time.
        case recurringSubscriptionInitiation
        /// Refers to a recurring subscription that automatically renewed.
        case recurringSubscriptionRenewal
    }

    private enum StoreConstants {
        static let errorCollection = "SubRecCredReqErrorStore"
        static let successCollection = "SubRecCredReqSuccessStore"

        static let oneTimeBoostKey = "oneTimeBoost"
        static let recurringSubscriptionInitiationKey = "recurringSubscriptionInitiation"
        static let recurringSubscriptionRenewalKey = "recurringSubscriptionRenewal"
    }

    private let errorKVStore: NewKeyValueStore
    private let successKVStore: NewKeyValueStore

    private let errorPresentationKVStore: NewKeyValueStore
    private let successPresentationKVStore: NewKeyValueStore

    init() {
        errorKVStore = NewKeyValueStore(collection: StoreConstants.errorCollection)
        successKVStore = NewKeyValueStore(collection: StoreConstants.successCollection)

        errorPresentationKVStore = NewKeyValueStore(collection: "SubRecCredReqErrorPresStore")
        successPresentationKVStore = NewKeyValueStore(collection: "SubRecCredReqSuccessPresStore")
    }

    private func key(mode: Mode) -> String {
        switch mode {
        case .oneTimeBoost: return StoreConstants.oneTimeBoostKey
        case .recurringSubscriptionInitiation: return StoreConstants.recurringSubscriptionInitiationKey
        case .recurringSubscriptionRenewal: return StoreConstants.recurringSubscriptionRenewalKey
        }
    }

    // MARK: -

    public func getRequestErrorForAnyRecurringSubscription(
        tx: DBReadTransaction,
    ) -> DonationReceiptCredentialRequestError? {
        if
            let initiationError = getRequestError(
                errorMode: .recurringSubscriptionInitiation,
                tx: tx,
            )
        {
            return initiationError
        } else if
            let renewalError = getRequestError(
                errorMode: .recurringSubscriptionRenewal,
                tx: tx,
            )
        {
            return renewalError
        }

        return nil
    }

    public func getRequestError(
        errorMode: Mode,
        tx: DBReadTransaction,
    ) -> DonationReceiptCredentialRequestError? {
        return try? errorKVStore.fetchJSONAsValue(
            DonationReceiptCredentialRequestError.self,
            forKey: key(mode: errorMode),
            tx: tx,
        )
    }

    // MARK: -

    public func setRequestError(
        error: DonationReceiptCredentialRequestError,
        errorMode: Mode,
        tx: DBWriteTransaction,
    ) {
        let modeKey = key(mode: errorMode)
        errorKVStore.writeValueAsJSON(error, forKey: modeKey, tx: tx)

        // Setting a new error means we haven't presented it, either.
        errorPresentationKVStore.removeValue(forKey: modeKey, tx: tx)
    }

    public func clearRequestErrorForAnyRecurringSubscription(tx: DBWriteTransaction) {
        clearRequestError(errorMode: .recurringSubscriptionInitiation, tx: tx)
        clearRequestError(errorMode: .recurringSubscriptionRenewal, tx: tx)
    }

    public func clearRequestError(errorMode: Mode, tx: DBWriteTransaction) {
        let modeKey = key(mode: errorMode)
        errorKVStore.removeValue(forKey: modeKey, tx: tx)

        // Clearing the error means we haven't presented it, either.
        errorPresentationKVStore.removeValue(forKey: modeKey, tx: tx)
    }

    // MARK: -

    public func getRedemptionSuccessForAnyRecurringSubscription(
        tx: DBReadTransaction,
    ) -> DonationReceiptCredentialRedemptionSuccess? {
        if
            let initiationSuccess = getRedemptionSuccess(
                successMode: .recurringSubscriptionInitiation,
                tx: tx,
            )
        {
            return initiationSuccess
        } else if
            let renewalSuccess = getRedemptionSuccess(
                successMode: .recurringSubscriptionRenewal,
                tx: tx,
            )
        {
            return renewalSuccess
        }

        return nil
    }

    public func getRedemptionSuccess(
        successMode: Mode,
        tx: DBReadTransaction,
    ) -> DonationReceiptCredentialRedemptionSuccess? {
        return try? successKVStore.fetchJSONAsValue(
            DonationReceiptCredentialRedemptionSuccess.self,
            forKey: key(mode: successMode),
            tx: tx,
        )
    }

    // MARK: -

    public func setRedemptionSuccess(
        success: DonationReceiptCredentialRedemptionSuccess,
        successMode: Mode,
        tx: DBWriteTransaction,
    ) {
        let modeKey = key(mode: successMode)
        successKVStore.writeValueAsJSON(success, forKey: modeKey, tx: tx)

        // Setting a new success means we haven't presented it, either.
        successPresentationKVStore.removeValue(forKey: modeKey, tx: tx)
    }

    public func clearRedemptionSuccessForAnyRecurringSubscription(tx: DBWriteTransaction) {
        clearRedemptionSuccess(successMode: .recurringSubscriptionInitiation, tx: tx)
        clearRedemptionSuccess(successMode: .recurringSubscriptionRenewal, tx: tx)
    }

    public func clearRedemptionSuccess(
        successMode: Mode,
        tx: DBWriteTransaction,
    ) {
        let modeKey = key(mode: successMode)
        successKVStore.removeValue(forKey: modeKey, tx: tx)

        // Clearing the success means we haven't presented it, either.
        successPresentationKVStore.removeValue(forKey: modeKey, tx: tx)
    }

    // MARK: -

    public func hasPresentedError(errorMode: Mode, tx: DBReadTransaction) -> Bool {
        return errorPresentationKVStore.fetchValue(
            Bool.self,
            forKey: key(mode: errorMode),
            tx: tx,
        ) ?? false
    }

    public func setHasPresentedError(errorMode: Mode, tx: DBWriteTransaction) {
        errorPresentationKVStore.writeValue(
            true,
            forKey: key(mode: errorMode),
            tx: tx,
        )
    }

    public func hasPresentedSuccess(successMode: Mode, tx: DBReadTransaction) -> Bool {
        return successPresentationKVStore.fetchValue(
            Bool.self,
            forKey: key(mode: successMode),
            tx: tx,
        ) ?? false
    }

    public func setHasPresentedSuccess(successMode: Mode, tx: DBWriteTransaction) {
        successPresentationKVStore.writeValue(
            true,
            forKey: key(mode: successMode),
            tx: tx,
        )
    }
}
