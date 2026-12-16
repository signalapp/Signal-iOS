//
// Copyright 2019 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

public import SignalServiceKit

public protocol StickerPickerViewDelegate: StickerPickerDelegate, StickerPickerContextMenuDelegate {
    func presentManageStickersView(for: StickerPickerView)
}

public class StickerPickerView: UIView {

    weak var delegate: StickerPickerViewDelegate?
    private let storyStickerConfigation: StoryStickerConfiguration

    private let contextMenuActions: StickerPackCollectionView.StickerContextMenuActions

    var stickerPackCollectionViewPages: [UICollectionView] {
        stickerPageView.stickerPackCollectionViews
    }

    public var currentCollectionIsScrolledToTop: Bool {
        stickerPageView.currentCollectionIsScrolledToTop
    }

    public init(
        delegate: StickerPickerViewDelegate,
        storyStickerConfiguration: StoryStickerConfiguration = .hide,
        contextMenuActions: StickerPackCollectionView.StickerContextMenuActions,
        toastPresenter: ToastPresenter? = nil,
    ) {
        self.delegate = delegate
        self.storyStickerConfigation = storyStickerConfiguration
        self.contextMenuActions = contextMenuActions

        super.init(frame: .zero)

        stickerPageView.toastPresenter = toastPresenter
        addSubview(stickerPageView)
        stickerPageView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stickerPageView.topAnchor.constraint(equalTo: topAnchor),
            stickerPageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            stickerPageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            stickerPageView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        addSubview(toolbar)
        toolbar.preservesSuperviewLayoutMargins = true
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            toolbar.leadingAnchor.constraint(equalTo: leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: trailingAnchor),
            toolbar.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        if #available(iOS 26, *) {
            let interaction = UIScrollEdgeElementContainerInteraction()
            interaction.edge = .bottom
            interaction.scrollView = stickerPageView.scrollViewForScrollEdgeElementContainerInteraction
            toolbar.addInteraction(interaction)
        }

        updateStickerPageViewContentInsets()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: Presentation

    public func willBePresented() {
        stickerPageView.willBePresented()
    }

    public func wasPresented() {
        stickerPageView.wasPresented()
    }

    public func select(page: StickerPickerPage, bouncingSticker: StickerInfo? = nil) {
        stickerPageView.select(page: page, bouncingSticker: bouncingSticker)
    }

    // MARK: Layout

    private lazy var toolbar = StickerPacksToolbar(delegate: self)
    private lazy var stickerPageView = StickerPickerPageView(
        delegate: self,
        storyStickerConfiguration: storyStickerConfigation,
        contextMenuActions: contextMenuActions,
    )

    private lazy var noStickerPacksView: UIView = {
        let textLabel = UILabel.explanationTextLabel(text: OWSLocalizedString(
            "STICKER_KEYBOARD_NO_PACKS",
            comment: "Text displayed in the sticker keyboard when no sticker packs are installed.",
        ))
        textLabel.font = .dynamicTypeSubheadline

        var addButtonConfig = UIButton.Configuration.smallSecondary(
            title: OWSLocalizedString(
                "STICKER_KEYBOARD_NO_PACKS_ADD_BUTTON",
                comment: "Button in the sticker keyboard, shown when no sticker packs are installed, that opens the sticker pack manager.",
            ),
        )
        addButtonConfig.background.backgroundColor = .Signal.tertiaryBackground

        let addButton = UIButton(
            configuration: addButtonConfig,
            primaryAction: UIAction { [weak self] _ in
                guard let self else { return }
                self.delegate?.presentManageStickersView(for: self)
            },
        )

        let vStack = UIStackView(arrangedSubviews: [textLabel, addButton])
        vStack.axis = .vertical
        vStack.alignment = .center
        vStack.spacing = 16
        vStack.translatesAutoresizingMaskIntoConstraints = false

        let view = UIView()
        view.directionalLayoutMargins = .init(margin: 20)
        view.addSubview(vStack)
        NSLayoutConstraint.activate([
            vStack.topAnchor.constraint(greaterThanOrEqualTo: view.layoutMarginsGuide.topAnchor),
            vStack.centerYAnchor.constraint(equalTo: view.layoutMarginsGuide.centerYAnchor),
            vStack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            vStack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
        ])
        return view
    }()

    override public func layoutMarginsDidChange() {
        super.layoutMarginsDidChange()
        updateStickerPageViewContentInsets()
    }

    override public func layoutSubviews() {
        super.layoutSubviews()

        // Necessary to update bottom inset after footer has its final position and size.
        DispatchQueue.main.async {
            self.updateStickerPageViewBottomContentInset()
        }
    }

