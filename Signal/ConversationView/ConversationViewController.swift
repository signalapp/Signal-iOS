//
// Copyright 2021 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import SignalUI

enum ConversationUIMode: UInt {
    case normal
    case search
    case selection

    // These two modes are used to select interactions.
    var hasSelectionUI: Bool {
        switch self {
        case .normal, .search:
            return false
        case .selection:
            return true
        }
    }
}

enum ConversationViewAction {
    case none
    case compose
    case voiceCall
    case videoCall
    case groupCallLobby
    case newGroupActionSheet
    case updateDraft
    case privateReply
}

final class ConversationViewController: OWSViewController, OWSNavigationChildController,
    UIAdaptivePresentationControllerDelegate, UIContextMenuInteractionDelegate, UIDocumentPickerDelegate,
    UINavigationControllerDelegate, UIScrollViewDelegate, UIGestureRecognizerDelegate,
    AttachmentApprovalViewControllerDelegate, AttachmentApprovalViewControllerDataSource, BadgeIssueSheetDelegate,
    BodyRangesTextViewDelegate, CallServiceStateObserver, ContactPickerDelegate, ContactShareViewControllerDelegate,
    ContactSharingPickerDelegate, ContactsViewHelperObserver, ContextMenuInteractionDelegate, ConversationCollectionViewDelegate,
    ConversationHeaderViewDelegate, ConversationInputTextViewDelegate, ConversationInputToolbarDelegate,
    ConversationSearchControllerDelegate, ConversationSettingsViewDelegate, CVLoadCoordinatorDelegate, CVSelectionStateDelegate,
    CVViewStateDelegate, ForwardMessageDelegate, GroupViewHelperDelegate, LocationPickerDelegate, LongTextViewDelegate,
    MediaPresentationContextProvider, MemberLabelViewControllerPresenter, MessageActionsToolbarDelegate, MessageDetailViewDelegate,
    MessageEditHistoryViewDelegate, MessageRequestDelegate, NameCollisionResolutionDelegate, PinnedMessageInteractionManagerDelegate,
    PollDetailsViewControllerDelegate, PollSendDelegate, SendMediaNavDataSource, SendMediaNavDelegate, SendPaymentViewDelegate,
    SingleOrDoubleTapGestureDelegate, StickerPickerSheetDelegate, StickerPickerDelegate
{

    let context: ViewControllerContext

    let viewState: CVViewState
    let loadCoordinator: CVLoadCoordinator
    let layout: ConversationViewLayout
    let collectionView: ConversationCollectionView
    let searchController: ConversationSearchController
    var pinnedMessageIndex: Int = 0
    var memberLabelCoordinator: MemberLabelCoordinator?
    var sendStickerFlow: SendStickerFlow?

    weak var threadActionProviderDelegate: ThreadContextualActionProvider?

    var selectionToolbar: MessageActionsToolbar?

    var otherUsersProfileDidChangeEvent: DebouncedEvent?

    /// See `ConversationViewController+OWS.updateContentInsetsDebounced`
    lazy var updateContentInsetsEvent = DebouncedEvents.build(
        mode: .lastOnly,
        maxFrequencySeconds: 0.01,
        onQueue: .main,
        notifyBlock: { [weak self] in
            self?.updateContentInsets()
        },
    )

    // MARK: -

    static func load(
        threadViewModel: ThreadViewModel,
        action: ConversationViewAction,
        focusMessageId: String?,
        tx: DBReadTransaction,
    ) -> ConversationViewController {
        let thread = threadViewModel.threadRecord

        // We always need to find where the unread divider should be placed, even
        // if we opened the chat by tapping on a search result.
        let interactionFinder = InteractionFinder(threadUniqueId: thread.uniqueId)
        let oldestUnreadMessage = try? interactionFinder.oldestUnreadInteraction(transaction: tx)

        let loadAroundMessageId: String?
        let scrollToMessageId: String?

        if let focusMessageId {
            loadAroundMessageId = focusMessageId
            scrollToMessageId = focusMessageId
        } else if let oldestUnreadMessage {
            loadAroundMessageId = oldestUnreadMessage.uniqueId
            // Set this to `nil` so that we scroll to the unread divider.
            scrollToMessageId = nil
        } else {
            // If we're not scrolling to a specific message AND we don't have any
            // unread messages, try to focus on the last visible interaction.
            let lastVisibleMessageId = Self.lastVisibleInteractionId(for: threadViewModel.threadRecord, tx: tx)
            loadAroundMessageId = lastVisibleMessageId
            scrollToMessageId = lastVisibleMessageId
        }

        let chatColor = Self.loadChatColor(for: thread, tx: tx)
        let wallpaperViewBuilder = Self.loadWallpaperViewBuilder(for: thread, tx: tx)

        let conversationStyle = Self.buildInitialConversationStyle(
            for: thread,
            chatColor: chatColor,
            wallpaperViewBuilder: wallpaperViewBuilder,
        )
        let conversationViewModel = ConversationViewModel.load(for: thread, tx: tx)

        let cvc = ConversationViewController(
            threadViewModel: threadViewModel,
            conversationViewModel: conversationViewModel,
            action: action,
            conversationStyle: conversationStyle,
            loadAroundMessageId: loadAroundMessageId,
            scrollToMessageId: scrollToMessageId,
            oldestUnreadMessage: oldestUnreadMessage,
            chatColor: chatColor,
            wallpaperViewBuilder: wallpaperViewBuilder,
        )

        return cvc
    }

    static func loadChatColor(for thread: TSThread, tx: DBReadTransaction) -> ColorOrGradientSetting {
        return DependenciesBridge.shared.chatColorSettingStore.resolvedChatColor(
            for: thread,
            tx: tx,
        )
    }

    static func loadWallpaperViewBuilder(for thread: TSThread, tx: DBReadTransaction) -> WallpaperViewBuilder? {
        return Wallpaper.viewBuilder(for: thread, tx: tx)
    }

    private init(
        threadViewModel: ThreadViewModel,
        conversationViewModel: ConversationViewModel,
        action: ConversationViewAction,
        conversationStyle: ConversationStyle,
        loadAroundMessageId: String?,
        scrollToMessageId: String?,
        oldestUnreadMessage: TSInteraction?,
        chatColor: ColorOrGradientSetting,
        wallpaperViewBuilder: WallpaperViewBuilder?,
    ) {
        context = ViewControllerContext.shared

        viewState = CVViewState(
            threadUniqueId: threadViewModel.threadRecord.uniqueId,
            conversationStyle: conversationStyle,
            chatColor: chatColor,
            wallpaperViewBuilder: wallpaperViewBuilder,
        )
        loadCoordinator = CVLoadCoordinator(
            viewState: viewState,
            threadViewModel: threadViewModel,
            conversationViewModel: conversationViewModel,
            oldestUnreadMessageSortId: oldestUnreadMessage?.sortId,
        )
        layout = ConversationViewLayout(conversationStyle: conversationStyle)
        collectionView = ConversationCollectionView(frame: .zero, collectionViewLayout: self.layout)
        searchController = ConversationSearchController(thread: threadViewModel.threadRecord)

        super.init()

        viewState.delegate = self
        viewState.selectionState.delegate = self

        SUIEnvironment.shared.contactsViewHelperRef.addObserver(self)

        actionOnOpen = action

        recordInitialScrollState(scrollToMessageId)

        loadCoordinator.configure(
            delegate: self,
            componentDelegate: self,
            focusMessageIdOnOpen: loadAroundMessageId,
        )

        searchController.delegate = self

        otherUsersProfileDidChangeEvent = DebouncedEvents.build(
            mode: .firstLast,
            maxFrequencySeconds: 1.0,
            onQueue: .main,
        ) { [weak self] in
            // Reload all cells if this is a group conversation,
            // since we may need to update the sender names on the messages.
            self?.loadCoordinator.enqueueReload(canReuseInteractionModels: true, canReuseComponentStates: false)
        }

        let tsAccountManager = DependenciesBridge.shared.tsAccountManager
        if
            let groupModelV2 = currentGroupModel as? TSGroupModelV2,
            let localIdentifiers = tsAccountManager.localIdentifiersWithMaybeSneakyTransaction
        {
            let groupNameColors = GroupNameColors.forThread(threadViewModel.threadRecord)
            memberLabelCoordinator = MemberLabelCoordinator(
                groupModel: groupModelV2,
                groupNameColors: groupNameColors,
                localIdentifiers: localIdentifiers,
            )
        }
    }

    deinit {
        reloadTimer?.invalidate()
        scrollUpdateTimer?.invalidate()
    }

    // MARK: - View Lifecycle

    override func viewDidLoad() {
        // We won't have a navigation controller if we're presented in a preview
        owsAssertDebug(navigationController != nil || isInPreviewPlatter)

        super.viewDidLoad()

        createContents()
        createConversationScrollButtons()
        createHeaderViews()
        addNotificationListeners()
        loadCoordinator.viewDidLoad()

        startReloadTimer()
    }

    private func createContents() {
        layout.delegate = self.loadCoordinator

        // Wallpaper view is behind everything.
        backgroundContainer.delegate = self
        view.addSubview(backgroundContainer)
        backgroundContainer.autoPinEdgesToSuperviewEdges()
        setUpWallpaper()

        // Wallpaper view is behind everything.
        backgroundContainer.delegate = self
        view.addSubview(backgroundContainer)
        backgroundContainer.autoPinEdgesToSuperviewEdges()
        setUpWallpaper()

        // We use the root view bounds as the initial frame for the collection
        // view so that its contents can be laid out immediately.
        //
        // TODO: To avoid relayout, it'd be better to take into account safeAreaInsets,
        //       but they're not yet set when this method is called.
        collectionView.frame = view.bounds
        collectionView.layoutDelegate = self
        collectionView.delegate = loadCoordinator
        collectionView.dataSource = loadCoordinator
        collectionView.showsVerticalScrollIndicator = true
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.keyboardDismissMode = .interactive
        collectionView.allowsMultipleSelection = true
        collectionView.backgroundColor = .clear
        if #available(iOS 26, *) {
            collectionView.topEdgeEffect.style = .soft
        }

        // To minimize time to initial apearance, we initially disable prefetching, but then
        // re-enable it once the view has appeared.
        collectionView.isPrefetchingEnabled = false

        view.addSubview(collectionView)
        collectionView.autoPinEdge(toSuperviewEdge: .top)
        collectionView.autoPinEdge(toSuperviewEdge: .bottom)
        collectionView.autoPinEdge(toSuperviewSafeArea: .leading)
        collectionView.autoPinEdge(toSuperviewSafeArea: .trailing)

        // This is necessary because collection view is neither the root view
        // nor is it located at index 0.
        setContentScrollView(collectionView)

        registerReuseIdentifiers()

        view.addSubview(bottomBarContainer)
        bottomBarContainer.autoPinWidthToSuperview()
        bottomBarContainer.autoPinEdge(toSuperviewEdge: .bottom)

        selectionToolbar = buildSelectionToolbar()

        // Obscures content underneath bottom bar to improve legibility.
        if #available(iOS 26, *) {
            let scrollInteraction = UIScrollEdgeElementContainerInteraction()
            scrollInteraction.scrollView = collectionView
            scrollInteraction.edge = .bottom
            if let selectionToolbar {
                selectionToolbar.addInteraction(scrollInteraction)
            }
            searchController.resultsBar.addInteraction(scrollInteraction)
        }

        // This should kick off the first load.
        owsAssertDebug(!hasRenderState)
        updateConversationStyle()
    }

    override var canBecomeFirstResponder: Bool {
        return true
    }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()

        guard hasViewWillAppearEverBegun else {
            return result
        }
        guard let inputToolbar else {
            return result
        }

        // If we become the first responder, it means that the
        // input toolbar is not the first responder. As such,
        // we should clear out the desired keyboard since an
        // interactive dismissal may have just occurred and we
        // need to update the UI to reflect that fact. We don't
        // actually ever want to be the first responder, so resign
        // immediately. We just want to know when the responder
        // state of our children changed and that information is
        // conveniently bubbled up the responder chain.
        if result {
            self.resignFirstResponder()
            inputToolbar.clearDesiredKeyboard()
        }

        return result
    }

    override var textInputContextIdentifier: String? {
        thread.uniqueId
    }

    func dismissPresentedViewControllerIfNecessary() {
        guard let presentedViewController else { return }

        if presentedViewController is ActionSheetController || presentedViewController is UIAlertController {
            dismiss(animated: false, completion: nil)
            return
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        viewWillAppearDidBegin()

        super.viewWillAppear(animated)

        configureGestureRecognizersIfNeeded()

        ensureBannerState()

        isViewVisible = true
        viewWillAppearForLoad()

        // We should have already requested contact access at this point, so this should be a no-op
        // unless it ever becomes possible to load this VC without going via the ChatListViewController.
        SSKEnvironment.shared.contactManagerImplRef.requestSystemContactsOnce()

        updateBarButtonItems()

        if thread.isReleaseNotesThread {
            updateReleaseNotesBarButtonItems()
        }
        updateNavigationTitle()

        ensureBottomViewType()
        inputToolbar?.scrollToBottom()

        refreshCallState()

        showMessageRequestDialogIfRequired()
        viewWillAppearDidComplete()
    }

    private var groupAndProfileRefresherTask: Task<Void, any Error>?

    func performConversationActionWhenVisible(_ action: ConversationViewAction) {
        if case .none = action {
            return
        }
        if isViewCompletelyAppeared {
            performConversationAction(action)
        } else {
            actionOnOpen = action
        }
    }

    private func performConversationAction(_ action: ConversationViewAction) {
        switch action {
        case .none:
            break
        case .compose:
            // Don't pop the keyboard if we have a pending message request, since
            // the user can't currently send a message until acting on this
            if nil == requestView {
                popKeyBoard()
            }
        case .voiceCall:
            startIndividualAudioCall()
        case .videoCall:
            startIndividualVideoCall()
        case .groupCallLobby:
            showGroupLobbyOrActiveCall()
        case .newGroupActionSheet:
            DispatchQueue.main.async { [weak self] in
                self?.showGroupLinkPromotionActionSheet()
            }
        case .privateReply:
            startPrivateReply()
        case .updateDraft:
            if viewHasEverAppeared {
                popKeyBoard()
                reloadDraft()
            }
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        viewDidAppearDidBegin()

        super.viewDidAppear(animated)

        // We don't present incoming message notifications for the presented
        // conversation. But there's a narrow window *while* the conversationVC
        // is being presented where a message notification for the not-quite-yet
        // presented conversation can be shown. If that happens, dismiss it as soon
        // as we enter the conversation.
        SSKEnvironment.shared.notificationPresenterRef.cancelNotifications(threadId: thread.uniqueId)

        // recover status bar when returning from PhotoPicker, which is dark (uses light status bar)
        setNeedsStatusBarAppearanceUpdate()

        markVisibleMessagesAsRead()
        startReadTimer()
        updateNavigationBarSubtitleLabel()
        autoLoadMoreIfNecessary()

        let serviceIds = thread.recipientAddressesWithSneakyTransaction.compactMap(\.serviceId)

        groupAndProfileRefresherTask?.cancel()
        groupAndProfileRefresherTask = Task {
            await self.updateV2GroupIfNecessary()

            // Fetch profiles AFTER refreshing the group to ensure GSEs are available.
            let profileFetcher = SSKEnvironment.shared.profileFetcherRef
            for serviceId in Set(serviceIds).shuffled() {
                try Task.checkCancellation()
                let thread = self.thread as? TSGroupThread
                let context = ProfileFetchContext(groupId: try? thread?.groupIdentifier, isOpportunistic: true)
                _ = try? await profileFetcher.fetchProfile(for: serviceId, context: context)
            }
        }

        if !viewHasEverAppeared {
            // To minimize time to initial apearance, we initially disable prefetching, but then
            // re-enable it once the view has appeared.
            collectionView.isPrefetchingEnabled = true
        }

        isViewCompletelyAppeared = true
        shouldAnimateKeyboardChanges = true

        let action = actionOnOpen
        actionOnOpen = .none
        performConversationAction(action)

        scrollToInitialPosition(animated: false)
        if viewState.hasAppliedFirstLoad {
            clearInitialScrollState()
        }

        configureScrollDownButtons()
        inputToolbar?.viewDidAppear()

        focusInitialVoiceoverElement()

        viewDidAppearDidComplete()
    }

    // `viewWillDisappear` is called whenever the view *starts* to disappear,
    // but, as is the case with the "pan left for message details view" gesture,
    // this can be canceled. As such, we shouldn't tear down anything expensive
    // until `viewDidDisappear`.
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)

        isViewCompletelyAppeared = false

        dismissMessageContextMenu(animated: false)

        dismissReactionsDetailSheet(animated: false)
        saveLastVisibleSortIdAndOnScreenPercentage(async: true)

        groupAndProfileRefresherTask?.cancel()
        groupAndProfileRefresherTask = nil
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)

        userHasScrolled = false
        isViewVisible = false
        shouldAnimateKeyboardChanges = false

        AppEnvironment.shared.cvAudioPlayerRef.stopAll()

        cancelReadTimer()
        saveDraft()
        markVisibleMessagesAsRead()
        finishRecordingVoiceMessage(sendImmediately: false)
        mediaCache.removeAllObjects()
        inputToolbar?.clearDesiredKeyboard()

        isUserScrolling = false
        isWaitingForDeceleration = false

        scrollingAnimationCompletionTimer?.invalidate()
        scrollingAnimationCompletionTimer = nil
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        guard hasViewWillAppearEverBegun else { return }

        guard let inputToolbar else { return }

        // We resize the inputToolbar whenever it's text is modified, including when setting saved draft-text.
        // However it's possible this draft-text is set before the inputToolbar (an inputAccessoryView) is mounted
        // in the view hierarchy. Since it's not in the view hierarchy, it hasn't been laid out and has no width,
        // which is used to determine height.
        // So here we unsure the proper height once we know everything's been laid out.
        inputToolbar.ensureTextViewHeight()

        updateContentInsets()
    }

    override var shouldAutorotate: Bool {
        // Don't allow orientation changes while recording voice messages.
        if viewState.inProgressVoiceMessage?.isRecording == true {
            return false
        }

        return super.shouldAutorotate
    }

    override func contentSizeCategoryDidChange() {
        super.contentSizeCategoryDidChange()

        Logger.info("didChangePreferredContentSize")

        resetForSizeOrOrientationChange()
    }

    override func themeDidChange() {
        super.themeDidChange()

        applyTheme()
        updateThemeIfNecessary()
    }

    private func updateThemeIfNecessary() {
        guard isDarkThemeEnabled != Theme.isDarkThemeEnabled else { return }

        isDarkThemeEnabled = Theme.isDarkThemeEnabled

        updateConversationStyle()
        applyTheme()
    }

    private func applyTheme() {
        guard hasViewWillAppearEverBegun else {
            owsFailDebug("Not yet ready.")
            return
        }

        updateWallpaperView()
        updateNavigationTitle()
        updateNavigationBarSubtitleLabel()
        updateBarButtonItems()
        ensureBannerState()

        dismissReactionsDetailSheet(animated: false)
    }

    func reloadCollectionViewForReset() {
        guard hasAppearedAndHasAppliedFirstLoad else { return }

        // We use an obj-c free function so that we can handle NSException.
        collectionView.cvc_reloadData(animated: false, cvc: self)
    }

    var isViewVisible: Bool {
        get { viewState.isViewVisible }
        set {
            viewState.isViewVisible = newValue

            updateCellsVisible()
        }
    }

    func updateCellsVisible() {
        let isAppInBackground = CurrentAppContext().isInBackground()
        let isCellVisible = isViewVisible && !isAppInBackground
        for cell in collectionView.visibleCells {
            guard let cell = cell as? CVCell else {
                owsFailDebug("Invalid cell.")
                continue
            }
            cell.isCellVisible = isCellVisible
        }
        updateScrollingContent()
    }

    // MARK: - Orientation

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)

        dismissReactionsDetailSheet(animated: false)

        guard hasAppearedAndHasAppliedFirstLoad else { return }

        setScrollActionForSizeTransition()
        coordinator.animate(
            alongsideTransition: nil,
            completion: { [weak self] _ in
                self?.clearScrollActionForSizeTransition()
            },
        )
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()

        // Workaround for iOS 26 animating bottom bar getting in its final position
        // during view presentation animation.
        if #available(iOS 26, *) {
            UIView.performWithoutAnimation {
                bottomBarContainer.setNeedsLayout()
                bottomBarContainer.layoutIfNeeded()
                bottomBarContainer.frame = CGRect(
                    origin: CGPoint(
                        x: 0,
                        y: view.bounds.maxY - bottomBarContainer.frame.height,
                    ),
                    size: bottomBarContainer.bounds.size,
                )
            }
        }

        updateContentInsetsDebounced()
        viewSafeAreaInsetsDidChangeForLoad()
        updateConversationStyle()
    }

    // MARK: - ContactsViewHelperObserver

    func contactsViewHelperDidUpdateContacts() {
        AssertIsOnMainThread()

        loadCoordinator.enqueueReload(canReuseInteractionModels: true, canReuseComponentStates: false)
    }
}
