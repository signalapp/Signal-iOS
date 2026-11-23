//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import LibSignalClient
import Testing

@testable import SignalServiceKit

struct GroupDataDeletionSendTests {
    private let memberAci = Aci.constantForTesting("00000000-0000-4000-8000-00000000000B")
    private let formerMemberAci = Aci.constantForTesting("00000000-0000-4000-8000-00000000000C")

    private func buildEndGroupChange(dataDeletionRequest: GroupDataDeletionRequest?) throws -> GroupsV2BuiltGroupChange {
        let groupModel = try TSGroupModelBuilder(secretParams: try GroupSecretParams.generate()).buildAsV2()
        let changes = try GroupsV2OutgoingChanges(for: groupModel)
        changes.setShouldTerminateGroup()
        if let dataDeletionRequest {
            changes.setDataDeletionRequest(dataDeletionRequest)
        }
        return try #require(try changes.buildGroupChangeProto(
            currentGroupModel: groupModel,
            currentDisappearingMessageToken: .disabledToken,
            localIdentifiers: .forUnitTests,
            profileKeyCredentials: [:],
            remoteConfig: RemoteConfig(clockSkew: 0, valueFlags: [:]),
        ))
    }

    @Test
    func endingGroupWithDataDeletionClearsMembership() throws {
        let builtChange = try buildEndGroupChange(dataDeletionRequest: .groupTerminated)

        #expect(builtChange.proto.terminateGroup?.shouldClearMembership == true)
        #expect(builtChange.dataDeletionRequest == .groupTerminated)
    }

    @Test
    func endingGroupWithoutDataDeletionKeepsMembership() throws {
        let builtChange = try buildEndGroupChange(dataDeletionRequest: nil)

        #expect(builtChange.proto.terminateGroup?.shouldClearMembership == false)
        #expect(builtChange.dataDeletionRequest == nil)
    }

    @Test
    func groupContextCarriesRemovalRequest() throws {
        let groupContext = GroupsV2Protos.buildGroupContextProto(
            masterKey: try GroupSecretParams.generate().getMasterKey(),
            revision: 1,
            groupChangeProtoData: nil,
            deleteData: GroupDataDeletionRequest.membersRemoved([memberAci]).asProto,
        )

        #expect(groupContext.deleteData?.memberAcis == [memberAci.serviceIdBinary])
        #expect(groupContext.deleteData?.terminate == false)
    }

    @Test
    func groupContextCarriesTerminationRequest() throws {
        let groupContext = GroupsV2Protos.buildGroupContextProto(
            masterKey: try GroupSecretParams.generate().getMasterKey(),
            revision: 1,
            groupChangeProtoData: nil,
            deleteData: GroupDataDeletionRequest.groupTerminated.asProto,
        )

        #expect(groupContext.deleteData?.memberAcis.isEmpty == true)
        #expect(groupContext.deleteData?.terminate == true)
    }

    // MARK: - Data deletion handling

    private enum Handling: Equatable {
        case noLocalDeletion
        case finishImmediately
        case finishAfterSendingUpdate
    }

    private func handling(_ dataDeletionHandling: GroupsV2Impl.DataDeletionHandling) -> Handling {
        switch dataDeletionHandling {
        case .noLocalDeletion: return .noLocalDeletion
        case .finishImmediately: return .finishImmediately
        case .finishAfterSendingUpdate: return .finishAfterSendingUpdate
        }
    }

    private func receivedHandling(_ request: GroupDataDeletionRequest) -> Handling {
        return handling(GroupsV2Impl.DataDeletionHandling(
            receivedRequest: ReceivedGroupDataDeletionRequest(deleteData: request.asProto, senderAci: memberAci),
            localAci: LocalIdentifiers.forUnitTests.aci,
        ))
    }

    @Test
    func endingGroupFinishesDeletionAfterSendingUpdate() {
        let localAci = LocalIdentifiers.forUnitTests.aci
        let dataDeletionHandling = GroupsV2Impl.DataDeletionHandling(
            localRequest: .groupTerminated,
            messageBehavior: .sendUpdateToOtherGroupMembers,
            localAci: localAci,
        )

        #expect(handling(dataDeletionHandling) == .finishAfterSendingUpdate)
        #expect(dataDeletionHandling.request.senderAci == localAci)
        #expect(dataDeletionHandling.request.deleteData.terminate)
    }

    @Test
    func removingMembersDoesNotDeleteLocally() {
        let dataDeletionHandling = GroupsV2Impl.DataDeletionHandling(
            localRequest: .membersRemoved([memberAci]),
            messageBehavior: .sendUpdateToOtherGroupMembers,
            localAci: LocalIdentifiers.forUnitTests.aci,
        )

        #expect(handling(dataDeletionHandling) == .noLocalDeletion)
        #expect(dataDeletionHandling.request.deleteData.memberAcis == [memberAci.serviceIdBinary])
    }

    @Test
    func receivedTerminationFinishesImmediately() {
        #expect(receivedHandling(.groupTerminated) == .finishImmediately)
    }

    @Test
    func receivedRemovalOfLocalUserFinishesImmediately() {
        #expect(receivedHandling(.membersRemoved([LocalIdentifiers.forUnitTests.aci])) == .finishImmediately)
    }

    @Test
    func receivedRemovalOfOtherMemberDoesNotDeleteLocally() {
        #expect(receivedHandling(.membersRemoved([formerMemberAci])) == .noLocalDeletion)
    }
}