    // Leading, top and trailing insets are derived from view's layout margins.
    private func updateStickerPageViewContentInsets() {
        var contentInset = stickerPageView.stickerPageContentInset
        contentInset.top = layoutMargins.top - safeAreaInsets.top
        contentInset.leading = layoutMargins.leading - safeAreaInsets.leading
        contentInset.trailing = layoutMargins.trailing - safeAreaInsets.trailing
        stickerPageView.stickerPageContentInset = contentInset
    }

    // Update bottom inset separately - it depends on size and position of the toolbar.
    private func updateStickerPageViewBottomContentInset() {
        guard !toolbar.isHidden, toolbar.frame.height > 0 else { return }
        let bottomInset = safeAreaLayoutGuide.layoutFrame.maxY - toolbar.frame.minY
        stickerPageView.stickerPageContentInset.bottom = bottomInset
    }
}

extension StickerPickerView: StickerPacksToolbarDelegate {

    fileprivate func presentManageStickersView(for toolbar: StickerPacksToolbar) {
        delegate?.presentManageStickersView(for: self)
    }
}

extension StickerPickerView: StickerPickerPageViewDelegate {
    func setItems(_ items: [any StickerHorizontalListViewItem]) {
        toolbar.packsCollectionView.items = items
    }

    func updateSelections(scrollToSelectedItem: Bool) {
        toolbar.packsCollectionView.updateSelections(scrollToSelectedItem: scrollToSelectedItem)
    }

    // MARK: - StickerPickerDelegate

    public func didSelectSticker(_ stickerMetadata: any StickerMetadata) {
        delegate?.didSelectSticker(stickerMetadata)
    }

    // MARK: - StickerPickerContextMenuDelegate

    public func viewStickerPack(_ stickerPackInfo: StickerPackInfo) {
        delegate?.viewStickerPack(stickerPackInfo)
    }

    public func stickerFavoriteDidChange(_ stickerInfo: StickerInfo, change: StickerFavoriteChange) {
        delegate?.stickerFavoriteDidChange(stickerInfo, change: change)
    }

    public func sendSticker(_ stickerMetadata: any StickerMetadata) {
        delegate?.sendSticker(stickerMetadata)
    }

    public func queueStickerPackForSending(_ stickerPackInfo: StickerPackInfo) {
        delegate?.queueStickerPackForSending(stickerPackInfo)
    }

    public func stickerContextMenuWillDisplay() {
        delegate?.stickerContextMenuWillDisplay()
    }

    public func stickerContextMenuWillEnd() {
        delegate?.stickerContextMenuWillEnd()
    }

    func setHasInstalledStickerPacks(_ hasInstalledStickerPacks: Bool) {
        if hasInstalledStickerPacks {
            toolbar.isHidden = false
            noStickerPacksView.removeFromSuperview()
            setNeedsLayout()
        } else {
            toolbar.isHidden = true
            addSubview(noStickerPacksView)
            noStickerPacksView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                noStickerPacksView.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor),
                noStickerPacksView.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
                noStickerPacksView.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor),
                noStickerPacksView.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor),
            ])
        }
    }
}

// MARK: - StickerPacksToolbar

private protocol StickerPacksToolbarDelegate: AnyObject {

    func presentManageStickersView(for: StickerPacksToolbar)
}

/// Designed to be pinned to the bottom edge of the screen, stretched to leading and trailing edges of the view.
/// Toolbar will inherit superview's leading and trailing margins and will use them for content layout.
private class StickerPacksToolbar: UIView {

    weak var delegate: StickerPacksToolbarDelegate? {
        didSet {
            configureManageButton()
        }
    }

