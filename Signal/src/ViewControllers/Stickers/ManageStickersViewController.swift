//
// Copyright 2019 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import SignalUI

private class StickerPackActionButton: UIView {

    private let block: () -> Void

    @available(*, unavailable, message: "use other constructor instead.")
    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    init(actionIconName: String, actionIconTint: UIColor, showsBackground: Bool = true, block: @escaping () -> Void) {
        self.block = block

        super.init(frame: .zero)

        configure(actionIconName: actionIconName, actionIconTint: actionIconTint, showsBackground: showsBackground)
    }

    private func configure(actionIconName: String, actionIconTint: UIColor, showsBackground: Bool) {
        let actionIconSize: CGFloat = 20
        let actionCircleSize: CGFloat = 32
        let actionCircleView = CircleView(diameter: actionCircleSize)
        actionCircleView.backgroundColor = showsBackground ? .Signal.secondaryFill : .clear
        let actionIcon = UIImage(named: actionIconName)?.withRenderingMode(.alwaysTemplate)
        let actionIconView = UIImageView(image: actionIcon)
        actionIconView.tintColor = actionIconTint
        actionCircleView.addSubview(actionIconView)
        actionIconView.autoCenterInSuperview()
        actionIconView.autoSetDimensions(to: CGSize(square: actionIconSize))

        self.addSubview(actionCircleView)
        actionCircleView.autoPinEdgesToSuperviewEdges()

        isUserInteractionEnabled = true
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(didTapButton)))
    }

    @objc
    func didTapButton(sender: UIGestureRecognizer) {
        block()
    }
}

class ManageStickersViewController: OWSTableViewController2, SendMessageDelegate, StickerPackDataSourceDelegate {

    typealias DatedStickerPackInfo = StickerManager.DatedStickerPackInfo

    let stickerManager: StickerManager
    let stickerDownloader: any StickerDownloader
    let db: DB

    override convenience init() {
        self.init(
            stickerManager: DependenciesBridge.shared.stickerManager,
            stickerDownloader: DependenciesBridge.shared.stickerDownloader,
            db: DependenciesBridge.shared.db,
        )
    }

    init(stickerManager: StickerManager, stickerDownloader: any StickerDownloader, db: DB) {
        self.stickerManager = stickerManager
        self.stickerDownloader = stickerDownloader
        self.db = db

        super.init()
    }

    // MARK: - View Lifecycle

    override var navbarBackgroundColorOverride: UIColor? { cellBackgroundColor }

    override var tableViewStyle: UITableView.Style { .grouped }

    override func viewDidLoad() {
        super.viewDidLoad()

        setNavigationToolbar(animated: false)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(packsDidChange),
            name: StickerManager.packsDidChange,
            object: nil,
        )

        backgroundStyle = .none
        tableView.backgroundColor = cellBackgroundColor
        defaultSeparatorInsetLeading = Self.cellHInnerMargin + iconSize + iconSpacing
        defaultSeparatorInsetTrailing = Self.cellHInnerMargin

        updateState(animated: false)

