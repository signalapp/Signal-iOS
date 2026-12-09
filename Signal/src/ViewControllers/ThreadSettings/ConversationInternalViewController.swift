//
// Copyright 2021 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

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
            let capabilitiesSection = OWSTableSection(title: "Capabilities")
            let db = DependenciesBridge.shared.db
            db.read { tx in
                let recipientStore = RecipientStore()
                let recipientCapabilityStore = RecipientCapabilityStore()
                let recipient = recipientStore.fetchRecipient(
                    address: contactThread.contactAddress,
                    tx: tx,
                )
                for capability in RecipientCapability.allCases where capability.isStoredPerRecipient {
                    let isEnabled = recipient.flatMap {
                        recipientCapabilityStore.isEnabled(
                            capability: capability,
                            recipientRowId: $0.id,
                            tx: tx,
                        )
                    }
                    capabilitiesSection.add(.copyableItem(
                        label: capability.rawValue,
                        value: isEnabled.map { $0 ? "Yes" : "No" } ?? "Unknown",
                    ))
                }
            }
            contents.add(capabilitiesSection)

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

        self.contents = contents
    }

    // MARK: - Helpers

    override public func themeDidChange() {
        super.themeDidChange()
        updateTableContents()
    }
}
