//
// Copyright 2020 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
public import LibSignalClient

public struct ChangedGroupModel {
    public let oldGroupModel: TSGroupModelV2
    public let newGroupModel: TSGroupModelV2
    // newDisappearingMessageToken is only set of DM state changed.
    public let newDisappearingMessageToken: DisappearingMessageToken?
    public let updateSource: GroupUpdateSource
    public let profileKeys: [Aci: Data]

    /// Associations between a PNI and ACI that we learned as a part of this
    /// group change.
    public let newlyLearnedPniToAciAssociations: [Pni: Aci]

    /// Whether we should update the last verified name hash because the local user changed it.
    public let shouldUpdateLastVerifiedGroupNameHash: Bool

    /// A validated request to delete group data that accompanied this change.
    public let dataDeletionRequest: GroupDataDeletionRequest?

    public init(
        oldGroupModel: TSGroupModelV2,
        newGroupModel: TSGroupModelV2,
        newDisappearingMessageToken: DisappearingMessageToken?,
        updateSource: GroupUpdateSource,
        profileKeys: [Aci: Data],
        newlyLearnedPniToAciAssociations: [Pni: Aci],
        shouldUpdateLastVerifiedGroupNameHash: Bool,
        dataDeletionRequest: GroupDataDeletionRequest?,
    ) {
        self.oldGroupModel = oldGroupModel
        self.newGroupModel = newGroupModel
        self.newDisappearingMessageToken = newDisappearingMessageToken
        self.updateSource = updateSource
        self.profileKeys = profileKeys
        self.newlyLearnedPniToAciAssociations = newlyLearnedPniToAciAssociations
        self.shouldUpdateLastVerifiedGroupNameHash = shouldUpdateLastVerifiedGroupNameHash
        self.dataDeletionRequest = dataDeletionRequest
    }
}

// MARK: -

public class GroupsV2IncomingChanges {

