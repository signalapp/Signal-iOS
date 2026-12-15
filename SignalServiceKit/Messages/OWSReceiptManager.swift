//
// Copyright 2021 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import GRDB
import LibSignalClient

public protocol PendingReceiptRecorder {
    func recordPendingReadReceipt(for message: TSIncomingMessage, thread: TSThread, transaction: DBWriteTransaction)
    func recordPendingViewedReceipt(for message: TSIncomingMessage, thread: TSThread, transaction: DBWriteTransaction)
}

struct ReceiptForLinkedDevice: Codable {
    let senderAddress: SignalServiceAddress
    let messageUniqueId: String? // Only nil when decoding old values
    let messageIdTimestamp: UInt64
    let timestamp: UInt64

    init(senderAddress: SignalServiceAddress, messageUniqueId: String, messageIdTimestamp: UInt64, timestamp: UInt64) {
        self.senderAddress = senderAddress
        self.messageUniqueId = messageUniqueId
        self.messageIdTimestamp = messageIdTimestamp
        self.timestamp = timestamp
    }

    var asLinkedDeviceReadReceipt: LinkedDeviceReadReceipt? {
        guard let senderAci = senderAddress.aci else { return nil }
        return LinkedDeviceReadReceipt(
            senderAci: senderAci,
            messageUniqueId: messageUniqueId,
            messageIdTimestamp: messageIdTimestamp,
            readTimestamp: timestamp,
        )
    }

    var asLinkedDeviceViewedReceipt: LinkedDeviceViewedReceipt? {
        guard let senderAci = senderAddress.aci else { return nil }
        return LinkedDeviceViewedReceipt(
            senderAci: senderAci,
            messageUniqueId: messageUniqueId,
            messageIdTimestamp: messageIdTimestamp,
            viewedTimestamp: timestamp,
        )
    }
}

/// There are four kinds of read receipts:
///
/// * Read receipts that this client sends to linked
///   devices to inform them that a message has been read.
/// * Read receipts that this client receives from linked
///   devices that inform this client that a message has been read.
///    * These read receipts are saved so that they can be applied
///      if they arrive before the corresponding message.
/// * Read receipts that this client sends to other users
///   to inform them that a message has been read.
/// * Read receipts that this client receives from other users
///   that inform this client that a message has been read.
///    * These read receipts are saved so that they can be applied
///      if they arrive before the corresponding message.
///
/// This manager is responsible for handling and emitting all four kinds.
@objc
public class OWSReceiptManager: NSObject {

    private let appReadiness: any AppReadiness
    private let messageSenderJobQueue: MessageSenderJobQueue
    private let unreadReminderManager: UnreadReminderManager
    private var pendingReceiptRecorder: any PendingReceiptRecorder {
        SSKEnvironment.shared.pendingReceiptRecorderRef
    }

    private var receiptSender: ReceiptSender {
        SSKEnvironment.shared.receiptSenderRef
    }

    private var isProcessing = AtomicValue(false, lock: .init())

    private static let keyValueStore = KeyValueStore(collection: "OWSReadReceiptManagerCollection")
    private static let toLinkedDevicesReadReceiptMapStore = KeyValueStore(collection: "OWSReceiptManager.toLinkedDevicesReadReceiptMapStore")
    private static let toLinkedDevicesViewedReceiptMapStore = KeyValueStore(collection: "OWSReceiptManager.toLinkedDevicesViewedReceiptMapStore")

    private static let kOwsReceiptManagerAreReadReceiptsEnabled = "areReadReceiptsEnabled"

    init(
        appReadiness: any AppReadiness,
        databaseStorage: SDSDatabaseStorage,
        messageSenderJobQueue: MessageSenderJobQueue,
        notificationPresenter: NotificationPresenter,
        unreadReminderManager: UnreadReminderManager,
    ) {
        self.appReadiness = appReadiness
        self.messageSenderJobQueue = messageSenderJobQueue
        self.unreadReminderManager = unreadReminderManager

        super.init()

        self.appReadiness.runNowOrWhenAppDidBecomeReadyAsync { [self] in
            scheduleProcessing()
        }
    }

    /// Schedules a processing pass, unless one is already scheduled.
    private func scheduleProcessing() {
        owsAssertDebug(appReadiness.isAppReady)

        Task(priority: .medium) {
            do {
                try isProcessing.transition(from: false, to: true)
            } catch {
                return
            }
            await processReceiptsForLinkedDevices()
            do {
                try isProcessing.transition(from: true, to: false)
            } catch {
                owsFailDebug("someone else overwrote isProcessing while we were processing")
            }
        }
    }

    // MARK: - Locally Read

    @objc
    public func messageWasRead(_ message: TSIncomingMessage, thread: TSThread, circumstance: OWSReceiptCircumstance, transaction: DBWriteTransaction) {
        switch circumstance {
        case .onLinkedDevice:
            break
        case .onLinkedDeviceWhilePendingMessageRequest:
            if Self.areReadReceiptsEnabled(transaction: transaction) {
                pendingReceiptRecorder.recordPendingReadReceipt(for: message, thread: thread, transaction: transaction)
            }
        case .onThisDevice:
            enqueueLinkedDeviceReadReceipt(forMessage: message, transaction: transaction)
            transaction.addSyncCompletion { self.scheduleProcessing() }
            if message.authorAddress.isLocalAddress {
                owsFailDebug("We don't support incoming messages from self.")
                return
            }
            guard let authorAci = self.authorAci(forMessage: message, tx: transaction) else {
                Logger.warn("Dropping receipt for message without an Aci.")
                return
            }
            if Self.areReadReceiptsEnabled(transaction: transaction) {
                receiptSender.enqueueReadReceipt(for: authorAci, timestamp: message.timestamp, messageUniqueId: message.uniqueId, tx: transaction)
            }
        case .onThisDeviceWhilePendingMessageRequest:
            enqueueLinkedDeviceReadReceipt(forMessage: message, transaction: transaction)
            if Self.areReadReceiptsEnabled(transaction: transaction) {
                pendingReceiptRecorder.recordPendingReadReceipt(for: message, thread: thread, transaction: transaction)
            }
        }
    }

