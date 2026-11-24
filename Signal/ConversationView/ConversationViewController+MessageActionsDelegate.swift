//
// Copyright 2020 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import AVFAudio
import LibSignalClient
import SignalServiceKit
import SignalUI

extension ConversationViewController: MessageActionsDelegate {
    func messageActionsEditItem(_ itemViewModel: CVItemViewModelImpl) {
        let hasUnsavedDraft: Bool

        if let inputToolbar {
            hasUnsavedDraft = inputToolbar.hasUnsavedDraft
        } else {
            hasUnsavedDraft = false
        }

        if hasUnsavedDraft {
            let sheet = ActionSheetController(
                title: OWSLocalizedString("DISCARD_DRAFT_CONFIRMATION_TITLE", comment: "Title for confirmation prompt when discarding a draft before editing a message"),
                message: OWSLocalizedString("DISCARD_DRAFT_CONFIRMATION_MESSAGE", comment: "Message/subtitle for confirmation prompt when discarding a draft before editing a message"),
            )
            sheet.addAction(
                ActionSheetAction(title: CommonStrings.discardButton, style: .destructive) { [self] _ in
                    populateMessageEdit(itemViewModel)
                },
            )
            sheet.addAction(.cancel)
            present(sheet, animated: true)
        } else {
            populateMessageEdit(itemViewModel)
        }
    }

    func populateMessageEdit(_ itemViewModel: CVItemViewModelImpl) {
        guard let message = itemViewModel.interaction as? TSOutgoingMessage else {
            return owsFailDebug("Invalid interaction.")
        }

        var editValidationError: EditSendValidationError?
        var quotedReplyModel: DraftQuotedReplyModel?
        SSKEnvironment.shared.databaseStorageRef.read { transaction in

            // If edit send validation fails (timeframe expired,
            // too many edits, etc), display a message here.
            if
                let error = context.editManager.validateCanSendEdit(
                    targetMessageTimestamp: message.timestamp,
                    thread: self.thread,
                    tx: transaction,
                )
            {
                editValidationError = error
                return
            }

            quotedReplyModel = buildDraftQuotedReplyForEditing(message, tx: transaction)
        }

        if let editValidationError {
            OWSActionSheets.showActionSheet(message: editValidationError.localizedDescription)
        } else {
            inputToolbar?.quotedReplyDraft = quotedReplyModel
            inputToolbar?.editTarget = message

            inputToolbar?.editThumbnail = nil
            let imageStream = itemViewModel.bodyMediaAttachmentStreams.first(where: {
                $0.contentType.isImage
            })
            if let imageStream {
                Task {
                    guard let image = await imageStream.thumbnailImage(quality: .small) else {
                        owsFailDebug("Could not load thumnail.")
                        return
                    }
                    guard let inputToolbar, inputToolbar.isEditingMessage else { return }
                    inputToolbar.editThumbnail = image
                }
            }

            inputToolbar?.beginEditingMessage()
        }
    }

    func messageActionsShowDetailsForItem(_ itemViewModel: CVItemViewModelImpl) {
        showDetailView(itemViewModel)
    }

    func prepareDetailViewForInteractivePresentation(_ itemViewModel: CVItemViewModelImpl) {
        guard let message = itemViewModel.interaction as? TSMessage else {
            return owsFailDebug("Invalid interaction.")
        }

        guard let panHandler else {
            return owsFailDebug("Missing panHandler")
        }

        let detailVC = MessageDetailViewController(
            message: message,
            threadViewModel: self.threadViewModel,
            spoilerState: self.viewState.spoilerState,
            editManager: self.context.editManager,
            thread: thread,
        )
        detailVC.detailDelegate = self
        homeTabBarController?.navigationTransitionDelegate = detailVC
        panHandler.messageDetailViewController = detailVC
    }

