//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import LibSignalClient
import XCTest

@testable import SignalServiceKit

final class GroupProfileKeySharingTest: SSKBaseTest {
    private let localAci = LocalIdentifiers.forUnitTests.aci
    private let otherAci = Aci.constantForTesting("00000000-0000-4000-8000-000000000CCC")

    override func setUp() {
        super.setUp()
        write { tx in
            let manager = DependenciesBridge.shared.registrationStateChangeManager
            (manager as! RegistrationStateChangeManagerImpl).registerForTests(
                localIdentifiers: .forUnitTests,
                tx: tx,
            )
        }
    }

    private func insertGroupThread(
        isSharingProfile: Bool,
        tx: DBWriteTransaction,
    ) -> TSGroupThread {
        let groupThread = try! GroupManager.createGroupForTests(
            members: [SignalServiceAddress(localAci), SignalServiceAddress(otherAci)],
            transaction: tx,
        )
        let profileManager = SSKEnvironment.shared.profileManagerRef
        var groupRecord = GroupStore().fetchGroup(forGroupIdData: groupThread.groupId, tx: tx)!
        if isSharingProfile {
            profileManager.addGroupToProfileWhitelist(
                &groupRecord,
                userProfileWriter: .localUser,
                tx: tx,
            )
        } else {
            _ = profileManager.removeGroupFromProfileWhitelist(
                &groupRecord,
                userProfileWriter: .localUser,
                tx: tx,
            )
        }
        return groupThread
    }

    // MARK: - GroupsV2ProfileKeyUpdater

    func testScheduleAllSkipsGroupsNotSharingProfile() {
        let (sharedGroup, unsharedGroup) = write { tx in
            return (
                insertGroupThread(isSharingProfile: true, tx: tx),
                insertGroupThread(isSharingProfile: false, tx: tx),
            )
        }

        write { tx in
            GroupsV2ProfileKeyUpdater().scheduleAllGroupsV2ForProfileKeyUpdate(transaction: tx)
        }

        read { tx in
            let keyValueStore = NewKeyValueStore(collection: "GroupsV2ProfileKeyUpdater")
            let scheduledKeys = Set(keyValueStore.fetchKeys(tx: tx))
            XCTAssertTrue(scheduledKeys.contains(sharedGroup.groupId.hexadecimalString))
            XCTAssertFalse(scheduledKeys.contains(unsharedGroup.groupId.hexadecimalString))
        }
    }

    // MARK: - GroupManager

    func testMutualGroupNotSharingProfileDoesNotCountAsHavingProfileKey() {
        write { tx in
            _ = insertGroupThread(isSharingProfile: false, tx: tx)
        }
        read { tx in
            XCTAssertFalse(GroupManager.hasGroupThreadWithProfileKey(
                otherMember: otherAci,
                localAci: localAci,
                tx: tx,
            ))
        }

        write { tx in
            _ = insertGroupThread(isSharingProfile: true, tx: tx)
        }
        read { tx in
            XCTAssertTrue(GroupManager.hasGroupThreadWithProfileKey(
                otherMember: otherAci,
                localAci: localAci,
                tx: tx,
            ))
        }
    }
}
