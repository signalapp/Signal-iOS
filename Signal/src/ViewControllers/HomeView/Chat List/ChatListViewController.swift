//
// Copyright 2021 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import SignalUI
import StoreKit

class ChatListViewController: OWSViewController, HomeTabViewController {
    init(
        chatListMode: ChatListMode,
    ) {
        self.viewState = CLVViewState(chatListMode: chatListMode, inboxFilter: nil)

        super.init()

        tableDataSource.scrollViewDelegate = self
        tableDataSource.viewController = self
        loadCoordinator.viewController = self
        viewState.reminderViews.chatListViewController = self
        viewState.backupDownloadProgressView.chatListViewController = self
        viewState.backupExportProgressView.chatListViewController = self
        viewState.localFileBackupRestoreProgressView.chatListViewController = self
        viewState.localFileBackupExportProgressView.chatListViewController = self
        viewState.settingsButtonCreator.delegate = self
        viewState.proxyButtonCreator.delegate = self
        viewState.configure()
    }

    override var canBecomeFirstResponder: Bool {
        true
    }

    // MARK: View Lifecycle

    override func loadView() {
        view = containerView
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        view.backgroundColor = .Signal.background
        tableView.backgroundColor = .Signal.background

        switch viewState.chatListMode {
        case .inbox:
            title = NSLocalizedString("CHAT_LIST_TITLE_INBOX", comment: "Title for the chat list's default mode.")
        case .archive:
            title = NSLocalizedString("HOME_VIEW_TITLE_ARCHIVE", comment: "Title for the conversation list's 'archive' mode.")
        }

        if !viewState.multiSelectState.isActive {
            applyDefaultBackButton()
        }

        // Table View
        tableView.accessibilityIdentifier = "ChatListViewController.tableView"
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 60
        tableView.allowsSelectionDuringEditing = true
        tableView.allowsMultipleSelectionDuringEditing = true
        tableView.selectionFollowsFocus = false

        if let filterControl {
            filterControl.clearAction = .disableChatListFilter(target: self)
            filterControl.delegate = self
        }

        // Empty Inbox
        view.addSubview(emptyChatListView)
        emptyChatListView.autoPinWidthToSuperviewMargins()
        emptyChatListView.autoAlignAxis(.horizontal, toSameAxisOf: view, withMultiplier: 0.85)

        // First Conversation Cue
        view.addSubview(firstConversationCueView)
        firstConversationCueView.autoPinEdge(toSuperviewSafeArea: .top)
        // This inset bakes in assumptions about UINavigationBar layout, but I'm not sure
        // there's a better way to do it, since it isn't safe to use iOS auto layout with
        // UINavigationBar contents.
        firstConversationCueView.autoPinEdge(toSuperviewEdge: .trailing, withInset: 6)
        firstConversationCueView.autoPinEdge(toSuperviewEdge: .leading, withInset: 10, relation: .greaterThanOrEqual)
        firstConversationCueView.autoPinEdge(toSuperviewMargin: .bottom, relation: .greaterThanOrEqual)

        // Chat folders
        let chatFolderPickerView = viewState.chatFolderPickerView
        chatFolderPickerView.isHidden = true
        chatFolderPickerView.didSelectFolder = { [weak self] chatFolderId in
            self?.selectChatFolder(chatFolderId: chatFolderId)
        }
        chatFolderPickerView.menuElementsForFolder = { [weak self] chatFolderId in
            self?.chatFolderMenuElements(chatFolderId: chatFolderId) ?? []
        }
        view.addSubview(chatFolderPickerView)
        chatFolderPickerView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            chatFolderPickerView.leadingAnchor.constraint(equalTo: tableView.leadingAnchor),
            chatFolderPickerView.trailingAnchor.constraint(equalTo: tableView.trailingAnchor),
            // The picker sits within the top safe area
            chatFolderPickerView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            // The height of the safe area gets updated in viewDidLayoutSubviews
        ])
        if #available(iOS 26, *) {
            let scrollEdgeInteraction = UIScrollEdgeElementContainerInteraction()
            scrollEdgeInteraction.scrollView = tableView
            scrollEdgeInteraction.edge = .top
            chatFolderPickerView.addInteraction(scrollEdgeInteraction)
        }

        // Search
        navigationItem.searchController = viewState.searchController
        viewState.searchController.searchResultsUpdater = self
        searchResultsController.delegate = self

        // Backups
        viewState.backupDownloadProgressView.startTracking()
        viewState.backupExportProgressView.startTracking()
        viewState.localFileBackupRestoreProgressView.startTracking()
        viewState.localFileBackupExportProgressView.startTracking()

        updateBarButtonItems()
        updateArchiveReminderView()
        updateRegistrationReminderView()
        updateOutageDetectionReminderView()
        updateExpirationReminderView()
        updatePaymentReminderView()
        updateUsernameReminderView()
        updateListCellAppearance()
        observeNotifications()
    }

    private var viewHasAppeared = false

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)

        isViewVisible = true

        // Ensure the tabBar is always hidden if we're in the archive.
        let shouldHideTabBar = viewState.chatListMode == .archive
        if shouldHideTabBar {
            tabBarController?.tabBar.isHidden = true
            extendedLayoutIncludesOpaqueBars = true
        }

        guard #available(iOS 26, *) else {
            self._viewWillAppear(animated)
            return
        }

        // iOS 26.1 introduced an egregious bug where view controller lifecycle
        // functions are called inside the push/pop animation blocks when using
        // UITabViewController. In practice, this means that changes to the chat
        // list while in a conversation manifest as a growing-from-the-top-left
        // animation when popping back. This dispatch alleviates that issue by
        // ensuring the reloading doesn't happen with an animation.
        if !viewHasAppeared {
            // Prevent the chat list from flickering an empty state on launch
            self._viewWillAppear(animated)
            viewHasAppeared = true
        } else {
            DispatchQueue.main.async {
                self._viewWillAppear(animated)
            }
        }
    }

    private func _viewWillAppear(_ animated: Bool) {
        defer {
            loadCoordinator.loadIfNecessary(suppressAnimations: true)
        }

        if isSearching {
            scrollSearchBarToTop(animated: false)
        } else if let lastViewedThreadUniqueId {
            owsAssertDebug((searchBar.text ?? "").stripped.isEmpty)

            // When returning to conversation list, try to ensure that the "last" thread is still
            // visible.  The threads often change ordering while in conversation view due
            // to incoming & outgoing messages. Reload to ensure we have this latest ordering
            // before we find the index path we want to scroll to.
            loadCoordinator.loadIfNecessary(suppressAnimations: true, shouldForceLoad: true)
            if let indexPathOfLastThread = renderState.indexPath(forUniqueId: lastViewedThreadUniqueId) {
                tableView.scrollToRow(at: indexPathOfLastThread, at: .none, animated: false)
            }
        }

        if viewState.multiSelectState.isActive {
            tableView.setEditing(true, animated: false)
            reloadTableData()
            willEnterMultiselectMode()
        } else {
            applyDefaultBackButton()
        }

        viewState.searchResultsController.viewWillAppear(animated)
        viewState.backupDownloadProgressView.willAppear()
        viewState.backupExportProgressView.willAppear()
        viewState.localFileBackupRestoreProgressView.willAppear()
        viewState.localFileBackupExportProgressView.willAppear()

        updateUnreadPaymentNotificationsCountWithSneakyTransaction()

        // Populate Backups error states
        updateBackupFailureAlertsWithSneakyTransaction()
        updateBackupSubscriptionFailedToRedeemAlertsWithSneakyTx()
        updateBackupIAPNotFoundLocallyAlertsWithSneakyTx()
        updateHasConsumedMediaTierCapacityWithSneakyTransaction()

        // During main app launch, the chat list becomes visible _before_
        // app is foreground and active.  Therefore we need to make an
        // exception and update the view contents; otherwise, the home
        // view will briefly appear empty after launch. But to avoid
        // hurting first launch perf, we only want to make an exception
        // for a single load.
        if !hasEverAppeared {
            loadCoordinator.ensureFirstLoad()
        } else {
            ensureCellAnimations()
        }

        let isCollapsed = splitViewController?.isCollapsed ?? true
        if
            let selectedIndexPath = tableView.indexPathForSelectedRow,
            let selectedThreadUniqueId = renderState.threadUniqueId(forIndexPath: selectedIndexPath)
        {
            if viewState.lastSelectedThreadId != selectedThreadUniqueId {
                owsFailDebug("viewState.lastSelectedThreadId out of sync with table view")
                viewState.lastSelectedThreadId = selectedThreadUniqueId
                updateShouldBeUpdatingView()
            }

            if isCollapsed {
                if animated, let transitionCoordinator {
                    transitionCoordinator.animate { [self] _ in
                        tableView.deselectRow(at: selectedIndexPath, animated: true)
                    } completion: { [self] context in
                        if context.isCancelled {
                            tableView.selectRow(at: selectedIndexPath, animated: false, scrollPosition: .none)
                        } else {
                            viewState.lastSelectedThreadId = nil
                            loadCoordinator.scheduleLoad(updatedThreadIds: [selectedThreadUniqueId], animated: true)
                        }
                    }
                } else {
                    // No animated transition, so just update the state immediately.
                    viewState.lastSelectedThreadId = nil
                    tableView.deselectRow(at: selectedIndexPath, animated: false)
                    loadCoordinator.scheduleLoad(updatedThreadIds: [selectedThreadUniqueId], animated: false)
                }
            }
        } else if isCollapsed, let threadId = viewState.lastSelectedThreadId {
            // If there is no currently selected table row, clean up the
            // lastSelectedThreadId viewState and reload that item
            viewState.lastSelectedThreadId = nil
            loadCoordinator.scheduleLoad(updatedThreadIds: [threadId], animated: animated)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        defer {
            hasEverAppeared = true
        }

        unlockTableViewContentOffset()

        presentGetStartedBannerIfNecessary()
        reconcileExperienceUpgrades()
        requestReviewIfAppropriate()
        showFYISheetIfNecessary()

        viewState.searchResultsController.viewDidAppear(animated)

        if viewState.shouldFocusSearchOnAppear {
            viewState.shouldFocusSearchOnAppear = false
            DispatchQueue.main.async {
                self.focusSearch()
            }
        }

        Task {
            await self.checkForServiceExtensionDeliveryLoops(
                ofType: .entireOperation,
                threshold: \.serviceExtensionDeliveryLoopEntireOperationThreshold,
                emailFilter: "DeliveryLoopEntireOperation",
            )
            await self.checkForServiceExtensionDeliveryLoops(
                ofType: .messageDelivery,
                threshold: \.serviceExtensionDeliveryLoopMessageDeliveryThreshold,
                emailFilter: "DeliveryLoopMessageDelivery",
            )
            try? await self.checkForFailedServiceExtensionLaunches()
        }

        if viewState.multiSelectState.isActive {
            showToolbar()
        } else {
            applyDefaultBackButton()
        }
        tableDataSource.updateAndSetRefreshTimer()
    }

    override func viewWillDisappear(_ animated: Bool) {
        leaveMultiselectMode()
        tableDataSource.stopRefreshTimer()

        super.viewWillDisappear(animated)

        isViewVisible = false
        searchResultsController.viewWillDisappear(animated)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)

        unlockTableViewContentOffset()

        searchResultsController.viewDidDisappear(animated)
        viewState.backupDownloadProgressView.didDisappear()
        viewState.backupExportProgressView.didDisappear()
        viewState.localFileBackupRestoreProgressView.didDisappear()
        viewState.localFileBackupExportProgressView.didDisappear()
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)

        updateFilterControl(animated: false)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        let chatFolderPickerView = viewState.chatFolderPickerView
        let chatFolderPickerHeight = chatFolderPickerView.isHidden ? 0 : chatFolderPickerView.frame.height
        if additionalSafeAreaInsets.top != chatFolderPickerHeight {
            additionalSafeAreaInsets.top = chatFolderPickerHeight
        }

        let bottomInset = if let getStartedBanner, getStartedBanner.isViewLoaded, getStartedBanner.view.alpha > 0 {
            getStartedBanner.opaqueHeight
        } else {
            CGFloat(0.0)
        }

        if tableView.contentInset.bottom != bottomInset {
            UIView.animate(withDuration: CATransaction.animationDuration()) {
                self.tableView.contentInset.bottom = bottomInset
                self.tableView.verticalScrollIndicatorInsets.bottom = bottomInset
            }
        }
    }

    // MARK: Theme, content size, and layout changes

    override func contentSizeCategoryDidChange() {
        super.contentSizeCategoryDidChange()

        // This is expensive but this event is very rare.
        reloadTableDataAndResetCellContentCache()
    }

    override func themeDidChange() {
        super.themeDidChange()

        reloadTableDataAndResetCellContentCache()
        applyThemeToContextMenuAndToolbar()
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)

        guard isViewLoaded else { return }

        containerView.willTransition(to: size, with: coordinator)

        coordinator.animate { context in
            self.updateListCellAppearance()
            self.reloadTableDataAndResetCellContentCache()

            // The Get Started banner will occupy most of the screen in landscape
            // If we're transitioning to landscape, fade out the view (if it exists)
            if let getStartedBanner = self.getStartedBanner, getStartedBanner.isViewLoaded {
                if size.width > size.height {
                    getStartedBanner.view.alpha = 0
                } else {
                    getStartedBanner.view.alpha = 1
                }
            }
        }
    }

    // MARK: - Experience Upgrades

    @objc
    func reconcileExperienceUpgrades() {
        let experienceUpgradeManager = AppEnvironment.shared.experienceUpgradeManager!
        experienceUpgradeManager.reconcilePresentedExperienceUpgrade(fromViewController: self)
    }

    // MARK: - FYI sheets

    @objc
    func showFYISheetIfNecessary() {
        let fyiSheetCoordinator = ChatListFYISheetCoordinator(
            backupArchiveErrorStore: BackupArchiveErrorStore(),
            backupAttachmentDownloadStore: BackupAttachmentDownloadStore(),
            backupExportJobRunner: DependenciesBridge.shared.backupExportJobRunner,
            backupSubscriptionIssueStore: BackupSubscriptionIssueStore(),
            dateProvider: { Date() },
            db: DependenciesBridge.shared.db,
            donationReceiptCredentialResultStore: DependenciesBridge.shared.donationReceiptCredentialResultStore,
            donationSubscriptionManager: DependenciesBridge.shared.donationSubscriptionManager,
            keyTransparencyStore: KeyTransparencyStore(),
            lowDiskSpaceManager: AppEnvironment.shared.lowDiskSpaceManager,
            networkManager: SSKEnvironment.shared.networkManagerRef,
            profileBadgeManager: DependenciesBridge.shared.profileBadgeManager,
            profileManager: SSKEnvironment.shared.profileManagerRef,
            localFileBackupManager: DependenciesBridge.shared.localFileBackupManager,
            localFileBackupStore: LocalFileBackupStore(),
        )

        Task {
            await fyiSheetCoordinator.presentIfNecessary(from: self)
        }
    }

    // MARK: UI Components -

    private lazy var emptyChatListView: UIView = {
        let titleLabel = UILabel.explanationTextLabel(text: NSLocalizedString(
            "CHAT_LIST_NO_CHATS_TITLE",
            comment: "Message shown in the chat list when the chat list is empty.",
        ))
        titleLabel.font = .dynamicTypeTitle3.semibold()
        titleLabel.adjustsFontForContentSizeCategory = true

        let subtitleLabel = UILabel.explanationTextLabel(text: NSLocalizedString(
            "CHAT_LIST_NO_CHATS_SUBTITLE",
            comment: "Message shown in the chat list when the chat list is empty.",
        ))
        subtitleLabel.adjustsFontForContentSizeCategory = true

        let textStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        textStack.axis = .vertical
        textStack.spacing = 4
        return textStack
    }()

    private lazy var firstConversationLabel: UILabel = {
        let label = UILabel()
        label.textColor = .white
        label.font = .dynamicTypeBodyClamped
        label.numberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.accessibilityIdentifier = "ChatListViewController.firstConversationLabel"
        return label
    }()

    lazy var firstConversationCueView: UIView = {
        let kTailWidth: CGFloat = 16
        let kTailHeight: CGFloat = 8
        let kTailHMargin: CGFloat = 12

        let layerView = OWSLayerView()
        layerView.isUserInteractionEnabled = true
        layerView.accessibilityIdentifier = "ChatListViewController.firstConversationCueView"
        layerView.layoutMargins = UIEdgeInsets(top: 11 + kTailHeight, leading: 16, bottom: 11, trailing: 16)

        let shapeLayer = CAShapeLayer()
        shapeLayer.fillColor = UIColor.Signal.accent.cgColor
        layerView.layer.addSublayer(shapeLayer)
        layerView.layoutCallback = { view in
            let bezierPath = UIBezierPath()

            // Bubble
            var bubbleBounds = view.bounds
            bubbleBounds.origin.y += kTailHeight
            bubbleBounds.size.height -= kTailHeight
            bezierPath.append(UIBezierPath(roundedRect: bubbleBounds, cornerRadius: 9))

            // Tail
            var tailTop = CGPoint(x: kTailHMargin + kTailWidth * 0.5, y: 0)
            var tailLeft = CGPoint(x: kTailHMargin, y: kTailHeight)
            var tailRight = CGPoint(x: kTailHMargin + kTailWidth, y: kTailHeight)
            if !CurrentAppContext().isRTL {
                tailTop.x = view.width - tailTop.x
                tailLeft.x = view.width - tailLeft.x
                tailRight.x = view.width - tailRight.x
            }
            bezierPath.move(to: tailTop)
            bezierPath.addLine(to: tailLeft)
            bezierPath.addLine(to: tailRight)
            bezierPath.addLine(to: tailTop)
            shapeLayer.path = bezierPath.cgPath
            shapeLayer.frame = view.bounds
        }

        layerView.addSubview(firstConversationLabel)
        firstConversationLabel.autoPinEdgesToSuperviewMargins()

        layerView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(firstConversationCueWasTapped)))

        return layerView
    }()

    private func settingsBarButtonItem() -> UIBarButtonItem {
        let backupSettingsStore = BackupSettingsStore()
        let failureStateManager = DependenciesBridge.shared.backupFailureStateManager
        let backupSubscriptionIssueStore = BackupSubscriptionIssueStore()
        let db = SSKEnvironment.shared.databaseStorageRef

        let badgeColor: UIColor?
        var onDidDismissContextMenu: () -> Void
        if viewState.settingsButtonCreator.showBackupsFailedAvatarBadge {
            badgeColor = .Signal.yellow
            onDidDismissContextMenu = { [weak self] in
                db.write { tx in
                    backupSettingsStore.setErrorBadgeMuted(target: .chatListAvatar, tx: tx)
                }
                self?.updateBackupFailureAlertsWithSneakyTransaction()
            }
        } else if viewState.settingsButtonCreator.showBackupsSubscriptionAlreadyRedeemedAvatarBadge {
            badgeColor = .Signal.yellow
            onDidDismissContextMenu = { [weak self] in
                db.write { tx in
                    backupSubscriptionIssueStore.setDidAckIAPSubscriptionAlreadyRedeemedChatListBadge(tx: tx)
                }
                self?.updateBackupSubscriptionFailedToRedeemAlertsWithSneakyTx()
            }
        } else if viewState.settingsButtonCreator.showBackupsIAPNotFoundLocallyAvatarBadge {
            badgeColor = .Signal.yellow
            onDidDismissContextMenu = { [weak self] in
                db.write { tx in
                    backupSubscriptionIssueStore.setDidAckIAPSubscriptionNotFoundLocallyChatListBadge(tx: tx)
                }
                self?.updateBackupIAPNotFoundLocallyAlertsWithSneakyTx()
            }
        } else if viewState.settingsButtonCreator.hasUnreadPaymentNotification {
            badgeColor = .Signal.accent
            onDidDismissContextMenu = {}
        } else if viewState.settingsButtonCreator.hasConsumedMediaTierCapacity {
            badgeColor = .Signal.red
            onDidDismissContextMenu = {}
        } else {
            badgeColor = nil
            onDidDismissContextMenu = {}
        }

        return createSettingsBarButtonItem(
            databaseStorage: db,
            badgeColor: badgeColor,
            onDidDismissContextMenu: onDidDismissContextMenu,
            buildActions: {
                var contextMenuActions: [UIMenuElement] = []

                if viewState.settingsButtonCreator.showBackupsFailedMenuItem {
                    var image = Theme.iconImage(.backup).withTintColor(.Signal.label)
                    if viewState.settingsButtonCreator.showBackupsFailedMenuItemBadge {
                        image = image.withBadge(color: .Signal.yellow)
                    }

                    contextMenuActions.append(
                        UIMenu(options: [.displayInline], children: [
                            UIAction(
                                title: OWSLocalizedString(
                                    "HOME_VIEW_TITLE_FAILED_TO_BACKUP",
                                    comment: "Title for the conversation list's failed to backup context menu action.",
                                ),
                                image: image,
                                handler: { [weak self] _ in
                                    let backupSettingPageType: HomeTabBarController.ShowAppSettingsMode.BackupSettingsPage = db.read { tx in
                                        if failureStateManager.hasFailedRemoteBackup(tx: tx) {
                                            return .remote()
                                        } else if failureStateManager.hasFailedLocalBackup(tx: tx) {
                                            return .local
                                        }
                                        return .landingPage
                                    }

                                    SignalApp.shared.showAppSettings(mode: .backups(page: backupSettingPageType))
                                    db.write { tx in
                                        backupSettingsStore.setErrorBadgeMuted(target: .chatListMenuItem, tx: tx)
                                    }
                                    self?.updateBackupFailureAlertsWithSneakyTransaction()
                                },
                            ),
                        ]),
                    )
                } else if viewState.settingsButtonCreator.showBackupsSubscriptionAlreadyRedeemedMenuItem {
                    let image = Theme.iconImage(.backup)
                        .withTintColor(.Signal.label)
                        .withBadge(color: .Signal.yellow)

                    contextMenuActions.append(
                        UIMenu(options: .displayInline, children: [
                            UIAction(
                                title: OWSLocalizedString(
                                    "HOME_VIEW_TITLE_BACKUP_SUBSCRIPTION_FAILED_TO_REDEEM",
                                    comment: "Title for the conversation list's failed to redeem backup subscription context menu action.",
                                ),
                                image: image,
                                handler: { [weak self] _ in
                                    SignalApp.shared.showAppSettings(mode: .backups())
                                    db.write { tx in
                                        backupSubscriptionIssueStore.setDidAckIAPSubscriptionAlreadyRedeemedChatListMenuItem(tx: tx)
                                    }
                                    self?.updateBackupSubscriptionFailedToRedeemAlertsWithSneakyTx()
                                },
                            ),
                        ]),
                    )
                } else if viewState.settingsButtonCreator.showBackupsIAPNotFoundLocallyMenuItem {
                    let image = Theme.iconImage(.backup)
                        .withTintColor(.Signal.label)
                        .withBadge(
                            color: .Signal.yellow,
                            badgeSize: .square(8.5),
                        )

                    contextMenuActions.append(
                        UIMenu(options: .displayInline, children: [
                            UIAction(
                                title: OWSLocalizedString(
                                    "HOME_VIEW_TITLE_BACKUP_SUBSCRIPTION_NOT_FOUND_LOCALLY",
                                    comment: "Title for the conversation list's backup subscription not found locally context menu action.",
                                ),
                                image: image,
                                handler: { [weak self] _ in
                                    SignalApp.shared.showAppSettings(mode: .backups())
                                    db.write { tx in
                                        backupSubscriptionIssueStore.setDidAckIAPSubscriptionNotFoundLocallyChatListMenuItem(tx: tx)
                                    }
                                    self?.updateBackupIAPNotFoundLocallyAlertsWithSneakyTx()
                                },
                            ),
                        ]),
                    )
                } else if viewState.settingsButtonCreator.hasConsumedMediaTierCapacity {
                    let image = Theme.iconImage(.backup)
                        .withTintColor(.Signal.label)
                        .withBadge(color: .Signal.red)

                    contextMenuActions.append(
                        UIMenu(options: [.displayInline], children: [
                            UIAction(
                                title: OWSLocalizedString(
                                    "HOME_VIEW_TITLE_BACKUP_OUT_OF_STORAGE_QUOTA",
                                    comment: "Title for the conversation list's backup storage full context menu action.",
                                ),
                                image: image,
                                handler: { _ in
                                    SignalApp.shared.showAppSettings(mode: .backups())
                                },
                            ),
                        ]),
                    )
                }

                if viewState.settingsButtonCreator.hasInboxChats {
                    contextMenuActions.append(
                        UIAction(
                            title: OWSLocalizedString(
                                "HOME_VIEW_TITLE_SELECT_CHATS",
                                comment: "Title for the 'Select Chats' option in the ChatList.",
                            ),
                            image: Theme.iconImage(.contextMenuSelect),
                            handler: { [weak self] _ in
                                self?.willEnterMultiselectMode()
                            },
                        ),
                    )
                }

                // FIXME: combine viewState.inboxFilter and renderState.viewInfo.inboxFilter to avoid bugs with them getting out of sync
                switch viewState.inboxFilter {
                case .unread:
                    contextMenuActions.append(.disableChatListFilter(target: self))
                case .unfiltered, nil:
                    contextMenuActions.append(.enableChatListFilter(target: self))
                }

                contextMenuActions.append(
                    UIAction(
                        title: OWSLocalizedString(
                            "HOME_VIEW_TITLE_ARCHIVE",
                            comment: "Title for the conversation list's 'archive' mode.",
                        ),
                        image: Theme.iconImage(.contextMenuArchive),
                        handler: { [weak self] _ in
                            self?.showArchivedConversations(offerMultiSelectMode: true)
                        },
                    ),
                )

                return contextMenuActions
            },
            showAppSettings: { [weak self] in
                self?.showAppSettings()
            },
        )
    }

    // MARK: Table View

    func reloadTableDataAndResetThreadViewModelCache() {
        threadViewModelCache.clear()
        reloadTableDataAndResetCellContentCache()
    }

    func reloadTableDataAndResetCellContentCache() {
        cellContentCache.clear()
        conversationCellHeightCache = nil
        reloadTableData()
    }

    func reloadTableData(previouslySelectedThreadUniqueIds: [String] = []) {
        tableView.reloadData()

        let selectedThreadIds: Set<String> = Set(previouslySelectedThreadUniqueIds)

        if !selectedThreadIds.isEmpty {
            var threadIdsToBeSelected = selectedThreadIds
            for section in 0..<tableDataSource.numberOfSections(in: tableView) {
                for row in 0..<tableDataSource.tableView(tableView, numberOfRowsInSection: section) {
                    let indexPath = IndexPath(row: row, section: section)
                    if
                        let key = renderState.threadUniqueId(forIndexPath: indexPath),
                        threadIdsToBeSelected.contains(key)
                    {
                        tableView.selectRow(at: indexPath, animated: false, scrollPosition: .none)
                        threadIdsToBeSelected.remove(key)
                        if threadIdsToBeSelected.isEmpty {
                            return
                        }
                    }
                }
            }
        }
    }

    func updateCellVisibility() {
        for cell in tableView.visibleCells {
            guard let cell = cell as? ChatListCell else {
                continue
            }
            updateCellVisibility(cell: cell, isCellVisible: true)
        }
    }

    func updateCellVisibility(cell: ChatListCell, isCellVisible: Bool) {
        cell.isCellVisible = isViewVisible && isCellVisible
    }

    private func ensureCellAnimations() {
        for cell in tableView.visibleCells {
            guard let cell = cell as? ChatListCell else {
                continue
            }
            cell.ensureCellAnimations()
        }
    }

    /// Checks whether this view controller is displayed in an expanded or collapsed split view controller
    /// and updates `tableDataSource.useSideBarChatListCellAppearance` accordingly.
    /// No-op on versions below iOS 26.
    private func updateListCellAppearance() {
        guard #available(iOS 26, *) else { return }

        let useSidebarChatListCellAppearance: Bool
        if let splitViewController, !splitViewController.isCollapsed {
            useSidebarChatListCellAppearance = true
        } else {
            useSidebarChatListCellAppearance = false
        }
        // CLVTableDataSource will tell ChatListCell to use different selected state background appearance
        // (rounded corners, inset) if chat list is presented in an expanded UISplitViewController.
        tableDataSource.useSideBarListCellAppearance = useSidebarChatListCellAppearance
    }

    // MARK: UI Helpers

    private var getStartedBanner: GetStartedBannerViewController?

    private var hasEverPresentedExperienceUpgrade = false

    var lastViewedThreadUniqueId: String?

    func updateBarButtonItems() {
        updateSettingsBarButtonItem()
        updateRightBarButtonItems()
    }

    func updateSettingsBarButtonItem() {
        guard viewState.chatListMode == .inbox, !viewState.multiSelectState.isActive else { return }

        navigationItem.leftBarButtonItem = settingsBarButtonItem()
    }

    private func updateRightBarButtonItems() {
        guard viewState.chatListMode == .inbox, !viewState.multiSelectState.isActive else { return }

        var rightBarButtonItems = [UIBarButtonItem]()

        let compose = UIBarButtonItem.button(icon: .buttonCompose) { [weak self] in
            self?.showNewConversationView()
        }
        compose.accessibilityLabel = NSLocalizedString("COMPOSE_BUTTON_LABEL", comment: "Accessibility label from compose button.")
        compose.accessibilityHint = NSLocalizedString(
            "COMPOSE_BUTTON_HINT",
            comment: "Accessibility hint describing what you can do with the compose button",
        )
        rightBarButtonItems.append(compose)

        let camera = UIBarButtonItem.button(icon: .buttonCamera) { [weak self] in
            self?.showCameraView()
        }
        camera.accessibilityLabel = NSLocalizedString("CAMERA_BUTTON_LABEL", comment: "Accessibility label for camera button.")
        camera.accessibilityHint = NSLocalizedString(
            "CAMERA_BUTTON_HINT",
            comment: "Accessibility hint describing what you can do with the camera button",
        )
        rightBarButtonItems.append(camera)

        if let proxyButton = viewState.proxyButtonCreator.buildButton() {
            rightBarButtonItems.append(proxyButton)
        }

        navigationItem.rightBarButtonItems = rightBarButtonItems
    }

    func showNewConversationView() {
        Logger.info("")

        // Dismiss any message actions if they're presented
        homeTabBarController?.selectedConversationViewController?.dismissMessageContextMenu(animated: true)

        let viewController = ComposeViewController()
        SSKEnvironment.shared.contactManagerImplRef.requestSystemContactsOnce { error in
            if let error {
                Logger.error("Error when requesting contacts: \(error)")
            }

            // Even if there is an error fetching contacts we proceed to the next screen.
            // As the compose view will present the proper thing depending on contact access.
            //
            // We just want to make sure contact access is *complete* before showing the compose
            // screen to avoid flicker.
            let modal = OWSNavigationController(rootViewController: viewController)
            self.navigationController?.presentFormSheet(modal, animated: true)
        }
    }

    func showNewGroupView() {
        Logger.info("")

        // Dismiss any message actions if they're presented
        homeTabBarController?.selectedConversationViewController?.dismissMessageContextMenu(animated: true)

        let newGroupViewController = NewGroupMembersViewController()
        SSKEnvironment.shared.contactManagerImplRef.requestSystemContactsOnce { error in
            if let error {
                Logger.error("Error when requesting contacts: \(error)")
            }

            // Even if there is an error fetching contacts we proceed to the next screen.
            // As the compose view will present the proper thing depending on contact access.
            //
            // We just want to make sure contact access is *complete* before showing the compose
            // screen to avoid flicker.
            let modal = OWSNavigationController(rootViewController: newGroupViewController)
            self.navigationController?.presentFormSheet(modal, animated: true)
        }
    }

    func showAppSettings(mode: HomeTabBarController.ShowAppSettingsMode? = nil, completion: (() -> Void)? = nil) {
        homeTabBarController?.showAppSettingsWithMode(mode, completion: completion)
    }

    @objc
    private func firstConversationCueWasTapped(_ gestureRecognizer: UITapGestureRecognizer) {
        Logger.info("")

        showNewConversationView()
    }

    private func applyDefaultBackButton() {
        AssertIsOnMainThread()

        if #available(iOS 26, *) { return }

        // We don't show any text for the back button, so there's no need to localize it. But because we left align the
        // conversation title view, we add a little tappable padding after the back button, by having a title of spaces.
        // Admittedly this is kind of a hack and not super fine grained, but it's simple and results in the interactive pop
        // gesture animating our title view nicely vs. creating our own back button bar item with custom padding, which does
        // not properly animate with the "swipe to go back" or "swipe left for info" gestures.
        let paddingLength: Int = 3
        let paddingString = "".padding(toLength: paddingLength, withPad: " ", startingAt: 0)

        navigationItem.backBarButtonItem = .button(title: paddingString) {}
    }

    // We want to delay asking for a review until an opportune time.
    // If the user has *just* launched Signal they intend to do something, we don't want to interrupt them.

    private static var requestReviewCount = 0
    private static var didRequestReview = false

    private func requestReviewIfAppropriate() {
        Self.requestReviewCount += 1

        // Despite `SKStoreReviewController` docs, some people have reported seeing
        // the "request review" prompt repeatedly after first installation. Let's
        // make sure it only happens at most once per launch.
        if Self.didRequestReview {
            return
        }

        guard hasEverAppeared, Self.requestReviewCount > 25 else {
            return
        }

        guard let windowScene = self.view.window?.windowScene else {
            return
        }

        // In Production this will pop up at most 3 times per 365 days.
        Logger.info("requesting review")
        SKStoreReviewController.requestReview(in: windowScene)
        Self.didRequestReview = true
    }

    // MARK: View State

    let viewState: CLVViewState

    private func shouldShowFirstConversationCue() -> Bool {
        return shouldShowEmptyInboxView && !SSKEnvironment.shared.databaseStorageRef.read(block: SSKPreferences.hasSavedThread(transaction:))
    }

    private var shouldShowEmptyInboxView: Bool {
        return viewState.chatListMode == .inbox && renderState.viewInfo.inboxCount == 0 && renderState.viewInfo.archiveCount == 0 && !renderState.hasVisibleReminders
    }

    func updateViewState() {
        if shouldShowEmptyInboxView {
            tableView.isHidden = true
            emptyChatListView.isHidden = false
            updateFirstConversationView(shouldShow: shouldShowFirstConversationCue())
        } else {
            tableView.isHidden = false
            emptyChatListView.isHidden = true
            firstConversationCueView.isHidden = true
        }

        let isChatFolderPickerHidden = !renderState.viewInfo.hasChatFolderPicker
        if viewState.chatFolderPickerView.isHidden != isChatFolderPickerHidden {
            viewState.chatFolderPickerView.isHidden = isChatFolderPickerHidden
            view.setNeedsLayout()
        }
    }

    func updateFirstConversationView(shouldShow: Bool) {
        let tsAccountManager = DependenciesBridge.shared.tsAccountManager
        if
            shouldShow,
            let registeredState = try? tsAccountManager.registeredStateWithMaybeSneakyTransaction()
        {
            firstConversationCueView.isHidden = false
            updateFirstConversationLabel(registeredState: registeredState)
        } else {
            firstConversationCueView.isHidden = true
        }
    }

    // MARK: Chat folders

    private func chatFolderMenuElements(chatFolderId: UUID) -> [UIMenuElement] {
        let db = DependenciesBridge.shared.db
        let chatFolderManager = DependenciesBridge.shared.chatFolderManager
        let threadStore = DependenciesBridge.shared.threadStore
        let threadFinder = ThreadFinder()

        let contents = db.read { tx -> (ChatFolder, [TSThread], Bool)? in
            guard let folder = chatFolderManager.fetch(chatFolderId: chatFolderId, tx: tx), !folder.isDeleted else {
                return nil
            }
            let threadIds = threadFinder.visibleInboxThreadUniqueIds(
                chatFolder: folder,
                transaction: tx,
            )
            let threads = threadIds.compactMap { threadStore.fetchThread(uniqueId: $0, tx: tx) }
            let hasUnreadChats = !threadFinder.visibleInboxThreadUniqueIds(
                filteredBy: .unread,
                chatFolder: folder,
                transaction: tx,
            ).isEmpty
            return (folder, threads, hasUnreadChats)
        }
        guard let (folder, threads, hasUnreadChats) = contents else {
            return []
        }

        let threadIds = threads.map(\.uniqueId)

        var actions = [UIMenuElement]()
        if hasUnreadChats {
            actions.append(UIAction(
                title: OWSLocalizedString(
                    "CHAT_FOLDERS_MARK_ALL_READ",
                    comment: "Chat folder context menu action to mark every chat in the folder as read.",
                ),
                image: UIImage(resource: .chatCheck),
            ) { [weak self] _ in
                self?.markChatFolderAsRead(threadIds: threadIds)
            })
        }

        let areAllMuted = !threads.isEmpty && threads.allSatisfy(\.isMuted)
        actions.append(UIAction(
            title: areAllMuted ? OWSLocalizedString(
                "CHAT_FOLDERS_UNMUTE_ALL",
                comment: "Chat folder context menu action to unmute every chat in the folder.",
            ) : OWSLocalizedString(
                "CHAT_FOLDERS_MUTE_ALL",
                comment: "Chat folder context menu action to mute every chat in the folder.",
            ),
            image: areAllMuted ? UIImage(resource: .bell) : UIImage(resource: .bellSlash),
            attributes: threads.isEmpty ? .disabled : [],
        ) { [weak self] _ in
            self?.setChatFolderMuted(!areAllMuted, threadIds: threadIds)
        })

        actions.append(UIAction(
            title: folder.folderType == .all ? OWSLocalizedString(
                "CHAT_FOLDERS_FOLDER_SETTINGS",
                comment: "All Chats context menu action to open chat folder settings.",
            ) : ChatFolderStrings.editFolder,
            image: folder.folderType == .all ? UIImage(resource: .folder) : UIImage(resource: .edit),
        ) { [weak self] _ in
            self?.presentChatFolderSettings(chatFolderId: chatFolderId)
        })
        return actions
    }

    private func markChatFolderAsRead(threadIds: [String]) {
        let db = DependenciesBridge.shared.db
        let threadStore = DependenciesBridge.shared.threadStore
        db.write { tx in
            for threadId in threadIds {
                threadStore.fetchThread(uniqueId: threadId, tx: tx)?
                    .markAllAsRead(updateStorageService: true, transaction: tx)
            }
        }
    }

    private func setChatFolderMuted(_ isMuted: Bool, threadIds: [String]) {
        let db = DependenciesBridge.shared.db
        let threadStore = DependenciesBridge.shared.threadStore
        let muteManager = ConversationMuteManager()

        let threadViewModels = db.read { tx in
            threadIds.compactMap { threadId in
                threadStore.fetchThread(uniqueId: threadId, tx: tx).map {
                    ThreadViewModel(thread: $0, forChatList: false, transaction: tx)
                }
            }
        }
        if isMuted {
            muteManager.presentMuteActionSheet(for: threadViewModels, from: self)
        } else {
            muteManager.unmute(threadViewModels)
        }
    }

    private func presentChatFolderSettings(chatFolderId: UUID) {
        let db = DependenciesBridge.shared.db
        let chatFolderManager = DependenciesBridge.shared.chatFolderManager

        let folder = db.read { tx in
            chatFolderManager.fetch(chatFolderId: chatFolderId, tx: tx)
        }
        guard let folder, !folder.isDeleted else { return }

        let viewController: UIViewController
        switch folder.folderType {
        case .all:
            viewController = ChatFoldersSettingsViewController()
            viewController.navigationItem.rightBarButtonItem = .doneButton(dismissingFrom: viewController)
        case .custom:
            viewController = ChatFolderEditorViewController(folder: folder)
        }
        presentFormSheet(OWSNavigationController(rootViewController: viewController), animated: true)
    }

    func selectChatFolder(chatFolderId: UUID) {
        let folder = renderState.viewInfo.chatFolders.first { $0.chatFolderId == chatFolderId }
        let selectedChatFolderId: UUID? = switch folder?.folderType {
        case .all, nil:
            nil
        case .custom:
            chatFolderId
        }
        guard selectedChatFolderId != viewState.selectedChatFolderId else {
            return
        }
        viewState.selectedChatFolderId = selectedChatFolderId
        loadCoordinator.loadIfNecessary()
    }

    // MARK: -

    private var donationReceiptCredentialResultStore: DonationReceiptCredentialResultStore {
        DependenciesBridge.shared.donationReceiptCredentialResultStore
    }

    // MARK: -

    func isChatListTopmostViewController() -> Bool {
        guard
            UIApplication.shared.frontmostViewController == homeTabBarController,
            homeTabBarController?.selectedHomeTab == .chatList,
            homeTabBarController?.selectedThread == nil,
            presentedViewController == nil
        else { return false }

        return true
    }

    // MARK: - Payments

    func configureUnreadPaymentsBannerSingle(
        _ paymentsReminderView: UIView,
        paymentModel: TSPaymentModel,
        transaction: DBReadTransaction,
    ) {

        guard
            paymentModel.isIncoming,
            !paymentModel.isUnidentified,
            let senderAci = paymentModel.senderOrRecipientAci,
            let paymentAmount = paymentModel.paymentAmount,
            paymentAmount.isValid
        else {
            configureUnreadPaymentsBannerMultiple(paymentsReminderView, unreadCount: 1)
            return
        }
        let address = SignalServiceAddress(senderAci)
        guard nil != TSContactThread.getWithContactAddress(address, transaction: transaction) else {
            configureUnreadPaymentsBannerMultiple(paymentsReminderView, unreadCount: 1)
            return
        }

        let shortName = SSKEnvironment.shared.contactManagerRef.displayName(for: address, tx: transaction).resolvedValue(useShortNameIfAvailable: true)
        let formattedAmount = PaymentsFormat.format(
            paymentAmount: paymentAmount,
            isShortForm: true,
            withCurrencyCode: true,
            withSpace: true,
        )
        let format = OWSLocalizedString(
            "PAYMENTS_NOTIFICATION_BANNER_1_WITH_DETAILS_FORMAT",
            comment: "Format for the payments notification banner for a single payment notification with details. Embeds: {{ %1$@ the name of the user who sent you the payment, %2$@ the amount of the payment }}.",
        )
        let title = String.nonPluralLocalizedStringWithFormat(format, shortName, formattedAmount)

        let avatarView = ConversationAvatarView(sizeClass: .customDiameter(Self.paymentsBannerAvatarSize), localUserDisplayMode: .asUser)
        avatarView.update(transaction) { config in
            config.dataSource = .address(address)
        }

        let paymentsHistoryItem = PaymentsHistoryModelItem(
            paymentModel: paymentModel,
            displayName: shortName,
        )

        configureUnreadPaymentsBanner(
            paymentsReminderView,
            title: title,
            avatarView: avatarView,
        ) { [weak self] in
            self?.showAppSettings(mode: .payment(paymentsHistoryItem: paymentsHistoryItem))
        }
    }

    func configureUnreadPaymentsBannerMultiple(
        _ paymentsReminderView: UIView,
        unreadCount: UInt,
    ) {
        let title: String
        if unreadCount == 1 {
            title = OWSLocalizedString(
                "PAYMENTS_NOTIFICATION_BANNER_1",
                comment: "Label for the payments notification banner for a single payment notification.",
            )
        } else {
            let format = OWSLocalizedString(
                "PAYMENTS_NOTIFICATION_BANNER_N_FORMAT",
                comment: "Format for the payments notification banner for multiple payment notifications. Embeds: {{ the number of unread payment notifications }}.",
            )
            title = String.nonPluralLocalizedStringWithFormat(format, OWSFormat.formatUInt(unreadCount))
        }

        let iconView = UIImageView.withTemplateImageName(
            "payment",
            tintColor: Theme.isDarkThemeEnabled ? .ows_gray15 : .white,
        )
        iconView.autoSetDimensions(to: .square(24))
        let iconCircleView = OWSLayerView.circleView(size: CGFloat(Self.paymentsBannerAvatarSize))
        iconCircleView.backgroundColor = (
            Theme.isDarkThemeEnabled
                ? .ows_gray80
                : .ows_gray95,
        )
        iconCircleView.addSubview(iconView)
        iconView.autoCenterInSuperview()

        configureUnreadPaymentsBanner(
            paymentsReminderView,
            title: title,
            avatarView: iconCircleView,
        ) { [weak self] in
            self?.showAppSettings(mode: .payments)
        }
    }

    private static let paymentsBannerAvatarSize: UInt = 40

    private class PaymentsBannerView: UIView {
        let block: () -> Void

        init(block: @escaping () -> Void) {
            self.block = block

            super.init(frame: .zero)

            isUserInteractionEnabled = true
            addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(didTap)))
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        @objc
        func didTap() {
            block()
        }
    }

    private func configureUnreadPaymentsBanner(
        _ paymentsReminderView: UIView,
        title: String,
        avatarView: UIView,
        block: @escaping () -> Void,
    ) {
        paymentsReminderView.removeAllSubviews()

        let paymentsBannerView = PaymentsBannerView(block: block)
        paymentsReminderView.addSubview(paymentsBannerView)
        paymentsBannerView.autoPinEdgesToSuperviewEdges()

        if UIDevice.current.isIPad {
            paymentsReminderView.backgroundColor = (
                Theme.isDarkThemeEnabled
                    ? .ows_gray75
                    : .ows_gray05,
            )
        } else {
            paymentsReminderView.backgroundColor = (
                Theme.isDarkThemeEnabled
                    ? .ows_gray90
                    : .ows_gray02,
            )
        }

        avatarView.setCompressionResistanceHigh()
        avatarView.setContentHuggingHigh()

        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.textColor = Theme.primaryTextColor
        titleLabel.font = UIFont.dynamicTypeSubheadlineClamped.semibold()

        let viewLabel = UILabel()
        viewLabel.text = CommonStrings.viewButton
        viewLabel.textColor = .Signal.accent
        viewLabel.font = UIFont.dynamicTypeSubheadlineClamped

        let textStack = UIStackView(arrangedSubviews: [titleLabel, viewLabel])
        textStack.axis = .vertical
        textStack.alignment = .leading

        let dismissButton = OWSLayerView.circleView(size: 20)
        dismissButton.backgroundColor = (
            Theme.isDarkThemeEnabled
                ? .ows_gray65
                : .ows_gray05,
        )
        dismissButton.setCompressionResistanceHigh()
        dismissButton.setContentHuggingHigh()

        let dismissIcon = UIImageView.withTemplateImageName(
            "x-compact",
            tintColor: Theme.isDarkThemeEnabled ? .white : .ows_gray60,
        )
        dismissIcon.autoSetDimensions(to: .square(16))
        dismissButton.addSubview(dismissIcon)
        dismissIcon.autoCenterInSuperview()

        let stack = UIStackView(arrangedSubviews: [
            avatarView,
            textStack,
            dismissButton,
        ])
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 10
        stack.layoutMargins = UIEdgeInsets(
            top: OWSTableViewController2.cellVInnerMargin,
            leading: OWSTableViewController2.cellHInnerMargin,
            bottom: OWSTableViewController2.cellVInnerMargin,
            trailing: OWSTableViewController2.cellHInnerMargin,
        )
        stack.isLayoutMarginsRelativeArrangement = true
        paymentsBannerView.addSubview(stack)
        stack.autoPinEdgesToSuperviewEdges()
    }

    // MARK: - Notifications

    func checkForFailedServiceExtensionLaunches() async throws(CancellationError) {
        guard #available(iOS 17.0, *) else {
            return
        }

        guard RemoteConfig.current.shouldCheckForServiceExtensionFailures else {
            return
        }

        let databaseStorage = SSKEnvironment.shared.databaseStorageRef

        try await SSKEnvironment.shared.messageProcessorRef.waitForFetchingAndProcessing()

        let notificationSettings = await UNUserNotificationCenter.current().notificationSettings()
        guard notificationSettings.authorizationStatus == .authorized else {
            return
        }

        // Has the NSE ever launched with the current version?
        let appVersion = AppVersionImpl.shared
        guard
            let mainAppVersion = appVersion.lastCompletedLaunchMainAppVersion,
            let nseAppVersion = appVersion.lastCompletedLaunchNSEAppVersion,
            let upgradeDate = appVersion.firstMainAppLaunchDateAfterUpdate
        else {
            return
        }
        guard nseAppVersion != mainAppVersion else {
            return
        }

        // Has it been at least an hour since we upgraded?
        guard -upgradeDate.timeIntervalSinceNow > .hour else {
            return
        }

        // Has the user restarted since the most recent update was installed?
        let bootTime: Date? = {
            var timeVal = timeval()
            var timeValSize = MemoryLayout<timeval>.size
            let err = sysctlbyname("kern.boottime", &timeVal, &timeValSize, nil, 0)
            guard err == 0, timeValSize == MemoryLayout<timeval>.size else {
                return nil
            }
            return Date(timeIntervalSince1970: TimeInterval(timeVal.tv_sec))
        }()
        guard let bootTime else {
            return
        }
        guard bootTime < upgradeDate else {
            return
        }

        let errorStore = NotificationErrorStore()

        let shouldShowPrompt = databaseStorage.read { tx -> Bool in
            guard errorStore.canShowPrompt(tx: tx) else {
                return false
            }

            // If we haven't received a message since upgrading, don't show it.
            guard
                let mostRecentMessage = InteractionFinder.lastInsertedIncomingMessage(transaction: tx),
                Date(millisecondsSince1970: mostRecentMessage.receivedAtTimestamp) > upgradeDate
            else {
                return false
            }
            guard let serverTimestampMs = mostRecentMessage.serverTimestamp else {
                return false
            }
            let serverTimestamp = Date(millisecondsSince1970: serverTimestampMs.uint64Value)
            let serverDeliveryTimestamp = Date(millisecondsSince1970: mostRecentMessage.serverDeliveryTimestamp)
            // If the most recent message was delivered quickly, don't show it. (This
            // handles cases where the NSE doesn't launch because the app happens to be
            // open when the message is received.)
            guard serverDeliveryTimestamp > (serverTimestamp + .minute) else {
                return false
            }
            return true
        }

        guard shouldShowPrompt else {
            return
        }

        let didShowActionSheet = showNotificationErrorPromptIfPossible(
            emailFilter: "NotLaunchingNSE",
            actionSheetMessage: String.nonPluralLocalizedStringWithFormat(
                OWSLocalizedString(
                    "NOTIFICATIONS_ERROR_MESSAGE",
                    comment: "Shown as the body of an alert when notifications can't be shown due to an error.",
                ),
                UIDevice.current.localizedModel,
            ),
        )
        guard didShowActionSheet else {
            return
        }

        let promptDate = Date()
        await databaseStorage.awaitableWrite { tx in
            errorStore.didShowPrompt(now: promptDate, tx: tx)
        }
    }

    func checkForServiceExtensionDeliveryLoops(
        ofType collection: DeliveryLoopStore.Collection,
        threshold thresholdKeyPath: KeyPath<RemoteConfig, UInt64>,
        emailFilter: String,
    ) async {
        let threshold = RemoteConfig.current[keyPath: thresholdKeyPath]

        guard threshold > 0 else {
            // Not enabled.
            return
        }

        let databaseStorage = SSKEnvironment.shared.databaseStorageRef

        let notificationSettings = await UNUserNotificationCenter.current().notificationSettings()
        guard notificationSettings.authorizationStatus == .authorized else {
            return
        }

        let errorStore = NotificationErrorStore()
        let loopStore = DeliveryLoopStore(collection: collection)

        let shouldShowPrompt = databaseStorage.read { tx -> Bool in
            guard errorStore.canShowPrompt(tx: tx) else {
                return false
            }
            return loopStore.fetchCounter(tx: tx) >= threshold
        }

        guard shouldShowPrompt else {
            return
        }

        let didShowActionSheet = showNotificationErrorPromptIfPossible(
            emailFilter: emailFilter,
            actionSheetMessage: OWSLocalizedString(
                "NOTIFICATION_LOOP_ERROR_MESSAGE",
                comment: "Shown as the body of an alert when notifications can't be shown due to an error.",
            ),
        )
        guard didShowActionSheet else {
            return
        }

        let promptDate = Date()
        await databaseStorage.awaitableWrite { tx in
            errorStore.didShowPrompt(now: promptDate, tx: tx)
            loopStore.resetCounter(tx: tx)
        }
    }

    private func showNotificationErrorPromptIfPossible(
        emailFilter: String,
        actionSheetMessage: String,
    ) -> Bool {
        guard isChatListTopmostViewController() else {
            return false
        }

        OWSActionSheets.showContactSupportActionSheet(
            title: OWSLocalizedString(
                "NOTIFICATIONS_ERROR_TITLE",
                comment: "Shown as the title of an alert when notifications can't be shown due to an error.",
            ),
            message: actionSheetMessage,
            emailFilter: .custom(emailFilter),
            fromViewController: self,
        )
        return true
    }
}

