//
// Copyright 2020 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import LibSignalClient
import SafariServices
import SignalServiceKit
import SignalUI

extension GroupViewHelper {

    // This group of member actions follow a similar pattern:
    //
    // * Show a confirmation alert.
    // * Present a modal activity indicator.
    // * Perform the action using a promise.
    // * Reload the group model and update the table content.
    @MainActor
    private func showMemberActionConfirmationActionSheet<T: ServiceId>(
        address: SignalServiceAddress,
        titleFormat: String,
        message: String?,
        actionTitle: String,
        updateDescription: String,
        updateBlock: @escaping (GroupSecretParams, T) async throws -> Void,
    ) {
        guard let actionBlock = memberActionBlock(address: address, updateDescription: updateDescription, updateBlock: updateBlock) else {
            return
        }
        presentMemberActionSheet(address: address, titleFormat: titleFormat, message: message, actions: [
            ActionSheetAction(title: actionTitle, style: .default, handler: { _ in actionBlock() }),
        ])
    }

    @MainActor
    private func presentMemberActionSheet(
        address: SignalServiceAddress,
        titleFormat: String,
        message: String?,
        actions: [ActionSheetAction],
    ) {
        guard let fromViewController else {
            return
        }
        let title = String.nonPluralLocalizedStringWithFormat(titleFormat, SSKEnvironment.shared.databaseStorageRef.read { tx in
            return SSKEnvironment.shared.contactManagerRef.displayName(for: address, tx: tx).resolvedValue()
        })
        let actionSheet = ActionSheetController(title: title, message: message)
        actions.forEach(actionSheet.addAction(_:))
        actionSheet.addAction(OWSActionSheets.cancelAction)
        fromViewController.presentActionSheet(actionSheet)
    }

    @MainActor
    private func memberActionBlock<T: ServiceId>(
        address: SignalServiceAddress,
        updateDescription: String,
        updateBlock: @escaping (GroupSecretParams, T) async throws -> Void,
    ) -> (@MainActor () -> Void)? {
        guard
            let fromViewController,
            let oldGroupModel = delegate?.currentGroupModel as? TSGroupModelV2,
            oldGroupModel.groupMembership.isMemberOfAnyKind(address),
            let serviceId = address.serviceId as? T
        else {
            GroupViewUtils.showUpdateErrorUI(error: OWSAssertionError("Invalid parameters for update: \(updateDescription)"))
            return nil
        }
        let secretParams = Result(catching: { try oldGroupModel.secretParams() })

        return { @MainActor [self] in
            GroupViewUtils.updateGroupWithActivityIndicator(
                fromViewController: fromViewController,
                updateBlock: { try await updateBlock(secretParams.get(), serviceId) },
                completion: { [weak self] in
                    self?.delegate?.groupViewHelperDidUpdateGroup()
                },
            )
        }
    }

    // MARK: - Make Group Admin

    func memberActionSheetCanMakeGroupAdmin(address: SignalServiceAddress) -> Bool {
        guard
            let groupThread = thread as? TSGroupThread,
            groupThread.isGroupV2Thread
        else {
            return false
        }
        guard let localAddress = DependenciesBridge.shared.tsAccountManager.localIdentifiersWithMaybeSneakyTransaction?.aciAddress else {
            owsFailDebug("Missing localAddress.")
            return false
        }
        let isLocalUserAdmin = groupThread.groupModel.groupMembership.isFullMemberAndAdministrator(localAddress)
        let groupMembership = groupThread.groupModel.groupMembership
        let canBecomeAdmin = (
            groupMembership.isFullMember(address) &&
                !groupMembership.isFullMemberAndAdministrator(address),
        )
        let isGroupEnded = (groupThread.groupModel as? TSGroupModelV2)?.isTerminated ?? false

        return canEditConversationMembership && isLocalUserAdmin && canBecomeAdmin && !isGroupEnded
    }

