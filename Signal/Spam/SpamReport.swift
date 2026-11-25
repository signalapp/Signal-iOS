//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient
import SignalServiceKit

struct SpamReport {
    let aci: Aci
    let serverGuids: Set<UUID>
    let reportingToken: SpamReportingToken?

    func submit(using serviceProvider: any ServiceProvider) async throws {
        Logger.info("reporting \(serverGuids.count) message(s) from \(aci) as spam (reportingToken? \(reportingToken != nil)")
        try await withThrowingTaskGroup(of: Void.self) { taskGroup in
            for guid in serverGuids {
                taskGroup.addTask {
                    try await serviceProvider.withAuthService(.messages) {
                        _ = try await $0.reportMessage(guid, from: aci, spamToken: reportingToken?.rawValue ?? Data())
                    }
                }
            }
            try await taskGroup.waitForAll()
        }
        Logger.info("reported \(serverGuids.count) message(s) from \(aci) as spam")
    }
}