    @objc
    public func messageWasViewed(_ message: TSIncomingMessage, thread: TSThread, circumstance: OWSReceiptCircumstance, transaction: DBWriteTransaction) {
        switch circumstance {
        case .onLinkedDevice:
            break
        case .onLinkedDeviceWhilePendingMessageRequest:
            if Self.areReadReceiptsEnabled(transaction: transaction) {
                pendingReceiptRecorder.recordPendingViewedReceipt(for: message, thread: thread, transaction: transaction)
            }
        case .onThisDevice:
            enqueueLinkedDeviceViewedReceipt(forIncomingMessage: message, transaction: transaction)
            transaction.addSyncCompletion { self.scheduleProcessing() }
            if message.authorAddress.isLocalAddress {
                owsFailDebug("We don't support incoming messages from self.")
                return
            }
            guard let authorAci = self.authorAci(forMessage: message, tx: transaction) else {
                Logger.warn("Dropping receipt for message without an Aci.")
                return
            }
            if Self.areReadReceiptsEnabled(transaction: transaction) {
                receiptSender.enqueueViewedReceipt(for: authorAci, timestamp: message.timestamp, messageUniqueId: message.uniqueId, tx: transaction)
            }
        case .onThisDeviceWhilePendingMessageRequest:
            enqueueLinkedDeviceViewedReceipt(forIncomingMessage: message, transaction: transaction)
            if Self.areReadReceiptsEnabled(transaction: transaction) {
                pendingReceiptRecorder.recordPendingViewedReceipt(for: message, thread: thread, transaction: transaction)
            }
        }
    }

    private func authorAci(forMessage message: TSIncomingMessage, tx: DBReadTransaction) -> Aci? {
        if let authorAddressAci = message.authorAddress.aci {
            // By far the most common case.
            return authorAddressAci
        }
        if let authorAddressPhoneNumber = message.authorAddress.phoneNumber {
            let recipientStore = RecipientStore()
            return recipientStore.fetchRecipient(phoneNumber: authorAddressPhoneNumber, transaction: tx)?.aci
        }
        return nil
    }

    public func storyWasRead(_ storyMessage: StoryMessage, circumstance: OWSReceiptCircumstance, transaction: DBWriteTransaction) {
        switch circumstance {
        case .onLinkedDevice:
            break
        case .onLinkedDeviceWhilePendingMessageRequest:
            owsFailDebug("Unexpectedly had story receipt blocked by message request.")
        case .onThisDeviceWhilePendingMessageRequest:
            owsFailDebug("Unexpectedly had story receipt blocked by message request.")
        case .onThisDevice:
            // We only send read receipts to linked devices, not to the author.
            enqueueLinkedDeviceReadReceipt(forStoryMessage: storyMessage, transaction: transaction)
            transaction.addSyncCompletion { self.scheduleProcessing() }
        }
    }

    public func storyWasViewed(_ storyMessage: StoryMessage, circumstance: OWSReceiptCircumstance, transaction: DBWriteTransaction) {
        switch circumstance {
        case .onLinkedDevice:
            break
        case .onLinkedDeviceWhilePendingMessageRequest:
            owsFailDebug("Unexpectedly had story receipt blocked by message request.")
        case .onThisDeviceWhilePendingMessageRequest:
            owsFailDebug("Unexpectedly had story receipt blocked by message request.")
        case .onThisDevice:
            enqueueLinkedDeviceViewedReceipt(forStoryMessage: storyMessage, transaction: transaction)
            transaction.addSyncCompletion { self.scheduleProcessing() }

            if StoryManager.areViewReceiptsEnabled(tx: transaction) {
                enqueueSenderViewedReceipt(forStoryMessage: storyMessage, transaction: transaction)
            }
        }
    }

    public func incomingGiftWasRedeemed(_ incomingMessage: TSIncomingMessage, transaction: DBWriteTransaction) {
        enqueueLinkedDeviceViewedReceipt(forIncomingMessage: incomingMessage, transaction: transaction)
        transaction.addSyncCompletion { self.scheduleProcessing() }
    }

    public func outgoingGiftWasOpened(_ outgoingMessage: TSOutgoingMessage, transaction: DBWriteTransaction) {
        enqueueLinkedDeviceViewedReceipt(forOutgoingMessage: outgoingMessage, transaction: transaction)
        transaction.addSyncCompletion { self.scheduleProcessing() }
    }

    // MARK: - Settings

    public static func areReadReceiptsEnabled(transaction: DBReadTransaction) -> Bool {
        return keyValueStore.fetchValue(Bool.self, forKey: kOwsReceiptManagerAreReadReceiptsEnabled, tx: transaction) ?? false
    }

    public func setAreReadReceiptsEnabledWithSneakyTransactionAndSyncConfiguration(_ value: Bool) {
        let db = DependenciesBridge.shared.db
        let storageServiceManager = SSKEnvironment.shared.storageServiceManagerRef
        let syncManager = SSKEnvironment.shared.syncManagerRef
        Logger.info("setAreReadReceiptsEnabledWithSneakyTransactionAndSyncConfiguration: \(value)")

        db.write { tx in
            self.setAreReadReceiptsEnabled(value, transaction: tx)
            syncManager.sendConfigurationSyncMessage(tx: tx)
        }

        storageServiceManager.recordPendingLocalAccountUpdates()
    }