    init(delegate: StickerPacksToolbarDelegate) {
        self.delegate = delegate

        super.init(frame: .zero)

        directionalLayoutMargins = .zero

        //
        // Content layout is different on iOS 26 vs previous versions.
        // See below for layout explanation.
        //
        if #available(iOS 26, *) {
            // Glass capsule-shaped panel on iOS 26+.
            let glassEffect = UIGlassEffect(style: .regular)
            glassEffect.tintColor = .Signal.glassBackgroundTint
            let glassEffectView = UIVisualEffectView(effect: glassEffect)
            glassEffectView.clipsToBounds = true
            glassEffectView.cornerConfiguration = .capsule()

            glassEffectView.contentView.addSubview(stackView)
            addSubview(glassEffectView)

            visualEffectView = glassEffectView
        }
        // Blur on earlier iOS versions, but only if "Reduce Transparency" is disabled.
        else if !UIAccessibility.isReduceTransparencyEnabled {
            let blurEffectView = UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterial))

            blurEffectView.contentView.addSubview(stackView)
            addSubview(blurEffectView)

            visualEffectView = blurEffectView
        } else {
            // Basically the same layout as above, but with no blur effect view.

            backgroundColor = .Signal.background

            addSubview(stackView)
        }

        configureManageButton()
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        invalidateIntrinsicContentSize()
    }

    // MARK: - Layout

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        cachedHeight = 0
    }

    override var intrinsicContentSize: CGSize {
        calculateHeightIfNeeded()
        return CGSize(width: UIView.noIntrinsicMetric, height: cachedHeight)
    }

    private var cachedHeight: CGFloat = 0

    private func calculateHeightIfNeeded() {
        guard cachedHeight == 0 else { return }

        // Collection view height is the base.
        var height: CGFloat = Metrics.collectionViewHeight

        if #available(iOS 26, *) {
            // Vertical padding to glass container's vertical edges.
            height += 2 * Metrics.listVMargin

            // Bottom padding
            height += bottomContentMargin
        } else {
            // Padding above the sticker list.
            height += Metrics.listVMargin

            // Bottom padding
            height += bottomContentMargin
        }

        cachedHeight = height
    }

    private var bottomContentMargin: CGFloat {
        // Use 8 dp padding on devices with the home button that doesn't have bottom safe area inset.
        // Use fixed 28 dp padding on devices with a bottom safe area inset. The intent is to
        // make the toolbar wider than it would have been if we used default safeAreaInsets.bottom (30+ dp) insets.
        // The width is increased because side margins are made the same as this bottom margin.
        safeAreaInsets.bottom == 0 ? Metrics.minimumBottomMargin : 28
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if #available(iOS 26, *) {
            layoutSubviewsForGlassBackground()
        } else {
            layoutSubviewsForBlurBackground()
        }
    }

    @available(iOS 26, *)
    private func layoutSubviewsForGlassBackground() {
        guard let visualEffectView else {
            owsFailBeta("No glass view")
            return
        }

        var sideMargin: CGFloat = 0
        var glassPanelWidth: CGFloat = 0
        if safeAreaInsets.totalWidth == 0 {
            // No left/right safe areas insets - use same amount as bottom padding.
            sideMargin = bottomContentMargin
            glassPanelWidth = bounds.width - 2 * sideMargin
        } else {
            // Non-zero left/right safe area margins - constrain width to safe area.
            sideMargin = safeAreaInsets.left
            glassPanelWidth = bounds.width - safeAreaInsets.totalWidth
        }
        visualEffectView.frame = CGRect(
            x: sideMargin,
            y: 0,
            width: glassPanelWidth,
            height: Metrics.collectionViewHeight + 2 * Metrics.listVMargin,
        )

        // Content is inset from glass panel's edges by the same amount on all sides.
        stackView.frame = visualEffectView.contentView.bounds.inset(by: .init(margin: Metrics.listVMargin))
    }

    @available(iOS, deprecated: 26)
    private func layoutSubviewsForBlurBackground() {
        // Blur, if present, covers the whole view.
        if let visualEffectView {
            visualEffectView.frame = bounds
        }

        // Use left/right layout margins as side margins (they include safe area insets).
        stackView.frame = CGRect(
            x: layoutMargins.left,
            y: Metrics.listVMargin,
            width: bounds.width - layoutMargins.totalWidth,
            height: Metrics.collectionViewHeight,
        )
    }

    private enum Metrics {
        static let listItemCellSize: CGFloat = 40 // side of each collection view cell.
        static let listItemContentInset: CGFloat = 6 // how much cell's content is inset from cell's edges.
        static let listItemSpacing: CGFloat = 4 // between cells

        static let listVMargin: CGFloat = 4 // spacing above and below collection view
        static let minimumBottomMargin: CGFloat = 8 // for devices with no bottom safe area

        static var collectionViewHeight: CGFloat { listItemCellSize }
    }

    // Glass on iOS 26+, blur or nothing on iOS 15-18.
    private var visualEffectView: UIVisualEffectView?

    // [scrollable list ][manage button]
    private lazy var stackView: UIStackView = {
        let stackView = UIStackView(arrangedSubviews: [packsCollectionView, buttonManageStickers])
        stackView.axis = .horizontal
        stackView.spacing = Metrics.listItemSpacing
        return stackView
    }()

    lazy var packsCollectionView: StickerHorizontalListView = {
        StickerHorizontalListView(
            cellSize: Metrics.listItemCellSize,
            cellContentInset: Metrics.listItemContentInset,
            spacing: Metrics.listItemSpacing,
        )
    }()

    private lazy var buttonManageStickers: UIButton = {
        let button = UIButton(
            configuration: .plain(),
            primaryAction: UIAction { [weak self] _ in
                guard let self else { return }
                self.delegate?.presentManageStickersView(for: self)
            },
        )
        if #available(iOS 26, *) {
            button.configuration?.cornerStyle = .capsule
        } else {
            button.configuration?.cornerStyle = .fixed
        }
        button.tintColor = .Signal.label
        button.configuration?.image = UIImage(named: "sticker-pack-plus") // 24 dp
        button.configuration?.contentInsets = .init(margin: 8) // makes 40 dp button
        button.setContentHuggingHigh()
        button.setCompressionResistanceHigh()
        button.accessibilityIdentifier = UIView.accessibilityIdentifier(in: self, name: "manageButton")
        button.accessibilityLabel = OWSLocalizedString(
            "STICKER_KEYBOARD_MANAGE_BUTTON_ACCESSIBILITY_LABEL",
            comment: "Accessibility label for the button in the sticker keyboard that opens the screen for managing sticker packs.",
        )
        return button
    }()

    private func configureManageButton() {
        buttonManageStickers.isHidden = (delegate == nil)
    }
}

