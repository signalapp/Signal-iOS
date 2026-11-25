//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import GRDB
import LibSignalClient
import SignalServiceKit
import XCTest

final class SpamReportingTokenRecordTest: XCTestCase {
    func testRoundTrip() throws {
        let db = InMemoryDB()

        let sourceAci = Aci.randomForTesting()
        let spamReportingToken = SpamReportingToken(rawValue: Data([1, 2, 3]))

        try db.write { tx in
            let record = SpamReportingTokenRecord(
                sourceAci: sourceAci,
                spamReportingToken: spamReportingToken,
            )
            try record.insert(tx.database)
        }

        let loadedRecord = try db.read { tx in
            try SpamReportingTokenRecord.fetchOne(tx.database, key: sourceAci.rawUUID)!
        }
        XCTAssertEqual(loadedRecord.sourceAci, sourceAci)
        XCTAssertEqual(loadedRecord.spamReportingToken.rawValue, spamReportingToken.rawValue)
    }

    func testUpsert() throws {
        let db = InMemoryDB()

        let sourceAci1 = Aci.randomForTesting()
        let sourceAci2 = Aci.randomForTesting()
        let spamReportingToken1 = SpamReportingToken(rawValue: Data([1]))
        let spamReportingToken2 = SpamReportingToken(rawValue: Data([2]))

        db.write { tx in
            let recordsToUpsert: [SpamReportingTokenRecord] = [
                .init(sourceAci: sourceAci1, spamReportingToken: spamReportingToken1),
                .init(sourceAci: sourceAci2, spamReportingToken: spamReportingToken1),
                .init(sourceAci: sourceAci1, spamReportingToken: spamReportingToken2),
            ]
            for record in recordsToUpsert {
                record.upsert(tx: tx)
            }
        }

        let (tokenForUuid1, tokenForUuid2) = try db.read { tx in (
            try SpamReportingTokenRecord.fetchOne(tx.database, key: sourceAci1.rawUUID)?.spamReportingToken,
            try SpamReportingTokenRecord.fetchOne(tx.database, key: sourceAci2.rawUUID)?.spamReportingToken,
        ) }
        XCTAssertEqual(tokenForUuid1?.rawValue, spamReportingToken2.rawValue)
        XCTAssertEqual(tokenForUuid2?.rawValue, spamReportingToken1.rawValue)
    }
}