    public func setAreReadReceiptsEnabled(_ value: Bool, transaction: DBWriteTransaction) {
        Self.keyValueStore.writeValue(value, forKey: Self.kOwsReceiptManagerAreReadReceiptsEnabled, tx: transaction)
    }

    // MARK: -

    private func processReceiptsForLinkedDevices(transaction: DBWriteTransaction) -> Bool {
        let readReceiptsForLinkedDevices: [ReceiptForLinkedDevice]
        do {
            readReceiptsForLinkedDevices = try Self.toLinkedDevicesReadReceiptMapStore.fetchKeys(tx: transaction).compactMap {
                return try Self.toLinkedDevicesReadReceiptMapStore.fetchJSONAsValue(ReceiptForLinkedDevice.self, forKey: $0, tx: transaction)
            }
        } catch {
            owsFailDebug("Error: \(error).")
            return false
        }

        let viewedReceiptsForLinkedDevices: [ReceiptForLinkedDevice]
        do {
            viewedReceiptsForLinkedDevices = try Self.toLinkedDevicesViewedReceiptMapStore.fetchKeys(tx: transaction).compactMap {
                return try Self.toLinkedDevicesViewedReceiptMapStore.fetchJSONAsValue(ReceiptForLinkedDevice.self, forKey: $0, tx: transaction)
            }
        } catch {
            owsFailDebug("Error: \(error).")
            return false
        }

        guard !readReceiptsForLinkedDevices.isEmpty || !viewedReceiptsForLinkedDevices.isEmpty else {
            return false
        }

        guard let thread = TSContactThread.getOrCreateLocalThread(transaction: transaction) else {
            owsFailDebug("Missing thread.")
            return false
        }

        if !readReceiptsForLinkedDevices.isEmpty {
            let readReceiptsToSend = readReceiptsForLinkedDevices.compactMap { $0.asLinkedDeviceReadReceipt }
            if !readReceiptsToSend.isEmpty {
                let message = OutgoingReadReceiptsSyncMessage(
                    localThread: thread,
                    readReceipts: readReceiptsToSend,
                    tx: transaction,
                )
                let preparedMessage = PreparedOutgoingMessage.preprepared(transientMessageWithoutAttachments: message)
                messageSenderJobQueue.add(message: preparedMessage, transaction: transaction)
            }
            Self.toLinkedDevicesReadReceiptMapStore.removeAll(tx: transaction)
        }

        if !viewedReceiptsForLinkedDevices.isEmpty {
            let viewedReceiptsToSend = viewedReceiptsForLinkedDevices.compactMap { $0.asLinkedDeviceViewedReceipt }
            if !viewedReceiptsToSend.isEmpty {
                let message = OutgoingViewedReceiptsSyncMessage(
                    localThread: thread,
                    viewedReceipts: viewedReceiptsToSend,
                    tx: transaction,
                )
                let preparedMessage = PreparedOutgoingMessage.preprepared(transientMessageWithoutAttachments: message)
                messageSenderJobQueue.add(message: preparedMessage, transaction: transaction)
            }
            Self.toLinkedDevicesViewedReceiptMapStore.removeAll(tx: transaction)
        }

        return true
    }

    func processReceiptsForLinkedDevices() async {
        let didWork = await SSKEnvironment.shared.databaseStorageRef.awaitableWrite { self.processReceiptsForLinkedDevices(transaction: $0) }

        if didWork {
            // Wait N seconds before processing read receipts again.
            // This allows time for a batch to accumulate.
            //
            // We want a value high enough to allow us to effectively de-duplicate,
            // read receipts without being so high that we risk not sending read
            // receipts due to app exit.
            do {
                try await Task.sleep(nanoseconds: 3 * NSEC_PER_SEC)
                await processReceiptsForLinkedDevices()
            } catch {}
        }
    }

    func enqueueLinkedDeviceReadReceipt(
        forMessage message: TSIncomingMessage,
        transaction tx: DBWriteTransaction,
    ) {
        let threadUniqueId = message.uniqueThreadId

        let messageAuthorAddress = message.authorAddress
        assert(messageAuthorAddress.isValid)

        let newReadReceipt = ReceiptForLinkedDevice(
            senderAddress: messageAuthorAddress,
            messageUniqueId: message.uniqueId,
            messageIdTimestamp: message.timestamp,
            timestamp: Date.ows_millisecondTimestamp(),
        )

        if
            let oldReadReceipt = try? Self.toLinkedDevicesReadReceiptMapStore.fetchJSONAsValue(
                ReceiptForLinkedDevice.self,
                forKey: threadUniqueId,
                tx: tx,
            ),
            let oldReadReceiptTargetUniqueId = oldReadReceipt.messageUniqueId,
            let oldReadReceiptTarget = TSIncomingMessage.fetchIncomingMessageViaCache(
                uniqueId: oldReadReceiptTargetUniqueId,
                transaction: tx,
            ),
            oldReadReceiptTarget.sortId > message.sortId
        {
            // If there's an existing linked device read receipt for the same
            // thread that's displayed as more recent, discard this new read
            // receipt.
            //
            // Compared using sortId to de-dupe on the visible ordering in the
            // chat, rather than timestamps (as edits to old messages carry new
            // timestamps).
        } else {
            Self.toLinkedDevicesReadReceiptMapStore.writeValueAsJSON(
                newReadReceipt,
                forKey: threadUniqueId,
                tx: tx,
            )
        }
    }

