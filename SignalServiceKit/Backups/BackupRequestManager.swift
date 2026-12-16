//
// Copyright 2024 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
public import LibSignalClient

public extension BackupArchive {
    enum Request {
        public struct SourceAttachment {
            let cdn: UInt32
            let key: String
        }

        public struct MediaItem {
            let sourceAttachment: SourceAttachment
            let objectLength: UInt32
            let mediaId: Data
            let hmacKey: Data
            let aesKey: Data

            var asParameters: [String: Any] {
                [
                    "sourceAttachment": [
                        "cdn": self.sourceAttachment.cdn,
                        "key": self.sourceAttachment.key,
                    ],
                    "objectLength": self.objectLength,
                    "mediaId": self.mediaId.asBase64Url,
                    "hmacKey": self.hmacKey.base64EncodedString(),
                    "encryptionKey": self.aesKey.base64EncodedString(),
                ]
            }
        }

        public struct DeleteMediaTarget: Codable {
            let cdn: UInt32
            let mediaId: Data

            var asParameters: [String: Any] {
                [
                    "cdn": self.cdn,
                    "mediaId": self.mediaId.asBase64Url,
                ]
            }
        }
    }

    enum Response {
        public struct BatchedBackupMediaResult: Codable {
            let status: UInt32?
            let failureReason: String?
            let cdn: UInt32?
            let mediaId: String
        }

        public struct ListMediaResult: Codable {
            let storedMediaObjects: [StoredMedia]
            let backupDir: String
            let mediaDir: String
            let cursor: String?
        }

        public struct StoredMedia: Codable {
            let cdn: UInt32
            let mediaId: String
            let objectLength: UInt64
        }

        public enum CopyToMediaTierError: Int, Error {
            case badArgument = 400
            case invalidAuth = 401
            case forbidden = 403
            case sourceObjectNotFound = 410
            case outOfCapacity = 413
            case rateLimited = 429
        }

        public enum BackupUploadFormError: Error {
            case tooLarge
        }
    }
}

public protocol BackupRequestManager {

