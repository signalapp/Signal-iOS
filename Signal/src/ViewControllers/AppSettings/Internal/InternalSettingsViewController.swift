//
// Copyright 2021 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import AVFoundation
import SignalServiceKit
import SignalUI

public enum InMemorySettings {
    static var spinningCheckmarks = false
    static var spinningConversationTitle = false
    static var forceCallQualitySurvey = false
}

class InternalSettingsViewController: OWSTableViewController2 {

    enum Mode: Equatable {
        case registration
        case standard
    }

    private let mode: Mode

    init(
        mode: Mode = .standard,
    ) {
        self.mode = mode
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "Internal"

        updateTableContents()
    }

    func updateTableContents() {
        let accountKeyStore = DependenciesBridge.shared.accountKeyStore
        let db = DependenciesBridge.shared.db
        let tsAccountManager = DependenciesBridge.shared.tsAccountManager

        let contents = OWSTableContents()

        let debugSection = OWSTableSection()

#if USE_DEBUG_UI
        debugSection.add(.disclosureItem(
            withText: "Debug UI",
            actionBlock: { [weak self] in
                guard let self else { return }
                DebugUITableViewController.presentDebugUI(
                    fromViewController: self,
                    thread: nil,
                )
            },
        ))
#endif

        debugSection.add(.disclosureItem(
            withText: "Remote Configs",
            actionBlock: { [weak self] in
                let vc = FlagsViewController()
                self?.navigationController?.pushViewController(vc, animated: true)
            },
        ))
        debugSection.add(.disclosureItem(
            withText: "Testing",
            actionBlock: { [weak self] in
                let vc = TestingViewController()
                self?.navigationController?.pushViewController(vc, animated: true)
            },
        ))
        debugSection.add(.actionItem(
            withText: "Export Database",
            actionBlock: { [weak self] in
                guard let self else {
                    return
                }
                SignalApp.shared.showExportDatabaseUI(from: self)
            },
        ))
        debugSection.add(.actionItem(
            withText: "Query Database",
            actionBlock: { [weak self] in
                let vc = InternalSQLClientViewController()
                self?.navigationController?.pushViewController(vc, animated: true)
            },
        ))
        debugSection.add(.disclosureItem(
            withText: "Backups",
            actionBlock: { [weak self] in
                let vc = InternalBackupSettingsViewController()
                self?.navigationController?.pushViewController(vc, animated: true)
            },
        ))
        debugSection.add(.disclosureItem(
            withText: "Misc.",
            actionBlock: { [weak self] in
                let vc = InternalMiscViewController()
                self?.navigationController?.pushViewController(vc, animated: true)
            },
        ))

        if mode == .registration {
            debugSection.add(.actionItem(withText: "Submit debug logs") { [weak self] in
                guard let self else { return }
                let logs = DebugLogs(dumper: .fromGlobals())
                logs.promptToSubmitLogs(from: self, supportTag: "Registration")
            })
        }

        contents.add(debugSection)

        let (
            contactThreadCount,
            groupThreadCount,
            messageCount,
            attachmentCount,
            donationSubscriberID,
            storageServiceManifestVersion,
            aciRegistrationId,
            pniRegistrationId,
        ) = SSKEnvironment.shared.databaseStorageRef.read { tx in
            return (
                TSThread.anyFetchAll(transaction: tx).filter { !$0.isGroupThread }.count,
                TSThread.anyFetchAll(transaction: tx).filter { $0.isGroupThread }.count,
                TSInteraction.anyCount(transaction: tx),
                try? Attachment.Record.fetchCount(tx.database),
                DependenciesBridge.shared.donationSubscriptionManager.getSubscriberID(tx: tx),
                SSKEnvironment.shared.storageServiceManagerRef.currentManifestVersion(tx: tx),
                tsAccountManager.getRegistrationId(for: .aci, tx: tx),
                tsAccountManager.getRegistrationId(for: .pni, tx: tx),
            )
        }

        let regSection = OWSTableSection(title: "Account")
        let localIdentifiers = tsAccountManager.localIdentifiersWithMaybeSneakyTransaction
            .owsFailUnwrap("must have been registered at some point")
        regSection.add(.copyableItem(label: "Phone Number", value: localIdentifiers.phoneNumber))
        regSection.add(.copyableItem(label: "ACI", value: localIdentifiers.aci.serviceIdString))
        regSection.add(.copyableItem(label: "PNI", value: localIdentifiers.pni?.serviceIdString))
        if let aep = db.read(block: { accountKeyStore.getAccountEntropyPool(tx: $0) }) {
            regSection.add(.disclosureItem(withText: "AEP", actionBlock: { [weak self] in
                self?.showAccountEntropyPool(aep: aep)
            }))
        }
        if let loggingKey = DebugLogger.shared.loggingKey {
            regSection.add(.copyableItem(label: "Phone Number Log Hash", value: localIdentifiers.phoneNumber.map { loggingKey.hashForLogging(string: $0) }))
            regSection.add(.copyableItem(label: "ACI Log Hash", value: loggingKey.hashForLogging(aci: localIdentifiers.aci)))
            regSection.add(.copyableItem(label: "PNI Log Hash", value: localIdentifiers.pni.map { loggingKey.hashForLogging(pni: $0) }))
        }
        regSection.add(.copyableItem(label: "Device ID", value: "\(tsAccountManager.storedDeviceIdWithMaybeTransaction)"))
        regSection.add(.copyableItem(label: "ACI Registration ID", value: aciRegistrationId.map({ "\($0)" }) ?? "<missing>"))
        regSection.add(.copyableItem(label: "PNI Registration ID", value: pniRegistrationId.map({ "\($0)" }) ?? "<missing>"))
        regSection.add(.copyableItem(label: "Push Token", value: SSKEnvironment.shared.preferencesRef.pushToken))
        regSection.add(.copyableItem(label: "Profile Key", value: SSKEnvironment.shared.databaseStorageRef.read(block: SSKEnvironment.shared.profileManagerRef.localUserProfile(tx:))?.profileKey?.keyData.hexadecimalString ?? "none"))
        if let donationSubscriberID {
            regSection.add(.copyableItem(label: "Donation Subscriber ID", value: donationSubscriberID.asBase64Url))
        }
        contents.add(regSection)

        let capabilitiesSection = OWSTableSection(title: "Capabilities")
        db.read { tx in
            let recipientStore = RecipientStore()
            let recipientCapabilityStore = RecipientCapabilityStore()
            let localRecipient = recipientStore.fetchRecipient(
                serviceId: localIdentifiers.aci,
                transaction: tx,
            )
            for capability in RecipientCapability.allCases where capability.isStoredPerRecipient {
                let isEnabled = localRecipient.flatMap {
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

        let buildSection = OWSTableSection(title: "Build")
        buildSection.add(.copyableItem(label: "Environment", value: TSConstants.isUsingProductionService ? "Production" : "Staging"))
        buildSection.add(.copyableItem(label: "Variant", value: BuildFlags.buildVariantString))
        buildSection.add(.copyableItem(label: "Current Version", value: AppVersionImpl.shared.currentAppVersion))
        buildSection.add(.copyableItem(label: "First Version", value: AppVersionImpl.shared.firstAppVersion))
        if let buildDetails = Bundle.main.object(forInfoDictionaryKey: "BuildDetails") as? [String: AnyObject] {
            if let signalCommit = (buildDetails["SignalCommit"] as? String)?.strippedOrNil?.prefix(12) {
                buildSection.add(.copyableItem(label: "Git Commit", value: String(signalCommit)))
            }
        }
        contents.add(buildSection)

        // format counts with thousands separator
        let numberFormatter = NumberFormatter()
        numberFormatter.formatterBehavior = .behavior10_4
        numberFormatter.numberStyle = .decimal

        let dbSection = OWSTableSection(title: "Database")
        dbSection.add(.copyableItem(label: "Contact Threads", value: numberFormatter.string(for: contactThreadCount)))
        dbSection.add(.copyableItem(label: "Group Threads", value: numberFormatter.string(for: groupThreadCount)))
        dbSection.add(.copyableItem(label: "Messages", value: numberFormatter.string(for: messageCount)))
        dbSection.add(.copyableItem(label: "Attachments", value: numberFormatter.string(for: attachmentCount)))
        dbSection.add(.actionItem(
            withText: "Disk Usage",
            actionBlock: { [weak self] in
                ModalActivityIndicatorViewController.present(
                    fromViewController: self!,
                    asyncBlock: { [weak self] modal in
                        let vc = await InternalDiskUsageViewController.build()
                        self?.navigationController?.pushViewController(vc, animated: true)
                        modal.dismiss(animated: true)
                    },
                )
            },
        ))
        contents.add(dbSection)

        let deviceSection = OWSTableSection(title: "Device")
        deviceSection.add(.copyableItem(label: "Model", value: AppVersionImpl.shared.hardwareInfoString))
        deviceSection.add(.copyableItem(label: "iOS Version", value: AppVersionImpl.shared.iosVersionString))
        let memoryUsage = LocalDevice.currentMemoryStatus(forceUpdate: true)?.footprint
        let memoryUsageString = memoryUsage.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .memory) }
        deviceSection.add(.copyableItem(label: "Memory Usage", value: memoryUsageString))
        deviceSection.add(.copyableItem(label: "Locale Identifier", value: Locale.current.identifier.nilIfEmpty))
        deviceSection.add(.copyableItem(label: "Language Code", value: Locale.current.languageCode?.nilIfEmpty))
        deviceSection.add(.copyableItem(label: "Region Code", value: Locale.current.regionCode?.nilIfEmpty))
        deviceSection.add(.copyableItem(label: "Currency Code", value: Locale.current.currencyCode?.nilIfEmpty))
        contents.add(deviceSection)

        let otherSection = OWSTableSection(title: "Other")
        otherSection.add(.copyableItem(label: "Storage Service Manifest Version", value: "\(storageServiceManifestVersion)"))
        otherSection.add(.copyableItem(label: "CC?", value: SSKEnvironment.shared.signalServiceRef.isCensorshipCircumventionActive ? "Yes" : "No"))
        otherSection.add(.copyableItem(label: "Audio Category", value: AVAudioSession.sharedInstance().category.rawValue.replacingOccurrences(of: "AVAudioSessionCategory", with: "")))
        otherSection.add(.switch(
            withText: "Spinning checkmarks",
            isOn: { InMemorySettings.spinningCheckmarks },
            actionBlock: { [weak self] uiSwitch in
                self?.spinCheckmarks(uiSwitch)
            },
        ))
        otherSection.add(.switch(
            withText: "Spinning conversation title",
            isOn: { InMemorySettings.spinningConversationTitle },
            actionBlock: { _ in
                InMemorySettings.spinningConversationTitle.toggle()
            },
        ))
        otherSection.add(.switch(
            withText: "Force call quality survey",
            isOn: { InMemorySettings.forceCallQualitySurvey },
            actionBlock: { _ in
                InMemorySettings.forceCallQualitySurvey.toggle()
            },
        ))
        if #available(iOS 26, *) {
            otherSection.add(.switch(
                withText: "Disable Content Tracking in Chat Header",
                isOn: { self.isChatHeaderContentTrackingDisabled },
                actionBlock: { [weak self] uiSwitch in
                    self?.toggleChatHeaderContentTrackingDisabled(uiSwitch)
                },
            ))
        }
        contents.add(otherSection)

        if mode != .registration {
            let paymentsSection = OWSTableSection(title: "Payments")
            paymentsSection.add(.copyableItem(label: "MobileCoin Environment", value: MobileCoinAPI.Environment.current.description))
            paymentsSection.add(.copyableItem(label: "Enabled?", value: SSKEnvironment.shared.paymentsHelperRef.arePaymentsEnabled ? "Yes" : "No"))
            if SSKEnvironment.shared.paymentsHelperRef.arePaymentsEnabled, let paymentsEntropy = SUIEnvironment.shared.paymentsSwiftRef.paymentsEntropy {
                paymentsSection.add(.copyableItem(label: "Entropy", value: paymentsEntropy.hexadecimalString))
                if let passphrase = SUIEnvironment.shared.paymentsSwiftRef.passphrase {
                    paymentsSection.add(.copyableItem(label: "Mnemonic", value: passphrase.asPassphrase))
                }
                if let walletAddressBase58 = SUIEnvironment.shared.paymentsSwiftRef.walletAddressBase58() {
                    paymentsSection.add(.copyableItem(label: "B58", value: walletAddressBase58))
                }
            }
            contents.add(paymentsSection)
        }

        self.contents = contents
    }