    func enqueueLinkedDeviceViewedReceipt(
        forIncomingMessage message: TSIncomingMessage,
        transaction: DBWriteTransaction,
    ) {

        self.enqueueLinkedDeviceViewedReceipt(
            messageAuthorAddress: message.authorAddress,
            messageUniqueId: message.uniqueId,
            messageIdTimestamp: message.timestamp,
            transaction: transaction,
        )
    }

    func enqueueLinkedDeviceViewedReceipt(
        forOutgoingMessage message: TSOutgoingMessage,
        transaction: DBWriteTransaction,
    ) {

        guard let localAddress = DependenciesBridge.shared.tsAccountManager.localIdentifiers(tx: transaction)?.aciAddress else {
            owsFailDebug("no local address")
            return
        }

        self.enqueueLinkedDeviceViewedReceipt(
            messageAuthorAddress: localAddress,
            messageUniqueId: message.uniqueId,
            messageIdTimestamp: message.timestamp,
            transaction: transaction,
        )
    }

    func enqueueLinkedDeviceReadReceipt(
        forStoryMessage message: StoryMessage,
        transaction: DBWriteTransaction,
    ) {
        guard !message.authorAddress.isSystemStoryAddress else {
            Logger.info("Not sending linked device read receipt for system story")
            return
        }

        assert(message.authorAddress.isValid)

        let newReadReceipt = ReceiptForLinkedDevice(
            senderAddress: message.authorAddress,
            messageUniqueId: message.uniqueId,
            messageIdTimestamp: message.timestamp,
            timestamp: Date.ows_millisecondTimestamp(),
        )

        // Unlike message read receipts, we send every story message read receipt requested.
        // On the caller side of things, we may choose to only send a read receipt for the latest
        // known message per story context at the time of reading.
        // On the receiving end we keep track of the latest read timestamp per context and should
        // be fine whether we send every read receipt or just the latest; its purely a bandwidth/perf difference.
        Self.toLinkedDevicesReadReceiptMapStore.writeValueAsJSON(newReadReceipt, forKey: message.uniqueId, tx: transaction)
    }

    func enqueueLinkedDeviceViewedReceipt(
        forStoryMessage message: StoryMessage,
        transaction: DBWriteTransaction,
    ) {
        guard !message.authorAddress.isSystemStoryAddress else {
            Logger.info("Not sending linked device viewed receipt for system story")
            return
        }

        self.enqueueLinkedDeviceViewedReceipt(
            messageAuthorAddress: message.authorAddress,
            messageUniqueId: message.uniqueId,
            messageIdTimestamp: message.timestamp,
            transaction: transaction,
        )
    }

    func enqueueSenderViewedReceipt(
        forStoryMessage message: StoryMessage,
        transaction: DBWriteTransaction,
    ) {
        guard !message.authorAddress.isSystemStoryAddress else {
            Logger.info("Not sending sender viewed receipt for system story")
            return
        }
        guard !message.authorAddress.isLocalAddress else {
            Logger.info("We don't support incoming messages from self.")
            return
        }

        receiptSender.enqueueViewedReceipt(
            for: message.authorAci,
            timestamp: message.timestamp,
            messageUniqueId: message.uniqueId,
            tx: transaction,
        )
    }

    private func enqueueLinkedDeviceViewedReceipt(
        messageAuthorAddress: SignalServiceAddress,
        messageUniqueId: String,
        messageIdTimestamp: UInt64,
        transaction: DBWriteTransaction,
    ) {

        assert(messageAuthorAddress.isValid)

        let newViewedReceipt = ReceiptForLinkedDevice(
            senderAddress: messageAuthorAddress,
            messageUniqueId: messageUniqueId,
            messageIdTimestamp: messageIdTimestamp,
            timestamp: Date.ows_millisecondTimestamp(),
        )

        // Unlike read receipts, we must send *every* viewed receipt, so we use
        // `message.uniqueId` as the key. If you read message N, we can assume that
        // messages [0, N-1] have also been read, and this is reflected in the UI
        // via the unread marker. However, if you view message N (whether it's view
        // once, voice note, etc.), this has no bearing on whether or not you've
        // viewed other messages in the chat.
        Self.toLinkedDevicesViewedReceiptMapStore.writeValueAsJSON(newViewedReceipt, forKey: messageUniqueId, tx: transaction)
    }

    private func processReceiptsFromLinkedDevice<T>(
        _ receiptProtos: [T],
        senderAciBinary: KeyPath<T, Data?>,
        messageTimestamp: KeyPath<T, UInt64>,
        registeredState: RegisteredState,
        tx: DBWriteTransaction,
        markMessage: (TSMessage) -> Void,
        markStoryMessage: (StoryMessage) -> Void,
    ) -> [T] {
        var earlyReceiptProtos = [T]()
        let messageTimestamps = receiptProtos.map { $0[keyPath: messageTimestamp] }
        Logger.info("Handling \(receiptProtos.count) \(T.self)(s) w/timestamps: \(messageTimestamps)")
        for receiptProto in receiptProtos {
            guard let senderAci = try? receiptProto[keyPath: senderAciBinary].map({ try Aci.parseFrom(serviceIdBinary: $0) }) else {
                owsFailDebug("Missing ACI.")
                continue
            }
            let messageTimestamp = receiptProto[keyPath: messageTimestamp]
            guard messageTimestamp > 0, Timestamp.isValid(messageTimestamp) else {
                owsFailDebug("Invalid timestamp.")
                continue
            }

            let interactions: [TSInteraction]
            do {
                interactions = try InteractionFinder.fetchInteractions(
                    timestamp: messageTimestamp,
                    transaction: tx,
                )
            } catch {
                owsFailDebug("Error loading interactions: \(error)")
                interactions = []
            }

            let messages = interactions.compactMap({ $0 as? TSMessage }).filter {
                switch $0 {
                case is TSOutgoingMessage:
                    return senderAci == registeredState.localIdentifiers.aci
                case let incomingMessage as TSIncomingMessage:
                    return senderAci == incomingMessage.authorAddress.serviceId
                default:
                    return false
                }
            }

            if !messages.isEmpty {
                messages.forEach { markMessage($0) }
                continue
            }

            let storyMessage = StoryFinder.story(timestamp: messageTimestamp, author: senderAci, transaction: tx)
            if let storyMessage {
                markStoryMessage(storyMessage)
                continue
            }

            earlyReceiptProtos.append(receiptProto)
        }
        return earlyReceiptProtos
    }