    // GroupsV2IncomingChanges has one responsibility: applying incremental
    // changes to group models. It should exactly mimic the behavior
    // of the service. Applying these "diffs" allow us to do two things:
    //
    // * Update groups without the burden of contacting the service.
    // * Stay aligned with service state... mostly.
    //
    // We can always deviate due to a bug or due to new "change actions"
    // that the local client doesn't know about. We're not versioning
    // the changes so if we introduce a breaking changes to the "change
    // actions" we'll need to roll out support for the new actions
    // before they go live.
    //
    // This method applies a single set of "change actions" to a group
    // model, thereby deriving a new group model whose revision is
    // exactly 1 higher.
    class func applyChangesToGroupModel(
        groupThread: TSGroupThread,
        localIdentifiers: LocalIdentifiers,
        changeActionsProto: GroupsProtoGroupChangeActions,
        downloadedAvatars: GroupAvatarStateMap,
        options: TSGroupModelOptions,
        receivedDataDeletionRequest: ReceivedGroupDataDeletionRequest?,
    ) throws -> ChangedGroupModel {
        guard let oldGroupModel = groupThread.groupModel as? TSGroupModelV2 else {
            throw OWSAssertionError("Invalid group model.")
        }
        guard !oldGroupModel.requiresSnapshotForNextUpdate else {
            throw GroupsV2Error.cantApplyChangesWithoutSnapshot
        }
        let groupV2Params = try oldGroupModel.groupV2Params()
        let (updateSource, changeAuthor) = try changeActionsProto.updateSource(
            groupV2Params: groupV2Params,
            localIdentifiers: localIdentifiers,
        )
        guard let changeAuthor else {
            // Many change actions have author info, e.g. addedByUserID. But we can
            // safely assume that all actions in the "change actions" have the same author.
            throw OWSAssertionError("Missing changeAuthorUuid.")
        }

        let newRevision = changeActionsProto.revision
        guard newRevision == oldGroupModel.revision + 1 else {
            throw OWSAssertionError("Unexpected revision: \(newRevision) != \(oldGroupModel.revision + 1).")
        }

        var newGroupName: String? = oldGroupModel.groupName
        var newGroupDescription: String? = oldGroupModel.descriptionText
        var newAvatarDataState: TSGroupModel.AvatarDataState = oldGroupModel.avatarDataState
        var newAvatarUrlPath = oldGroupModel.avatarUrlPath
        var newInviteLinkPassword: Data? = oldGroupModel.inviteLinkPassword
        var newIsAnnouncementsOnly: Bool = oldGroupModel.isAnnouncementsOnly
        var didJustAddSelfViaGroupLink = false

        let oldGroupMembership = oldGroupModel.groupMembership
        var groupMembershipBuilder = oldGroupMembership.asBuilder

        let oldGroupAccess: GroupAccess = oldGroupModel.access
        var newMembersAccess = oldGroupAccess.members
        var newAttributesAccess = oldGroupAccess.attributes
        var newAddFromInviteLinkAccess = oldGroupAccess.addFromInviteLink
        var newMemberLabelsAccess = oldGroupAccess.memberLabels
        var newGroupTerminated = oldGroupModel.isTerminated

        if !oldGroupMembership.isMemberOfAnyKind(changeAuthor) {
            // Change author may have just added themself via a group invite link.
            Logger.warn("changeAuthor not a member of the group.")
        }
        let isChangeAuthorMember = oldGroupMembership.isFullMember(changeAuthor)
        let isChangeAuthorAdmin = oldGroupMembership.isFullMemberAndAdministrator(changeAuthor)
        let canAddMembers: Bool
        switch oldGroupAccess.members {
        case .unknown:
            canAddMembers = false
        case .member:
            canAddMembers = isChangeAuthorMember
        case .administrator:
            canAddMembers = isChangeAuthorAdmin
        case .any:
            // We no longer honor the "any" level.
            canAddMembers = false
        case .unsatisfiable:
            canAddMembers = false
        }
        let canRemoveMembers = isChangeAuthorAdmin
        let canModifyRoles = isChangeAuthorAdmin
        let canEditAttributes: Bool
        switch oldGroupAccess.attributes {
        case .unknown:
            canEditAttributes = false
        case .member:
            canEditAttributes = isChangeAuthorMember
        case .administrator:
            canEditAttributes = isChangeAuthorAdmin
        case .any:
            // We no longer honor the "any" level.
            canEditAttributes = false
        case .unsatisfiable:
            canEditAttributes = false
        }
        let canEditAccess = isChangeAuthorAdmin
        let canEditInviteLinks = isChangeAuthorAdmin
        let canEditIsAnnouncementsOnly = isChangeAuthorAdmin

        // This client can learn of profile keys from parsing group state protos.
        // After parsing, we should fill in profileKeys in the profile manager.
        var profileKeys = [Aci: Data]()

        // We may learn that a PNI and ACI are associated while processing group
        // change protos.
        var newlyLearnedPniToAciAssociations = [Pni: Aci]()

        for action in changeActionsProto.addMembers {
            let didJoinFromInviteLink = action.joinFromInviteLink

            if !canAddMembers, !didJoinFromInviteLink {
                owsFailDebug("Cannot add members.")
            }

            guard let member = action.added else {
                throw OWSAssertionError("Missing member.")
            }
            guard let userId = member.userID else {
                throw OWSAssertionError("Missing userID.")
            }
            guard let role = TSGroupMemberRole.role(for: member.role) else {
                throw OWSAssertionError("Invalid role: \(member.role.rawValue)")
            }
            if role == .administrator, !isChangeAuthorAdmin {
                owsFailDebug("Only admins can add admins.")
            }

            // Some userIds/uuidCiphertexts can be validated by
            // the service. This is one.
            let aci = try groupV2Params.aci(for: userId)

            guard !oldGroupMembership.isFullMember(aci) else {
                throw OWSAssertionError("Invalid membership.")
            }
            groupMembershipBuilder.removeInvalidInvite(userId: userId)
            groupMembershipBuilder.remove(aci)
            groupMembershipBuilder.addFullMember(aci, role: role, didJoinFromInviteLink: didJoinFromInviteLink)

            if changeAuthor == localIdentifiers.aci, aci == localIdentifiers.aci {
                didJustAddSelfViaGroupLink = true
            }

            guard let profileKeyCiphertextData = member.profileKey else {
                throw OWSAssertionError("Missing profileKeyCiphertext.")
            }
            let profileKeyCiphertext = try ProfileKeyCiphertext(contents: profileKeyCiphertextData)
            let profileKey = try groupV2Params.profileKey(forProfileKeyCiphertext: profileKeyCiphertext, aci: aci)

            profileKeys[aci] = profileKey
        }

        var removedAcis = Set<Aci>()
        for action in changeActionsProto.deleteMembers {
            guard let userId = action.deletedUserID else {
                throw OWSAssertionError("Missing userID.")
            }
            // Some userIds/uuidCiphertexts can be validated by
            // the service. This is one.
            let aci = try groupV2Params.aci(for: userId)

            if !canRemoveMembers, aci != changeAuthor {
                // Admin can kick any member.
                // Any member can leave the group.
                owsFailDebug("Cannot kick member.")
            }
            if !oldGroupMembership.isFullMember(aci) {
                owsFailDebug("Invalid membership.")
            }
            groupMembershipBuilder.removeInvalidInvite(userId: userId)
            groupMembershipBuilder.remove(aci)
            groupMembershipBuilder.setMemberLabel(label: nil, aci: aci)
            removedAcis.insert(aci)
        }

        for action in changeActionsProto.modifyMemberRoles {
            if !canModifyRoles {
                owsFailDebug("Cannot modify member role.")
            }

            guard let userId = action.userID else {
                throw OWSAssertionError("Missing userID.")
            }
            let protoRole = action.role
            guard let role = TSGroupMemberRole.role(for: protoRole) else {
                throw OWSAssertionError("Invalid role: \(protoRole.rawValue)")
            }

            if !isChangeAuthorAdmin {
                owsFailDebug("Only admins can add admins (or resign as admin).")
            }

            // Some userIds/uuidCiphertexts can be validated by
            // the service. This is one.
            let aci = try groupV2Params.aci(for: userId)

            guard oldGroupMembership.isFullMember(aci) else {
                throw OWSAssertionError("Invalid membership.")
            }
            if oldGroupMembership.role(for: aci) == role {
                owsFailDebug("Member already has that role.")
            }
            groupMembershipBuilder.remove(aci)
            groupMembershipBuilder.addFullMember(aci, role: role)
        }

        for action in changeActionsProto.modifyMemberLabel {
            guard let userId = action.userID else {
                throw OWSAssertionError("Missing userID.")
            }

            let aci = try groupV2Params.aci(for: userId)

            var decryptedLabelString: String?
            if let encryptedLabelString = action.labelString {
                decryptedLabelString = try? groupV2Params.decryptMemberLabel(encryptedLabelString)
            }

            var decryptedLabelEmoji: String?
            if let encryptedLabelEmoji = action.labelEmoji {
                decryptedLabelEmoji = try? groupV2Params.decryptMemberLabelEmoji(encryptedLabelEmoji)
            }

            var memberLabel: MemberLabel?
            if !decryptedLabelString.isEmptyOrNil, let decryptedLabelString {
                memberLabel = MemberLabel(label: decryptedLabelString, labelEmoji: decryptedLabelEmoji)
            }
            groupMembershipBuilder.setMemberLabel(label: memberLabel, aci: aci)
        }

        for action in changeActionsProto.modifyMemberProfileKeys {
            let (aci, profileKey) = try {
                let props = try action.getAciProperties(groupV2Params: groupV2Params)
                return (props.aci, props.profileKey)
            }()

            guard oldGroupMembership.isFullMember(aci) else {
                throw OWSAssertionError("Attempting to modify profile key for ACI that is not a member!")
            }

            profileKeys[aci] = profileKey
        }

        for action in changeActionsProto.addPendingMembers {
            if !canAddMembers {
                owsFailDebug("Cannot invite member.")
            }

            guard let pendingMember = action.added else {
                throw OWSAssertionError("Missing pendingMember.")
            }
            guard let member = pendingMember.member else {
                throw OWSAssertionError("Missing member.")
            }
            guard let userId = member.userID else {
                throw OWSAssertionError("Missing userID.")
            }
            let protoRole = member.role
            guard let role = TSGroupMemberRole.role(for: protoRole) else {
                throw OWSAssertionError("Invalid role: \(protoRole.rawValue)")
            }
            guard let addedByUserId = pendingMember.addedByUserID else {
                throw OWSAssertionError("Group pending member missing addedByUserId.")
            }

            // Some userIds/uuidCiphertexts can be validated by
            // the service. This is one.
            let addedByAci = try groupV2Params.aci(for: addedByUserId)

            if role == .administrator, !isChangeAuthorAdmin {
                owsFailDebug("Only admins can add admins.")
            }
            if addedByAci != changeAuthor {
                owsFailDebug("Unexpected addedByAci.")
            }

            // Some userIds/uuidCiphertexts can be validated by
            // the service. This one cannot.  Therefore we need to
            // be robust to invalid ciphertexts.
            let serviceId: ServiceId
            do {
                serviceId = try groupV2Params.serviceId(for: userId)
            } catch {
                groupMembershipBuilder.addInvalidInvite(userId: userId, addedByUserId: addedByUserId)
                owsFailDebug("Error parsing uuid: \(error)")
                continue
            }
            guard !oldGroupMembership.isMemberOfAnyKind(serviceId) else {
                throw OWSAssertionError("Invalid membership.")
            }
            groupMembershipBuilder.removeInvalidInvite(userId: userId)
            groupMembershipBuilder.remove(serviceId)
            groupMembershipBuilder.addInvitedMember(serviceId, role: role, addedByAci: addedByAci)
        }

        for action in changeActionsProto.deletePendingMembers {
            guard let userId = action.deletedUserID else {
                throw OWSAssertionError("Missing userID.")
            }

            // DeletePendingMemberAction is used to remove invalid invites,
            // so uuid ciphertexts might be invalid.
            do {
                let serviceId = try groupV2Params.serviceId(for: userId)

                if !canRemoveMembers && serviceId != changeAuthor {
                    // Admin can revoke any invitation.
                    // The invitee can decline the invitation.
                    owsFailDebug("Cannot revoke invitation.")
                }

                guard
                    oldGroupMembership.hasInvalidInvite(forUserId: userId) ||
                    oldGroupMembership.isInvitedMember(serviceId)
                else {
                    throw OWSAssertionError("Invalid membership.")
                }
                groupMembershipBuilder.removeInvalidInvite(userId: userId)
                groupMembershipBuilder.remove(serviceId)
            } catch {
                if !canRemoveMembers {
                    // Admin can revoke any invitation.
                    owsFailDebug("Cannot revoke invitation.")
                }

                guard oldGroupMembership.hasInvalidInvite(forUserId: userId) else {
                    throw OWSAssertionError("Invalid membership.")
                }
                groupMembershipBuilder.removeInvalidInvite(userId: userId)
            }
        }

        for action in changeActionsProto.promotePendingMembers {
            let (aci, aciCiphertext, profileKey) = try {
                let props = try action.getAciProperties(groupV2Params: groupV2Params)
                return (props.aci, props.aciCiphertext, props.profileKey)
            }()

            guard oldGroupMembership.isInvitedMember(aci) else {
                throw OWSAssertionError("Attempting to promote ACI that is not currently invited!")
            }
            guard !oldGroupMembership.isFullMember(aci) else {
                throw OWSAssertionError("Attempting to promote ACI that is already a full member!")
            }
            guard let role = oldGroupMembership.role(for: aci) else {
                throw OWSAssertionError("Attempting to promote ACI, but missing invited role")
            }

            groupMembershipBuilder.removeInvalidInvite(userId: aciCiphertext)
            groupMembershipBuilder.remove(aci)
            groupMembershipBuilder.addFullMember(aci, role: role)

            if aci != changeAuthor {
                // Only the invitee can accept an invitation.
                owsFailDebug("Cannot accept the invitation.")
            }

            profileKeys[aci] = profileKey
        }

        for action in changeActionsProto.promotePniPendingMembers {
            let (aci, pni, pniCiphertext, profileKey) = try {
                let props = try action.getPniAndAciProperties(groupV2Params: groupV2Params)
                return (props.aci, props.pni, props.pniCiphertext, props.profileKey)
            }()

            guard
                oldGroupMembership.isInvitedMember(pni),
                let pniRole = oldGroupMembership.role(for: pni)
            else {
                throw OWSAssertionError("Attempting to promote PNI that was not previously an invited member or is missing role!")
            }

            // Clear the invited PNI from the membership...
            groupMembershipBuilder.removeInvalidInvite(userId: pniCiphertext)
            groupMembershipBuilder.remove(pni)

            // ...and ensure the ACI is a full member...
            if oldGroupMembership.isFullMember(aci) {
                owsFailDebug("Promoting PNI whose ACI is already a full member!")
            } else {
                groupMembershipBuilder.addFullMember(aci, role: pniRole)
            }

            // ...and hold onto the profile key...
            profileKeys[aci] = profileKey

            // ...and track the PNI -> ACI promotion.
            newlyLearnedPniToAciAssociations[pni] = aci
        }

        for action in changeActionsProto.addRequestingMembers {
            guard let requestingMember = action.added else {
                throw OWSAssertionError("Missing requestingMember.")
            }
            // Some userIds/uuidCiphertexts can be validated by
            // the service. This is one.
            guard let userId = requestingMember.userID else {
                throw OWSAssertionError("Missing userID.")
            }
            let aci = try groupV2Params.aci(for: userId)

            guard let profileKeyCiphertextData = requestingMember.profileKey else {
                throw OWSAssertionError("Missing profileKeyCiphertext.")
            }
            let profileKeyCiphertext = try ProfileKeyCiphertext(contents: profileKeyCiphertextData)
            let profileKey = try groupV2Params.profileKey(forProfileKeyCiphertext: profileKeyCiphertext, aci: aci)

            guard !oldGroupMembership.isMemberOfAnyKind(aci) else {
                throw OWSAssertionError("Invalid membership.")
            }
            groupMembershipBuilder.removeInvalidInvite(userId: userId)
            groupMembershipBuilder.remove(aci)
            groupMembershipBuilder.addRequestingMember(aci)

            profileKeys[aci] = profileKey
        }

        for action in changeActionsProto.deleteRequestingMembers {

            guard let userId = action.deletedUserID else {
                throw OWSAssertionError("Missing userID.")
            }
            // Some userIds/uuidCiphertexts can be validated by
            // the service. This is one.
            let aci = try groupV2Params.aci(for: userId)

            if !canRemoveMembers, aci != changeAuthor {
                owsFailDebug("Cannot remove members.")
            }

            guard oldGroupMembership.isMemberOfAnyKind(aci) else {
                throw OWSAssertionError("Invalid membership.")
            }

            groupMembershipBuilder.removeInvalidInvite(userId: userId)
            groupMembershipBuilder.remove(aci)
        }

        for action in changeActionsProto.promoteRequestingMembers {
            guard let userId = action.userID else {
                throw OWSAssertionError("Missing userID.")
            }
            // Some userIds/uuidCiphertexts can be validated by
            // the service. This is one.
            let aci = try groupV2Params.aci(for: userId)

            if oldGroupModel.isJoinRequestPlaceholder {
                // We can't check permissions using a placeholder.
            } else if !canAddMembers, aci != changeAuthor {
                owsFailDebug("Cannot add members.")
            }

            let protoRole = action.role
            guard let role = TSGroupMemberRole.role(for: protoRole) else {
                throw OWSAssertionError("Invalid role: \(protoRole.rawValue)")
            }

            guard oldGroupMembership.isRequestingMember(aci) else {
                throw OWSAssertionError("Invalid membership.")
            }
            groupMembershipBuilder.removeInvalidInvite(userId: userId)
            groupMembershipBuilder.remove(aci)
            groupMembershipBuilder.addFullMember(
                aci,
                role: role,
                didJoinFromAcceptedJoinRequest: true,
            )
        }

        for action in changeActionsProto.addBannedMembers {
            guard
                let userId = action.added?.userID,
                let bannedAtTimestamp = action.added?.bannedAtTimestamp
            else {
                throw OWSAssertionError("Invalid addBannedMember action")
            }

            let aci = try groupV2Params.aci(for: userId)

            groupMembershipBuilder.addBannedMember(aci, bannedAtTimestamp: bannedAtTimestamp)
        }

        for action in changeActionsProto.deleteBannedMembers {
            guard let userId = action.deletedUserID else {
                throw OWSAssertionError("Invalid deleteBannedMember action")
            }

            let aci = try groupV2Params.aci(for: userId)

            groupMembershipBuilder.removeBannedMember(aci)
        }

        var shouldUpdateLastVerifiedGroupNameHash = false
        if let action = changeActionsProto.modifyTitle {
            if !canEditAttributes {
                owsFailDebug("Cannot modify title.")
            }

            // Change clears or updates the group title.
            newGroupName = groupV2Params.decryptGroupName(action.title)

            if changeAuthor == localIdentifiers.aci {
                shouldUpdateLastVerifiedGroupNameHash = true
            }
        }

        if let action = changeActionsProto.modifyDescription {
            if !canEditAttributes {
                owsFailDebug("Cannot modify description.")
            }

            // Change clears or updates the group title.
            newGroupDescription = groupV2Params.decryptGroupDescription(action.descriptionBytes)
        }

        if let action = changeActionsProto.modifyAvatar {
            if !canEditAttributes {
                owsFailDebug("Cannot modify avatar.")
            }

            if
                let avatarUrl = action.avatar,
                !avatarUrl.isEmpty
            {
                newAvatarUrlPath = avatarUrl
                newAvatarDataState = downloadedAvatars.avatarDataState(for: avatarUrl) ?? .missing
            } else {
                newAvatarUrlPath = nil
                newAvatarDataState = .missing
            }
        }

        var newDisappearingMessageToken: DisappearingMessageToken?
        if let action = changeActionsProto.modifyDisappearingMessagesTimer {
            if !canEditAttributes {
                owsFailDebug("Cannot modify disappearing message timer.")
            }

            // If the timer blob is not populated or has zero duration,
            // disappearing messages should be disabled.
            newDisappearingMessageToken = groupV2Params.decryptDisappearingMessagesTimer(action.timer)
        }

        if let action = changeActionsProto.modifyAttributesAccess {
            if !canEditAccess {
                owsFailDebug("Cannot edit attributes access.")
            }

            let protoAccess = action.attributesAccess
            newAttributesAccess = GroupV2Access.access(forProtoAccess: protoAccess)

            if newAttributesAccess == .unknown {
                owsFailDebug("Unknown attributes access.")
            }
        }

        if let action = changeActionsProto.modifyMemberAccess {
            if !canEditAccess {
                owsFailDebug("Cannot edit member access.")
            }

            let protoAccess = action.membersAccess
            newMembersAccess = GroupV2Access.access(forProtoAccess: protoAccess)

            if newMembersAccess == .unknown {
                owsFailDebug("Unknown member access.")
            }
        }

        if let action = changeActionsProto.modifyMemberLabelAccess {
            if !canEditAccess {
                owsFailDebug("Cannot edit member label access")
            }

            let protoAccess = action.memberLabelAccess
            newMemberLabelsAccess = GroupV2Access.access(forProtoAccess: protoAccess)

            if newMemberLabelsAccess == .unknown {
                owsFailDebug("Unknown member label access.")
            }
        }

        if let action = changeActionsProto.modifyAddFromInviteLinkAccess {
            if !canEditInviteLinks {
                owsFailDebug("Cannot edit addFromInviteLink access.")
            }

            let protoAccess = action.addFromInviteLinkAccess
            newAddFromInviteLinkAccess = GroupV2Access.access(forProtoAccess: protoAccess)

            if newAddFromInviteLinkAccess == .unknown {
                owsFailDebug("Unknown addFromInviteLink access.")
            }
        }

        if let action = changeActionsProto.modifyInviteLinkPassword {
            if !canEditInviteLinks {
                owsFailDebug("Cannot modify inviteLinkPassword.")
            }

            // Change clears or updates the group inviteLinkPassword.
            newInviteLinkPassword = action.inviteLinkPassword
        }

        if let action = changeActionsProto.modifyAnnouncementsOnly {
            if !canEditIsAnnouncementsOnly {
                owsFailDebug("Cannot modify inviteLinkPassword.")
            }

            newIsAnnouncementsOnly = action.announcementsOnly
        }

        if changeActionsProto.terminateGroup != nil {
            if !isChangeAuthorAdmin {
                owsFailDebug("Cannot terminate group")
            }
            newGroupTerminated = true
        }

        let newGroupMembership = groupMembershipBuilder.build()
        let newGroupAccess = GroupAccess(members: newMembersAccess, attributes: newAttributesAccess, addFromInviteLink: newAddFromInviteLinkAccess, memberLabels: newMemberLabelsAccess)

        var builder = oldGroupModel.asBuilder
        builder.name = newGroupName
        builder.descriptionText = newGroupDescription
        builder.avatarDataState = newAvatarDataState
        builder.groupMembership = newGroupMembership
        builder.groupAccess = newGroupAccess
        builder.groupV2Revision = newRevision
        builder.avatarUrlPath = newAvatarUrlPath
        builder.inviteLinkPassword = newInviteLinkPassword
        builder.isAnnouncementsOnly = newIsAnnouncementsOnly
        builder.isTerminated = newGroupTerminated

        builder.didJustAddSelfViaGroupLink = didJustAddSelfViaGroupLink

        builder.apply(options: options)

        let newGroupModel = try builder.buildAsV2()

        let dataDeletionRequest = receivedDataDeletionRequest.flatMap {
            GroupDataDeletionRequest(
                received: $0,
                changeAuthorAci: changeAuthor as? Aci,
                oldGroupMembership: oldGroupMembership,
                removedAcis: removedAcis,
                terminatesGroup: changeActionsProto.terminateGroup != nil,
            )
        }

        return ChangedGroupModel(
            oldGroupModel: oldGroupModel,
            newGroupModel: newGroupModel,
            newDisappearingMessageToken: newDisappearingMessageToken,
            updateSource: updateSource,
            profileKeys: profileKeys,
            newlyLearnedPniToAciAssociations: newlyLearnedPniToAciAssociations,
            shouldUpdateLastVerifiedGroupNameHash: shouldUpdateLastVerifiedGroupNameHash,
            dataDeletionRequest: dataDeletionRequest,
        )
    }
}