// MARK: - StickerPickerPageView

private protocol StickerPickerPageViewDelegate: StickerPickerDelegate, StickerPickerContextMenuDelegate {
    func setItems(_ items: [StickerHorizontalListViewItem])

    func updateSelections(scrollToSelectedItem: Bool)

    func setHasInstalledStickerPacks(_ hasInstalledStickerPacks: Bool)
}

public enum StickerPickerPage: Equatable {
    case recents
    case favorites
    case pack(StickerPackRecord)
}

private class StickerPickerPageView: UIView {

    private weak var delegate: StickerPickerPageViewDelegate?
    weak var toastPresenter: ToastPresenter?

    private let storyStickerConfiguration: StoryStickerConfiguration

    private var stickerPacks = [StickerPackRecord]()
    private var hasFavorites = false
    private var hasRecents = false

    private var pendingBounce: (page: StickerPickerPage, stickerInfo: StickerInfo)?

    private let contextMenuActions: StickerPackCollectionView.StickerContextMenuActions

    private var selectedStickerPackPage: StickerPickerPage {
        didSet {
            selectedPackChanged(oldSelectedPack: oldValue)
        }
    }

    init(
        delegate: StickerPickerPageViewDelegate,
        storyStickerConfiguration: StoryStickerConfiguration = .hide,
        contextMenuActions: StickerPackCollectionView.StickerContextMenuActions,
    ) {
        self.delegate = delegate
        self.storyStickerConfiguration = storyStickerConfiguration
        self.contextMenuActions = contextMenuActions

        // By default, show the "recent" stickers.
        // If we have no recents, we'll switch pages
        // in reloadStickers().
        selectedStickerPackPage = .recents

        super.init(frame: .zero)

        setupPaging()
        reloadStickers()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(stickersOrPacksDidChange),
            name: StickerManager.stickersOrPacksDidChange,
            object: nil,
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(favoriteStickersDidChange),
            name: StickerManager.favoriteStickersDidChange,
            object: nil,
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(recentStickersDidChange),
            name: StickerManager.recentStickersDidChange,
            object: nil,
        )
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func willBePresented() {
        // If the current page has no stickers, fallback to default.
        if currentPageCollectionView.stickerCount < 1, let defaultPage {
            updateSelectedStickerPack(defaultPage)
        }
    }

    func wasPresented() {
        updatePageConstraints(ignoreScrollingState: true)
        performPendingBounce()
    }

    override var bounds: CGRect {
        didSet {
            guard bounds.width != oldValue.width else { return }
            updatePageConstraints(ignoreScrollingState: true)
        }
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        updateStickerPageContentInset()
    }

    var stickerPageContentInset: UIEdgeInsets = .zero {
        didSet {
            updateStickerPageContentInset()
        }
    }

    @available(iOS 26, *)
    var scrollViewForScrollEdgeElementContainerInteraction: UIScrollView {
        stickerPagingScrollView
    }

    private func updateStickerPageContentInset() {
        var contentInset = stickerPageContentInset
        // Paging scroll view uses whole screen width - otherwise paging would look broken.
        // But each page must respect left and right safe areas when displaying content.
        contentInset.leading += safeAreaInsets.leading
        contentInset.trailing += safeAreaInsets.trailing
        // On the bottom there's usually a sticker pack toolbar which defines the bottom inset.
        // To make sure content doesn't go too close to the toolbar we increase the bottom margin.
        // However, scroll indicator should go all the way down.
        contentInset.bottom += 8
        for stickerPackCollectionView in stickerPackCollectionViews {
            let wasScrolledToTop = stickerPackCollectionView.contentOffset.y == -stickerPackCollectionView.adjustedContentInset.top
            stickerPackCollectionView.contentInset = contentInset
            if wasScrolledToTop {
                stickerPackCollectionView.contentOffset.y = -stickerPackCollectionView.adjustedContentInset.top
            }
            stickerPackCollectionView.verticalScrollIndicatorInsets.bottom = stickerPageContentInset.bottom
        }
    }

    private let reusableStickerViewCache = StickerViewCache(maxSize: 32)