    func processReadReceiptsFromLinkedDevice(
        _ readReceiptProtos: [SSKProtoSyncMessageRead],
        readTimestamp: UInt64,
        registeredState: RegisteredState,
        tx: DBWriteTransaction,
    ) -> [SSKProtoSyncMessageRead] {
        return processReceiptsFromLinkedDevice(
            readReceiptProtos,
            senderAciBinary: \.senderAciBinary,
            messageTimestamp: \.timestamp,
            registeredState: registeredState,
            tx: tx,
            markMessage: {
                markMessageAsReadOnLinkedDevice($0, readTimestamp: readTimestamp, tx: tx)
            },
            markStoryMessage: {
                $0.markAsRead(at: readTimestamp, circumstance: .onLinkedDevice, transaction: tx)
            },
        )
    }

    func processViewedReceiptsFromLinkedDevice(
        _ viewedReceiptProtos: [SSKProtoSyncMessageViewed],
        viewedTimestamp: UInt64,
        registeredState: RegisteredState,
        tx: DBWriteTransaction,
    ) -> [SSKProtoSyncMessageViewed] {
        return processReceiptsFromLinkedDevice(
            viewedReceiptProtos,
            senderAciBinary: \.senderAciBinary,
            messageTimestamp: \.timestamp,
            registeredState: registeredState,
            tx: tx,
            markMessage: {
                markMessageAsViewedOnLinkedDevice($0, viewedTimestamp: viewedTimestamp, tx: tx)
            },
            markStoryMessage: {
                $0.markAsViewed(at: viewedTimestamp, circumstance: .onLinkedDevice, transaction: tx)
            },
        )
    }

    // MARK: - Mark as read

    /// Serializes calls to `markAsReadLocally` per-thread.
    private let markAsReadTaskQueues = KeyedConcurrentTaskQueue<TSThread.RowId>(
        concurrentLimitPerKey: 1,
    )

    /// Tallies one write transaction's worth of work in `markAsReadLocally`.
    private struct MarkAsReadBatch {
        /// Records taken from the cursor, including ones we skipped.
        var recordCount = 0
        /// Records we actually marked as read.
        var markedCount = 0

        /// Whether or not we can read more records in this batch.
        /// - Important
        /// Considers the number of records, not the number marked read, to
        /// avoid unbounded fetching in pathological cases.
        var canReadMoreRecords: Bool {
            return recordCount < 500
        }
    }

    public func markAsReadLocally(
        beforeSortId sortId: UInt64,
        thread: TSThread,
        hasPendingMessageRequest: Bool,
    ) async {
        await markAsReadTaskQueues.runWithoutTaskCancellationHandler(forKey: thread.sqliteRowId!) {
            await _markAsReadLocally(
                beforeSortId: sortId,
                thread: thread,
                hasPendingMessageRequest: hasPendingMessageRequest,
            )
        }
    }

    private func _markAsReadLocally(
        beforeSortId: UInt64,
        thread: TSThread,
        hasPendingMessageRequest: Bool,
    ) async {
        let db = DependenciesBridge.shared.db
        let interactionFinder = InteractionFinder(threadUniqueId: thread.uniqueId)

        let hasSomethingToMarkRead = db.read { tx in
            if interactionFinder.hasUnreadMessage(beforeSortId: beforeSortId, tx: tx) {
                return true
            }
            let anyUnreadReaction = ReactionFinder.fetchNextUnreadReaction(
                inThreadId: thread.sqliteRowId.owsFailUnwrap("must exist"),
                upThroughMessageId: Int64(beforeSortId),
                tx: tx,
            )
            if anyUnreadReaction != nil {
                return true
            }
            return false
        }
        guard hasSomethingToMarkRead else {
            // If we have nothing to mark as read, avoid opening a write.
            return
        }

        let circumstance: OWSReceiptCircumstance
        if hasPendingMessageRequest {
            circumstance = .onThisDeviceWhilePendingMessageRequest
        } else {
            circumstance = .onThisDevice
        }

        let logger = PrefixedLogger(prefix: "\(circumstance)")
        let readTimestamp = Date().ows_millisecondsSince1970

        logger.info("readTimestamp: \(readTimestamp)")

        // First, do all unread messages.
        while true {
            let batch = await markUnreadMessagesBatch(
                beforeSortId: beforeSortId,
                thread: thread,
                circumstance: circumstance,
                readTimestamp: readTimestamp,
                logger: logger,
            )

            guard shouldProcessAnotherBatch(batch, of: "unread messages", logger: logger) else {
                break
            }
        }

        // Next, outgoing messages with unread reactions.
        while true {
            let batch = await markUnreadReactionsBatch(
                beforeSortId: beforeSortId,
                thread: thread,
                readTimestamp: readTimestamp,
                logger: logger,
            )

            guard shouldProcessAnotherBatch(batch, of: "unread reactions", logger: logger) else {
                break
            }
        }

        db.read { tx in
            // There may be nothing left to remind about
            unreadReminderManager.reconcile(thread: thread, tx: tx)
        }
    }

