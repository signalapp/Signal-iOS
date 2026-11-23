//
// Copyright 2021 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import LibSignalClient
import SignalServiceKit
public import SignalUI

public class ConversationInternalViewController: OWSTableViewController2 {

    private let thread: TSThread

    init(thread: TSThread) {
        self.thread = thread

        super.init()
    }

    // MARK: -

    override public func viewDidLoad() {
        super.viewDidLoad()

        title = "Internal"

        updateTableContents()
    }

    private func updateTableContents() {
        AssertIsOnMainThread()

        let contents = OWSTableContents()
        let thread = self.thread

        let databaseSection = OWSTableSection()
        databaseSection.add(.actionItem(withText: "Query Database") { [weak self] in
            let vc = InternalSQLClientViewController()
            self?.navigationController?.pushViewController(vc, animated: true)
        })
        contents.add(databaseSection)

        let infoSection = OWSTableSection()
        SSKEnvironment.shared.databaseStorageRef.read { transaction in
            let section = infoSection

            let isThreadInProfileWhitelist = SSKEnvironment.shared.profileManagerRef.isThread(
                inProfileWhitelist: thread,
                transaction: transaction,
            )
            section.add(.copyableItem(
                label: "Whitelisted",
                value: isThreadInProfileWhitelist ? "Yes" : "No",
            ))

            if let contactThread = thread as? TSContactThread {
                let address = contactThread.contactAddress

                let recipientStore = RecipientStore()
                let signalRecipient = recipientStore.fetchRecipient(address: address, tx: transaction)

                section.add(.copyableItem(
                    label: "ACI",
                    value: signalRecipient?.aci?.serviceIdString,
                ))

                section.add(.copyableItem(
                    label: "Phone Number",
                    value: signalRecipient?.phoneNumber?.stringValue,
                ))

                section.add(.copyableItem(
                    label: "PNI",
                    value: signalRecipient?.pni?.serviceIdString,
                ))

                if let loggingKey = DebugLogger.shared.loggingKey, let signalRecipient {
                    section.add(.copyableItem(
                        label: "ACI Log Hash",
                        value: signalRecipient.aci.map { loggingKey.hashForLogging(aci: $0) },
                    ))
                    section.add(.copyableItem(
                        label: "Phone Number Log Hash",
                        value: signalRecipient.phoneNumber.map { loggingKey.hashForLogging(string: $0.stringValue) },
                    ))
                    section.add(.copyableItem(
                        label: "PNI Log Hash",
                        value: signalRecipient.pni.map { loggingKey.hashForLogging(pni: $0) },
                    ))
                }

                section.add(.copyableItem(
                    label: "Discoverable Phone Number?",
                    value: signalRecipient?.phoneNumber?.isDiscoverable == true ? "Yes" : "No",
                ))

                let userProfile = SSKEnvironment.shared.profileManagerRef.userProfile(for: address, tx: transaction)

                section.add(.copyableItem(
                    label: "Sharing Phone Number?",
                    value: {
                        switch userProfile?.isPhoneNumberShared {
                        case .some(true):
                            return "Yes"
                        case .some(false):
                            return "No"
                        case .none:
                            return "!isProfileNameKnown"
                        }
                    }(),
                ))

                section.add(.copyableItem(
                    label: "Profile Key",
                    value: userProfile?.profileKey?.keyData.hexadecimalString,
                ))

                let identityManager = DependenciesBridge.shared.identityManager
                let identityKey = identityManager.recipientIdentity(for: address, tx: transaction)?.identityKey
                section.add(.copyableItem(
                    label: "Identity Key",
                    value: identityKey?.hexadecimalString,
                ))

                let arePaymentsEnabled = userProfile?.hasPaymentAddress == true
                section.add(.copyableItem(
                    label: "Payments",
                    value: arePaymentsEnabled ? "Yes" : "No",
                ))

            } else if let groupThread = thread as? TSGroupThread {
                section.add(.copyableItem(
                    label: "Group ID",
                    value: groupThread.groupId.toHex(),
                ))
            }

            section.add(.copyableItem(
                label: "DB Unique ID",
                value: thread.uniqueId,
            ))
        }
        contents.add(infoSection)

        if let contactThread = thread as? TSContactThread {
            let address = contactThread.contactAddress
            let actionSection = OWSTableSection()
            let section = actionSection

            section.add(.actionItem(withText: "Fetch Profile") {
                Task {
                    let profileFetcher = SSKEnvironment.shared.profileFetcherRef
                    _ = try? await profileFetcher.fetchProfile(for: address.serviceId!)
                }
            })

            contents.add(actionSection)

            let sessionSection = OWSTableSection()
            sessionSection.add(.actionItem(withText: "Delete Session") {
                SSKEnvironment.shared.databaseStorageRef.write { transaction in
                    let sessionStore = DependenciesBridge.shared.signalProtocolStoreManager.signalProtocolStore(for: .aci).sessionStore
                    sessionStore.deleteSessions(forServiceId: address.serviceId!, tx: transaction)
                }
            })

            contents.add(sessionSection)
        }

        if BuildFlags.groupDataDeletionSend, let groupDataDeletionSection = buildGroupDataDeletionSection() {
            contents.add(groupDataDeletionSection)
        }

        self.contents = contents
    }