    private func reloadStickers() {
        let db = DependenciesBridge.shared.db
        let stickerManager = DependenciesBridge.shared.stickerManager

        let oldPages = orderedPages

        db.read { transaction in
            self.stickerPacks = stickerManager.installedStickerPacks(transaction: transaction)
            if BuildFlags.stickerFavorites {
                self.hasFavorites = stickerManager.stickerFavoriteCount(tx: transaction) > 0
            }
            self.hasRecents = stickerManager.recentStickers(transaction: transaction).count > 0
        }

        // If there are no installed packs, hide the page view and notify the delegate to show replacement UI.
        isHidden = stickerPacks.isEmpty
        delegate?.setHasInstalledStickerPacks(!stickerPacks.isEmpty)
        guard !stickerPacks.isEmpty else {
            return
        }

        // These go (via delegate) as source data to the toolbar.
        // No need to reverse order because toolbar supports mirrored layout for RTL languages.
        var items = [StickerHorizontalListViewItem]()

        if BuildFlags.stickerFavorites {
            items.append(StickerHorizontalListViewItemFavorites(
                didSelectBlock: { [weak self] in
                    self?.favoritesButtonWasTapped()
                },
                isSelectedBlock: { [weak self] in
                    self?.selectedStickerPackPage == .favorites
                },
            ))
        }

        items.append(StickerHorizontalListViewItemRecents(
            didSelectBlock: { [weak self] in
                self?.recentsButtonWasTapped()
            },
            isSelectedBlock: { [weak self] in
                self?.selectedStickerPackPage == .recents
            },
        ))
        items += stickerPacks.map { stickerPack in
            StickerHorizontalListViewItemSticker(
                stickerInfo: stickerPack.coverInfo,
                accessibilityLabel: stickerPack.title?.nilIfEmpty ?? OWSLocalizedString(
                    "STICKERS_PACK_DEFAULT_TITLE",
                    comment: "Default title for sticker packs.",
                ),
                didSelectBlock: { [weak self] in
                    self?.updateSelectedStickerPack(.pack(stickerPack))
                },
                isSelectedBlock: { [weak self] in
                    guard let self else { return false }
                    switch (self.selectedStickerPackPage) {
                    case .favorites, .recents:
                        return false
                    case .pack(let selectedPack):
                        return selectedPack.info == stickerPack.info
                    }
                },
                cache: reusableStickerViewCache,
            )
        }
        delegate?.setItems(items)

        guard stickerPacks.count > 0 else {
            _ = resignFirstResponder()
            return
        }

        // Simply reverse sticker packs for RTL languages.
        if traitCollection.layoutDirection == .rightToLeft {
            stickerPacks = stickerPacks.reversed()
        }

        guard oldPages != orderedPages else {
            return
        }

        // If the carousel of pages no longer contains whatever the user was
        // looking at, fall back to the default page.
        if !orderedPages.contains(selectedStickerPackPage), let defaultPage {
            updateSelectedStickerPack(defaultPage)
        }

        resetStickerPages()
    }

    // MARK: Events

    @objc
    private func stickersOrPacksDidChange() {
        reloadStickers()
    }

    @objc
    private func favoriteStickersDidChange() {
        reloadStickers()
    }

    @objc
    private func recentStickersDidChange() {
        reloadStickers()
    }

    private func recentsButtonWasTapped() {
        if !shouldShowRecents {
            presentEmptyPageToast(OWSLocalizedString(
                "STICKER_KEYBOARD_NO_RECENTS_TOAST",
                comment: "Toast shown when user tries to tap Recents in sticker keyboard but has none",
            ))
            return
        }
        updateSelectedStickerPack(.recents)
    }

    private func favoritesButtonWasTapped() {
        if !hasFavorites {
            presentEmptyPageToast(OWSLocalizedString(
                "STICKER_KEYBOARD_NO_FAVORITES_TOAST",
                comment: "Toast shown when user tries to tap Favorites in sticker keyboard but has none",
            ))
            return
        }

        updateSelectedStickerPack(.favorites)
    }

    private func presentEmptyPageToast(_ text: String) {
        let inset = stickerPageContentInset.bottom + safeAreaInsets.bottom + 16
        if let toastPresenter {
            toastPresenter.presentToast(Toast(text: text, inset: inset))
        } else {
            Toast(text: text).presentToastView(from: .bottom, of: self, inset: inset)
        }
    }

    private func updateSelectedStickerPack(_ stickerPage: StickerPickerPage, scrollToSelected: Bool = false) {
        selectedStickerPackPage = stickerPage
        delegate?.updateSelections(scrollToSelectedItem: scrollToSelected)
    }

    func select(page: StickerPickerPage, bouncingSticker: StickerInfo? = nil) {
        pendingBounce = bouncingSticker.map { (page, $0) }
        updateSelectedStickerPack(page, scrollToSelected: true)

        // If the keyboard is already on screen when the user adds to favorites,
        // wasPresented() won't be called after select(), so call it ourselves.
        if window != nil {
            self.performPendingBounce()
        }
    }