// MARK: - HasAciAndProfileKey

private struct AciProperties {
    let aci: Aci
    let aciCiphertext: Data
    let profileKey: Data
}

private struct PniAndAciProperties {
    let pni: Pni
    let pniCiphertext: Data

    let aci: Aci
    let aciCiphertext: Data
    let profileKey: Data

    init(pni: Pni, pniCiphertext: Data, aciProperties: AciProperties) {
        self.pni = pni
        self.pniCiphertext = pniCiphertext
        self.aci = aciProperties.aci
        self.aciCiphertext = aciProperties.aciCiphertext
        self.profileKey = aciProperties.profileKey
    }
}

private protocol HasAciAndProfileKey {
    var userID: Data? { get }
    var profileKey: Data? { get }
    var presentation: Data? { get }
}

private protocol HasPniAndAciAndProfileKey: HasAciAndProfileKey {
    var pni: Data? { get }
}

extension GroupsProtoGroupChangeActionsModifyMemberProfileKeyAction: HasAciAndProfileKey {}
extension GroupsProtoGroupChangeActionsPromotePendingMemberAction: HasAciAndProfileKey {}
extension GroupsProtoGroupChangeActionsPromoteMemberPendingPniAciProfileKeyAction: HasPniAndAciAndProfileKey {}

