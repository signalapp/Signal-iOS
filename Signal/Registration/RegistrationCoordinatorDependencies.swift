//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
public import SignalServiceKit

public struct RegistrationCoordinatorDependencies {
    public let appExpiry: AppExpiry
    public let accountEntropyPoolGenerator: () -> AccountEntropyPool
    public let accountKeyStore: AccountKeyStore
    public let backupArchiveManager: BackupArchiveManager
    public let backupIdService: BackupIdService
    public let backupNonceStore: BackupNonceMetadataStore
    public let backupRequestManager: BackupRequestManager
    public let changeNumberPniManager: ChangePhoneNumberPniManager
    public let contactsManager: RegistrationCoordinatorImpl.Shims.ContactsManager
    public let contactsStore: RegistrationCoordinatorImpl.Shims.ContactsStore
    public let dateProvider: DateProvider
    public let db: any DB
    let deviceSleepManager: (any DeviceSleepManager)?
    let deviceTransferRestore: any DeviceTransferRestore
    public let experienceManager: RegistrationCoordinatorImpl.Shims.ExperienceManager
    public let identityManager: RegistrationCoordinatorImpl.Shims.IdentityManager
    public let localFileBackupManager: LocalFileBackupManager
    public let localUsernameManager: LocalUsernameManager
    public let messagePipelineSupervisor: RegistrationCoordinatorImpl.Shims.MessagePipelineSupervisor
    public let messageProcessor: RegistrationCoordinatorImpl.Shims.MessageProcessor
    let networkManager: any NetworkManagerProtocol
    public let ows2FAManager: RegistrationCoordinatorImpl.Shims.OWS2FAManager
    public let passwordManager: PasswordManagerManager
    public let phoneNumberDiscoverabilityManager: PhoneNumberDiscoverabilityManager
    public let preKeyManager: any PreKeyManager
    public let profileManager: RegistrationCoordinatorImpl.Shims.ProfileManager
    public let pushRegistrationManager: RegistrationCoordinatorImpl.Shims.PushRegistrationManager
    let quickRestoreManager: QuickRestoreManager
    public let receiptManager: RegistrationCoordinatorImpl.Shims.ReceiptManager
    public let registrationBackupErrorPresenter: RegistrationCoordinatorBackupErrorPresenter
    let registrationIdentityManager: RegistrationIdentityManager
    public let registrationStateChangeManager: RegistrationStateChangeManager
    let registrationWebSocketManager: any RegistrationWebSocketManager
    public let remoteConfigManager: any RemoteConfigManager
    public let securityScopedBookmarkAccess: SecurityScopedBookmarkAccess
    let serviceProvider: any ServiceProvider
    public let sessionManager: RegistrationSessionManager
    public let signalService: OWSSignalServiceProtocol
    public let storageServiceManager: RegistrationCoordinatorImpl.Shims.StorageServiceManager
    let supportKeyValueStore: SupportKeyValueStore
    public let svr: SecureValueRecovery
    public let svrLocalStorage: SVRLocalStorage
    public let svrAuthCredentialManager: SVRAuthCredentialManager
    public let timeoutProvider: RegistrationCoordinatorImpl.Shims.TimeoutProvider
    public let tsAccountManager: TSAccountManager
    public let udManager: RegistrationCoordinatorImpl.Shims.UDManager