    func showDetailView(_ itemViewModel: CVItemViewModelImpl) {
        guard let message = itemViewModel.interaction as? TSMessage else {
            owsFailDebug("Invalid interaction.")
            return
        }

        let panHandler = viewState.panHandler

        let detailVC: MessageDetailViewController
        if
            let panHandler,
            let messageDetailViewController = panHandler.messageDetailViewController,
            messageDetailViewController.message.uniqueId == message.uniqueId
        {
            detailVC = messageDetailViewController
            detailVC.pushPercentDrivenTransition = panHandler.percentDrivenTransition
        } else {
            detailVC = MessageDetailViewController(
                message: message,
                threadViewModel: self.threadViewModel,
                spoilerState: self.viewState.spoilerState,
                editManager: self.context.editManager,
                thread: thread,
            )
            detailVC.detailDelegate = self
            homeTabBarController?.navigationTransitionDelegate = detailVC
        }
        // We don't create the navigation controller, therefore
        // assign the delegate just before the transition start.
        navigationController?.delegate = homeTabBarController
        navigationController?.pushViewController(detailVC, animated: true)
    }

    func messageActionsReplyToItem(_ itemViewModel: CVItemViewModelImpl) {
        populateReplyForMessage(itemViewModel)
    }

    // Gets called on the group view controller
    func messageActionsReplyPrivatelyToItem(_ itemViewModel: CVItemViewModelImpl) {
        AssertIsOnMainThread()

        enum PrivateReplyResult {
            case unavailable
            case blocked(SignalServiceAddress)
            case unsupported
            case ready(ThreadReplyInfo, author: SignalServiceAddress, hasUnsavedEdit: Bool)
        }

        let db = DependenciesBridge.shared.db
        let threadFinder = ThreadFinder()
        let blockingManager = SSKEnvironment.shared.blockingManagerRef
        let recipientStore = RecipientStore()
        let recipientCapabilityStore = DependenciesBridge.shared.recipientCapabilityStore

        let result = db.read { tx -> PrivateReplyResult in
            guard
                let message = TSIncomingMessage.fetchIncomingMessageViaCache(
                    uniqueId: itemViewModel.interaction.uniqueId,
                    transaction: tx,
                ),
                let group = message.thread(tx: tx) as? TSGroupThread,
                MessageActionBuilder.canReplyPrivately(message: message, thread: group),
                let groupId = try? group.groupIdentifier,
                let authorAci = message.authorAddress.aci,
                !threadFinder.hasPendingMessageRequest(thread: group, transaction: tx)
            else {
                return .unavailable
            }
            let author = message.authorAddress
            if blockingManager.isAddressBlocked(author, transaction: tx) {
                return .blocked(author)
            }

            // Check recipient's capability
            guard
                let recipient = recipientStore.fetchRecipient(serviceId: authorAci, transaction: tx),
                recipientCapabilityStore.isEnabled(
                    capability: .replyPrivately,
                    recipientRowId: recipient.id,
                    tx: tx,
                ) == true
            else {
                return .unsupported
            }

            let replyInfo = ThreadReplyInfo(
                timestamp: message.timestamp,
                author: authorAci,
                privateReplyGroupId: groupId.serialize(),
            )
            let hasUnsavedEdit = TSContactThread.getWithContactAddress(author, transaction: tx).map {
                Self.hasUnsavedEdit(in: $0, tx: tx)
            } ?? false
            return .ready(replyInfo, author: author, hasUnsavedEdit: hasUnsavedEdit)
        }
        switch result {
        case .unavailable:
            break
        case .blocked(let address):
            BlockListUIUtils.showUnblockAddressActionSheet(address, from: self) { [weak self] isBlocked in
                if !isBlocked {
                    self?.messageActionsReplyPrivatelyToItem(itemViewModel)
                }
            }
        case .unsupported:
            presentToastCVC(OWSLocalizedString(
                "PRIVATE_REPLY_RECIPIENT_UNSUPPORTED",
                comment: "Toast shown in a group chat when the author of a message does not support receiving private replies.",
            ))
        case .ready(let replyInfo, let author, let hasUnsavedEdit):
            let saveAndOpen = {
                Self.saveDraftAndOpenPrivateReply(replyInfo, author: author)
            }
            if hasUnsavedEdit {
                OWSActionSheets.showPendingChangesActionSheet(discardAction: saveAndOpen)
            } else {
                saveAndOpen()
            }
        }
    }