private extension HasAciAndProfileKey {
    func getAciProperties(groupV2Params: GroupV2Params) throws -> AciProperties {
        if
            let aciCiphertext = userID,
            let profileKeyCiphertextData = profileKey
        {
            let aci = try groupV2Params.aci(for: aciCiphertext)

            let profileKeyCiphertext = try ProfileKeyCiphertext(contents: profileKeyCiphertextData)
            let profileKey = try groupV2Params.profileKey(forProfileKeyCiphertext: profileKeyCiphertext, aci: aci)

            return AciProperties(
                aci: aci,
                aciCiphertext: aciCiphertext,
                profileKey: profileKey,
            )
        } else if let presentationData = presentation {
            // We should only ever fall back to presentation data if a client
            // is parsing *old* group history, since the server has been writing
            // the properties required for the block above for a long time.

            let presentation = try ProfileKeyCredentialPresentation(contents: presentationData)
            let aciCiphertext = try presentation.getUuidCiphertext()
            let aci = try groupV2Params.aci(for: aciCiphertext)

            let profileKeyCiphertext = try presentation.getProfileKeyCiphertext()
            let profileKey = try groupV2Params.profileKey(forProfileKeyCiphertext: profileKeyCiphertext, aci: aci)

            return AciProperties(
                aci: aci,
                aciCiphertext: aciCiphertext.serialize(),
                profileKey: profileKey,
            )
        } else {
            throw OWSAssertionError("Malformed proto!")
        }
    }
}

private extension HasPniAndAciAndProfileKey {
    func getPniAndAciProperties(groupV2Params: GroupV2Params) throws -> PniAndAciProperties {
        let aciProperties = try getAciProperties(groupV2Params: groupV2Params)

        guard let pniCiphertext = pni else {
            throw OWSAssertionError("Malformed proto!")
        }

        guard let pni = try groupV2Params.serviceId(for: pniCiphertext) as? Pni else {
            throw ServiceIdError.wrongServiceIdKind
        }

        return PniAndAciProperties(
            pni: pni,
            pniCiphertext: pniCiphertext,
            aciProperties: aciProperties,
        )
    }
}