    public static func from(_ object: NSObject) -> RegistrationCoordinatorDependencies {
        return RegistrationCoordinatorDependencies(
            appExpiry: DependenciesBridge.shared.appExpiry,
            accountEntropyPoolGenerator: { AccountEntropyPool() },
            accountKeyStore: DependenciesBridge.shared.accountKeyStore,
            backupArchiveManager: DependenciesBridge.shared.backupArchiveManager,
            backupIdService: DependenciesBridge.shared.backupIdService,
            backupNonceStore: BackupNonceMetadataStore(),
            backupRequestManager: DependenciesBridge.shared.backupRequestManager,
            changeNumberPniManager: DependenciesBridge.shared.changePhoneNumberPniManager,
            contactsManager: RegistrationCoordinatorImpl.Wrappers.ContactsManager(SSKEnvironment.shared.contactManagerImplRef),
            contactsStore: RegistrationCoordinatorImpl.Wrappers.ContactsStore(),
            dateProvider: { Date() },
            db: DependenciesBridge.shared.db,
            deviceSleepManager: DependenciesBridge.shared.deviceSleepManager,
            deviceTransferRestore: AppEnvironment.shared.deviceTransferRestore,
            experienceManager: RegistrationCoordinatorImpl.Wrappers.ExperienceManager(),
            identityManager: RegistrationCoordinatorImpl.Wrappers.IdentityManager(DependenciesBridge.shared.identityManager),
            localFileBackupManager: DependenciesBridge.shared.localFileBackupManager,
            localUsernameManager: DependenciesBridge.shared.localUsernameManager,
            messagePipelineSupervisor: RegistrationCoordinatorImpl.Wrappers.MessagePipelineSupervisor(SSKEnvironment.shared.messagePipelineSupervisorRef),
            messageProcessor: RegistrationCoordinatorImpl.Wrappers.MessageProcessor(SSKEnvironment.shared.messageProcessorRef),
            networkManager: SSKEnvironment.shared.networkManagerRef,
            ows2FAManager: RegistrationCoordinatorImpl.Wrappers.OWS2FAManager(SSKEnvironment.shared.ows2FAManagerRef),
            passwordManager: AppEnvironment.shared.passwordManagerManager,
            phoneNumberDiscoverabilityManager: DependenciesBridge.shared.phoneNumberDiscoverabilityManager,
            preKeyManager: DependenciesBridge.shared.preKeyManager,
            profileManager: RegistrationCoordinatorImpl.Wrappers.ProfileManager(SSKEnvironment.shared.profileManagerRef),
            pushRegistrationManager: RegistrationCoordinatorImpl.Wrappers.PushRegistrationManager(AppEnvironment.shared.pushRegistrationManagerRef),
            quickRestoreManager: AppEnvironment.shared.quickRestoreManager,
            receiptManager: RegistrationCoordinatorImpl.Wrappers.ReceiptManager(SSKEnvironment.shared.receiptManagerRef),
            registrationBackupErrorPresenter: RegistrationCoordinatorBackupErrorPresenterImpl(),
            registrationIdentityManager: RegistrationIdentityManager(
                identityManager: DependenciesBridge.shared.identityManager,
                preKeyManager: DependenciesBridge.shared.preKeyManager,
                tsAccountManager: DependenciesBridge.shared.tsAccountManager,
            ),
            registrationStateChangeManager: DependenciesBridge.shared.registrationStateChangeManager,
            registrationWebSocketManager: RegistrationWebSocketManagerImpl(
                chatConnectionManager: DependenciesBridge.shared.chatConnectionManager,
                messagePipelineSupervisor: SSKEnvironment.shared.messagePipelineSupervisorRef,
                messageProcessor: SSKEnvironment.shared.messageProcessorRef,
            ),
            remoteConfigManager: SSKEnvironment.shared.remoteConfigManagerRef,
            securityScopedBookmarkAccess: SecurityScopedBookmarkAccessImpl(),
            serviceProvider: DependenciesBridge.shared.chatConnectionManager,
            sessionManager: DependenciesBridge.shared.registrationSessionManager,
            signalService: SSKEnvironment.shared.signalServiceRef,
            storageServiceManager: RegistrationCoordinatorImpl.Wrappers.StorageServiceManager(SSKEnvironment.shared.storageServiceManagerRef),
            supportKeyValueStore: SupportKeyValueStore(),
            svr: DependenciesBridge.shared.svr,
            svrLocalStorage: DependenciesBridge.shared.svrLocalStorage,
            svrAuthCredentialManager: DependenciesBridge.shared.svrAuthCredentialManager,
            timeoutProvider: RegistrationCoordinatorImpl.Wrappers.TimeoutProvider(),
            tsAccountManager: DependenciesBridge.shared.tsAccountManager,
            udManager: RegistrationCoordinatorImpl.Wrappers.UDManager(SSKEnvironment.shared.udManagerRef),
        )
    }
}