    /// Whether another batch is worth running after the given one.
    private func shouldProcessAnotherBatch(
        _ batch: MarkAsReadBatch,
        of description: String,
        logger: PrefixedLogger,
    ) -> Bool {
        // A partial batch means the cursor was exhausted.
        if batch.canReadMoreRecords {
            return false
        }

        // If we made it through an entire batch without making any forward
        // progress, stop. This should never happen, but enough consecutive
        // invalid interaction rows could, for example, produce this.
        if batch.markedCount == 0 {
            owsFailDebug("Marked nothing in a full batch of \(description)!", logger: logger)
            return false
        }

        return true
    }

    /// Mark at most one batch of unread messages as read.
    private func markUnreadMessagesBatch(
        beforeSortId: UInt64,
        thread: TSThread,
        circumstance: OWSReceiptCircumstance,
        readTimestamp: UInt64,
        logger: PrefixedLogger,
    ) async -> MarkAsReadBatch {
        let db = DependenciesBridge.shared.db
        let interactionFinder = InteractionFinder(threadUniqueId: thread.uniqueId)

        return await db.awaitableWrite { tx -> MarkAsReadBatch in
            var batch = MarkAsReadBatch()
            var cursor = interactionFinder.fetchUnreadMessages(
                beforeSortId: beforeSortId,
                tx: tx,
            )

            while
                batch.canReadMoreRecords,
                let record = cursor.next()
            {
                batch.recordCount += 1

                let nextInteraction: TSInteraction
                do {
                    nextInteraction = try TSInteraction.fromRecord(record)
                } catch {
                    owsFailDebug("Failed to instantiate unread TSInteraction! \(error)", logger: logger)
                    continue
                }

                guard let readTracking = nextInteraction as? OWSReadTracking else {
                    owsFailDebug("Unread TSInteraction was not OWSReadTracking?", logger: logger)
                    continue
                }

                readTracking.markAsRead(
                    atTimestamp: readTimestamp,
                    thread: thread,
                    circumstance: circumstance,
                    shouldClearNotifications: true,
                    transaction: tx,
                )
                batch.markedCount += 1
            }

            return batch
        }
    }

    /// Mark at most one batch of "unread reactions on outgoing messages" as
    /// read, enqueuing sync messages for the resulting receipts.
    private func markUnreadReactionsBatch(
        beforeSortId: UInt64,
        thread: TSThread,
        readTimestamp: UInt64,
        logger: PrefixedLogger,
    ) async -> MarkAsReadBatch {
        let db = DependenciesBridge.shared.db
        let messageSenderJobQueue = SSKEnvironment.shared.messageSenderJobQueueRef
        let notificationPresenter = SSKEnvironment.shared.notificationPresenterRef
        let tsAccountManager = DependenciesBridge.shared.tsAccountManager

        return await db.awaitableWrite { tx -> MarkAsReadBatch in
            var batch = MarkAsReadBatch()
            let localAci = tsAccountManager.localIdentifiers(tx: tx)?.aci
            var receiptsForMessage = [LinkedDeviceReadReceipt]()

            while
                batch.canReadMoreRecords,
                let record = ReactionFinder.fetchNextUnreadReaction(
                    inThreadId: thread.sqliteRowId.owsFailUnwrap("must exist"),
                    upThroughMessageId: Int64(beforeSortId),
                    tx: tx,
                )
            {
                batch.recordCount += 1

                let reactionFinder = ReactionFinder(messageId: record.messageId)
                let unreadReactions = reactionFinder.fetchUnreadReactions(inThreadId: record.threadId, tx: tx)
                for var unreadReaction in unreadReactions {
                    notificationPresenter.cancelNotifications(reactionId: unreadReaction.id, tx: tx)
                    unreadReaction.markRead(tx: tx)
                }
                batch.markedCount += 1

                if let localAci {
                    guard
                        let interaction = InteractionFinder.fetch(
                            rowId: record.messageId,
                            transaction: tx,
                        ),
                        let outgoingMessage = interaction as? TSOutgoingMessage
                    else {
                        logger.warn("Missing or non-outgoing message for reaction.")
                        continue
                    }

                    receiptsForMessage.append(LinkedDeviceReadReceipt(
                        senderAci: localAci,
                        messageUniqueId: outgoingMessage.uniqueId,
                        messageIdTimestamp: outgoingMessage.timestamp,
                        readTimestamp: readTimestamp,
                    ))
                }
            }

            if
                !receiptsForMessage.isEmpty,
                let localThread = TSContactThread.getOrCreateLocalThread(transaction: tx)
            {
                for receiptChunk in receiptsForMessage.chunked(by: 500) {
                    let syncMessage = OutgoingReadReceiptsSyncMessage(
                        localThread: localThread,
                        readReceipts: Array(receiptChunk),
                        tx: tx,
                    )
                    messageSenderJobQueue.add(
                        message: PreparedOutgoingMessage.preprepared(
                            transientMessageWithoutAttachments: syncMessage,
                        ),
                        transaction: tx,
                    )
                }
            }

            return batch
        }
    }