    private static func hasUnsavedEdit(in thread: TSThread, tx: DBReadTransaction) -> Bool {
        guard let editTarget = thread.editTarget(transaction: tx) else {
            return false
        }
        return thread.currentDraft(transaction: tx)?.text != editTarget.body
    }

    private static func saveDraftAndOpenPrivateReply(_ replyInfo: ThreadReplyInfo, author: SignalServiceAddress) {
        Task { @MainActor in
            let thread = await DependenciesBridge.shared.db.awaitableWrite { tx in
                let thread = TSContactThread.getOrCreateThread(withContactAddress: author, transaction: tx)
                // A reply replaces a message edit, along with the edit's text.
                // Otherwise, keep any text being composed.
                let hasEditTarget = thread.editTargetTimestamp != nil
                thread.updateWithDraft(
                    draftMessageBody: hasEditTarget ? nil : thread.currentDraft(transaction: tx),
                    replyInfo: replyInfo,
                    editTargetTimestamp: nil,
                    transaction: tx,
                )
                return thread
            }
            SignalApp.shared.presentConversationForThread(
                threadUniqueId: thread.uniqueId,
                action: .privateReply,
                animated: true,
            )
        }
    }

    // Gets called on the target 1:1 chat view controller
    func startPrivateReply() {
        // With a pending message request, the saved draft appears once the request is accepted.
        guard requestView == nil, let inputToolbar else {
            return
        }
        uiMode = .normal

        // Reload the draft in case this chat's composer was built before the reply was saved.
        let replyInfo = SSKEnvironment.shared.databaseStorageRef.read { tx in
            DependenciesBridge.shared.threadReplyInfoStore.fetch(for: thread.uniqueId, tx: tx)
        }
        guard let reply = replyInfo.flatMap(buildDraftQuotedReply(_:)) else {
            return
        }
        Self.applyQuotedReply(reply, to: inputToolbar)
    }

    func populateReplyForMessage(_ itemViewModel: CVItemViewModelImpl) {
        AssertIsOnMainThread()

        guard let inputToolbar else {
            return
        }

        self.uiMode = .normal

        let load: () -> DraftQuotedReplyModel? = {
            guard let message = itemViewModel.interaction as? TSMessage else {
                return nil
            }
            return SSKEnvironment.shared.databaseStorageRef.read { transaction in
                if message is OWSPaymentMessage {
                    return DraftQuotedReplyModel.fromOriginalPaymentMessage(message, tx: transaction)
                }
                return DependenciesBridge.shared.quotedReplyManager.buildDraftQuotedReply(
                    originalMessage: message,
                    privateReplyGroupId: nil,
                    loadNormalizedImage: NormalizedImage.loadImage(imageSource:maxPixelSize:),
                    tx: transaction,
                )
            }
        }
        guard let quotedReply = load() else {
            owsFailDebug("Could not build quoted reply.")
            return
        }

        Self.applyQuotedReply(quotedReply, to: inputToolbar)
    }

    private static func applyQuotedReply(_ reply: DraftQuotedReplyModel, to inputToolbar: ConversationInputToolbar) {
        inputToolbar.editTarget = nil
        inputToolbar.quotedReplyDraft = reply
        inputToolbar.beginEditingMessage()
    }

    func messageActionsForwardItem(_ itemViewModel: CVItemViewModelImpl) {
        AssertIsOnMainThread()

        ForwardMessageViewController.present(forItemViewModel: itemViewModel, from: self, delegate: self)
    }

    func messageActionsStartedSelect(initialItem itemViewModel: CVItemViewModelImpl) {
        uiMode = .selection

        selectionState.add(itemViewModel: itemViewModel, selectionType: .allContent)
    }

    func messageActionsDeleteItem(_ itemViewModel: CVItemViewModelImpl) {
        itemViewModel.interaction.presentDeletionActionSheet(from: self)
    }

