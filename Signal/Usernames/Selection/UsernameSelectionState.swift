//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import LibSignalClient
import SignalServiceKit

public struct UsernameSelectionViewControllerState {

    enum Mode {
        case settings
        case registration
    }

    /// Reserves the first available of the given username candidates.
    let reserveUsername: @MainActor (_ candidates: [LibSignalClient.Username]) async throws -> LibSignalClient.Username

    let confirmUsername: @MainActor (_ username: LibSignalClient.Username) async throws -> Void

    let updateUsername: @MainActor (_ username: LibSignalClient.Username) async throws -> Void

    /// If present, called when the user chooses not to add a username.
    let skip: (@MainActor () -> Void)?

    /// If the user is attempting to recover a corrupted username.
    let isAttemptingRecovery: Bool

    /// A pre-existing username this controller was seeded with.
    let existingUsername: UsernameComponents?

    let mode: Mode
}