    private func performPendingBounce() {
        guard let pendingBounce else {
            return
        }
        guard pendingBounce.page == selectedStickerPackPage else {
            // The user moved to another page before we could bounce.
            self.pendingBounce = nil
            return
        }
        self.currentPageCollectionView.bounceSticker(pendingBounce.stickerInfo)
        self.pendingBounce = nil
    }

    // MARK: Paging

    /// This array always includes three collection views, where the indices represent:
    /// 0 - Previous Page
    /// 1 - Current Page
    /// 2 - Next Page
    lazy var stickerPackCollectionViews: [StickerPackCollectionView] = [
        StickerPackCollectionView(storyStickerConfiguration: storyStickerConfiguration, shouldShowSectionHeaders: true, contextMenuActions: contextMenuActions),
        StickerPackCollectionView(storyStickerConfiguration: storyStickerConfiguration, shouldShowSectionHeaders: true, contextMenuActions: contextMenuActions),
        StickerPackCollectionView(storyStickerConfiguration: storyStickerConfiguration, shouldShowSectionHeaders: true, contextMenuActions: contextMenuActions),
    ]
    private var stickerPackCollectionViewConstraints = [NSLayoutConstraint]()

    private var currentPageCollectionView: StickerPackCollectionView {
        return stickerPackCollectionViews[1]
    }

    var currentCollectionIsScrolledToTop: Bool {
        currentPageCollectionView.contentOffset.y <= -currentPageCollectionView.adjustedContentInset.top
    }

    private var nextPageCollectionView: StickerPackCollectionView {
        return stickerPackCollectionViews[2]
    }

    private var previousPageCollectionView: StickerPackCollectionView {
        return stickerPackCollectionViews[0]
    }

    private lazy var stickerPagingScrollView: UIScrollView = {
        let scrollView = UIScrollView()
        scrollView.isPagingEnabled = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.isDirectionalLockEnabled = true
        scrollView.delegate = self
        scrollView.clipsToBounds = false
        scrollView.contentInsetAdjustmentBehavior = .never
        return scrollView
    }()

    private var defaultPage: StickerPickerPage? {
        if shouldShowRecents { return .recents }
        if hasFavorites { return .favorites }
        return stickerPacks.first.map { .pack($0) }
    }

    private var shouldShowRecents: Bool {
        // Only show recents page if we have recents.
        // The exception is if we're in the image editor where
        // "Featured" stickers are shown always.
        switch storyStickerConfiguration {
        case .hide: return hasRecents
        case .showWithDelegate: return true
        }
    }

    private var orderedPages: [StickerPickerPage] {
        var pages: [StickerPickerPage] = []
        if hasFavorites { pages.append(.favorites) }
        if shouldShowRecents { pages.append(.recents) }
        return pages + stickerPacks.map { .pack($0) }
    }

    private var nextPageStickerPack: StickerPickerPage {
        guard let index = orderedPages.firstIndex(of: selectedStickerPackPage) else { return .recents }
        return orderedPages[(index + 1) % orderedPages.count]
    }

    private var previousPageStickerPack: StickerPickerPage {
        guard let index = orderedPages.firstIndex(of: selectedStickerPackPage) else { return .recents }
        return orderedPages[(index - 1 + orderedPages.count) % orderedPages.count]
    }

    private var pageWidth: CGFloat { return stickerPagingScrollView.frame.width }

    private var numberOfPages: CGFloat { return CGFloat(stickerPackCollectionViews.count) }

    // These thresholds indicate the offset at which we update the next / previous page.
    // They're not exactly half way through the transition, to avoid us continuously
    // bouncing back and forth between pages.
    private var previousPageThreshold: CGFloat { return pageWidth * 0.45 }

    private var nextPageThreshold: CGFloat { return pageWidth + previousPageThreshold }