    private func markAsRead(
        beforeSortId sortId: UInt64,
        thread: TSThread,
        readTimestamp: UInt64,
        circumstance: OWSReceiptCircumstance,
        shouldClearNotifications: Bool,
        tx: DBWriteTransaction,
    ) -> [String] {
        owsAssertDebug(sortId > 0)
        let interactionFinder = InteractionFinder(threadUniqueId: thread.uniqueId)

        var cursor = interactionFinder.fetchUnreadMessages(
            beforeSortId: sortId,
            tx: tx,
        )
        var readUniqueIds = [String]()
        while let interactionRecord = cursor.next() {
            do {
                let interaction = try TSInteraction.fromRecord(interactionRecord)

                guard let readItem = interaction as? OWSReadTracking else {
                    owsFailDebug("TSInteraction was not OWSReadTracking?")
                    continue
                }

                readItem.markAsRead(
                    atTimestamp: readTimestamp,
                    thread: thread,
                    circumstance: circumstance,
                    shouldClearNotifications: shouldClearNotifications,
                    transaction: tx,
                )
                readUniqueIds.append(readItem.uniqueId)
            } catch {
                owsFailDebug("Failed to instantiate TSInteraction! \(error)")
            }
        }

        return readUniqueIds
    }

    func markMessageAsReadOnLinkedDevice(
        _ message: TSMessage,
        readTimestamp: UInt64,
        tx: DBWriteTransaction,
    ) {
        let notificationPresenter = SSKEnvironment.shared.notificationPresenterRef
        switch message {
        case let incomingMessage as TSIncomingMessage:
            guard let thread = message.thread(tx: tx) else {
                break
            }
            let circumstance = linkedDeviceReceiptCircumstance(for: thread, tx: tx)

            // Always re-mark the message as read to ensure any earlier read time is
            // applied to disappearing messages.
            incomingMessage.markAsRead(
                atTimestamp: readTimestamp,
                thread: thread,
                circumstance: circumstance,
                // Do not automatically clear notifications; we will do so below.
                shouldClearNotifications: false,
                transaction: tx,
            )

            // Also mark any unread messages appearing earlier in the thread as read.
            let markedAsReadIds = self.markAsRead(
                beforeSortId: incomingMessage.sortId,
                thread: thread,
                readTimestamp: readTimestamp,
                circumstance: circumstance,
                // Do not automatically clear notifications; we will do so below.
                shouldClearNotifications: false,
                tx: tx,
            )

            // Clear notifications for all the now-marked-read messages in one batch.
            notificationPresenter.cancelNotifications(messageIds: [incomingMessage.uniqueId] + markedAsReadIds)

            // There may be nothing left to remind about
            unreadReminderManager.reconcile(thread: thread, tx: tx)
        case let outgoingMessage as TSOutgoingMessage:
            guard let thread = message.thread(tx: tx) else {
                break
            }
            // Outgoing messages are always "read", but if we get a receipt
            // from our linked device about one that indicates that any reactions
            // we received on this message should also be marked read.
            let messageId = outgoingMessage.sqliteRowId.owsFailUnwrap("must exist")
            let unreadReactions = ReactionFinder(messageId: messageId).fetchUnreadReactions(
                inThreadId: thread.sqliteRowId.owsFailUnwrap("must exist"),
                tx: tx,
            )
            for var unreadReaction in unreadReactions {
                notificationPresenter.cancelNotifications(reactionId: unreadReaction.id, tx: tx)
                unreadReaction.markRead(tx: tx)
            }
        default:
            owsFailDebug("Message was neither incoming nor outgoing!")
        }
    }

    func markMessageAsViewedOnLinkedDevice(_ message: TSMessage, viewedTimestamp: UInt64, tx: DBWriteTransaction) {
        if message.giftBadge != nil {
            message.anyUpdateMessage(transaction: tx) { obj in
                switch obj {
                case let incomingMessage as TSIncomingMessage:
                    incomingMessage.giftBadge?.redemptionState = .redeemed
                case let outgoingMessage as TSOutgoingMessage:
                    outgoingMessage.giftBadge?.redemptionState = .opened
                default:
                    owsFailDebug("Unexpected giftBadge message")
                }
            }
            return
        }

        switch message {
        case let incomingMessage as TSIncomingMessage:
            guard let thread = message.thread(tx: tx) else {
                break
            }
            let circumstance = linkedDeviceReceiptCircumstance(for: thread, tx: tx)
            incomingMessage.markAsViewed(
                atTimestamp: viewedTimestamp,
                thread: thread,
                circumstance: circumstance,
                transaction: tx,
            )
        default:
            break
        }
    }

    private func linkedDeviceReceiptCircumstance(for thread: TSThread, tx: DBReadTransaction) -> OWSReceiptCircumstance {
        if thread.hasPendingMessageRequest(transaction: tx) {
            return .onLinkedDeviceWhilePendingMessageRequest
        } else {
            return .onLinkedDevice
        }
    }

    static func markAllCallInteractionsAsReadLocally(
        beforeSQLId sqlId: NSNumber?, /* Clears everything if nil */
        thread: TSThread,
        transaction tx: DBWriteTransaction,
    ) {
        var sql = """
        UPDATE \(InteractionRecord.databaseTableName)
        \(DEBUG_INDEXED_BY("index_model_TSInteraction_UnreadMessages"))
        SET read = 1
        WHERE \(interactionColumn: .read) = 0
        AND \(interactionColumn: .threadUniqueId) = ?
        AND \(interactionColumn: .recordType) = ?
        """
        var arguments: StatementArguments = [thread.uniqueId, SDSRecordType.call.rawValue]
        if let sqlId {
            sql += " AND \(interactionColumn: .id) <= ?"
            arguments += [sqlId]
        }
        failIfThrows {
            try tx.database.execute(
                sql: sql,
                arguments: arguments,
            )
        }
    }