// MARK: - ChatListFilterActions

extension ChatListViewController {
    func enableChatListFilter(_ sender: AnyObject?) {
        updateChatListFilter(.unread)
        updateBarButtonItems()

        if filterControl?.isFiltering == true {
            // No need to update the filter control if it's already in the
            // filtering state.
            loadCoordinator.loadIfNecessary()
        } else {
            tableView.performBatchUpdates {
                filterControl?.startFiltering(animated: true)
                loadCoordinator.loadIfNecessary()
            }
        }
    }

    func disableChatListFilter(_ sender: AnyObject?) {
        updateChatListFilter(.unfiltered)
        updateBarButtonItems()

        tableView.performBatchUpdates {
            filterControl?.stopFiltering(animated: true)
            loadCoordinator.loadIfNecessary()
        }
    }

    private func updateFilterControl(animated: Bool) {
        guard let filterControl else { return }
        switch viewState.inboxFilter {
        case .unread:
            filterControl.startFiltering(animated: animated)
        case .unfiltered, nil:
            filterControl.stopFiltering(animated: animated)
        }
    }

    private func updateChatListFilter(_ inboxFilter: InboxFilter) {
        viewState.inboxFilter = inboxFilter
        loadCoordinator.saveInboxFilter(inboxFilter)
        updateBarButtonItems()
    }
}

