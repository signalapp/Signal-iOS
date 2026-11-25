//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import XCTest

final class SpamReportingTokenTest: XCTestCase {
    func testInit() {
        XCTAssertNil(SpamReportingToken.fromProtoValue(Data()))
        XCTAssertNotNil(SpamReportingToken.fromProtoValue(Data([1, 2, 3])))
    }
}
