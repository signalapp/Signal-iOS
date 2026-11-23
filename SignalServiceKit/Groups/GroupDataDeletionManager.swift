//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

public import LibSignalClient

/// A request to delete group data as it arrived, before it's checked against
/// the group change it accompanies.
public struct ReceivedGroupDataDeletionRequest {
    let deleteData: SSKProtoGroupContextV2DeleteData
    let senderAci: Aci
}

/// A request, sent alongside a group change, for members to delete their group data.
public enum GroupDataDeletionRequest: Hashable {
    /// The removed members should delete their group data.
    case membersRemoved(Set<Aci>)
    /// Every member should delete their group data because the group ended.
    case groupTerminated

    /// Validates `received` against the change it arrived with. Returns nil
    /// if the request should be ignored.
    init?(
        received: ReceivedGroupDataDeletionRequest,
        changeAuthorAci: Aci?,
        oldGroupMembership: GroupMembership,
        removedAcis: Set<Aci>,
        terminatesGroup: Bool,
    ) {
        let senderAci = received.senderAci
        guard changeAuthorAci == senderAci else {
            Logger.warn("Ignoring data deletion request not sent by the change's author.")
            return nil
        }
        guard oldGroupMembership.isFullMemberAndAdministrator(senderAci) else {
            Logger.warn("Ignoring data deletion request from a non-admin.")
            return nil
        }
        let requestedMemberAcis: Set<Aci>
        do {
            requestedMemberAcis = Set(try received.deleteData.memberAcis.map { try Aci.parseFrom(serviceIdBinary: $0) })
        } catch {
            Logger.warn("Ignoring data deletion request with an invalid ACI.")
            return nil
        }
        // We do a subset check here because the protos technically support removing N people and only
        // requesting that M of them perform the deletion.
        guard requestedMemberAcis.isSubset(of: removedAcis) else {
            Logger.warn("Ignoring data deletion request for members the change doesn't remove.")
            return nil
        }
        if received.deleteData.terminate {
            guard terminatesGroup else {
                Logger.warn("Ignoring data deletion request for a change that doesn't end the group.")
                return nil
            }
            self = .groupTerminated
        } else if !requestedMemberAcis.isEmpty {
            self = .membersRemoved(requestedMemberAcis)
        } else {
            Logger.warn("Ignoring empty data deletion request.")
            return nil
        }
    }

    /// The request as sent in `GroupContextV2.deleteData`.
    var asProto: SSKProtoGroupContextV2DeleteData {
        let builder = SSKProtoGroupContextV2DeleteData.builder()
        switch self {
        case .membersRemoved(let memberAcis):
            builder.setMemberAcis(memberAcis.map(\.serviceIdBinary))
        case .groupTerminated:
            builder.setTerminate(true)
        }
        return builder.buildInfallibly()
    }
}

/// A manager that can delete group data.
public protocol GroupDataDeletionManager {
    /// Deletes the group's content on this device from before `preservedInteraction`,
    /// and clears the group's info down to its title. Interactions are deleted
    /// asynchronously as there may be a lot of them.
    ///
    /// The members are kept. When an admin ends a group with data deletion,
    /// the admin needs the member list until the update has been sent to every
    /// member. `finishDeletingGroupData` removes them and exists
    /// as a place where other finalization could occur. It is fine to call `finishDeletingGroupData`
    /// immediately after calling `beginDeletingGroupData` in other scenarios.
    func beginDeletingGroupData(
        groupThread: TSGroupThread,
        preservedInteraction: TSInteraction,
        localIdentifiers: LocalIdentifiers,
        tx: DBWriteTransaction,
    )

    /// Finalizes group data deletion by deleting the members of the group. Should be called
    /// after `beginDeletingGroupData`. Group messages that are being deleted in the
    /// background may still be deleting at this point.
    func finishDeletingGroupData(groupThread: TSGroupThread, tx: DBWriteTransaction)
}

final class GroupDataDeletionManagerImpl: GroupDataDeletionManager {
    private let bulkDeleteInteractionJobQueue: BulkDeleteInteractionJobQueue
    private let threadDeletionManager: any ThreadDeletionManager

    init(
        bulkDeleteInteractionJobQueue: BulkDeleteInteractionJobQueue,
        threadDeletionManager: any ThreadDeletionManager,
    ) {
        self.bulkDeleteInteractionJobQueue = bulkDeleteInteractionJobQueue
        self.threadDeletionManager = threadDeletionManager
    }

    func beginDeletingGroupData(
        groupThread: TSGroupThread,
        preservedInteraction: TSInteraction,
        localIdentifiers: LocalIdentifiers,
        tx: DBWriteTransaction,
    ) {
        guard
            preservedInteraction.uniqueThreadId == groupThread.uniqueId,
            let preservedInteractionRowId = preservedInteraction.sqliteRowId
        else {
            owsFailDebug("Preserved interaction isn't saved in \(groupThread.logString).")
            return
        }

        Logger.info("Deleting group data in \(groupThread.logString) before interaction \(preservedInteractionRowId).")

        bulkDeleteInteractionJobQueue.addJob(
            anchorMessageRowId: preservedInteractionRowId - 1,
            isFullThreadDelete: false,
            threadUniqueId: groupThread.uniqueId,
            tx: tx,
        )

        threadDeletionManager.removeAssociatedContent(
            thread: groupThread,
            keepingNotificationForMessageId: preservedInteraction.uniqueId,
            localIdentifiers: localIdentifiers,
            tx: tx,
        )

        clearGroupModel(groupThread: groupThread, tx: tx)
    }

    func finishDeletingGroupData(groupThread: TSGroupThread, tx: DBWriteTransaction) {
        guard
            let groupModel = groupThread.groupModel as? TSGroupModelV2,
            groupModel.isDeletedTombstone,
            !groupModel.groupMembership.allMembersOfAnyKind.isEmpty
        else {
            return
        }

        Logger.info("Removing the members kept after deleting group data in \(groupThread.logString).")

        do {
            var builder = groupModel.asBuilder
            builder.groupMembership = GroupMembership()
            groupThread.update(with: try builder.buildAsV2(), transaction: tx)
        } catch {
            owsFailDebug("Couldn't remove the members of \(groupThread.logString): \(error)")
        }
    }

    private func clearGroupModel(groupThread: TSGroupThread, tx: DBWriteTransaction) {
        guard let groupModel = groupThread.groupModel as? TSGroupModelV2 else {
            owsFailDebug("Can't clear the group model of \(groupThread.logString).")
            return
        }

        do {
            var builder = groupModel.asBuilder
            builder.groupAccess = .defaultForV2
            builder.descriptionText = nil
            builder.avatarDataState = .missing
            builder.avatarUrlPath = nil
            builder.inviteLinkPassword = nil
            builder.isAnnouncementsOnly = false
            builder.addedByAddress = nil
            builder.isDeletedTombstone = true
            groupThread.update(with: try builder.buildAsV2(), transaction: tx)
        } catch {
            owsFailDebug("Couldn't clear the group model of \(groupThread.logString): \(error)")
        }
    }
}