// MARK: - Settings Button

extension ChatListViewController: ChatListSettingsButtonDelegate {
    func didUpdateButton(_ settingsButtonCreator: ChatListSettingsButtonState) {
        updateSettingsBarButtonItem()
    }
}

extension ChatListViewController: ChatListProxyButtonDelegate {
    func didUpdateButton(_ proxyButtonCreator: ChatListProxyButtonCreator) {
        updateRightBarButtonItems()
    }

    func didTapButton(_ proxyButtonCreator: ChatListProxyButtonCreator) {
        showAppSettings(mode: .proxy)
    }
}

// MARK: - ThreadContextualActionProvider

extension ChatListViewController: ThreadContextualActionProvider {
    func threadContextualActionShouldCloseThreadIfActive(threadViewModel: ThreadViewModel) {
        guard
            let homeTabBarController,
            homeTabBarController.selectedThread?.uniqueId == threadViewModel.threadUniqueId
        else { return }

        homeTabBarController.closeSelectedConversation(animated: true)
    }

    func threadContextualActionDidComplete() {
        updateViewState()
    }
}

// MARK: - GetStartedBannerViewControllerDelegate

extension ChatListViewController: GetStartedBannerViewControllerDelegate {
    func presentGetStartedBannerIfNecessary() {
        guard getStartedBanner == nil, viewState.chatListMode == .inbox else { return }

        let getStartedVC = GetStartedBannerViewController(delegate: self)
        if getStartedVC.hasIncompleteCards {
            getStartedBanner = getStartedVC

            addChild(getStartedVC)
            view.addSubview(getStartedVC.view)
            getStartedVC.view.autoPinEdgesToSuperviewEdges(with: .zero, excludingEdge: .top)

            // If we're in landscape, the banner covers most of the screen
            // Hide it until we transition to portrait
            if view.bounds.width > view.bounds.height {
                getStartedVC.view.alpha = 0
            }
        }
    }