        stickerManager.downloadPendingStickerPacks()
    }

    func setNavigationToolbar(animated: Bool) {
        switch currentUIMode {
        case .normal:
            switch currentFilterMode {
            case .all:
                navigationItem.leftBarButtonItem = nil
            case .installed:
                navigationItem.leftBarButtonItem = .button(title: OWSLocalizedString("STICKERS_MANAGE_EDIT", comment: "Enables selection mode for sticker pack")) { [weak self] in
                    self?.setUIMode(uiMode: .selection, animated: true)
                }
            }

            tableView.allowsSelectionDuringEditing = true
            tableView.allowsMultipleSelectionDuringEditing = false
            navigationItem.title = OWSLocalizedString("STICKERS_MANAGE_VIEW_TITLE", comment: "Title for the 'manage stickers' view.")
            navigationItem.titleView = filterPicker
            navigationItem.rightBarButtonItem = .cancelButton(dismissingFrom: self)
            self.navigationController?.setToolbarHidden(true, animated: animated)
            setToolbarItems(nil, animated: animated)

            searchController.searchResultsUpdater = self
            navigationItem.searchController = searchController
            if (lastSearchForSelection != nil) {
                searchController.searchBar.text = lastSearchForSelection
                lastSearchForSelection = nil
            }
            navigationItem.hidesSearchBarWhenScrolling = false
        case .selection:
            tableView.allowsSelectionDuringEditing = true
            tableView.allowsMultipleSelectionDuringEditing = true
            navigationItem.titleView = nil
            navigationItem.leftBarButtonItem = .closeButton { [weak self] in self?.setUIMode(uiMode: .normal, animated: true) }
            navigationItem.rightBarButtonItem = nil
            self.navigationController?.setToolbarHidden(false, animated: animated)

            lastSearchForSelection = searchController.searchBar.text?.stripped ?? ""
            navigationItem.searchController = nil
        }
    }

    private var pendingModalVC: ModalActivityIndicatorViewController?

    private var isShowingAllPacks = false

    private var isShowingHiddenPacks = false

    private weak var hiddenPacksSection: OWSTableSection?

    private var needsStateUpdate = false {
        didSet {
            if needsStateUpdate {
                updateEvent.requestNotify()
            }
        }
    }

    private var needsTableUpdate = false {
        didSet {
            if needsTableUpdate {
                updateEvent.requestNotify()
            }
        }
    }

    private lazy var updateEvent: DebouncedEvent = {
        DebouncedEvents.build(
            mode: .firstLast,
            maxFrequencySeconds: 0.75,
            onQueue: .main,
            notifyBlock: { [weak self] in
                guard let self else { return }
                if self.needsStateUpdate {
                    self.updateState(animated: true)
                } else if self.needsTableUpdate {
                    self.buildTable(animated: true)
                }
            },
        )
    }()

    // MARK: - Selection mode

    enum UIMode: Int {
        case normal
        case selection
    }

    private var currentUIMode = UIMode.normal

    // Keeping a record of the last search made so that during selection (which disallows searching), we still see filtered results
    private var lastSearchForSelection: String? = nil

    private var selectedPacks = [StickerPackInfo]()

    private func setUIMode(uiMode: UIMode, animated: Bool) {
        currentUIMode = uiMode
        setNavigationToolbar(animated: animated)
        tableView.setEditing(false, animated: animated)
        buildTable(shouldReload: false, animated: animated)
    }

    private lazy var selectAllButton = UIBarButtonItem.button(
        title: OWSLocalizedString("STICKERS_MANAGE_SELECT_ALL", comment: "Button used to select all sticker packs in selection mode"),
    ) { [weak self] in
        self?.selectAll()
    }

    private lazy var deselectAllButton = UIBarButtonItem.button(
        title: OWSLocalizedString("STICKERS_MANAGE_DESELECT_ALL", comment: "Button used to deselect all selected sticker packs in selection mode"),
    ) { [weak self] in
        self?.deselectAll()
    }

    private lazy var removeButton = UIBarButtonItem.button(
        title: OWSLocalizedString("STICKERS_MANAGE_REMOVE", comment: "Label for a button to uninstall all selected sticker packs"),
    ) { [weak self] in
        guard let self else { return }
        self.didTapUninstall(packs: self.selectedPacks)
    }

    private func updateSelectionToolbar(animated: Bool) {
        let count = selectedPacks.count

        if count == 0 {
            navigationItem.title = OWSLocalizedString("STICKERS_MANAGE_SELECT_ITEMS", comment: "Title for the selection mode of sticker packs.")
            removeButton.isEnabled = false
            setToolbarItems([selectAllButton, .flexibleSpace(), removeButton], animated: animated)
        } else {
            navigationItem.title = String.localizedStringWithFormat(OWSLocalizedString("STICKER_PACK_TOOLBAR_CAPTION_%d", tableName: "PluralAware", comment: "Label for the toolbar used in the multi-select mode. The number of selected items (1 or more) is passed."), count)
            removeButton.isEnabled = true
            setToolbarItems([deselectAllButton, .flexibleSpace(), removeButton], animated: animated)
        }
    }

    private func tryToSelect(dataSource: StickerPackDataSource) {
        guard let info = dataSource.info else {
            return
        }

        let isCellSelected = selectedPacks.contains(where: { $0.packId == info.packId })
        if isCellSelected {
            selectedPacks.removeAll(where: { $0.packId == info.packId })
        } else {
            selectedPacks.append(info)
        }
    }

    private func selectAll() {
        let scrollPosition = tableView.contentOffset
        for section in 0..<tableView.numberOfSections {
            for index in 0..<tableView.numberOfRows(inSection: section) {
                tableView.selectRow(at: IndexPath(item: index, section: section), animated: false, scrollPosition: .none)
            }
        }
        tableView.setContentOffset(scrollPosition, animated: false)
        selectedPacks = selectableStickerPackSources.compactMap { $0.info }
        updateSelectionToolbar(animated: true)
    }

    private func deselectAll() {
        tableView.indexPathsForSelectedRows?.forEach { indexPath in
            tableView.deselectRow(at: indexPath, animated: true)
        }
        selectedPacks = []
        updateSelectionToolbar(animated: true)
    }

    // MARK: - Tab picker

    private enum FilterMode: Int {
        case all = 0
        case installed = 1
    }

    private lazy var filterPicker: UISegmentedControl = {
        let segmentedControl = UISegmentedControl(items: [
            OWSLocalizedString(
                "STICKERS_MANAGE_VIEW_FILTER_TAB_ALL",
                comment: "An option in the sticker management screen allowing the user to select the filter option 'all'; i.e., 'unfiltered'.",
            ),
            OWSLocalizedString(
                "STICKERS_MANAGE_VIEW_FILTER_TAB_MY_STICKERS",
                comment: "An option in the sticker management screen allowing the user to select the filter option 'my stickers'; i.e., their installed packs.",
            ),
        ])
        segmentedControl.selectedSegmentIndex = 0
        segmentedControl.addAction(
            UIAction { [weak self] _ in self?.filterChanged() },
            for: .valueChanged,
        )
        return segmentedControl
    }()

    private func filterChanged() {
        setNavigationToolbar(animated: true)
        needsTableUpdate = true
    }

    private func setFilterMode(mode: FilterMode) {
        filterPicker.selectedSegmentIndex = mode.rawValue
        filterChanged()
    }

    private var currentFilterMode: FilterMode {
        FilterMode(rawValue: filterPicker.selectedSegmentIndex) ?? .all
    }

    // MARK: Search

    private let searchController: UISearchController = {
        let controller = UISearchController(searchResultsController: nil)
        controller.obscuresBackgroundDuringPresentation = false
        controller.hidesNavigationBarDuringPresentation = false
        controller.searchBar.placeholder = OWSLocalizedString(
            "STICKERS_MANAGE_SEARCH_BAR_PLACEHOLDER",
            comment: "Placeholder text for the search bar in the sticker pack management.",
        )
        return controller
    }()

    private var searchText: String {
        lastSearchForSelection ?? searchController.searchBar.text?.stripped ?? ""
    }

    private var isSearching: Bool {
        !searchText.isEmpty
    }

    // MARK: -

    private var installedStickerPackSources = [StickerPackDataSource]()
    private var defaultStickerPackSources = [StickerPackDataSource]()
    // Includes known and installed sticker pack sources
    private var nonDefaultStickerPackSources = [StickerPackDataSource]()
    private var hiddenStickerPackSources = [StickerPackDataSource]()
    // Sticker packs shown in selection mode (accounts for the search filter)
    private var selectableStickerPackSources = [StickerPackDataSource]()

    private func updateState(animated: Bool) {
        // If we're presenting a modal because the user tapped install, dismiss it.
        pendingModalVC?.dismiss()
        pendingModalVC = nil

        // We need to recycle data sources to maintain continuity.
        var oldInstalledSources = [StickerPackInfo: StickerPackDataSource]()
        var oldTransientSources = [StickerPackInfo: StickerPackDataSource]()
        let updateMapWithOldSources = { (map: inout [StickerPackInfo: StickerPackDataSource], sources: [StickerPackDataSource]) in
            for source in sources {
                guard let info = source.info else {
                    owsFailDebug("Source missing info.")
                    continue
                }
                map[info] = source
            }
        }
        updateMapWithOldSources(&oldInstalledSources, installedStickerPackSources)
        updateMapWithOldSources(&oldTransientSources, defaultStickerPackSources)
        updateMapWithOldSources(&oldTransientSources, nonDefaultStickerPackSources)
        updateMapWithOldSources(&oldTransientSources, hiddenStickerPackSources)

        var installedStickerPacks = [StickerPackRecord]()
        var defaultStickerPacks = [StickerPackRecord]()
        var nonDefaultStickerPacks = [DatedStickerPackInfo]()
        var hiddenStickerPacks = [StickerPackRecord]()
        db.read { transaction in
            let allPacks = stickerManager.allVisibleStickerPacks(transaction: transaction)
            let allPackIds = allPacks.map { $0.info.packId }
            hiddenStickerPacks = stickerManager.allHiddenStickerPacks(transaction: transaction)
            let hiddenPackIds = hiddenStickerPacks.map { $0.info.packId }

            // Only show packs with installed covers.
            let packsWithCovers = allPacks.filter {
                stickerManager.isStickerInstalled(stickerInfo: $0.coverInfo, transaction: transaction)
            }
            // Sort sticker packs by "date saved, descending" so that we feature
            // packs that the user has just learned about.
            installedStickerPacks = packsWithCovers.filter { $0.isInstalled }
            defaultStickerPacks = packsWithCovers.filter {
                StickerManager.isDefaultStickerPack(packId: $0.info.packId)
            }

            let installedPacksWithoutDefaults = installedStickerPacks.filter { !StickerManager.isDefaultStickerPack(packId: $0.info.packId) }
            let installedPacksWithDate = stickerManager.mapDatedStickerPacks(stickerPacks: installedPacksWithoutDefaults)
            let knownStickerPackFromMessages = stickerManager.knownStickerPacksFromMessages(transaction: transaction)

            let excludedPackIds = Set(allPackIds + hiddenPackIds)
            nonDefaultStickerPacks = knownStickerPackFromMessages.filter {
                !excludedPackIds.contains($0.info.packId)
            } + installedPacksWithDate
        }

        let installedSource = { (info: StickerPackInfo) -> StickerPackDataSource in
            if let source = oldInstalledSources[info] {
                return source
            }
            let source = InstalledStickerPackDataSource(
                stickerPackInfo: info,
                stickerManager: self.stickerManager,
                db: self.db,
            )
            source.add(delegate: self)
            return source
        }
        let transientSource = { (info: StickerPackInfo) -> StickerPackDataSource in
            if let source = oldTransientSources[info] {
                return source
            }
            // Don't download all stickers; we only need covers for this view.
            let source = TransientStickerPackDataSource(
                stickerPackInfo: info,
                shouldDownloadAllStickers: false,
                stickerDownloader: self.stickerDownloader,
                stickerManager: self.stickerManager,
                db: self.db,
            )
            source.add(delegate: self)
            return source
        }

        self.installedStickerPackSources = installedStickerPacks.sorted {
            if $0.sortOrder != $1.sortOrder {
                return $0.sortOrder < $1.sortOrder
            }
            return $0.packId.hexadecimalString < $1.packId.hexadecimalString
        }.map {
            installedSource($0.info)
        }
        self.defaultStickerPackSources = defaultStickerPacks.sorted {
            $0.dateCreated > $1.dateCreated
        }.map {
            transientSource($0.info)
        }
        self.nonDefaultStickerPackSources = nonDefaultStickerPacks.sorted {
            $0.timestamp > $1.timestamp
        }.map {
            transientSource($0.info)
        }
        self.hiddenStickerPackSources = hiddenStickerPacks.sorted {
            $0.dateCreated > $1.dateCreated
        }.map {
            transientSource($0.info)
        }

        needsStateUpdate = false
        buildTable(shouldReload: true, animated: animated)
    }

    private struct PackLoadState {
        // Sticker packs whose manifest is available.
        var loadedStickerPackSources = [StickerPackDataSource]()
        // Sticker packs whose manifest is downloading.
        var loadingStickerPackSources = [StickerPackDataSource]()
        // Sticker packs whose manifest download failed permanently.
        var failedStickerPackSources = [StickerPackDataSource]()
    }

    private func getLoadState(stickerPackSources: [StickerPackDataSource]) -> PackLoadState {
        var loadState = PackLoadState()

        for source in stickerPackSources {
            guard source.getStickerPack() == nil else {
                // Already loaded.
                loadState.loadedStickerPackSources.append(source)
                continue
            }
            guard let info = source.info else {
                owsFailDebug("Known source missing info.")
                continue
            }
            // Hide sticker packs whose download failed permanently.
            let isFailed = stickerManager.isStickerPackMissing(stickerPackInfo: info)
            if isFailed {
                loadState.failedStickerPackSources.append(source)
            } else {
                loadState.loadingStickerPackSources.append(source)
            }
        }

        return loadState
    }

    private func buildTable(shouldReload: Bool = true, animated: Bool) {
        let contents = OWSTableContents()
        let hasResults: Bool
        let searchText = self.searchText
        selectedPacks = []
        hiddenPacksSection = nil

        switch currentFilterMode {
        case .installed:
            let filteredInstalledStickerPackSources = installedStickerPackSources.filter { searchText.isEmpty || $0.title?.filterForDisplay.localizedStandardContains(searchText) == true
            }
            hasResults = !filteredInstalledStickerPackSources.isEmpty

            switch currentUIMode {
            case .normal:
                tableView.setEditing(true, animated: animated)
                selectionBehavior = .actionWithAutoDeselect

                contents.add(getInstalledSection(stickerPackSources: filteredInstalledStickerPackSources, forSelection: false))
            case .selection:
                tableView.setEditing(true, animated: animated)
                selectionBehavior = .toggleSelectionWithAction
                selectableStickerPackSources = filteredInstalledStickerPackSources
                updateSelectionToolbar(animated: animated)

                contents.add(getInstalledSection(stickerPackSources: filteredInstalledStickerPackSources, forSelection: true))
            }
        case .all:
            tableView.setEditing(false, animated: animated)
            selectionBehavior = .actionWithAutoDeselect
            let itemForAvailablePack = { [self] (dataSource: StickerPackDataSource, isDefaultPack: Bool) -> OWSTableItem in
                OWSTableItem(
                    customCellBlock: { [weak self] in
                        guard let self else {
                            return UITableViewCell()
                        }
                        if (dataSource.getStickerPack()?.isInstalled == true) {
                            return self.buildTableCell(installedStickerPack: dataSource, showDownloaded: true)
                        } else {
                            return self.buildTableCell(availableStickerPack: dataSource)
                        }
                    },
                    actionBlock: { [weak self] in
                        guard let packInfo = dataSource.info else {
                            owsFailDebug("Source missing info.")
                            return
                        }
                        self?.show(packInfo: packInfo)
                    },
                    contextMenuActionProvider: contextMenuActionProvider(pack: dataSource, indexPath: nil, showHideAction: !isDefaultPack),
                )
            }

            let filteredDefaultStickerPackSources = defaultStickerPackSources.filter {
                searchText.isEmpty || $0.title?.filterForDisplay.localizedStandardContains(searchText) == true
            }
            let filteredNonDefaultStickerPackSources = nonDefaultStickerPackSources.filter {
                searchText.isEmpty || $0.title?.filterForDisplay.localizedStandardContains(searchText) == true
            }
            let filteredHiddenStickerPackSources = hiddenStickerPackSources.filter {
                searchText.isEmpty || $0.title?.filterForDisplay.localizedStandardContains(searchText) == true
            }
            hasResults = !filteredDefaultStickerPackSources.isEmpty || !filteredNonDefaultStickerPackSources.isEmpty || !filteredHiddenStickerPackSources.isEmpty
            let maxPacksToPreview = 5
            var packsToRender = filteredDefaultStickerPackSources
            let hasMorePacks = !isShowingAllPacks && packsToRender.count > maxPacksToPreview && !filteredNonDefaultStickerPackSources.isEmpty
            if hasMorePacks {
                packsToRender = Array(packsToRender.prefix(maxPacksToPreview - 1))
            }

            if !packsToRender.isEmpty {
                let section = OWSTableSection()
                section.hasSeparators = true
                section.customHeaderView = {
                    let titleLabel = UILabel.headlineLabel(
                        text: OWSLocalizedString(
                            "STICKERS_MANAGE_VIEW_AVAILABLE_BUILT_IN_PACKS_SECTION_TITLE",
                            comment: "Title for the 'available built-in stickers' section of the 'manage stickers' view.",
                        ),
                        semibold: true,
                    )
                    titleLabel.translatesAutoresizingMaskIntoConstraints = false
                    let container = UIView()
                    container.directionalLayoutMargins = OWSTableViewController2.headerTextInsets
                    container.addSubview(titleLabel)
                    NSLayoutConstraint.activate([
                        titleLabel.topAnchor.constraint(equalTo: container.layoutMarginsGuide.topAnchor),
                        titleLabel.leadingAnchor.constraint(equalTo: container.layoutMarginsGuide.leadingAnchor),
                        titleLabel.trailingAnchor.constraint(equalTo: container.layoutMarginsGuide.trailingAnchor),
                        titleLabel.bottomAnchor.constraint(equalTo: container.layoutMarginsGuide.bottomAnchor),
                    ])
                    return container
                }()

                for dataSource in packsToRender {
                    section.add(itemForAvailablePack(dataSource, true))
                }

                if hasMorePacks {
                    let expandedViewerIndices = (packsToRender.count..<filteredDefaultStickerPackSources.count).map {
                        IndexPath(row: $0, section: contents.sections.count)
                    }

                    section.add(OWSTableItem(
                        customCellBlock: {
                            let cell = OWSTableItem.newCell()
                            cell.preservesSuperviewLayoutMargins = true
                            cell.contentView.preservesSuperviewLayoutMargins = true

                            let iconView = OWSTableItem.buildIconInCircleView(
                                icon: ThemeIcon.chevronDown,
                                iconSize: AvatarBuilder.standardAvatarSizePoints,
                                innerIconSize: 24,
                                iconTintColor: .Signal.label,
                            )

                            let rowLabel = UILabel()
                            rowLabel.text = CommonStrings.seeAllButton
                            rowLabel.textColor = .Signal.label
                            rowLabel.font = OWSTableItem.primaryLabelFont
                            rowLabel.lineBreakMode = .byTruncatingTail

                            let contentRow = UIStackView(arrangedSubviews: [iconView, rowLabel])
                            contentRow.spacing = 16

                            cell.contentView.addSubview(contentRow)

                            contentRow.autoPinEdge(toSuperviewEdge: .leading, withInset: Self.cellHInnerMargin)
                            contentRow.autoPinEdge(toSuperviewEdge: .trailing, withInset: Self.cellHInnerMargin)
                            contentRow.autoPinEdge(toSuperviewEdge: .top, withInset: Self.cellVInnerMargin)
                            contentRow.autoPinEdge(toSuperviewEdge: .bottom, withInset: Self.cellVInnerMargin)

                            return cell
                        },
                        actionBlock: { [weak self] in
                            self?.showAllPacks(revealingIndices: expandedViewerIndices)
                        },
                    ))
                }

                contents.add(section)
            }

            if (!filteredNonDefaultStickerPackSources.isEmpty) {
                let knownStickerPackLoadState = getLoadState(stickerPackSources: filteredNonDefaultStickerPackSources)
                let knownSection = OWSTableSection()
                knownSection.customHeaderView = {
                    let titleLabel = UILabel.headlineLabel(
                        text: OWSLocalizedString(
                            "STICKERS_MANAGE_VIEW_AVAILABLE_KNOWN_PACKS_SECTION_TITLE",
                            comment: "Title for the 'available known stickers' section of the 'manage stickers' view.",
                        ),
                        semibold: true,
                    )
                    titleLabel.setCompressionResistanceVerticalHigh()

                    let subtitleLabel = UILabel()
                    subtitleLabel.text = OWSLocalizedString(
                        "STICKERS_MANAGE_VIEW_AVAILABLE_KNOWN_PACKS_SECTION_SUBTITLE",
                        comment: "Subtitle for the section of known stickers in the manage stickers view",
                    )
                    subtitleLabel.setCompressionResistanceVerticalHigh()
                    subtitleLabel.textAlignment = .natural
                    subtitleLabel.font = OWSTableViewController2.defaultFooterFont
                    subtitleLabel.textColor = OWSTableViewController2.defaultFooterTextColor
                    subtitleLabel.numberOfLines = 0

                    let introStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
                    introStack.axis = .vertical
                    introStack.spacing = 4
                    introStack.alignment = .leading
                    introStack.isLayoutMarginsRelativeArrangement = true
                    introStack.directionalLayoutMargins = OWSTableViewController2.headerTextInsets
                    return introStack
                }()

                for dataSource in knownStickerPackLoadState.loadedStickerPackSources {
                    knownSection.add(itemForAvailablePack(dataSource, false))
                }
                if let loadStateItem = buildLoadingStateItem(loadState: knownStickerPackLoadState) {
                    knownSection.add(loadStateItem)
                }
                contents.add(knownSection)
            }

            if !filteredHiddenStickerPackSources.isEmpty {
                let hiddenLoadState = getLoadState(stickerPackSources: filteredHiddenStickerPackSources)
                let hiddenSection = OWSTableSection()
                hiddenSection.shouldDisableCellSelection = true
                hiddenSection.customHeaderView = {
                    let title = OWSLocalizedString(
                        "STICKERS_MANAGE_VIEW_HIDDEN_PACKS_SECTION_TITLE",
                        comment: "Title for the 'hidden sticker packs' section of the 'manage stickers' view.",
                    )
                    let titleLabel = UILabel.headlineLabel(text: title, semibold: true)
                    titleLabel.translatesAutoresizingMaskIntoConstraints = false

                    let chevronButton = StickerPackActionButton(
                        actionIconName: isShowingHiddenPacks ? "chevron-up" : "chevron-down",
                        actionIconTint: .Signal.label,
                        showsBackground: false,
                    ) { [weak self] in
                        self?.didTapHiddenPacksSectionHeader()
                    }
                    chevronButton.translatesAutoresizingMaskIntoConstraints = false

                    let container = UIView()
                    container.directionalLayoutMargins = OWSTableViewController2.headerTextInsets
                    container.addSubview(titleLabel)
                    container.addSubview(chevronButton)

                    container.isAccessibilityElement = true
                    container.accessibilityLabel = title
                    container.accessibilityTraits = [.header, .button]
                    container.accessibilityHint = isShowingHiddenPacks
                        ? OWSLocalizedString(
                            "STICKERS_MANAGE_VIEW_HIDDEN_PACKS_SECTION_ACCESSIBILITY_HINT_HIDE",
                            comment: "Voiceover label for the chevron to hide the hidden packs.",
                        )
                        : OWSLocalizedString(
                            "STICKERS_MANAGE_VIEW_HIDDEN_PACKS_SECTION_ACCESSIBILITY_HINT_SHOW",
                            comment: "Voiceover label for the chevron to show the hidden packs.",
                        )

                    container.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(didTapHiddenPacksSectionHeader)))

                    NSLayoutConstraint.activate([
                        titleLabel.topAnchor.constraint(equalTo: container.layoutMarginsGuide.topAnchor),
                        titleLabel.leadingAnchor.constraint(equalTo: container.layoutMarginsGuide.leadingAnchor),
                        titleLabel.bottomAnchor.constraint(equalTo: container.layoutMarginsGuide.bottomAnchor),
                        titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: chevronButton.leadingAnchor, constant: 0),
                        chevronButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: 4),
                        chevronButton.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
                    ])

                    return container
                }()

                if isShowingHiddenPacks {
                    for dataSource in hiddenLoadState.loadedStickerPackSources {
                        hiddenSection.add(OWSTableItem(
                            customCellBlock: { [weak self] in
                                guard let self else {
                                    return UITableViewCell()
                                }
                                let cell = self.buildTableCell(dataSource: dataSource, actionIconName: nil, actionIconTint: nil) {}
                                cell.contentView.alpha = 0.5
                                return cell
                            },
                            contextMenuActionProvider: contextMenuActionProvider(pack: dataSource, showHideAction: false, isHiddenPack: true),
                        ))
                    }
                    if let loadStateItem = buildLoadingStateItem(loadState: hiddenLoadState) {
                        hiddenSection.add(loadStateItem)
                    }
                }
                contents.add(hiddenSection)
                hiddenPacksSection = hiddenSection
            }
        }

        tableView.backgroundView = if (isSearching && !hasResults) {
            emptySearchView
        } else if (currentFilterMode == .installed && !hasResults) {
            emptyStateView
        } else {
            nil
        }
        if currentUIMode == .normal {
            navigationItem.leftBarButtonItem?.isEnabled = hasResults
        }

        setContents(contents, shouldReload: shouldReload)
        needsTableUpdate = false
    }

    private func buildLoadingStateItem(loadState: PackLoadState) -> OWSTableItem? {
        if !loadState.loadingStickerPackSources.isEmpty {
            let text = OWSLocalizedString(
                "STICKERS_MANAGE_VIEW_LOADING_KNOWN_PACKS",
                comment: "Label indicating that one or more known sticker packs is loading.",
            )
            return buildEmptySectionItem(labelText: text)
        } else if !loadState.failedStickerPackSources.isEmpty {
            let text = OWSLocalizedString(
                "STICKERS_MANAGE_VIEW_FAILED_KNOWN_PACKS",
                comment: "Label indicating that one or more known sticker packs failed to load.",
            )
            return buildEmptySectionItem(labelText: text)
        }
        return nil
    }

    private func getInstalledSection(stickerPackSources: [StickerPackDataSource], forSelection: Bool) -> OWSTableSection {
        let installedSection = OWSTableSection()
        installedSection.customHeaderHeight = 1
        for (row, dataSource) in stickerPackSources.enumerated() {
            installedSection.add(OWSTableItem(
                customCellBlock: { [weak self] in
                    guard let self else {
                        return UITableViewCell()
                    }
                    return self.buildTableCell(installedStickerPack: dataSource, showDownloaded: false)
                },
                actionBlock: { [weak self] in
                    guard let packInfo = dataSource.info else {
                        owsFailDebug("Source missing info.")
                        return
                    }
                    if (forSelection) {
                        self?.tryToSelect(dataSource: dataSource)
                        self?.updateSelectionToolbar(animated: true)
                    } else {
                        self?.show(packInfo: packInfo)
                    }
                },
                contextMenuActionProvider: forSelection ? nil : contextMenuActionProvider(pack: dataSource, indexPath: IndexPath(row: row, section: 0), showHideAction: false),
            ))
        }

        return installedSection
    }

    private func buildTableCell(installedStickerPack dataSource: StickerPackDataSource, showDownloaded: Bool) -> UITableViewCell {
        if (showDownloaded) {
            return buildTableCell(dataSource: dataSource, actionIconName: "check", actionIconTint: UIColor.Signal.tertiaryLabel) {}
        } else {
            return buildTableCell(dataSource: dataSource, actionIconName: nil, actionIconTint: nil) {}
        }
    }

    private func buildTableCell(availableStickerPack dataSource: StickerPackDataSource) -> UITableViewCell {
        if let stickerPack = dataSource.getStickerPack() {
            return buildTableCell(dataSource: dataSource, actionIconName: "plus", actionIconTint: .Signal.label) { [weak self] in
                self?.install(stickerPack: stickerPack)
            }
        } else {
            // Hide "install" button if manifest isn't downloaded yet.
            return buildTableCell(dataSource: dataSource, actionIconName: nil, actionIconTint: nil) { }
        }
    }

    private typealias StickerViewCache = LRUCache<Data, ThreadSafeCacheHandle<StickerReusableView>>
    private let reusableCoverViewCache = StickerViewCache(maxSize: 16, shouldEvacuateInBackground: true)
    private func reusableCoverView(forDataSource dataSource: StickerPackDataSource) -> StickerReusableView? {
        guard let packId = dataSource.info?.packId else { return nil }

        let view: StickerReusableView = {
            if let view = reusableCoverViewCache.object(forKey: packId)?.value {
                return view
            }
            let view = StickerReusableView()
            reusableCoverViewCache.setObject(ThreadSafeCacheHandle(view), forKey: packId)
            return view
        }()

        guard !view.hasStickerView else { return view }

        guard
            let stickerInfo = dataSource.installedCoverInfo,
            let imageView = imageView(forStickerInfo: stickerInfo, dataSource: dataSource)
        else {
            view.showPlaceholder()
            return view
        }

        view.configure(with: imageView)

        return view
    }

    private let iconSize: CGFloat = 56
    private let iconSpacing: CGFloat = 12
    private func buildTableCell(
        dataSource: StickerPackDataSource,
        actionIconName: String?,
        actionIconTint: UIColor?,
        block: @escaping () -> Void,
    ) -> UITableViewCell {

        let cell = OWSTableItem.newCell()

        guard let packInfo = dataSource.info else {
            owsFailDebug("Source missing info.")
            return cell
        }

        let titleValue = dataSource.title?.filterForDisplay
        let authorValue = dataSource.author?.filterForDisplay

        let iconView = reusableCoverView(forDataSource: dataSource) ?? UIView()
        iconView.autoSetDimensions(to: CGSize(square: iconSize))

        var titleViews = [UIView]()
        let title: String
        if let titleValue = titleValue?.ows_stripped(), !titleValue.isEmpty {
            title = titleValue
        } else {
            title = OWSLocalizedString("STICKERS_PACK_DEFAULT_TITLE", comment: "Default title for sticker packs.")
        }
        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.font = .dynamicTypeBody
        titleLabel.textColor = .Signal.label
        titleLabel.lineBreakMode = .byTruncatingTail
        titleViews.append(titleLabel)

        let isDefaultStickerPack = StickerManager.isDefaultStickerPack(packId: packInfo.packId)
        if isDefaultStickerPack {
            let builtInPackView = UIImageView()
            builtInPackView.image = .official
            builtInPackView.setCompressionResistanceHigh()
            builtInPackView.setContentHuggingHigh()
            titleViews.append(builtInPackView)
        }

        let titleStack = UIStackView(arrangedSubviews: titleViews)
        titleStack.axis = .horizontal
        titleStack.alignment = .center
        titleStack.spacing = 4

        let textStack = UIStackView(arrangedSubviews: [titleStack])
        textStack.axis = .vertical
        textStack.alignment = .leading
        textStack.spacing = 4
        textStack.setContentHuggingHorizontalLow()
        textStack.setCompressionResistanceHorizontalLow()

        let author: String
        if let authorValue = authorValue?.ows_stripped(), !authorValue.isEmpty {
            author = authorValue
        } else {
            author = OWSLocalizedString("STICKERS_PACK_DEFAULT_AUTHOR", comment: "Default author for sticker packs.")
        }

        let authorLabel = UILabel()
        authorLabel.text = author
        authorLabel.font = UIFont.dynamicTypeCaption1
        authorLabel.textColor = .Signal.secondaryLabel
        authorLabel.lineBreakMode = .byTruncatingTail
        textStack.addArrangedSubview(authorLabel)

        var subviews: [UIView] = [
            iconView,
            textStack,
        ]

        if let actionIconName, let actionIconTint {
            let actionButton = StickerPackActionButton(actionIconName: actionIconName, actionIconTint: actionIconTint, block: block)
            subviews.append(actionButton)
        }

        let stack = UIStackView(arrangedSubviews: subviews)
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = iconSpacing

        cell.contentView.addSubview(stack)
        cell.tintColor = .Signal.accent
        stack.autoPinEdge(toSuperviewEdge: .leading, withInset: Self.cellHInnerMargin)
        stack.autoPinEdge(toSuperviewEdge: .trailing, withInset: Self.cellHInnerMargin)
        stack.autoPinEdge(toSuperviewEdge: .top, withInset: Self.cellVInnerMargin)
        stack.autoPinEdge(toSuperviewEdge: .bottom, withInset: Self.cellVInnerMargin)

        return cell
    }

    private func imageView(
        forStickerInfo stickerInfo: StickerInfo,
        dataSource: StickerPackDataSource,
    ) -> UIView? {
        StickerView.stickerView(forStickerInfo: stickerInfo, dataSource: dataSource)
    }

    private func buildEmptySectionItem(labelText: String) -> OWSTableItem {
        return OWSTableItem(customCellBlock: { [weak self] in
            guard let self else {
                return UITableViewCell()
            }
            return self.buildEmptySectionCell(labelText: labelText)
        })
    }

    private func buildEmptySectionCell(labelText: String) -> UITableViewCell {
        let cell = OWSTableItem.newCell()

        let label = UILabel()
        label.text = labelText
        label.font = UIFont.dynamicTypeCaption1
        label.textColor = .Signal.secondaryLabel
        label.textAlignment = .center
        label.numberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.setCompressionResistanceHigh()
        label.setContentHuggingHigh()
        cell.contentView.addSubview(label)
        label.autoPinEdgesToSuperviewMargins()

        return cell
    }

    private lazy var emptyStateView: UIView = {
        let label = UILabel()
        label.text = OWSLocalizedString("STICKERS_MANAGE_VIEW_NO_INSTALLED_PACKS", comment: "Label indicating that the user has no installed sticker packs.")
        label.font = .dynamicTypeSubheadline
        label.textColor = .Signal.secondaryLabel
        label.textAlignment = .center
        label.numberOfLines = 0

        let button = UIButton(
            configuration: .smallSecondary(title: OWSLocalizedString("STICKERS_MANAGE_VIEW_NO_INSTALLED_PACKS_BUTTON", comment: "Button to redirect back to the manage sticker 'all' section")),
            primaryAction: UIAction { [weak self] _ in
                if (self?.currentUIMode != .normal) {
                    self?.setUIMode(uiMode: .normal, animated: true)
                }
                self?.setFilterMode(mode: .all)
            },
        )

        let stack = UIStackView(arrangedSubviews: [label, button])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 8

        let container = UIView()
        container.addSubview(stack)
        stack.autoCenterInSuperview()
        stack.autoPinWidthToSuperviewMargins()
        return container
    }()

    private var emptySearchView: UIView {
        let label = UILabel()
        label.text = String(
            format: OWSLocalizedString("STICKERS_MANAGE_SEARCH_NO_RESULTS", comment: "Label for a view explaining that no search results were found. Embeds {{ the search term }}."),
            searchText,
        )
        label.font = .dynamicTypeSubheadline
        label.textColor = .Signal.secondaryLabel
        label.textAlignment = .center
        label.numberOfLines = 0

        let container = UIView()
        container.addSubview(label)
        label.autoCenterInSuperview()
        label.autoPinWidthToSuperviewMargins()
        label.autoPinHeightToSuperviewMargins()
        return container
    }

    // MARK: Reordering

    func tableView(
        _ tableView: UITableView,
        canMoveRowAt indexPath: IndexPath,
    ) -> Bool {
        return currentUIMode == .normal && currentFilterMode == .installed && searchText.isEmpty
    }

    func tableView(
        _ tableView: UITableView,
        moveRowAt sourceIndexPath: IndexPath,
        to destinationIndexPath: IndexPath,
    ) {
        guard sourceIndexPath != destinationIndexPath else { return }
        let removedAt = installedStickerPackSources.remove(at: sourceIndexPath.row)
        installedStickerPackSources.insert(removedAt, at: destinationIndexPath.row)
        buildTable(shouldReload: false, animated: false)
        reorder()
    }

    func tableView(
        _ tableView: UITableView,
        editingStyleForRowAt indexPath: IndexPath,
    ) -> UITableViewCell.EditingStyle {
        .none
    }

    func tableView(
        _ tableView: UITableView,
        shouldIndentWhileEditingRowAt indexPath: IndexPath,
    ) -> Bool {
        false
    }

    @objc
    private func didTapHiddenPacksSectionHeader() {
        isShowingHiddenPacks = !isShowingHiddenPacks

        if needsStateUpdate || needsTableUpdate {
            return
        }

        buildTable(shouldReload: false, animated: true)
        guard
            let hiddenPacksSection,
            let sectionIndex = contents.sections.firstIndex(where: { $0 === hiddenPacksSection })
        else {
            owsFailDebug("Missing hidden packs section")
            tableView.reloadData()
            return
        }
        tableView.reloadSections(IndexSet(integer: sectionIndex), with: .automatic)
    }

    // MARK: Context menu

    func contextMenuActionProvider(pack: StickerPackDataSource, indexPath: IndexPath? = nil, showHideAction: Bool, isHiddenPack: Bool = false) -> UIContextMenuActionProvider {
        return { [weak self] _ in
            guard
                let self,
                let stickerPack = pack.getStickerPack()
            else {
                return nil
            }

            if isHiddenPack {
                return UIMenu(
                    children: [self.unhideAction(pack: pack)],
                )
            } else {
                let hideAction: [UIAction] = if showHideAction, BuildFlags.stickerPackHide {
                    [self.hideAction(pack: pack)]
                } else {
                    []
                }

                let selectionAction: [UIAction] = if let path = indexPath {
                    [self.selectAction(pack: pack, indexPath: path)]
                } else {
                    []
                }

                let additionalAction = if (stickerPack.isInstalled == true) {
                    [self.removeAction(pack: pack)]
                } else {
                    [self.addAction(pack: pack)]
                }

                return UIMenu(
                    children:
                    selectionAction + [
                        self.sendAction(pack: pack),
                        self.copyAction(pack: pack),
                    ] + additionalAction + hideAction,
                )
            }
        }
    }

    private func sendAction(pack: StickerPackDataSource) -> UIAction {
        UIAction(
            title: OWSLocalizedString(
                "STICKERS_MANAGE_VIEW_CONTEXT_MENU_SEND",
                comment: "The title for a context menu item that sends the sticker pack link to someone else.",
            ),
            image: UIImage(named: "forward"),
        ) { [weak self] _ in
            guard let self, let info = pack.info else { return }
            self.share(packInfo: info)
        }
    }

    private func copyAction(pack: StickerPackDataSource) -> UIAction {
        UIAction(
            title: OWSLocalizedString(
                "STICKERS_MANAGE_VIEW_CONTEXT_MENU_COPY",
                comment: "The title for a context menu item that copies the sticker pack link.",
            ),
            image: UIImage(named: "link"),
        ) { [weak self] _ in
            guard let self, let info = pack.info else { return }
            self.copyLinkToPasteboard(packInfo: info)
        }
    }

    private func removeAction(pack: StickerPackDataSource) -> UIAction {
        UIAction(
            title: OWSLocalizedString(
                "STICKERS_MANAGE_VIEW_CONTEXT_MENU_REMOVE",
                comment: "The title for a context menu item that uninstalls a sticker pack.",
            ),
            image: UIImage(named: "minus-circle"),
        ) { [weak self] _ in
            guard let self, let info = pack.info else { return }
            self.didTapUninstall(pack: info)
        }
    }

    private func addAction(pack: StickerPackDataSource) -> UIAction {
        UIAction(
            title: OWSLocalizedString(
                "STICKERS_MANAGE_VIEW_CONTEXT_MENU_ADD",
                comment: "The title for a context menu item that installs a sticker pack.",
            ),
            image: UIImage(named: "plus-circle"),
        ) { [weak self] _ in
            guard let self, let stickerPack = pack.getStickerPack() else { return }
            self.install(stickerPack: stickerPack)
        }
    }

    private func selectAction(pack: StickerPackDataSource, indexPath: IndexPath) -> UIAction {
        UIAction(
            title: OWSLocalizedString(
                "STICKERS_MANAGE_VIEW_CONTEXT_MENU_SELECT",
                comment: "The title for a context menu item that selects a sticker pack for selection mode.",
            ),
            image: UIImage(named: "check-circle"),
        ) { [weak self] _ in
            guard let self, let stickerPack = pack.getStickerPack() else { return }
            self.select(stickerPack: stickerPack, indexPath: indexPath)
        }
    }

    private func hideAction(pack: StickerPackDataSource) -> UIAction {
        UIAction(
            title: OWSLocalizedString(
                "STICKERS_MANAGE_VIEW_CONTEXT_MENU_HIDE",
                comment: "The title for a context menu item to hide a sticker pack.",
            ),
            image: UIImage(named: "visible-slash"),
        ) { [weak self] _ in
            guard let self, let packInfo = pack.info else { return }
            self.didTapHide(packInfo: packInfo, isInstalled: pack.getStickerPack()?.isInstalled ?? false)
        }
    }

    private func unhideAction(pack: StickerPackDataSource) -> UIAction {
        UIAction(
            title: OWSLocalizedString(
                "STICKERS_MANAGE_VIEW_CONTEXT_MENU_UNHIDE",
                comment: "The title for a context menu item to unhide a hidden sticker pack.",
            ),
            image: UIImage(named: "visible"),
        ) { [db, stickerManager] _ in
            guard let packInfo = pack.info else { return }
            db.write { transaction in
                stickerManager.unhideStickerPack(packInfo: packInfo, transaction: transaction)
            }
        }
    }

    // MARK: Events

    private func show(packInfo: StickerPackInfo) {
        AssertIsOnMainThread()

        let packView = StickerPackViewController(stickerPackInfo: packInfo)
        packView.present(from: self, animated: true)
    }

    // We need to retain a link to the send flow during the send flow.
    private var sendMessageFlow: SendMessageFlow?

    private func share(packInfo: StickerPackInfo) {
        AssertIsOnMainThread()

        let packUrl = packInfo.shareUrl()

        guard let navigationController = self.navigationController else {
            owsFailDebug("Missing navigationController.")
            return
        }
        let messageBody = MessageBody(text: packUrl, ranges: .empty)
        guard let unapprovedContent = SendMessageUnapprovedContent(messageBody: messageBody) else {
            owsFailDebug("Missing messageBody.")
            return
        }
        let sendMessageFlow = SendMessageFlow(
            unapprovedContent: unapprovedContent,
            presentationStyle: .pushOnto(navigationController),
            delegate: self,
        )
        // Retain the flow until it is complete.
        self.sendMessageFlow = sendMessageFlow
    }

    private func reorder() {
        let packs = installedStickerPackSources.compactMap { $0.info }
        db.write { transaction in
            self.stickerManager.reorder(packInfos: packs, transaction: transaction)
        }
    }

    private func install(stickerPack: StickerPackRecord) {
        AssertIsOnMainThread()

        let modalVC = ModalActivityIndicatorViewController(canCancel: false, presentationDelay: 0)
        modalVC.modalPresentationStyle = .overFullScreen
        present(modalVC, animated: false, completion: nil)

        // This will be dismissed once we receive a sticker pack update notification from StickerManager
        pendingModalVC = modalVC
        db.asyncWrite { transaction in
            self.stickerManager.installStickerPack(
                stickerPack: stickerPack,
                wasLocallyInitiated: true,
                transaction: transaction,
            )
        }

        // or... if 6s have passed. just to be safe.
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(6)) { [weak self] in
            // If the current modal isn't the one we created, we can ignore it
            guard modalVC == self?.pendingModalVC else { return }

            if self != nil, SSKEnvironment.shared.reachabilityManagerRef.isReachable {
                owsFailDebug("Expected to hear back from StickerManager about a newly installed sticker pack")
            }
            self?.updateState(animated: true)
        }
    }

    private func copyLinkToPasteboard(packInfo: StickerPackInfo) {
        UIPasteboard.general.string = packInfo.shareUrl()
        presentToast(
            text: CommonStrings.copiedToClipboardToast,
            image: .copy,
        )
    }

    private func didTapUninstall(pack: StickerPackInfo) {
        didTapUninstall(packs: [pack])
    }

    private func didTapUninstall(packs: [StickerPackInfo]) {
        let confirmUninstallSheet = ActionSheetController(
            title: String.localizedStringWithFormat(OWSLocalizedString("STICKER_PACK_REMOVE_TITLE_%d", tableName: "PluralAware", comment: "Confirmation title when removing a sticker pack. Embeds the number of packs to be removed"), packs.count),
            message: String.localizedStringWithFormat(OWSLocalizedString("STICKER_PACK_REMOVE_MESSAGE_%d", tableName: "PluralAware", comment: "Confirmation message when removing a sticker pack"), packs.count),
        )

        confirmUninstallSheet.addAction(
            ActionSheetAction(
                title: OWSLocalizedString(
                    "STICKER_PACK_CONFIRM_REMOVE_BUTTON",
                    comment: "Button to confirm a user wants to remove a sticker pack",
                ),
                style: .destructive,
                handler: { [weak self] _ in
                    self?.didConfirmUninstall(packs: packs)
                },
            ),
        )
        confirmUninstallSheet.addAction(.cancel)
        presentActionSheet(confirmUninstallSheet)
    }

    private func didConfirmUninstall(packs: [StickerPackInfo]) {
        let stickerPackInfos = packs
        ModalActivityIndicatorViewController.present(
            fromViewController: self,
            canCancel: false,
            presentationDelay: 0,
            backgroundBlock: { [db, stickerManager] modal in
                db.write { transaction in
                    stickerManager.uninstallStickerPacks(
                        stickerPackInfos: stickerPackInfos,
                        wasLocallyInitiated: true,
                        transaction: transaction,
                    )
                }
                DispatchQueue.main.async {
                    modal.dismiss()
                    self.selectedPacks = []
                    self.presentToast(
                        text: String.localizedStringWithFormat(OWSLocalizedString("STICKER_PACK_REMOVE_TOAST_%d", tableName: "PluralAware", comment: "Toast for when a pack has been removed."), stickerPackInfos.count),
                        image: .minusCircle,
                    )
                }
            },
        )
    }

    private func select(stickerPack: StickerPackRecord, indexPath: IndexPath) {
        setUIMode(uiMode: .selection, animated: true)
        tableView.selectRow(at: indexPath, animated: true, scrollPosition: .none)
        selectedPacks = [stickerPack.info]
        updateSelectionToolbar(animated: true)
    }

    private func didTapHide(packInfo: StickerPackInfo, isInstalled: Bool) {
        let message = if isInstalled {
            OWSLocalizedString("STICKER_PACK_CONFIRM_HIDE_INSTALLED_MESSAGE", comment: "Confirmation message shown when hiding an installed sticker pack")
        } else {
            OWSLocalizedString("STICKER_PACK_CONFIRM_HIDE_AVAILABLE_MESSAGE", comment: "Confirmation message shown when hiding a sticker pack")
        }

        let confirmHideSheet = ActionSheetController(
            title: OWSLocalizedString("STICKER_PACK_CONFIRM_HIDE_TITLE", comment: "Confirmation title when hiding a sticker pack"),
            message: message,
        )

        confirmHideSheet.addAction(
            ActionSheetAction(
                title: OWSLocalizedString(
                    "STICKER_PACK_CONFIRM_HIDE_BUTTON",
                    comment: "Button to confirm a user wants to hide a sticker pack",
                ),
                style: .destructive,
                handler: { [weak self] _ in
                    self?.didConfirmHide(packInfo: packInfo)
                },
            ),
        )
        confirmHideSheet.addAction(.cancel)
        presentActionSheet(confirmHideSheet)
    }

    private func didConfirmHide(packInfo: StickerPackInfo) {
        ModalActivityIndicatorViewController.present(
            fromViewController: self,
            canCancel: false,
            presentationDelay: 0,
            backgroundBlock: { [db, stickerManager] modal in
                db.write { transaction in
                    stickerManager.hideStickerPack(
                        packInfo: packInfo,
                        wasLocallyInitiated: true,
                        transaction: transaction,
                    )
                }

                DispatchQueue.main.async {
                    modal.dismiss()
                    self.presentToast(
                        text: OWSLocalizedString("STICKER_PACK_HIDE_TOAST", comment: "Toast for when a pack has been hidden."),
                        image: .visibleSlash,
                        button: ToastController.Button(
                            title: OWSLocalizedString("STICKER_PACK_HIDE_TOAST_UNDO", comment: "Button in the toast shown after hiding a sticker pack that undoes the hide."),
                            onPrimaryAction: { [db, stickerManager] in
                                db.write { transaction in
                                    stickerManager.unhideStickerPack(packInfo: packInfo, transaction: transaction)
                                }
                            },
                        ),
                    )
                }
            },
        )
    }

    private func showAllPacks(revealingIndices: [IndexPath]) {
        isShowingAllPacks = true

        if needsStateUpdate || needsTableUpdate {
            return
        }

        if let firstIndex = revealingIndices.first {
            tableView.beginUpdates()

            // Delete the "See All" row.
            tableView.deleteRows(at: [IndexPath(row: firstIndex.row, section: firstIndex.section)], with: .bottom)

            // Insert the new rows.
            tableView.insertRows(at: revealingIndices, with: .top)

            buildTable(shouldReload: false, animated: true)
            tableView.endUpdates()
        } else {
            buildTable(shouldReload: true, animated: true)
        }
    }

    @objc
    func packsDidChange() {
        AssertIsOnMainThread()

        needsStateUpdate = true
    }

    // MARK: - StickerPackDataSourceDelegate

    func stickerPackDataDidChange() {
        AssertIsOnMainThread()
        needsTableUpdate = true
    }

    // MARK: - SendMessageDelegate

    func sendMessageFlowDidComplete(threads: [TSThread]) {
        AssertIsOnMainThread()

        sendMessageFlow = nil

        navigationController?.popToViewController(self, animated: true)
    }

    func sendMessageFlowWillShowConversation() {
        AssertIsOnMainThread()

        sendMessageFlow = nil

        // Don't pop anything -- the flow does that itself.
    }

    func sendMessageFlowDidCancel() {
        AssertIsOnMainThread()

        sendMessageFlow = nil

        navigationController?.popToViewController(self, animated: true)
    }
}

// MARK: - UISearchResultsUpdating

extension ManageStickersViewController: UISearchResultsUpdating {
    func updateSearchResults(for searchController: UISearchController) {
        needsTableUpdate = true
    }
}