    private func setupPaging() {
        // Horizontally scrolling paging scroll view is stretched to view's bounds.
        stickerPagingScrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stickerPagingScrollView)
        NSLayoutConstraint.activate([
            stickerPagingScrollView.topAnchor.constraint(equalTo: topAnchor),
            stickerPagingScrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            stickerPagingScrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            stickerPagingScrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        // Wide container that has several pages next to each other and is inside of the paging scroll view.
        let stickerPagesContainer = UIView()
        stickerPagesContainer.translatesAutoresizingMaskIntoConstraints = false
        stickerPagingScrollView.addSubview(stickerPagesContainer)
        NSLayoutConstraint.activate([
            // Pin all edges to scroll view's content layout guide.
            stickerPagesContainer.topAnchor.constraint(
                equalTo: stickerPagingScrollView.contentLayoutGuide.topAnchor,
            ),
            stickerPagesContainer.leadingAnchor.constraint(
                equalTo: stickerPagingScrollView.contentLayoutGuide.leadingAnchor,
            ),
            stickerPagesContainer.trailingAnchor.constraint(
                equalTo: stickerPagingScrollView.contentLayoutGuide.trailingAnchor,
            ),
            stickerPagesContainer.bottomAnchor.constraint(
                equalTo: stickerPagingScrollView.contentLayoutGuide.bottomAnchor,
            ),

            // Height must be equal to height of `stickerPagingScrollView`.
            stickerPagesContainer.heightAnchor.constraint(
                equalTo: stickerPagingScrollView.frameLayoutGuide.heightAnchor,
            ),

            // Width is width of `stickerPagingScrollView` * number of pages.
            stickerPagesContainer.widthAnchor.constraint(
                equalTo: stickerPagingScrollView.frameLayoutGuide.widthAnchor,
                multiplier: numberOfPages,
            ),
        ])

        // Place and set up constraints for sticker pages.
        for (index, collectionView) in stickerPackCollectionViews.enumerated() {
            collectionView.isDirectionalLockEnabled = true
            collectionView.alwaysBounceVertical = true
            collectionView.stickerDelegate = self

            // We want the current page on top, to prevent weird
            // animations when we initially calculate our frame.
            if collectionView == currentPageCollectionView {
                stickerPagesContainer.addSubview(collectionView)
            } else {
                stickerPagesContainer.insertSubview(collectionView, at: 0)
            }

            collectionView.translatesAutoresizingMaskIntoConstraints = false
            // Calculate X-position for each page. Make sure to use `left` instead of `leading`.
            let xPositionConstraint = collectionView.leftAnchor.constraint(
                equalTo: stickerPagesContainer.leftAnchor,
                constant: CGFloat(index) * pageWidth,
            )
            NSLayoutConstraint.activate([
                // Each page is as wide as the view or `stickerPagingScrollView` is.
                collectionView.widthAnchor.constraint(equalTo: stickerPagingScrollView.frameLayoutGuide.widthAnchor),

                xPositionConstraint,

                // Top and bottom are pinned to `stickerPagesContainer` which has its height
                // fixed to height of `stickerPagingScrollView`.
                collectionView.topAnchor.constraint(equalTo: stickerPagesContainer.topAnchor),
                collectionView.bottomAnchor.constraint(equalTo: stickerPagesContainer.bottomAnchor),
            ])

            stickerPackCollectionViewConstraints.append(xPositionConstraint)
        }
    }

    private var pendingPageChangeUpdates: (() -> Void)?

    private func applyPendingPageChangeUpdates() {
        pendingPageChangeUpdates?()
        pendingPageChangeUpdates = nil
    }

    private func selectedPackChanged(oldSelectedPack: StickerPickerPage) {
        // We're paging backwards!
        if oldSelectedPack == nextPageStickerPack {
            // The previous page becomes the current page and the current page becomes
            // the next page. We have to load the new previous.

            stickerPackCollectionViews.insert(stickerPackCollectionViews.removeLast(), at: 0)
            stickerPackCollectionViewConstraints.insert(stickerPackCollectionViewConstraints.removeLast(), at: 0)

            pendingPageChangeUpdates = {
                self.previousPageCollectionView.showSelectedStickerPickerPage(stickerPickerPage: self.previousPageStickerPack)
            }

            // We're paging forwards!
        } else if oldSelectedPack == previousPageStickerPack {
            // The next page becomes the current page and the current page becomes
            // the previous page. We have to load the new next.

            stickerPackCollectionViews.append(stickerPackCollectionViews.removeFirst())
            stickerPackCollectionViewConstraints.append(stickerPackCollectionViewConstraints.removeFirst())

            pendingPageChangeUpdates = {
                self.nextPageCollectionView.showSelectedStickerPickerPage(stickerPickerPage: self.nextPageStickerPack)
            }

            // We didn't get here through paging, stuff probably changed. Reload all the things.
        } else {
            currentPageCollectionView.showSelectedStickerPickerPage(stickerPickerPage: selectedStickerPackPage)
            previousPageCollectionView.showSelectedStickerPickerPage(stickerPickerPage: previousPageStickerPack)
            nextPageCollectionView.showSelectedStickerPickerPage(stickerPickerPage: nextPageStickerPack)

            pendingPageChangeUpdates = nil
        }

        // If we're not currently scrolling, apply the page change updates immediately.
        if !isScrollingChange { applyPendingPageChangeUpdates() }

        updatePageConstraints()

        // When we scroll to a new sticker page, focus voiceover on the first section header.
        let header = currentPageCollectionView
            .visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionHeader)
            .first
        UIAccessibility.post(notification: .layoutChanged, argument: header)
    }