    func messageActionsSpeakItem(_ itemViewModel: CVItemViewModelImpl) {
        guard let textValue = itemViewModel.displayableBodyText?.fullTextValue else {
            return
        }

        let utterance: AVSpeechUtterance = {
            switch textValue {
            case .text(let text):
                return AVSpeechUtterance(string: text)
            case .attributedText(let attributedText):
                return AVSpeechUtterance(attributedString: attributedText)
            case .messageBody(let messageBody):
                return messageBody.utterance
            }
        }()

        AppEnvironment.shared.speechManagerRef.speak(utterance)
    }

    func messageActionsStopSpeakingItem(_ itemViewModel: CVItemViewModelImpl) {
        AppEnvironment.shared.speechManagerRef.stop()
    }

    func messageActionsShowPaymentDetails(_ itemViewModel: CVItemViewModelImpl) {
        guard let contactAddress = (thread as? TSContactThread)?.contactAddress else {
            owsFailDebug("Should be contact thread")
            return
        }
        let contactName = SSKEnvironment.shared.databaseStorageRef.read { tx in
            return SSKEnvironment.shared.contactManagerRef.displayName(for: contactAddress, tx: tx).resolvedValue()
        }

        let paymentHistoryItem: PaymentsHistoryItem
        if
            let archivedPayment = itemViewModel.archivedPaymentAttachment?.archivedPayment,
            let item = ArchivedPaymentHistoryItem(
                archivedPayment: archivedPayment,
                address: contactAddress,
                displayName: contactName,
                interaction: itemViewModel.interaction,
            )
        {
            paymentHistoryItem = item
        } else if let paymentModel = itemViewModel.paymentAttachment?.model {
            paymentHistoryItem = PaymentsHistoryModelItem(paymentModel: paymentModel, displayName: contactName)
        } else {
            owsFailDebug("We should have a matching TSPaymentModel at this point")
            return
        }

        let paymentsDetailViewController = PaymentsDetailViewController(paymentItem: paymentHistoryItem)
        navigationController?.pushViewController(paymentsDetailViewController, animated: true)
    }

    func messageActionsEndPoll(_ itemViewModel: CVItemViewModelImpl) {
        if let poll = itemViewModel.componentState.poll?.state.poll {
            do {
                try DependenciesBridge.shared.pollMessageManager.sendPollTerminateMessage(poll: poll, thread: thread)
            } catch {
                Logger.error("Failed to end poll: \(error)")
            }
        }
    }

    func sendPinMessageChange(pinMessage: TransientOutgoingMessage) async throws {
        let db = DependenciesBridge.shared.db
        let messageSenderJobQueue = SSKEnvironment.shared.messageSenderJobQueueRef
        let pinnedMessageManager = DependenciesBridge.shared.pinnedMessageManager

        let sendPromise = await db.awaitableWrite { tx in
            let preparedMessage = PreparedOutgoingMessage.preprepared(
                transientMessageWithoutAttachments: pinMessage,
            )

            return messageSenderJobQueue.add(
                .promise,
                message: preparedMessage,
                transaction: tx,
            )
        }

        do {
            try await sendPromise.awaitable()
        } catch is MessageSenderNoSuchSignalRecipientError, is MessageSenderErrorNoValidRecipients {
            Logger.info("Recipient not found, still showing a pin success locally")
            db.write { tx in
                // since message was never sent, use current time as the sent time.
                let sentTimestamp = Date.ows_millisecondTimestamp()

                if let _pinMessage = pinMessage as? OutgoingPinMessage {
                    var expiresAtMs: UInt64?
                    if _pinMessage.pinDurationSeconds > 0 {
                        expiresAtMs = Date.ows_millisecondTimestamp() + UInt64(_pinMessage.pinDurationSeconds) * 1000
                    }

                    pinnedMessageManager.applyPinMessageChangeToLocalState(
                        targetTimestamp: _pinMessage.targetMessageTimestamp,
                        targetAuthorAci: _pinMessage.targetMessageAuthorAci,
                        expiresAt: expiresAtMs,
                        isPin: true,
                        sentTimestamp: sentTimestamp,
                        threadUniqueId: thread.uniqueId,
                        tx: tx,
                    )
                } else if let _unpinMessage = pinMessage as? OutgoingUnpinMessage {
                    pinnedMessageManager.applyPinMessageChangeToLocalState(
                        targetTimestamp: _unpinMessage.targetMessageTimestamp,
                        targetAuthorAci: _unpinMessage.targetMessageAuthorAci,
                        expiresAt: nil,
                        isPin: false,
                        sentTimestamp: sentTimestamp,
                        threadUniqueId: thread.uniqueId,
                        tx: tx,
                    )
                }
            }
        }
    }