    var isChatHeaderContentTrackingDisabled: Bool {
        CurrentAppContext().appUserDefaults().bool(forKey: "DisableChatHeaderContentTracking")
    }

    func toggleChatHeaderContentTrackingDisabled(_ sender: UISwitch) {
        CurrentAppContext().appUserDefaults().set(sender.isOn, forKey: "DisableChatHeaderContentTracking")
    }

    func spinCheckmarks(_ view: UISwitch) {
        let wasSpinning = InMemorySettings.spinningCheckmarks
        if wasSpinning {
            view.layer.removeAnimation(forKey: "spin")
        } else {
            let animation = CABasicAnimation(keyPath: "transform.rotation.z")
            animation.toValue = NSNumber(value: Double.pi * 2)
            animation.duration = TimeInterval.second
            animation.isCumulative = true
            animation.repeatCount = .greatestFiniteMagnitude
            view.layer.add(animation, forKey: "spin")
        }
        InMemorySettings.spinningCheckmarks = !wasSpinning
    }

    // MARK: - AEP

    private func showAccountEntropyPool(aep: AccountEntropyPool) {
        Task {
            let auth = LocalDeviceAuthentication(useCase: .viewRecoveryKey)
            guard let authSuccess = await auth.performBiometricAuth() else { return }

            let viewController = SaveAccountEntropyPoolViewController(
                aepMode: .current(aep, authSuccess),
                aepStartsCollapsed: false,
                bottomButtonConfigs: [],
            )
            navigationController?.pushViewController(viewController, animated: true)
        }
    }
}
