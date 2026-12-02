//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import SignalServiceKit

struct RegistrationIdentity {
    let registrationId: UInt32
    let preKeyBundle: RegistrationPreKeyBundle
}