    // MARK: - Group Data Deletion

    private func buildGroupDataDeletionSection() -> OWSTableSection? {
        let databaseStorage = SSKEnvironment.shared.databaseStorageRef
        let fetched: (groupModel: TSGroupModelV2, removableMembers: [(aci: Aci, name: String)])? = databaseStorage.read { tx in
            guard
                let groupThread = TSThread.fetchViaCache(uniqueId: thread.uniqueId, transaction: tx) as? TSGroupThread,
                let groupModel = groupThread.groupModel as? TSGroupModelV2,
                groupModel.groupMembership.isLocalUserFullMemberAndAdministrator,
                !groupModel.isTerminated
            else {
                return nil
            }
            let contactManager = SSKEnvironment.shared.contactManagerRef
            let removableMembers = groupModel.groupMembership.fullMembers
                .compactMap { address -> (aci: Aci, name: String)? in
                    guard let aci = address.aci, !address.isLocalAddress else {
                        return nil
                    }
                    return (aci, contactManager.displayName(for: address, tx: tx).resolvedValue())
                }
                .sorted { $0.name < $1.name }
            return (groupModel, removableMembers)
        }
        guard let fetched else {
            return nil
        }
        let groupModel = fetched.groupModel

        let section = OWSTableSection(title: "Group Data Deletion")
        section.add(.actionItem(withText: "End Group and Delete Data") { [weak self] in
            self?.confirmGroupUpdate(title: "End group and delete data?", actionTitle: "End Group") {
                try await GroupManager.terminateGroup(groupModel: groupModel, requestDataDeletion: true)
            }
        })
        for member in fetched.removableMembers {
            section.add(.actionItem(withText: "Remove \(member.name) and Delete Data") { [weak self] in
                self?.confirmGroupUpdate(title: "Remove \(member.name) and delete data?", actionTitle: "Remove") {
                    try await GroupManager.removeFromGroupOrRevokeInviteV2(
                        secretParams: try groupModel.secretParams(),
                        serviceIds: [member.aci],
                        requestDataDeletion: true,
                    )
                }
            })
        }
        return section
    }

    private func confirmGroupUpdate(title: String, actionTitle: String, update: @escaping () async throws -> Void) {
        let actionSheet = ActionSheetController(title: title)
        actionSheet.addAction(ActionSheetAction(title: actionTitle, style: .destructive) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                do {
                    try await ModalActivityIndicatorViewController.presentAndPropagateResult(
                        from: self,
                        title: CommonStrings.updatingModal,
                        wrappedAsyncBlock: update,
                    )
                    self.navigationController?.popViewController(animated: true)
                } catch {
                    OWSActionSheets.showActionSheet(title: "Update Failed", message: "\(error)")
                }
            }
        })
        actionSheet.addAction(OWSActionSheets.cancelAction)
        presentActionSheet(actionSheet)
    }

    // MARK: - Helpers

    override public func themeDidChange() {
        super.themeDidChange()
        updateTableContents()
    }
}