    func getStartedBannerDidTapInviteFriends(_ banner: GetStartedBannerViewController) {
        let inviteFlow = InviteFlow(presentingViewController: self)
        inviteFlow.present(isAnimated: true, completion: nil)
    }

    func getStartedBannerDidTapCreateGroup(_ banner: GetStartedBannerViewController) {
        showNewGroupView()
    }

    func getStartedBannerDidTapAppearance(_ banner: GetStartedBannerViewController) {
        showAppSettings(mode: .appearance)
    }

    func getStartedBannerDidDismissAllCards(_ banner: GetStartedBannerViewController, animated: Bool) {
        let dismissBlock = {
            banner.view.removeFromSuperview()
            banner.removeFromParent()
            self.getStartedBanner = nil
        }

        if animated {
            banner.view.setIsHidden(true, withAnimationDuration: 0.5) { _ in
                dismissBlock()
            }
        } else {
            dismissBlock()
        }
    }

    func getStartedBannerDidTapAvatarBuilder(_ banner: GetStartedBannerViewController) {
        showAppSettings(mode: .avatarBuilder)
    }
}

// MARK: - First conversation label

extension ChatListViewController {
    func updateFirstConversationLabel(registeredState: RegisteredState) {
        let contactManager = SSKEnvironment.shared.contactManagerRef
        let databaseStorage = SSKEnvironment.shared.databaseStorageRef
        let profileManager = SSKEnvironment.shared.profileManagerRef

        let contactNames = databaseStorage.read { tx -> [ComparableDisplayName] in
            let comparableNames = contactManager.sortedComparableNames(
                for: profileManager.allWhitelistedRegisteredAddresses(tx: tx),
                tx: tx,
            )
            return Array(
                comparableNames.lazy
                    .filter { !registeredState.localIdentifiers.contains(address: $0.address) }
                    .prefix(3),
            )
        }

        let formatString = { () -> String in
            switch contactNames.count {
            case 0:
                return OWSLocalizedString(
                    "HOME_VIEW_FIRST_CONVERSATION_OFFER_NO_CONTACTS",
                    comment: "A label offering to start a new conversation with your contacts, if you have no Signal contacts.",
                )
            case 1:
                return OWSLocalizedString(
                    "HOME_VIEW_FIRST_CONVERSATION_OFFER_1_CONTACT_FORMAT",
                    comment: "Format string for a label offering to start a new conversation with your contacts, if you have 1 Signal contact.  Embeds {{The name of 1 of your Signal contacts}}.",
                )
            case 2:
                return OWSLocalizedString(
                    "HOME_VIEW_FIRST_CONVERSATION_OFFER_2_CONTACTS_FORMAT",
                    comment: "Format string for a label offering to start a new conversation with your contacts, if you have 2 Signal contacts.  Embeds {{The names of 2 of your Signal contacts}}.",
                )
            case 3:
                return OWSLocalizedString(
                    "HOME_VIEW_FIRST_CONVERSATION_OFFER_3_CONTACTS_FORMAT",
                    comment: "Format string for a label offering to start a new conversation with your contacts, if you have at least 3 Signal contacts.  Embeds {{The names of 3 of your Signal contacts}}.",
                )
            default:
                owsFail("Too many contactNames.")
            }
        }()

        let attributedString = NSAttributedString.make(
            fromFormat: formatString,
            attributedFormatArgs: contactNames.map { comparableName in
                return .string(
                    comparableName.resolvedValue(),
                    attributes: [.font: firstConversationLabel.font.semibold()],
                )
            },
        )

        firstConversationLabel.attributedText = attributedString
    }
}

