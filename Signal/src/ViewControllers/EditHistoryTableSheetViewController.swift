//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import LibSignalClient
import SignalServiceKit
import SignalUI

protocol MessageEditHistoryViewDelegate: AnyObject {
    func editHistoryMessageWasDeleted()
}

class EditHistoryTableSheetViewController: NavTableSheetViewController, CVComponentDelegate, DatabaseChangeDelegate,
    LongTextViewDelegate
{

    enum Constants {
        static let cellSpacing: CGFloat = 12.0
    }

    weak var editHistoryDelegate: MessageEditHistoryViewDelegate?

    var parentRenderItems: [CVRenderItem]?
    var renderItems = [CVRenderItem]()
    let threadViewModel: ThreadViewModel
    let spoilerState: SpoilerRenderState
    private var message: TSMessage
    private let database: SDSDatabaseStorage
    private let editManager: EditManager

    init(
        message: TSMessage,
        threadViewModel: ThreadViewModel,
        spoilerState: SpoilerRenderState,
        editManager: EditManager,
        database: SDSDatabaseStorage,
        databaseChangeObserver: DatabaseChangeObserver,
    ) {
        self.threadViewModel = threadViewModel
        self.spoilerState = spoilerState
        self.message = message
        self.database = database
        self.editManager = editManager
        super.init()

        databaseChangeObserver.appendDatabaseChangeDelegate(self)
    }

    override var prefersNavigationBarHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        reloadTableContents()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)

        database.write { tx in
            guard
                let thread = TSThread.fetchViaCache(
                    uniqueId: message.uniqueThreadId,
                    transaction: tx,
                )
            else { return }

            editManager.markEditRevisionsAsRead(
                for: self.message,
                thread: thread,
                tx: tx,
            )
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        // Calculate current width for message history conversation snippets and reload table view
        // if that width doesn't match the width that was used during previous render cycle.
        let newWidth = conversationSnippetViewWidth()
        if newWidth != currentConversationSnippetViewWidth {
            currentConversationSnippetViewWidth = newWidth
            reloadTableContents()
        }
    }

    // MARK: - Table Update

    private lazy var currentConversationSnippetViewWidth = conversationSnippetViewWidth()

    private func conversationSnippetViewWidth() -> CGFloat {
        tableViewContentWidth
    }

    private func loadEditHistory() {
        let messageStillExists = database.read { tx in
            guard let newMessage = TSInteraction.fetchViaCache(uniqueId: message.uniqueId, transaction: tx) as? TSMessage else {
                return false
            }
            message = newMessage

            let edits: [TSMessage] = DependenciesBridge.shared.editMessageStore.findEditHistory(
                forMostRecentRevision: message,
                tx: tx,
            ).compactMap { $0.message }

            guard
                let thread = TSThread.fetchViaCache(
                    uniqueId: message.uniqueThreadId,
                    transaction: tx,
                )
            else {
                owsFailDebug("Missing thread.")
                return false
            }

            parentRenderItems = buildRenderItem(
                thread: thread,
                message: message,
                forceDateHeader: true,
                tx: tx,
            )

            var renderItems = [CVRenderItem]()
            for edit in edits {
                let items = buildRenderItem(
                    thread: thread,
                    message: edit,
                    tx: tx,
                )
                renderItems.append(contentsOf: items)
            }
            self.renderItems = renderItems

            return true
        }

        if !messageStillExists {
            editHistoryDelegate?.editHistoryMessageWasDeleted()
        }
    }

    private func reloadTableContents() {
        setContents(tableContents())
    }

    private func tableContents() -> OWSTableContents {
        loadEditHistory()

        let contents = OWSTableContents()

        guard let parentRenderItems else {
            return contents
        }

        let topSection = OWSTableSection()
        topSection.add(createMessageListTableItem(items: parentRenderItems))
        contents.add(topSection)

        let header = OWSLocalizedString(
            "EDIT_HISTORY_LABEL",
            comment: "Label for Edit History modal",
        )

        let section = OWSTableSection(
            title: header,
            items: [createMessageListTableItem(items: renderItems)],
        )
        section.hasSeparators = false
        contents.add(section)

        return contents
    }

    // MARK: - Utility Methods

    private func createMessageListTableItem(items: [CVRenderItem]) -> OWSTableItem {
        return OWSTableItem { [weak self] in
            guard let self else { return UITableViewCell() }

            let views = items.enumerated().map { index, item in
                let cellView = CVCellView()
                cellView.configure(renderItem: item, componentDelegate: self)
                cellView.isCellVisible = true
                cellView.autoSetDimension(.height, toSize: item.cellSize.height)

                // Its not 100% ideal to use an alternate mechanism to handle taps, but
                // hooking up full cell tap handling is a larger effort and for now
                // we just want to handle long text taps on this view.
                cellView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(self.didTapCell)))
                cellView.tag = index

                return cellView
            }

            let stack = UIStackView(arrangedSubviews: views)
            stack.spacing = Constants.cellSpacing
            stack.axis = .vertical
            stack.alignment = .fill

            let cell = OWSTableItem.newCell()
            cell.selectionStyle = .none
            cell.contentView.addSubview(stack)
            stack.autoPinEdgesToSuperviewMargins()

            return cell
        }
    }

    @objc
    func didTapCell(_ recognizer: UITapGestureRecognizer) {
        guard
            let view = recognizer.view as? CVCellView,
            let item = view.renderItem,
            item.itemModel.componentState.displayableBodyText?.isTextTruncated == true
        else {
            return
        }
        let itemViewModel = CVItemViewModelImpl(renderItem: item)
        let longTextVC = LongTextViewController(
            itemViewModel: itemViewModel,
            threadViewModel: threadViewModel,
            spoilerState: spoilerState,
        )
        longTextVC.delegate = self
        let navVc = OWSNavigationController(rootViewController: longTextVC)
        self.present(navVc, animated: true)
    }

    var currentDaysBefore: Int = -1
    private func buildRenderItem(
        thread: TSThread,
        message interaction: TSMessage,
        forceDateHeader: Bool = false,
        tx: DBReadTransaction,
    ) -> [CVRenderItem] {
        var results = [CVRenderItem]()
        let width = currentConversationSnippetViewWidth
        let conversationStyle = ConversationStyle(
            type: .messageDetails,
            thread: thread,
            viewWidth: width,
            hasWallpaper: false,
            shouldDimWallpaperInDarkMode: false,
            chatColor: DependenciesBridge.shared.chatColorSettingStore.resolvedChatColor(
                for: thread,
                tx: tx,
            ),
            isStandaloneRenderItem: true,
        )

        let groupNameColors = GroupNameColors.forThread(thread)

        let itemDate = Date(millisecondsSince1970: interaction.timestamp)
        let daysPrior = DateUtil.daysFrom(firstDate: itemDate, toSecondDate: Date())
        if forceDateHeader || daysPrior > currentDaysBefore {
            currentDaysBefore = daysPrior

            let dateInteraction = DateHeaderInteraction(
                threadUniqueId: thread.uniqueId,
                timestamp: interaction.timestamp,
            )
            if
                let dateItem = CVLoader.buildStandaloneRenderItem(
                    interaction: dateInteraction,
                    thread: thread,
                    conversationStyle: conversationStyle,
                    spoilerState: self.spoilerState,
                    groupNameColors: groupNameColors,
                    transaction: tx,
                )
            {
                results.append(dateItem)
            }
        }

        if
            let item = CVLoader.buildStandaloneRenderItem(
                interaction: interaction,
                thread: thread,
                conversationStyle: conversationStyle,
                spoilerState: self.spoilerState,
                groupNameColors: groupNameColors,
                timestampMode: .mostRecentEdit,
                transaction: tx,
            )
        {
            results.append(item)
        }
        return results
    }

    // MARK: - DatabaseChangeDelegate

    func databaseChangesDidUpdate(databaseChanges: SignalServiceKit.DatabaseChanges) {
        guard databaseChanges.didUpdate(interaction: self.message) else {
            return
        }

        reloadTableContents()
    }

    func databaseChangesDidUpdateExternally() {
        reloadTableContents()
    }

    func databaseChangesDidReset() {
        reloadTableContents()
    }

    // MARK: - CVComponentDelegate

    func enqueueReload() {}

    func enqueueReloadWithoutCaches() {}

    func didTapBodyTextItem(_ item: CVTextLabel.Item) {}

    func didLongPressBodyTextItem(_ item: CVTextLabel.Item) {}

    func didTapSystemMessageItem(_ item: CVTextLabel.Item) {}

    func didTapCollapseSet(collapseSetId: String) {}

    func didDoubleTapTextViewItem(_ itemViewModel: CVItemViewModelImpl) {}

    func didLongPressTextViewItem(
        _ cell: CVCell,
        itemViewModel: CVItemViewModelImpl,
        shouldAllowMessageSendActions: Bool,
    ) {}

    func didLongPressMediaViewItem(
        _ cell: CVCell,
        itemViewModel: CVItemViewModelImpl,
        shouldAllowMessageSendActions: Bool,
    ) {}

    func didLongPressQuote(
        _ cell: CVCell,
        itemViewModel: CVItemViewModelImpl,
        shouldAllowMessageSendActions: Bool,
    ) {}

    func didLongPressSystemMessage(
        _ cell: CVCell,
        itemViewModel: CVItemViewModelImpl,
    ) {}

    func didLongPressSticker(
        _ cell: CVCell,
        itemViewModel: CVItemViewModelImpl,
        shouldAllowMessageSendActions: Bool,
    ) {}

    func didLongPressPaymentMessage(
        _ cell: CVCell,
        itemViewModel: CVItemViewModelImpl,
        shouldAllowMessageSendActions: Bool,
    ) {}

    func didLongPressPoll(
        _ cell: CVCell,
        itemViewModel: CVItemViewModelImpl,
        shouldAllowMessageSendActions: Bool,
    ) {}

    func didTapPayment(_ payment: PaymentsHistoryItem) {}

    func didChangeLongPress(_ itemViewModel: CVItemViewModelImpl) {}

    func didEndLongPress(_ itemViewModel: CVItemViewModelImpl) {}

    func didCancelLongPress(_ itemViewModel: CVItemViewModelImpl) {}

    // MARK: -

    func willBecomeVisibleWithSkippedDownloads(_ message: TSMessage) {}

    func didTapSkippedDownloads(_ message: TSMessage) {}

    func didCancelDownload(_ message: TSMessage, attachmentId: Attachment.IDType) {}

    // MARK: -

    func didTapReplyToItem(_ itemViewModel: CVItemViewModelImpl) {}

    func didTapSenderAvatar(_ interaction: TSInteraction) {}

    func shouldAllowMessageSendActionsForItem(_ itemViewModel: CVItemViewModelImpl) -> Bool { false }

    func didTapReactions(
        reactionState: InteractionReactionState,
        message: TSMessage,
    ) {}

    func didTapTruncatedTextMessage(_ itemViewModel: CVItemViewModelImpl) {}

    func didTapShowEditHistory(_ itemViewModel: CVItemViewModelImpl) {}

    var hasPendingMessageRequest: Bool { false }

    func didTapUndownloadableMedia() {}

    func didTapUndownloadableGenericFile() {}

    func didTapUndownloadableOversizeText() {}

    func didTapUndownloadableAudio() {}

    func didTapUndownloadableSticker() {}

    func didTapBrokenVideo() {}

    func didTapBodyMedia(
        itemViewModel: CVItemViewModelImpl,
        attachment: ReferencedAttachment,
        imageView: UIView,
    ) {}

    func didTapGenericAttachment(
        _ attachment: CVComponentGenericAttachment,
    ) -> CVAttachmentTapAction { .default }

    func didTapQuotedReply(_ quotedReply: QuotedReplyModel) {}

    func didTapLinkPreview(url: URL) {}

    func didTapContactShare(_ contactShare: ContactShareViewModel) {}

    func didTapSendMessage(to phoneNumbers: [String]) {}

    func didTapSendMessage(toAci aci: Aci, sharedName: OWSContactName) {}

    func didTapAddToGroup(aci: Aci, sharedName: OWSContactName) {}

    func didTapSendInvite(toContactShare contactShare: ContactShareViewModel) {}

    func didTapAddToContacts(contactShare: ContactShareViewModel) {}

    func didTapStickerPack(_ stickerPackInfo: StickerPackInfo) {}

    func didTapSticker(_ stickerMetadata: any StickerMetadata) {}

    func didTapGroupInviteLink(url: PossibleGroupInviteLinkUrl) {}

    func didTapProxyLink(url: URL) {}

    func didTapShowMessageDetail(_ itemViewModel: CVItemViewModelImpl) {}

    func willWrapGift(_ messageUniqueId: String) -> Bool { false }

    func willShakeGift(_ messageUniqueId: String) -> Bool { false }

    func willUnwrapGift(_ itemViewModel: CVItemViewModelImpl) {}

    func didTapGiftBadge(
        _ itemViewModel: CVItemViewModelImpl,
        profileBadge: ProfileBadge,
        isExpired: Bool,
        isRedeemed: Bool,
    ) {}

    func prepareMessageDetailForInteractivePresentation(_ itemViewModel: CVItemViewModelImpl) {}

    func beginCellAnimation(maximumDuration: TimeInterval) -> EndCellAnimation {
        return {}
    }

    var wallpaperBlurProvider: WallpaperBlurProvider? { nil }

    var selectionState: CVSelectionState { CVSelectionState() }

    func didTapPreviouslyVerifiedIdentityChange(_ address: SignalServiceAddress) {}

    func didTapUnverifiedIdentityChange(_ address: SignalServiceAddress) {}

    func didTapSessionRefreshMessage(_ message: TSErrorMessage) {}

    func didTapResendGroupUpdateForErrorMessage(_ errorMessage: TSErrorMessage) {}

    func didTapIndividualCall(_ call: TSCall) {}

    func didTapLearnMoreMissedCallFromBlockedContact(_ call: TSCall) {}

    func didTapGroupCall() {}

    func didTapPendingOutgoingMessage(_ message: TSOutgoingMessage) {}

    func didTapFailedMessage(_ message: TSMessage) {}

    func didTapGroupMigrationLearnMore() {}

    func didTapGroupInviteLinkPromotion() {}

    func didTapViewGroupDescription(newGroupDescription: String) {}

    func didTapNameEducation(type: SafetyTipsType) {}

    func didTapShowConversationSettings() {}

    func didTapShowConversationSettingsAndShowMemberRequests() {}

    func didTapBlockRequest(
        secretParams: GroupSecretParams,
        requesterName: String,
        requesterAci: Aci,
    ) {}

    func didTapShowUpgradeAppUI() {}

    func didTapUpdateSystemContact(
        _ address: SignalServiceAddress,
        newNameComponents: PersonNameComponents,
    ) {}

    func didTapPhoneNumberChange(aci: Aci, phoneNumberOld: String, phoneNumberNew: String) {}

    func didTapViewOnceAttachment(_ interaction: TSInteraction) {}

    func didTapViewOnceExpired(_ interaction: TSInteraction) {}

    func didTapContactName(thread: TSContactThread) {}

    func didTapUnknownThreadWarningGroup() {}

    func didTapUnknownThreadWarningContact() {}

    func didTapDeliveryIssueWarning(_ message: TSErrorMessage) {}

    func didTapActivatePayments() {}

    func didTapSendPayment() {}

    func didTapThreadMergeLearnMore(phoneNumber: String) {}

    func didTapReportSpamLearnMore() {}

    func didTapMessageRequestAcceptedOptions() {}

    func didTapJoinCallLinkCall(callLink: CallLink) {}

    func didTapViewVotes(poll: OWSPoll) {}

    func didTapViewPoll(pollInteractionUniqueId: String) {}

    func didTapVoteOnPoll(poll: OWSPoll, optionIndex: UInt32, isUnvote: Bool) {}

    func didTapViewPinnedMessage(pinnedMessageUniqueId: String) {}

    func didTapSafetyTips() {}

    func didTapReleaseNotesAnnouncementAction(action: RemoteAnnouncementModel.Manifest.Action) {}

    // MARK: - LongTextViewDelegate

    func longTextViewMessageWasDeleted(_ longTextViewController: LongTextViewController) {
        self.dismiss(animated: true)
    }
}