    @MainActor
    func memberActionSheetMakeGroupAdminWasSelected(address: SignalServiceAddress) {
        let titleFormat = OWSLocalizedString(
            "CONVERSATION_SETTINGS_MAKE_GROUP_ADMIN_TITLE_FORMAT",
            comment: "Format for title for 'make group admin' confirmation alert. Embeds {user to make an admin}.",
        )
        let actionTitle = OWSLocalizedString(
            "CONVERSATION_SETTINGS_MAKE_GROUP_ADMIN_BUTTON",
            comment: "Label for 'make group admin' button in conversation settings view.",
        )
        showMemberActionConfirmationActionSheet(
            address: address,
            titleFormat: titleFormat,
            message: nil,
            actionTitle: actionTitle,
            updateDescription: "Make group admin",
            updateBlock: { (secretParams, aci: Aci) in
                try await GroupManager.changeMemberRoleV2(secretParams: secretParams, aci: aci, role: .administrator)
            },
        )
    }

    // MARK: - Revoke Group Admin

    func memberActionSheetCanRevokeGroupAdmin(address: SignalServiceAddress) -> Bool {
        guard
            let groupThread = thread as? TSGroupThread,
            groupThread.isGroupV2Thread
        else {
            return false
        }
        guard let localAddress = DependenciesBridge.shared.tsAccountManager.localIdentifiersWithMaybeSneakyTransaction?.aciAddress else {
            owsFailDebug("Missing localAddress.")
            return false
        }
        let groupMembership = groupThread.groupModel.groupMembership
        let isLocalUserAdmin = groupMembership.isFullMemberAndAdministrator(localAddress)
        let canRevokeAdmin = groupMembership.isFullMemberAndAdministrator(address)
        return canEditConversationMembership && isLocalUserAdmin && canRevokeAdmin && !groupThread.isTerminatedGroup
    }

    @MainActor
    func memberActionSheetRevokeGroupAdminWasSelected(address: SignalServiceAddress, hasMemberLabel: Bool) {
        let titleFormat = OWSLocalizedString(
            "CONVERSATION_SETTINGS_REVOKE_GROUP_ADMIN_TITLE_FORMAT",
            comment: "Format for title for 'revoke group admin' confirmation alert. Embeds {user to revoke admin status from}.",
        )
        let actionTitle = OWSLocalizedString(
            "CONVERSATION_SETTINGS_REVOKE_GROUP_ADMIN_BUTTON",
            comment: "Label for 'revoke group admin' button in conversation settings view.",
        )

        var message: String?
        if
            hasMemberLabel,
            let groupModel = (thread as? TSGroupThread)?.groupModel as? TSGroupModelV2,
            groupModel.access.memberLabels == .administrator
        {
            message = OWSLocalizedString(
                "CONVERSATION_SETTINGS_REVOKE_GROUP_ADMIN_MESSAGE",
                comment: "Message for 'revoke group admin' confirmation alert.",
            )
        }

        showMemberActionConfirmationActionSheet(
            address: address,
            titleFormat: titleFormat,
            message: message,
            actionTitle: actionTitle,
            updateDescription: "Revoke group admin",
            updateBlock: { (secretParams, aci: Aci) in
                try await GroupManager.changeMemberRoleV2(secretParams: secretParams, aci: aci, role: .normal)
            },
        )
    }

    // MARK: - Remove From Group

