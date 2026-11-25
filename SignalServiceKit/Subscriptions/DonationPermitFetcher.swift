//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

public import LibSignalClient

/// Responsible for fetching `DonationPermit`s, which are an input to various
/// "donations" and "subscriptions" endpoints.
///
/// - Note
/// Despite the name `DonationPermit`, these are also a dependency for some APIs
/// consumed by Backups subscriptions.
public class DonationPermitFetcher {
    private let dateProvider: DateProvider
    private let logger: PrefixedLogger
    private let serviceProvider: any ServiceProvider
    private let taskQueue: ConcurrentTaskQueue

    // Must be accessed only while in taskQueue, for exclusivity.
    private var cachedPermits: [DonationPermit] = []

    public init(
        dateProvider: @escaping DateProvider,
        serviceProvider: any ServiceProvider,
    ) {
        self.dateProvider = dateProvider
        self.logger = PrefixedLogger(prefix: "[DPermit]")
        self.serviceProvider = serviceProvider
        self.taskQueue = ConcurrentTaskQueue(concurrentLimit: 1)
    }

    public func fetchDonationPermit() async throws -> DonationPermit {
        return try await taskQueue.runWithThrowingTask {
            try await _fetchDonationPermit()
        }
    }

    private func _fetchDonationPermit() async throws -> DonationPermit {
        let now = dateProvider()

        while let nextValidPermit = cachedPermits.popLast() {
            // Add an hour of fudge factor to the expiration
            if nextValidPermit.expiration > now.addingTimeInterval(.hour) {
                return nextValidPermit
            }
        }

        // If we get here, we've drained cachedPermits.

        var permits = try await serviceProvider.withAuthService(.donations) {
            return try await $0.createDonationPermits(
                requestContext: .forCount(count: 3),
                serverParams: TSConstants.serverPublicParams(),
            )
        }.map { DonationPermit(donationPermit: $0) }

        guard let lastPermit = permits.popLast() else {
            throw OWSAssertionError("Missing permits in response!", logger: logger)
        }

        cachedPermits = permits
        return lastPermit
    }
}

// MARK: -

public struct DonationPermit {
    public let serializedPermit: Data
    public let expiration: Date

    public init(donationPermit: LibSignalClient.DonationPermit) {
        self.init(
            serializedPermit: donationPermit.serialize(),
            expiration: donationPermit.expiration,
        )
    }

    init(serializedPermit: Data, expiration: Date) {
        self.serializedPermit = serializedPermit
        self.expiration = expiration
    }
}