    private func resetStickerPages() {
        currentPageCollectionView.showSelectedStickerPickerPage(stickerPickerPage: selectedStickerPackPage)
        previousPageCollectionView.showSelectedStickerPickerPage(stickerPickerPage: previousPageStickerPack)
        nextPageCollectionView.showSelectedStickerPickerPage(stickerPickerPage: nextPageStickerPack)

        stickerPagingScrollView.isScrollEnabled = orderedPages.count > 1

        pendingPageChangeUpdates = nil

        updatePageConstraints()

        delegate?.updateSelections(scrollToSelectedItem: false)
    }

    private func updatePageConstraints(ignoreScrollingState: Bool = false) {
        let pageWidth = pageWidth

        // Do nothing if views have not been laid out yet.
        guard pageWidth > 0 else { return }

        // Setup the collection views in their page positions
        for (index, constraint) in stickerPackCollectionViewConstraints.enumerated() {
            constraint.constant = CGFloat(index) * pageWidth
        }

        // Scrolling backwards
        if !ignoreScrollingState, stickerPagingScrollView.contentOffset.x <= previousPageThreshold {
            stickerPagingScrollView.contentOffset.x += pageWidth

            // Scrolling forward
        } else if !ignoreScrollingState, stickerPagingScrollView.contentOffset.x >= nextPageThreshold {
            stickerPagingScrollView.contentOffset.x -= pageWidth

            // Not moving forward or back, just scroll back to center so we can go forward and back again
        } else {
            stickerPagingScrollView.contentOffset.x = pageWidth
        }
    }

    // MARK: - Scroll state management

    /// Indicates that the user stopped actively scrolling, but
    /// we still haven't reached their final destination.
    private var isWaitingForDeceleration = false

    /// Indicates that the user started scrolling and we've yet
    /// to reach their final destination.
    private var isUserScrolling = false

    /// Indicates that we're currently changing pages due to a
    /// user initiated scroll action.
    private var isScrollingChange = false

    private func userStartedScrolling() {
        isWaitingForDeceleration = false
        isUserScrolling = true
    }

    private func userStoppedScrolling(waitingForDeceleration: Bool = false) {
        guard isUserScrolling else { return }

        if waitingForDeceleration {
            isWaitingForDeceleration = true
        } else {
            isWaitingForDeceleration = false
            isUserScrolling = false
        }
    }

    private func checkForPageChange() {
        // Ignore any page changes unless the user is triggering them.
        guard isUserScrolling else { return }

        isScrollingChange = true

        let offsetX = stickerPagingScrollView.contentOffset.x

        // Scrolled left a page
        if offsetX <= previousPageThreshold {
            updateSelectedStickerPack(previousPageStickerPack, scrollToSelected: true)

            // Scrolled right a page
        } else if offsetX >= nextPageThreshold {
            updateSelectedStickerPack(nextPageStickerPack, scrollToSelected: true)

            // We're about to cross the threshold into a new page, execute any pending updates.
            // We wait to execute these until we're sure we're going to cross over as it
            // can cause some UI jitter that interrupts scrolling.
        } else if offsetX >= pageWidth * 0.95, offsetX <= pageWidth * 1.05 {
            applyPendingPageChangeUpdates()
        }

        isScrollingChange = false
    }
}

// MARK: UIScrollViewDelegate

extension StickerPickerPageView: UIScrollViewDelegate {

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        checkForPageChange()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        userStartedScrolling()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        userStoppedScrolling(waitingForDeceleration: decelerate)
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        userStoppedScrolling()
    }
}

// MARK: StickerPackCollectionViewDelegate

extension StickerPickerPageView: StickerPackCollectionViewDelegate {

    // MARK: - StickerPickerDelegate

    func didSelectSticker(_ stickerMetadata: any StickerMetadata) {
        delegate?.didSelectSticker(stickerMetadata)
    }

    // MARK: - StickerPickerContextMenuDelegate

    public func viewStickerPack(_ stickerPackInfo: StickerPackInfo) {
        delegate?.viewStickerPack(stickerPackInfo)
    }

    public func stickerFavoriteDidChange(_ stickerInfo: StickerInfo, change: StickerFavoriteChange) {
        delegate?.stickerFavoriteDidChange(stickerInfo, change: change)
    }

    public func sendSticker(_ stickerMetadata: any StickerMetadata) {
        delegate?.sendSticker(stickerMetadata)
    }

    public func queueStickerPackForSending(_ stickerPackInfo: StickerPackInfo) {
        delegate?.queueStickerPackForSending(stickerPackInfo)
    }

    public func stickerContextMenuWillDisplay() {
        delegate?.stickerContextMenuWillDisplay()
    }

    public func stickerContextMenuWillEnd() {
        delegate?.stickerContextMenuWillEnd()
    }
}
