//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

public protocol MessageWaiter {
    func waitForFetchingAndProcessingImpl(stages: MessageWaiterStages) async throws(CancellationError)
}

extension MessageWaiter {
    public func waitForFetchingAndProcessing(
        stages: MessageWaiterStages = [.messageFetcher, .messageProcessor, .groupMessageProcessor],
    ) async throws(CancellationError) {
        try await waitForFetchingAndProcessingImpl(stages: stages)
    }
}

public struct MessageWaiterStages: OptionSet {
    public var rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let messageFetcher = Self(rawValue: 1 << 0)
    public static let messageProcessor = Self(rawValue: 1 << 1)
    public static let groupMessageProcessor = Self(rawValue: 1 << 2)
}

#if TESTABLE_BUILD

struct MockMessageWaiter: MessageWaiter {
    func waitForFetchingAndProcessingImpl(stages: MessageWaiterStages) async throws(CancellationError) {
    }
}

#endif