    // This action can be used to remove members _or_ revoke invites.
    func canRemoveFromGroup(address: SignalServiceAddress) -> Bool {
        guard
            let groupThread = thread as? TSGroupThread,
            groupThread.isGroupV2Thread
        else {
            return false
        }
        guard let localAddress = DependenciesBridge.shared.tsAccountManager.localIdentifiersWithMaybeSneakyTransaction?.aciAddress else {
            owsFailDebug("Missing localAddress.")
            return false
        }
        // Only admins can kick out other members.
        let groupMembership = groupThread.groupModel.groupMembership
        let isLocalUserAdmin = groupMembership.isFullMemberAndAdministrator(localAddress)
        let isAddressInGroup = groupMembership.isMemberOfAnyKind(address)
        let isRemovalTargetLocalAdress = address.isLocalAddress
        let isGroupEnded = (groupThread.groupModel as? TSGroupModelV2)?.isTerminated ?? false

        return canEditConversationMembership && isLocalUserAdmin && isAddressInGroup && !isRemovalTargetLocalAdress && !isGroupEnded
    }

    @MainActor
    func presentRemoveFromGroupActionSheet(address: SignalServiceAddress) {
        let titleFormat = OWSLocalizedString(
            "CONVERSATION_SETTINGS_REMOVE_FROM_GROUP_TITLE_FORMAT",
            comment: "Format for title for 'remove from group' confirmation alert. Embeds {user to remove from the group}.",
        )

        if
            RemoteConfig.current.groupDataDeletionSend,
            let groupModel = delegate?.currentGroupModel as? TSGroupModelV2,
            let aci = address.aci,
            groupModel.groupMembership.isFullMember(aci)
        {
            guard
                let removeBlock = memberActionBlock(
                    address: address,
                    updateDescription: "Remove user from group",
                    updateBlock: Self.removeFromGroupUpdateBlock(requestDataDeletion: false),
                )
            else {
                return
            }
            presentMemberActionSheet(
                address: address,
                titleFormat: titleFormat,
                message: OWSLocalizedString(
                    "CONVERSATION_SETTINGS_REMOVE_FROM_GROUP_DESCRIPTION",
                    comment: "Description in the 'remove from group' confirmation alert.",
                ),
                actions: [
                    ActionSheetAction(
                        title: OWSLocalizedString(
                            "CONVERSATION_SETTINGS_REMOVE_FROM_GROUP_REMOVE_BUTTON",
                            comment: "Button in the 'remove from group' confirmation alert that removes the member without deleting their group messages.",
                        ),
                        style: .destructive,
                        handler: { _ in removeBlock() },
                    ),
                    ActionSheetAction(
                        title: Self.removeAndDeleteMessagesButtonTitle,
                        style: .destructive,
                        handler: { [self] _ in
                            if RemoteConfig.current.groupDataDeletionSkipCapabilityCheck {
                                presentRemoveAndDeleteMessagesConfirmation(address: address, groupModel: groupModel)
                            } else {
                                let canDeleteGroupData = DependenciesBridge.shared.db.read { tx in
                                    Self.canDeleteGroupData(aci: aci, tx: tx)
                                }
                                if canDeleteGroupData {
                                    presentRemoveAndDeleteMessagesConfirmation(address: address, groupModel: groupModel)
                                } else {
                                    presentDeleteMessagesUnavailableActionSheet(address: address)
                                }
                            }
                        },
                    ),
                ],
            )
        } else {
            let actionTitle = OWSLocalizedString(
                "CONVERSATION_SETTINGS_REMOVE_FROM_GROUP_BUTTON",
                comment: "Label for 'remove from group' button in conversation settings view.",
            )
            showMemberActionConfirmationActionSheet(
                address: address,
                titleFormat: titleFormat,
                message: nil,
                actionTitle: actionTitle,
                updateDescription: "Remove user from group",
                updateBlock: Self.removeFromGroupUpdateBlock(requestDataDeletion: false),
            )
        }
    }

    // MARK: - Remove and Delete Messages