    func queuePinMessageChangeWithModal(
        message: TSMessage,
        pinMessage: TransientOutgoingMessage,
        modalDelegate: UIViewController,
        completion: (() -> Void)?,
    ) async {
        do {
            try await ModalActivityIndicatorViewController.presentAndPropagateResult(
                from: modalDelegate,
                title: CommonStrings.updatingModal,
            ) {
                try await self.sendPinMessageChange(pinMessage: pinMessage)
            }
        } catch {
            OWSActionSheets.showActionSheet(
                title: OWSLocalizedString(
                    "PINNED_MESSAGE_SEND_ERROR_SHEET_TITLE",
                    comment: "Title for error sheet shown if the pinned message failed to send",
                ),
                message: OWSLocalizedString(
                    "PINNED_MESSAGE_SEND_ERROR_SHEET_BODY",
                    comment: "Body for error sheet shown if the pinned message failed to send",
                ),
            )
            return
        }

        // Pinned messages are sorted from most -> least recent.
        // Reset the index to 0 if someone pins or unpins. This will
        // make sure we always show the most recent pin after a change.
        pinnedMessageIndex = 0
        completion?()
    }

    private func showPinExpiryActionSheet(completion: @escaping (TimeInterval?) -> Void) {
        let actionSheet = ActionSheetController(
            title: nil,
            message: OWSLocalizedString(
                "PINNED_MESSAGES_EXPIRY_SHEET_TITLE",
                comment: "Title for an action sheet to indicate how long to keep the pin active",
            ),
        )
        actionSheet.addAction(ActionSheetAction(
            title: OWSLocalizedString(
                "PINNED_MESSAGES_24_HOURS",
                comment: "Option in pinned message action sheet to pin for 24 hours.",
            ),
            handler: { _ in
                completion(.day)
            },
        ))
        actionSheet.addAction(ActionSheetAction(
            title: OWSLocalizedString(
                "PINNED_MESSAGES_7_DAYS",
                comment: "Option in pinned message action sheet to pin for 7 days.",
            ),
            handler: { _ in
                completion(7 * .day)
            },
        ))
        actionSheet.addAction(ActionSheetAction(
            title: OWSLocalizedString(
                "PINNED_MESSAGES_30_DAYS",
                comment: "Option in pinned message action sheet to pin for 30 days.",
            ),
            handler: { _ in
                completion(30 * .day)
            },
        ))
        actionSheet.addAction(ActionSheetAction(
            title: OWSLocalizedString(
                "PINNED_MESSAGES_FOREVER",
                comment: "Option in pinned message action sheet to pin with no expiry.",
            ),
            handler: { _ in
                completion(nil)
            },
        ))
        actionSheet.addAction(.cancel)
        presentActionSheet(actionSheet)
    }

