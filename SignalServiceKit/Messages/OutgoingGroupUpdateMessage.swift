//
// Copyright 2022 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient

/// An outgoing group v2 update.
final class OutgoingGroupUpdateMessage: TransientOutgoingMessage {
    override class var supportsSecureCoding: Bool { true }

    required init?(coder: NSCoder) {
        self.isDeletingAccount = coder.decodeObject(of: NSNumber.self, forKey: "isDeletingAccount")?.boolValue ?? false
        self.isUpdateUrgent = coder.decodeObject(of: NSNumber.self, forKey: "isUpdateUrgent")?.boolValue ?? false
        self.dataDeletionRequest = Self.decodeDataDeletionRequest(coder: coder)
        super.init(coder: coder)
    }

    override func encode(with coder: NSCoder) {
        super.encode(with: coder)
        coder.encode(NSNumber(value: self.isDeletingAccount), forKey: "isDeletingAccount")
        coder.encode(NSNumber(value: self.isUpdateUrgent), forKey: "isUpdateUrgent")
        switch dataDeletionRequest {
        case .membersRemoved(let memberAcis):
            coder.encode(memberAcis.map { $0.rawUUID as NSUUID } as NSArray, forKey: "dataDeletionMemberAciUuids")
        case .groupTerminated:
            coder.encode(NSNumber(value: true), forKey: "dataDeletionTerminatesGroup")
        case nil:
            break
        }
    }

    private static func decodeDataDeletionRequest(coder: NSCoder) -> GroupDataDeletionRequest? {
        if coder.decodeObject(of: NSNumber.self, forKey: "dataDeletionTerminatesGroup")?.boolValue == true {
            return .groupTerminated
        }
        if let memberAciUuids = coder.decodeArrayOfObjects(ofClass: NSUUID.self, forKey: "dataDeletionMemberAciUuids") {
            return .membersRemoved(Set(memberAciUuids.map { Aci(fromUUID: $0 as UUID) }))
        }
        return nil
    }

    override var hash: Int {
        var hasher = Hasher()
        hasher.combine(super.hash)
        hasher.combine(isDeletingAccount)
        hasher.combine(isUpdateUrgent)
        hasher.combine(dataDeletionRequest)
        return hasher.finalize()
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let object = object as? Self else { return false }
        guard super.isEqual(object) else { return false }
        guard self.isDeletingAccount == object.isDeletingAccount else { return false }
        guard self.isUpdateUrgent == object.isUpdateUrgent else { return false }
        guard self.dataDeletionRequest == object.dataDeletionRequest else { return false }
        return true
    }

    private let isUpdateUrgent: Bool
    let isDeletingAccount: Bool

    /// The request for members to delete their group data, sent in
    /// `GroupContextV2.deleteData`.
    let dataDeletionRequest: GroupDataDeletionRequest?

    init(
        in thread: TSGroupThread,
        expiresInSeconds: UInt32 = 0,
        groupChangeProtoData: Data? = nil,
        additionalRecipients: some Sequence<ServiceId>,
        isUrgent: Bool = false,
        isDeletingAccount: Bool = false,
        dataDeletionRequest: GroupDataDeletionRequest? = nil,
        transaction: DBReadTransaction,
    ) {
        let builder: TSOutgoingMessageBuilder = .withDefaultValues(
            thread: thread,
            expiresInSeconds: expiresInSeconds,
            groupChangeProtoData: groupChangeProtoData,
        )
        self.isUpdateUrgent = isUrgent
        self.isDeletingAccount = isDeletingAccount
        self.dataDeletionRequest = dataDeletionRequest
        super.init(
            outgoingMessageWith: builder,
            additionalRecipients: additionalRecipients.map { ServiceIdObjC.wrapValue($0) },
            explicitRecipients: [],
            skippedRecipients: [],
            transaction: transaction,
        )
    }

    override var isUrgent: Bool { self.isUpdateUrgent }

    override func updateWithSendSuccess(tx: DBWriteTransaction) {
        super.updateWithSendSuccess(tx: tx)
        finishDeletingGroupDataIfNeeded(tx: tx)
    }

    override func updateWithAllSendingRecipientsMarkedAsFailed(
        error: (any Error)? = nil,
        transaction tx: DBWriteTransaction,
    ) {
        super.updateWithAllSendingRecipientsMarkedAsFailed(error: error, transaction: tx)
        finishDeletingGroupDataIfNeeded(tx: tx)
    }

    /// Ending a group with data deletion keeps its members until this update
    /// has been sent to them.
    private func finishDeletingGroupDataIfNeeded(tx: DBWriteTransaction) {
        guard
            dataDeletionRequest == .groupTerminated,
            let groupThread = TSThread.fetchViaCache(uniqueId: uniqueThreadId, transaction: tx) as? TSGroupThread
        else {
            return
        }
        DependenciesBridge.shared.groupDataDeletionManager.finishDeletingGroupData(groupThread: groupThread, tx: tx)
    }
}