    @MainActor
    private func presentRemoveAndDeleteMessagesConfirmation(address: SignalServiceAddress, groupModel: TSGroupModelV2) {
        guard
            let removeAndDeleteBlock = memberActionBlock(
                address: address,
                updateDescription: "Remove user from group and delete their group data",
                updateBlock: Self.removeFromGroupUpdateBlock(requestDataDeletion: true),
            )
        else {
            return
        }
        presentMemberActionSheet(
            address: address,
            titleFormat: OWSLocalizedString(
                "CONVERSATION_SETTINGS_REMOVE_AND_DELETE_MESSAGES_TITLE_FORMAT",
                comment: "Title for the confirmation alert shown before removing a member from a group and deleting the group's messages from their device. Embeds {{ member name }}.",
            ),
            message: String.nonPluralLocalizedStringWithFormat(
                OWSLocalizedString(
                    "CONVERSATION_SETTINGS_REMOVE_AND_DELETE_MESSAGES_DESCRIPTION_FORMAT",
                    comment: "Description in the confirmation alert shown before removing a member from a group and deleting the group's messages from their device. Embeds {{ group name }}.",
                ),
                groupModel.groupNameOrDefault,
            ),
            actions: [
                ActionSheetAction(
                    title: Self.removeAndDeleteMessagesButtonTitle,
                    style: .destructive,
                    handler: { _ in removeAndDeleteBlock() },
                ),
            ],
        )
    }

    // Can be deleted when RemoteConfig.groupDataDeletionSkipCapabilityCheck fully rolls out
    @MainActor
    private func presentDeleteMessagesUnavailableActionSheet(address: SignalServiceAddress) {
        guard
            let removeBlock = memberActionBlock(
                address: address,
                updateDescription: "Remove user from group",
                updateBlock: Self.removeFromGroupUpdateBlock(requestDataDeletion: false),
            ),
            let fromViewController
        else {
            return
        }
        let actionSheet = ActionSheetController(message: OWSLocalizedString(
            "CONVERSATION_SETTINGS_REMOVE_AND_DELETE_MESSAGES_UNAVAILABLE",
            comment: "Shown when a group admin tries to remove a member and delete the group's messages from their device, but the member's devices don't support it.",
        ))
        actionSheet.addAction(ActionSheetAction(
            title: OWSLocalizedString(
                "CONVERSATION_SETTINGS_REMOVE_AND_DELETE_MESSAGES_UNAVAILABLE_REMOVE_BUTTON",
                comment: "Button that removes a member from a group without deleting the group's messages from their device, shown when their devices don't support deleting them.",
            ),
            style: .destructive,
            handler: { _ in removeBlock() },
        ))
        actionSheet.addAction(ActionSheetAction(title: CommonStrings.learnMore, handler: { _ in
            fromViewController.present(SFSafariViewController(url: URL.Support.groupDataDeletion), animated: true)
        }))
        actionSheet.addAction(OWSActionSheets.cancelAction)
        fromViewController.presentActionSheet(actionSheet)
    }

    private static func removeFromGroupUpdateBlock(requestDataDeletion: Bool) -> (GroupSecretParams, ServiceId) async throws -> Void {
        return { secretParams, serviceId in
            try await GroupManager.removeFromGroupOrRevokeInviteV2(
                secretParams: secretParams,
                serviceIds: [serviceId],
                requestDataDeletion: requestDataDeletion,
            )
        }
    }

    // Can be deleted when RemoteConfig.groupDataDeletionSkipCapabilityCheck fully rolls out
    private static func canDeleteGroupData(aci: Aci, tx: DBReadTransaction) -> Bool {
        guard let recipient = RecipientStore().fetchRecipient(serviceId: aci, transaction: tx) else {
            return false
        }
        return DependenciesBridge.shared.recipientCapabilityStore.isEnabled(
            capability: .adminRemoveAndDelete,
            recipientRowId: recipient.id,
            tx: tx,
        ) ?? false
    }

    private static var removeAndDeleteMessagesButtonTitle: String {
        OWSLocalizedString(
            "CONVERSATION_SETTINGS_REMOVE_AND_DELETE_MESSAGES_BUTTON",
            comment: "Button that removes a member from a group and deletes the group's messages from their device.",
        )
    }
}