    private func handleActionPin(message: TSMessage) {
        let pinnedMessageManager = DependenciesBridge.shared.pinnedMessageManager
        let db = DependenciesBridge.shared.db

        let choosePinExpiryAndSendWithOptionalDMWarning: () -> Void = {
            self.showPinExpiryActionSheet(completion: { expiryInSeconds in
                db.write { tx in
                    let pinMessage = pinnedMessageManager.getOutgoingPinMessage(
                        interaction: message,
                        thread: self.thread,
                        expiresAt: expiryInSeconds,
                        tx: tx,
                    )

                    guard let pinMessage else {
                        return
                    }

                    if pinnedMessageManager.shouldShowDisappearingMessageWarning(message: message, tx: tx) {
                        pinnedMessageManager.incrementDisappearingMessageWarningCount(tx: tx)
                        self.present(
                            PinDisappearingMessageViewController(
                                pinnedMessageManager: pinnedMessageManager,
                                db: DependenciesBridge.shared.db,
                                completion: {
                                    Task {
                                        await self.queuePinMessageChangeWithModal(
                                            message: message,
                                            pinMessage: pinMessage,
                                            modalDelegate: self,
                                            completion: nil,
                                        )
                                    }
                                },
                            ),
                            animated: true,
                        )
                    } else {
                        Task {
                            await self.queuePinMessageChangeWithModal(message: message, pinMessage: pinMessage, modalDelegate: self, completion: nil)
                        }
                    }
                }
            })
        }

        if threadViewModel.pinnedMessages.count >= RemoteConfig.current.pinnedMessageLimit {
            let actionSheet = ActionSheetController(
                title: OWSLocalizedString(
                    "PINNED_MESSAGE_REPLACE_OLDEST_TITLE",
                    comment: "Title for an action sheet confirming the user wants to replace oldest pinned message.",
                ),
                message: OWSLocalizedString(
                    "PINNED_MESSAGE_REPLACE_OLDEST_BODY",
                    comment: "Message for an action sheet confirming the user wants to replace oldest pinned message.",
                ),
            )
            actionSheet.addAction(ActionSheetAction(
                title: OWSLocalizedString(
                    "PINNED_MESSAGE_REPLACE_OLDEST_BUTTON",
                    comment: "Option in pinned message action sheet to replace oldest pin.",
                ),
                handler: { _ in
                    choosePinExpiryAndSendWithOptionalDMWarning()
                },
            ))
            actionSheet.addAction(.cancel)
            presentActionSheet(actionSheet)
        } else {
            choosePinExpiryAndSendWithOptionalDMWarning()
        }
    }

    func handleActionUnpin(message: TSMessage, modalDelegate: UIViewController) {
        let pinnedMessageManager = DependenciesBridge.shared.pinnedMessageManager
        let db = DependenciesBridge.shared.db

        let unpinMessage = db.write { tx in
            pinnedMessageManager.getOutgoingUnpinMessage(
                interaction: message,
                thread: thread,
                expiresAt: nil,
                tx: tx,
            )
        }
        guard let unpinMessage else {
            return
        }

        Task { [self] in
            await queuePinMessageChangeWithModal(
                message: message,
                pinMessage: unpinMessage,
                modalDelegate: modalDelegate,
                completion: { [weak self] in
                    self?.presentToastCVC(OWSLocalizedString(
                        "PINNED_MESSAGE_TOAST",
                        comment: "Text to show on a toast when someone unpins a message",
                    ))
                },
            )
        }
    }

    func handleActionUnpinAsync(message: TSMessage) async {
        let pinnedMessageManager = DependenciesBridge.shared.pinnedMessageManager
        let db = DependenciesBridge.shared.db

        let unpinMessage = db.write { tx in
            pinnedMessageManager.getOutgoingUnpinMessage(
                interaction: message,
                thread: thread,
                expiresAt: nil,
                tx: tx,
            )
        }
        guard let unpinMessage else {
            return
        }

        await queuePinMessageChangeWithModal(
            message: message,
            pinMessage: unpinMessage,
            modalDelegate: self,
            completion: nil,
        )
    }

    func messageActionsChangePinStatus(_ itemViewModel: CVItemViewModelImpl, pin: Bool) {
        guard let message = itemViewModel.renderItem.interaction as? TSMessage else {
            return
        }

        if pin {
            handleActionPin(message: message)
            return
        }
        handleActionUnpin(message: message, modalDelegate: self)
    }

    func messageActionsViewStickerPack(_ itemViewModel: CVItemViewModelImpl) {
        guard let stickerMetadata = itemViewModel.stickerMetadata else {
            owsFailDebug("shouldn't show 'view pack' action on a sticker with no metadata")
            return
        }

        let stickerPackViewController = StickerPackViewController(stickerPackInfo: stickerMetadata.packInfo)
        stickerPackViewController.present(from: self, animated: true)
    }
}