    /// Passthrough API for ``BackupAuthCredentialManager/fetchBackupServiceAuthForRegistration``.
    func fetchBackupServiceAuthForRegistration(
        key: BackupKeyMaterial,
        localAci: Aci,
        chatServiceAuth: ChatServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> BackupServiceAuth

    /// Passthrough API for ``BackupAuthCredentialManager/fetchBackupServiceAuth``.
    func fetchBackupServiceAuth(
        for key: BackupKeyMaterial,
        localAci: Aci,
        auth: ChatServiceAuth,
        forceRefreshUnlessCachedPaidCredential: Bool,
        logger: PrefixedLogger,
    ) async throws -> BackupServiceAuth

    /// - parameter backupByteLength: length in bytes of the encrypted backup file we will upload
    func fetchBackupUploadForm(
        backupByteLength: UInt32,
        auth: BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> Upload.Form

    func fetchBackupMediaAttachmentUploadForm(
        encryptedByteLength: UInt32,
        auth: BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> Upload.Form

    func fetchMediaTierCdnRequestMetadata(
        cdn: Int32,
        auth: BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> MediaTierReadCredential

    func fetchBackupRequestMetadata(
        auth: BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> BackupReadCredential

    func copyToMediaTier(
        item: BackupArchive.Request.MediaItem,
        auth: BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> UInt32

    func copyToMediaTier(
        items: [BackupArchive.Request.MediaItem],
        auth: BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> [BackupArchive.Response.BatchedBackupMediaResult]

    func listMediaObjects(
        cursor: String?,
        limit: UInt32?,
        auth: BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> BackupArchive.Response.ListMediaResult

    func deleteMediaObjects(
        objects: [BackupArchive.Request.DeleteMediaTarget],
        auth: BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws

    func fetchSVRBAuthCredential(
        key: MessageRootBackupKey,
        chatServiceAuth auth: ChatServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> LibSignalClient.Auth
}

extension BackupRequestManager {
    public func fetchBackupServiceAuth(
        for key: BackupKeyMaterial,
        localAci: Aci,
        auth: ChatServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> BackupServiceAuth {
        return try await self.fetchBackupServiceAuth(
            for: key,
            localAci: localAci,
            auth: auth,
            forceRefreshUnlessCachedPaidCredential: false,
            logger: logger,
        )
    }
}

public struct BackupRequestManagerImpl: BackupRequestManager {

    private let backupAuthCredentialManager: BackupAuthCredentialManager
    private let backupCDNCredentialStore: BackupCDNCredentialStore
    private let backupKeyService: BackupKeyService
    private let backupSettingsStore: BackupSettingsStore
    private let chatConnectionManager: ChatConnectionManager
    private let dateProvider: DateProvider
    private let db: any DB
    private let networkManager: NetworkManager
    private let notificationPresenter: NotificationPresenter
    private let tsAccountManager: TSAccountManager

    /// When we last tried to set our public keys after a 401. In memory only:
    /// this just stops a burst of 401s from each repeating the attempt.
    private let lastPublicKeyRecoveryAttempt = AtomicValue<Date?>(nil, lock: .init())

    init(
        backupAuthCredentialManager: BackupAuthCredentialManager,
        backupCDNCredentialStore: BackupCDNCredentialStore,
        backupKeyService: BackupKeyService,
        backupSettingsStore: BackupSettingsStore,
        chatConnectionManager: ChatConnectionManager,
        dateProvider: @escaping DateProvider,
        db: any DB,
        networkManager: NetworkManager,
        notificationPresenter: NotificationPresenter,
        tsAccountManager: TSAccountManager,
    ) {
        self.backupAuthCredentialManager = backupAuthCredentialManager
        self.backupCDNCredentialStore = backupCDNCredentialStore
        self.backupKeyService = backupKeyService
        self.backupSettingsStore = backupSettingsStore
        self.chatConnectionManager = chatConnectionManager
        self.dateProvider = dateProvider
        self.db = db
        self.networkManager = networkManager
        self.notificationPresenter = notificationPresenter
        self.tsAccountManager = tsAccountManager
    }

    // MARK: - Backup Auth

    public func fetchBackupServiceAuthForRegistration(
        key: BackupKeyMaterial,
        localAci: Aci,
        chatServiceAuth: ChatServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> BackupServiceAuth {
        return try await backupAuthCredentialManager.fetchBackupServiceAuthForRegistration(
            key: key,
            localAci: localAci,
            chatServiceAuth: chatServiceAuth,
            logger: logger,
        )
    }

    public func fetchBackupServiceAuth(
        for key: BackupKeyMaterial,
        localAci: Aci,
        auth: ChatServiceAuth,
        forceRefreshUnlessCachedPaidCredential: Bool,
        logger: PrefixedLogger,
    ) async throws -> BackupServiceAuth {
        return try await backupAuthCredentialManager.fetchBackupServiceAuth(
            key: key,
            localAci: localAci,
            chatServiceAuth: auth,
            forceRefreshUnlessCachedPaidCredential: forceRefreshUnlessCachedPaidCredential,
            logger: logger,
        )
    }

    // MARK: - Upload Forms

    /// CDN upload form for uploading a backup
    public func fetchBackupUploadForm(
        backupByteLength: UInt32,
        auth: BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> Upload.Form {
        owsAssertDebug(auth.type == .messages)
        do {
            return try await executeRequestWithErrorRecovery(logger: logger) {
                try await chatConnectionManager.withUnauthService(.backups) {
                    try await $0.getUploadForm(
                        auth: auth.backupAuth,
                        uploadSize: UInt64(safeCast: backupByteLength),
                    )
                }.asUploadForm()
            }
        } catch SignalError.uploadTooLarge(let message) {
            logger.warn("Backup too large! \(backupByteLength); SignalError.uploadTooLarge(\(message)")
            throw BackupArchive.Response.BackupUploadFormError.tooLarge
        }
    }

    /// CDN upload form for uploading backup media
    public func fetchBackupMediaAttachmentUploadForm(
        encryptedByteLength: UInt32,
        auth: BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> Upload.Form {
        owsAssertDebug(auth.type == .media)
        return try await executeRequestWithErrorRecovery(logger: logger) {
            try await chatConnectionManager.withUnauthService(.backups) {
                try await $0.getMediaUploadForm(
                    auth: auth.backupAuth,
                    uploadSize: UInt64(safeCast: encryptedByteLength),
                )
            }.asUploadForm()
        }
    }

    // MARK: - Backup Info

    private func fetchBackupCDNMetadata(
        auth: BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> BackupCDNMetadata {
        if
            let cachedCDNMetadata = db.read(block: { tx in
                backupCDNCredentialStore.backupCDNMetadata(
                    authType: auth.type,
                    now: dateProvider(),
                    tx: tx,
                )
            })
        {
            return cachedCDNMetadata
        }

        let cdnMetadata: BackupCDNMetadata = try await executeBackupService(
            auth: auth,
            requestFactory: {
                OWSRequestFactory.backupInfoRequest(auth: $0, logger: logger)
            },
        )

        await db.awaitableWrite { tx in
            backupCDNCredentialStore.setBackupCDNMetadata(
                cdnMetadata,
                authType: auth.type,
                now: dateProvider(),
                currentBackupPlan: backupSettingsStore.backupPlan(tx: tx),
                tx: tx,
            )
        }

        return cdnMetadata
    }

    // TODO: [Backups] Call this regularly, or move it somewhere it is called regularly
    /// Backup keep-alive request.  If not called, the backup may be deleted after 30 days.
    private func refreshBackupInfo(
        auth: BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws {
        _ = try await executeBackupServiceRequest(
            auth: auth,
            requestFactory: {
                OWSRequestFactory.backupRefreshInfoRequest(auth: $0, logger: logger)
            },
        )
    }

    // MARK: - Media

    /// Retrieve credentials used for reading from the CDN
    private func fetchCDNReadCredentials(
        cdn: Int32,
        auth: BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> BackupCDNReadCredential {
        if
            let cachedCDNReadCredential = db.read(block: { tx in
                backupCDNCredentialStore.backupCDNReadCredential(
                    cdnNumber: cdn,
                    authType: auth.type,
                    now: dateProvider(),
                    tx: tx,
                )
            })
        {
            return cachedCDNReadCredential
        }

        let cdnReadCredential: BackupCDNReadCredential = try await executeBackupService(
            auth: auth,
            requestFactory: { OWSRequestFactory.fetchBackupCDNCredentials(auth: $0, cdn: cdn, logger: logger) },
        )

        await db.awaitableWrite { tx in
            backupCDNCredentialStore.setBackupCDNReadCredential(
                cdnReadCredential,
                cdnNumber: cdn,
                authType: auth.type,
                currentBackupPlan: backupSettingsStore.backupPlan(tx: tx),
                tx: tx,
            )
        }

        return cdnReadCredential
    }

    public func fetchBackupRequestMetadata(
        auth: BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> BackupReadCredential {
        let metadata = try await fetchBackupCDNMetadata(auth: auth, logger: logger)
        let authCredential = try await fetchCDNReadCredentials(cdn: metadata.cdn, auth: auth, logger: logger)
        return BackupReadCredential(credential: authCredential, metadata: metadata)
    }

    public func fetchMediaTierCdnRequestMetadata(
        cdn: Int32,
        auth: BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> MediaTierReadCredential {
        owsAssertDebug(auth.type == .media)
        let metadata = try await fetchBackupCDNMetadata(auth: auth, logger: logger)
        let authCredential = try await fetchCDNReadCredentials(cdn: cdn, auth: auth, logger: logger)
        return MediaTierReadCredential(cdn: cdn, credential: authCredential, metadata: metadata)
    }

    public func copyToMediaTier(
        item: BackupArchive.Request.MediaItem,
        auth: BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> UInt32 {
        owsAssertDebug(auth.type == .media)
        do {
            let response = try await executeBackupServiceRequest(
                auth: auth,
                requestFactory: {
                    OWSRequestFactory.copyToMediaTier(
                        auth: $0,
                        item: item,
                        logger: logger,
                    )
                },
            )
            if let error = BackupArchive.Response.CopyToMediaTierError(rawValue: response.responseStatusCode) {
                throw error
            }
            guard let bodyData = response.responseBodyData else {
                throw OWSAssertionError("Missing body data")
            }
            let dict = try JSONDecoder().decode([String: UInt32].self, from: bodyData)
            guard let cdn = dict["cdn"] else {
                throw OWSAssertionError("Missing cdn")
            }
            return cdn
        } catch let error {
            if
                let responseStatusCode = error.httpStatusCode,
                let typedError = BackupArchive.Response.CopyToMediaTierError(rawValue: responseStatusCode)
            {
                throw typedError
            } else {
                throw error
            }
        }
    }

    public func copyToMediaTier(
        items: [BackupArchive.Request.MediaItem],
        auth: BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> [BackupArchive.Response.BatchedBackupMediaResult] {
        owsAssertDebug(auth.type == .media)
        return try await executeBackupService(
            auth: auth,
            requestFactory: {
                OWSRequestFactory.archiveMedia(
                    auth: $0,
                    items: items,
                    logger: logger,
                )
            },
        )
    }

    public func listMediaObjects(
        cursor: String?,
        limit: UInt32?,
        auth: BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> BackupArchive.Response.ListMediaResult {
        owsAssertDebug(auth.type == .media)
        return try await executeBackupService(
            auth: auth,
            requestFactory: {
                OWSRequestFactory.listMedia(
                    auth: $0,
                    cursor: cursor,
                    limit: limit,
                    logger: logger,
                )
            },
        )
    }

    public func deleteMediaObjects(
        objects: [BackupArchive.Request.DeleteMediaTarget],
        auth: BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws {
        owsAssertDebug(auth.type == .media)
        _ = try await executeBackupServiceRequest(
            auth: auth,
            requestFactory: {
                OWSRequestFactory.deleteMedia(
                    auth: $0,
                    objects: objects,
                    logger: logger,
                )
            },
        )
    }

    public func fetchSVRBAuthCredential(
        key: MessageRootBackupKey,
        chatServiceAuth auth: ChatServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> LibSignalClient.Auth {
        return try await executeRequestWithErrorRecovery(logger: logger) {
            try await backupAuthCredentialManager.fetchSVRBAuthCredential(
                key: key,
                chatServiceAuth: auth,
                logger: logger,
            )
        }
    }

    // MARK: - Private utility methods

    private func executeBackupServiceRequest(
        auth: BackupServiceAuth,
        requestFactory: (BackupServiceAuth) -> TSRequest,
    ) async throws -> HTTPResponse {
        return try await executeRequestWithErrorRecovery(logger: PrefixedLogger(prefix: "[Backups]")) {
            try await networkManager.asyncRequest(requestFactory(auth))
        }
    }

    // MARK: - Unauthorized recovery

    private static func isUnauthorized(_ error: Error) -> Bool {
        if case SignalError.requestUnauthorized = error {
            return true
        }
        return error.httpStatusCode == 401
    }

    /// Runs a Backup-authenticated request. If the server rejects it with a
    /// 401, sets our public key and tries once more.
    private func executeRequestWithErrorRecovery<T>(
        logger: PrefixedLogger,
        _ block: () async throws -> T,
    ) async throws -> T {
        do {
            return try await block()
        } catch where Self.isUnauthorized(error) {
            notificationPresenter.notifyTestPopulation(ofErrorMessage: "Backup authentication failed")
            guard await reregisterBackupKey(logger: logger) else {
                throw error
            }
            return try await block()
        }
    }

    /// Re-set the backupID & backups public key after encountering a 401 unauthorized error.
    /// This only happens if the device is registered, so effectively only happens for backup exports.
    /// To avoid excessivly setting the key, limit attempts to 1 every 10 minutes. This limit is held in
    /// memory, so restarting the app can cause reset attempts to happen more often
    ///
    /// - Returns
    /// Whether the public keys were set, and so whether the request that
    /// failed is worth trying again.
    private func reregisterBackupKey(logger: PrefixedLogger) async -> Bool {
        // Only a primary with Backups enabled should have keys on the server.
        let localIdentifiers: LocalIdentifiers? = db.read { tx in
            let registeredState = try? tsAccountManager.registrationState(tx: tx).registeredState()
            guard let registeredState, registeredState.isPrimary else {
                return nil
            }
            switch backupSettingsStore.backupPlan(tx: tx) {
            case .disabled, .disabling:
                return nil
            case .free, .paid, .paidExpiringSoon, .paidAsTester:
                return registeredState.localIdentifiers
            }
        }
        guard let localIdentifiers else {
            return false
        }

        // If setting the key didn't help (or failed) a moment ago, making the request
        // most likely won't help, and could result in hitting rate-limits on excessive retries.
        let now = dateProvider()
        let attemptedRecently = lastPublicKeyRecoveryAttempt.update { lastAttempt in
            if let lastAttempt, abs(now.timeIntervalSince(lastAttempt)) < 10 * .minute {
                return true
            }
            lastAttempt = now
            return false
        }
        guard !attemptedRecently else {
            return false
        }

        logger.warn("Backup auth was rejected. Setting public keys again.")
        do {
            // The same call that enables Backups. It's idempotent, and if the
            // server doesn't recognize our Backup ID it registers that again.
            try await backupKeyService.registerBackupKey(
                localIdentifiers: localIdentifiers,
                auth: .implicit(),
                logger: logger,
            )
            return true
        } catch {
            logger.warn("Failed to set public keys after unauthorized response. \(error)")
            return false
        }
    }

    private func executeBackupService<T: Decodable>(
        auth: BackupServiceAuth,
        requestFactory: (BackupServiceAuth) -> TSRequest,
    ) async throws -> T {
        let response = try await executeBackupServiceRequest(
            auth: auth,
            requestFactory: requestFactory,
        )
        guard let bodyData = response.responseBodyData else {
            throw OWSAssertionError("Missing body data")
        }
        return try JSONDecoder().decode(T.self, from: bodyData)
    }
}

public struct MediaTierReadCredential {

    public let cdn: Int32
    private let credential: BackupCDNReadCredential
    private let metadata: BackupCDNMetadata

    fileprivate init(
        cdn: Int32,
        credential: BackupCDNReadCredential,
        metadata: BackupCDNMetadata,
    ) {
        self.cdn = cdn
        self.credential = credential
        self.metadata = metadata
    }

    var isExpired: Bool {
        return credential.isExpired(now: Date())
    }

    var cdnAuthHeaders: HttpHeaders {
        return credential.headers
    }

    func mediaTierUrlPrefix() -> String {
        return "backups/\(metadata.backupDir)/\(metadata.mediaDir)"
    }
}

public struct BackupReadCredential {

    private let credential: BackupCDNReadCredential
    private let metadata: BackupCDNMetadata

    fileprivate init(
        credential: BackupCDNReadCredential,
        metadata: BackupCDNMetadata,
    ) {
        self.credential = credential
        self.metadata = metadata
    }

    var isExpired: Bool {
        return credential.isExpired(now: Date())
    }

    var cdn: Int32 {
        return metadata.cdn
    }

    var cdnAuthHeaders: HttpHeaders {
        return credential.headers
    }

    func backupLocationUrl() -> String {
        return "backups/\(metadata.backupDir)/\(metadata.backupName)"
    }
}

// MARK: -

#if TESTABLE_BUILD

public class BackupRequestManagerMock: BackupRequestManager {

    init() {}

    public func fetchBackupServiceAuthForRegistration(
        key: BackupKeyMaterial,
        localAci: Aci,
        chatServiceAuth: ChatServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> BackupServiceAuth {
        return BackupServiceAuth.mock(type: .media, backupLevel: .paid)
    }

    public func fetchBackupServiceAuth(
        for key: SignalServiceKit.BackupKeyMaterial,
        localAci: LibSignalClient.Aci,
        auth: SignalServiceKit.ChatServiceAuth,
        forceRefreshUnlessCachedPaidCredential: Bool,
        logger: PrefixedLogger,
    ) async throws -> SignalServiceKit.BackupServiceAuth {
        return BackupServiceAuth.mock(type: .media, backupLevel: .paid)
    }

    public func fetchBackupUploadForm(
        backupByteLength: UInt32,
        auth: SignalServiceKit.BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> SignalServiceKit.Upload.Form {
        fatalError("Unimplemented")
    }

    public func fetchBackupMediaAttachmentUploadForm(
        encryptedByteLength: UInt32,
        auth: SignalServiceKit.BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> SignalServiceKit.Upload.Form {
        fatalError("Unimplemented")
    }

    public func fetchMediaTierCdnRequestMetadata(
        cdn: Int32,
        auth: SignalServiceKit.BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> SignalServiceKit.MediaTierReadCredential {
        fatalError("Unimplemented")
    }

    public func fetchBackupRequestMetadata(
        auth: SignalServiceKit.BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> SignalServiceKit.BackupReadCredential {
        fatalError("Unimplemented")
    }

    public func copyToMediaTier(
        item: SignalServiceKit.BackupArchive.Request.MediaItem,
        auth: SignalServiceKit.BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> UInt32 {
        fatalError("Unimplemented")
    }

    public func copyToMediaTier(
        items: [SignalServiceKit.BackupArchive.Request.MediaItem],
        auth: SignalServiceKit.BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> [SignalServiceKit.BackupArchive.Response.BatchedBackupMediaResult] {
        fatalError("Unimplemented")
    }

    var listMediaResults = [BackupArchive.Response.ListMediaResult]()

    public func listMediaObjects(
        cursor: String?,
        limit: UInt32?,
        auth: SignalServiceKit.BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> SignalServiceKit.BackupArchive.Response.ListMediaResult {
        return listMediaResults.popFirst()!
    }

    public func deleteMediaObjects(
        objects: [SignalServiceKit.BackupArchive.Request.DeleteMediaTarget],
        auth: SignalServiceKit.BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws {
        fatalError("Unimplemented")
    }

    func redeemReceipt(receiptCredentialPresentation: Data) async throws {
        fatalError("Unimplemented")
    }

    public func fetchSVRBAuthCredential(
        key: SignalServiceKit.MessageRootBackupKey,
        chatServiceAuth auth: SignalServiceKit.ChatServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> LibSignalClient.Auth {
        return LibSignalClient.Auth(username: "", password: "")
    }
}

#endif