    // MARK: -

    /// Fetches outgoing messages that need to have incoming receipts applied to them.
    private func outgoingMessages(sentAt timestamp: UInt64, tx: DBReadTransaction) -> [TSOutgoingMessage] {
        let interactions: [TSInteraction]
        do {
            interactions = try InteractionFinder.fetchInteractions(timestamp: timestamp, transaction: tx)
        } catch {
            owsFailDebug("Error loading interactions: \(error)")
            interactions = []
        }

        let result = interactions.compactMap({ $0 as? TSOutgoingMessage })

        if result.count > 1 {
            Logger.error("More than one matching message with timestamp: \(timestamp)")
        }

        return result
    }

    /// Processes a bundle of `sentTimestamps` from a receipt from another user.
    ///
    /// - Returns: A subset of `sentTimestamps` that don't have corresponding
    /// messages. These should be persisted by the caller since the messages
    /// might arrive after the receipts.
    private func processReceiptsForMessages(
        sentAt sentTimestamps: [UInt64],
        tx: DBReadTransaction,
        handleTimestampMessages: (UInt64, [TSOutgoingMessage]) -> Bool,
    ) -> [UInt64] {
        return sentTimestamps.filter { sentTimestamp in
            let messages = outgoingMessages(sentAt: sentTimestamp, tx: tx)
            return !handleTimestampMessages(sentTimestamp, messages)
        }
    }

    /// Processes a bundle of delivery receipts from another user.
    ///
    /// - Returns: A subset of `sentTimestamps` that don't have corresponding
    /// messages. These should be persisted by the caller since the messages
    /// might arrive after the receipts.
    func processDeliveryReceipts(
        from recipientServiceId: ServiceId,
        recipientDeviceId: DeviceId,
        sentTimestamps: [UInt64],
        deliveryTimestamp: UInt64,
        localIdentifiers: LocalIdentifiers,
        context: DeliveryReceiptContext,
        tx: DBWriteTransaction,
    ) -> [UInt64] {
        return processReceiptsForMessages(sentAt: sentTimestamps, tx: tx) { _, messages in
            if !messages.isEmpty {
                for message in messages {
                    message.update(
                        withDeliveredRecipient: SignalServiceAddress(recipientServiceId),
                        deviceId: recipientDeviceId,
                        deliveryTimestamp: deliveryTimestamp,
                        localIdentifiers: localIdentifiers,
                        context: context,
                        tx: tx,
                    )
                }
                return true
            }
            return false
        }
    }

    /// Processes a bundle of read receipts from another user.
    ///
    /// - Returns: A subset of `sentTimestamps` that don't have corresponding
    /// messages. These should be persisted by the caller since the messages
    /// might arrive after the receipts.
    func processReadReceipts(
        from recipientAci: Aci,
        recipientDeviceId: DeviceId,
        sentTimestamps: [UInt64],
        readTimestamp: UInt64,
        localIdentifiers: LocalIdentifiers,
        tx: DBWriteTransaction,
    ) -> [UInt64] {
        guard Self.areReadReceiptsEnabled(transaction: tx) else {
            return []
        }
        return processReceiptsForMessages(sentAt: sentTimestamps, tx: tx) { _, messages in
            if !messages.isEmpty {
                // TODO: We might also need to "mark as read by recipient" any older messages
                // from us in that thread. Or maybe this state should hang on the thread?
                for message in messages {
                    message.update(
                        withReadRecipient: SignalServiceAddress(recipientAci),
                        deviceId: recipientDeviceId,
                        readTimestamp: readTimestamp,
                        localIdentifiers: localIdentifiers,
                        tx: tx,
                    )
                }
                return true
            }
            return false
        }
    }

    /// Processes a bundle of viewed receipts from another user.
    ///
    /// - Returns: A subset of `sentTimestamps` that don't have corresponding
    /// messages. These should be persisted by the caller since the messages
    /// might arrive after the receipts.
    func processViewedReceipts(
        from recipientAci: Aci,
        recipientDeviceId: DeviceId,
        sentTimestamps: [UInt64],
        viewedTimestamp: UInt64,
        localIdentifiers: LocalIdentifiers,
        tx: DBWriteTransaction,
    ) -> [UInt64] {
        return processReceiptsForMessages(sentAt: sentTimestamps, tx: tx) { sentTimestamp, messages in
            if !messages.isEmpty {
                if Self.areReadReceiptsEnabled(transaction: tx) {
                    for message in messages {
                        message.update(
                            withViewedRecipient: SignalServiceAddress(recipientAci),
                            deviceId: recipientDeviceId,
                            viewedTimestamp: viewedTimestamp,
                            localIdentifiers: localIdentifiers,
                            tx: tx,
                        )
                    }
                } else {
                    Logger.info("Ignoring incoming receipt message as read receipts are disabled.")
                }
                return true
            }
            let localAci = localIdentifiers.aci
            let storyMessage = StoryFinder.story(timestamp: sentTimestamp, author: localAci, transaction: tx)
            if let storyMessage {
                if StoryManager.areViewReceiptsEnabled(tx: tx) {
                    storyMessage.markAsViewed(
                        at: viewedTimestamp,
                        by: recipientAci,
                        transaction: tx,
                    )
                } else {
                    Logger.info("Ignoring incoming story receipt message as view receipts are disabled.")
                }
                return true
            }
            return false
        }
    }
}