extension ChatListViewController: UIScrollViewDelegate {
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        filterControl?.draggingWillBegin(in: scrollView)
        cancelSearch()
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        correctSearchBarSnapping(in: scrollView, velocity: velocity, targetContentOffset: targetContentOffset)
        filterControl?.draggingWillEnd(in: scrollView)
    }

    /// UIKit normally snaps the scrolling around the search bar, but adding to
    /// the top safe area bugs that, so here we're manually recalculating it.
    ///
    /// The chat folder picker is added to the top safe area to make it stay
    /// pinned to the top of the view even when scrolling down. Pinning it
    /// _below_ the top safe area and adding content inset doesn't work here
    /// either because that puts the pull-to-filter UI in the wrong place.
    private func correctSearchBarSnapping(
        in scrollView: UIScrollView,
        velocity: CGPoint,
        targetContentOffset: UnsafeMutablePointer<CGPoint>,
    ) {
        let ignoredInset = additionalSafeAreaInsets.top + scrollView.contentInset.top
        guard ignoredInset > 0 else {
            return
        }
        if
            #available(iOS 26, *),
            navigationItem.searchBarPlacement != .stacked
        {
            return
        }

        let searchBarMinY = searchBar.convert(CGPoint.zero, to: scrollView).y - scrollView.contentOffset.y
        let hiddenOffsetY = -(searchBarMinY + ignoredInset)
        let shownOffsetY = hiddenOffsetY - searchBar.intrinsicContentSize.height

        let decelerationRate = scrollView.decelerationRate.rawValue
        let restingOffsetY = scrollView.contentOffset.y + velocity.y * decelerationRate / (1 - decelerationRate)

        if restingOffsetY > shownOffsetY, restingOffsetY < hiddenOffsetY {
            let midpointY = (shownOffsetY + hiddenOffsetY) / 2
            targetContentOffset.pointee.y = restingOffsetY > midpointY ? hiddenOffsetY : shownOffsetY
        } else if restingOffsetY >= hiddenOffsetY, restingOffsetY < hiddenOffsetY + ignoredInset {
            targetContentOffset.pointee.y = restingOffsetY
        }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate: Bool) {
        filterControl?.draggingDidEnd(in: scrollView)
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        filterControl?.scrollingDidStop(in: scrollView)
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        filterControl?.scrollingDidStop(in: scrollView)
    }
}

extension ChatListViewController: ChatListFilterControlDelegate {
    func filterControlWillChangeState(to state: ChatListFilterControl.FilterState) {
        switch state {
        case .on:
            updateChatListFilter(.unread)
        case .off:
            updateChatListFilter(.unfiltered)
        }

        // Because this happens in response to an interactive gesture, it feels
        // better to go a little slower than the default animation duration (0.25 sec).
        let animations = { [self] in
            tableView.performBatchUpdates {
                loadCoordinator.loadIfNecessary()
            }
        }
        if #available(iOS 26, *) {
            // Fixes an bug where the scroll animation and table view animations
            // fight and unread chats far down the list fly up too high.
            UIView.animate(springDuration: 0.4, animations: animations)
        } else {
            UIView.animate(withDuration: 0.4, animations: animations)
        }
    }
}
