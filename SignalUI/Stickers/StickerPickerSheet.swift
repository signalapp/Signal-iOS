//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

public import SignalServiceKit

public protocol StickerPickerSheetDelegate: AnyObject {
    func makeManageStickersViewController(for: StickerPickerSheet) -> UIViewController
    func makeStickerPackViewController(for: StickerPickerSheet, stickerPack: StickerPackInfo) -> UIViewController
    func didCloseStickerSearch()
}

public class StickerPickerSheet: InteractiveSheetViewController, UISearchBarDelegate, StickerPackCollectionViewDelegate {

    override public var interactiveScrollViews: [UIScrollView] { stickerPickerView.stickerPackCollectionViewPages }

    override public var sheetBackgroundColor: UIColor { .clear }

    private var sendStickerFlow: SendStickerFlow?

    private let stickerManager: StickerManager
    private let db: DB

    private let focusSearchBarOnViewWillAppear: Bool

    private var emojiSearchLocalization: String?
    private var emojiSearchIndex: [String: [String]]?
    private var allEmojisWithStickerMatches: [String: Set<StickerInfo>] = [:]

    lazy var searchBar: UISearchBar = {
        let searchBar = UISearchBar()
        searchBar.placeholder = OWSLocalizedString("STICKER_KEYBOARD_SEARCHBAR_PLACEHOLDER", comment: "Placeholder text for search bar for the sticker keyboard.")
        searchBar.delegate = self
        searchBar.searchBarStyle = .minimal
        searchBar.searchTextField.backgroundColor = .Signal.quaternaryFill
        return searchBar
    }()

    private lazy var closeSearchButton: UIButton = {
        let button = UIButton(
            configuration: .round(themeIcon: .buttonX),
            primaryAction: UIAction { [weak self] _ in
                self?.didTapCloseSearch()
            },
        )
        button.setContentHuggingHigh()
        button.setCompressionResistanceHigh()
        button.accessibilityLabel = CommonStrings.dismissButton
        return button
    }()

    private lazy var searchRow: UIStackView = {
        let stackView = UIStackView(arrangedSubviews: [searchBar, closeSearchButton])
        stackView.axis = .horizontal
        stackView.alignment = .center
        stackView.spacing = 6
        stackView.isLayoutMarginsRelativeArrangement = true
        stackView.directionalLayoutMargins = .init(top: 0, leading: 0, bottom: 0, trailing: OWSTableViewController2.cellHInnerMargin)

        NSLayoutConstraint.activate([
            closeSearchButton.heightAnchor.constraint(equalTo: searchBar.searchTextField.heightAnchor),
            closeSearchButton.widthAnchor.constraint(equalTo: closeSearchButton.heightAnchor),
        ])
        return stackView
    }()

    private lazy var searchResultsView: StickerPackCollectionView = {
        let collectionView = StickerPackCollectionView(
            shouldShowSectionHeaders: false,
            contextMenuActions: .allStickerActions,
            stickerManager: stickerManager,
            stickerDownloader: DependenciesBridge.shared.stickerDownloader,
            db: db,
        )
        collectionView.stickerDelegate = self
        collectionView.keyboardDismissMode = .onDrag
        collectionView.isHidden = true
        return collectionView
    }()

    /// Used for presenting the sticker manager from the toolbar.
    ///
    /// This delegate is optional. If it is not set, the picker sheet will
    /// still function, but the manage stickers button will not appear
    /// on the toolbar.
    public weak var sheetDelegate: StickerPickerSheetDelegate? {
        didSet {
            // The picker view only shows the manage button if it has a delegate
            // If the sheet doesn't have a delegate, it can't present the
            // manage stickers view controller, so only set the picker view
            // delegate if there is a sheet delegate.
            stickerPickerView.delegate = sheetDelegate == nil ? nil : self
        }
    }

    /// Used for handling sticker selection.
    private weak var pickerDelegate: StickerPickerDelegate?

    private let storyStickerConfiguration: StoryStickerConfiguration
    private lazy var stickerPickerView = StickerPickerView(
        delegate: self,
        storyStickerConfiguration: storyStickerConfiguration,
        contextMenuActions: .allStickerActions,
    )

    convenience init(
        pickerDelegate: StickerPickerDelegate,
        storyStickerConfiguration: StoryStickerConfiguration,
        overrideUserInterfaceToDarkMode: Bool,
        focusSearchBar: Bool,
    ) {
        self.init(
            pickerDelegate: pickerDelegate,
            storyStickerConfiguration: storyStickerConfiguration,
            overrideUserInterfaceToDarkMode: overrideUserInterfaceToDarkMode,
            focusSearchBar: focusSearchBar,
            stickerManager: DependenciesBridge.shared.stickerManager,
            db: DependenciesBridge.shared.db,
        )
    }

    public init(
        pickerDelegate: StickerPickerDelegate,
        storyStickerConfiguration: StoryStickerConfiguration,
        overrideUserInterfaceToDarkMode: Bool,
        focusSearchBar: Bool,
        stickerManager: StickerManager,
        db: DB,
    ) {
        self.pickerDelegate = pickerDelegate
        self.storyStickerConfiguration = storyStickerConfiguration
        self.stickerManager = stickerManager
        self.db = db
        self.focusSearchBarOnViewWillAppear = focusSearchBar

        let useBlurEffect = !UIAccessibility.isReduceTransparencyEnabled

        if overrideUserInterfaceToDarkMode {
            super.init(visualEffect: useBlurEffect ? UIBlurEffect(style: .dark) : nil)
        } else {
            super.init(visualEffect: useBlurEffect ? UIBlurEffect(style: .systemThickMaterial) : nil)
        }

        if !useBlurEffect {
            stickerPickerView.backgroundColor = .Signal.background
        }

        // Hide the search bar by default unless the caller requests it to be focused.
        searchRow.isHidden = !focusSearchBar

        loadEmojiSearchIfNeeded()

        allEmojisWithStickerMatches = db.read { tx in
            var result = [String: Set<StickerInfo>]()
            for (stickerInfo, emojiString) in stickerManager.matchingEmojiForInstalledAndFavoritedStickers(tx: tx) {
                // A sticker can have more than one emoji.
                for emoji in emojiString {
                    let key = EmojiWithSkinTones(rawValue: String(emoji))?.baseEmoji.rawValue ?? String(emoji)
                    result[key, default: []].insert(stickerInfo)
                }
            }
            return result
        }
    }

    private func didTapCloseSearch() {
        dismiss(animated: true, completion: { [weak self] in
            guard let self else { return }
            self.sheetDelegate?.didCloseStickerSearch()
        })
    }

    override public func viewDidLoad() {
        super.viewDidLoad()

        stickerPickerView.directionalLayoutMargins = .init(
            hMargin: OWSTableViewController2.cellHInnerMargin,
            vMargin: 8,
        )

        let stackView = UIStackView(arrangedSubviews: [searchRow, stickerPickerView, searchResultsView])
        stackView.axis = .vertical
        stackView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stackView)
        NSLayoutConstraint.activate([
            stackView.topAnchor.constraint(equalTo: contentView.topAnchor),
            stackView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            stackView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])
        stickerPickerView.stickerPackCollectionViewPages.forEach { $0.alwaysBounceVertical = true }
    }

    private var viewHasAppeared = false

    override public func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)

        stickerPickerView.willBePresented()
    }

    override public func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)

        if focusSearchBarOnViewWillAppear {
            searchBar.becomeFirstResponder()
        }

        viewHasAppeared = true
    }

    override public func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        if !viewHasAppeared {
            stickerPickerView.wasPresented()
        }
    }

    // MARK: - Search

    private func loadEmojiSearchIfNeeded() {
        loadEmojiSearch()
        if emojiSearchIndex == nil, emojiSearchLocalization != nil {
            Task {
                do {
                    try await EmojiSearchIndex.updateManifest()
                    self.loadEmojiSearch()
                } catch {
                    Logger.debug("Unable to update emoji search index: \(error)")
                }
            }
        }
    }

    private func loadEmojiSearch() {
        db.read { tx in
            self.emojiSearchLocalization = EmojiSearchIndex.searchIndexLocalization(
                forLocale: NSLocale.current.identifier,
                manifestLocalizations: EmojiSearchIndex.availableLocalizations(tx: tx) ?? [],
            )
            self.emojiSearchIndex = self.emojiSearchLocalization.flatMap {
                return EmojiSearchIndex.emojiSearchIndex(forLocalization: $0, tx: tx)
            }
        }
    }

    private func searchResults(for query: String) -> [StickerInfo] {
        db.read { tx in
            var packAndIndividualResults: [StickerInfo] = []
            var anchoredIndividualMatches: [StickerInfo] = []
            var unanchoredIndividualMatches: [StickerInfo] = []

            // Match an emoji directly. First convert it to the
            // "base" emoji which is what is stored in the index.
            let adjustedQuery = EmojiWithSkinTones(rawValue: query)?.baseEmoji.rawValue ?? query
            if let exactMatch = allEmojisWithStickerMatches[adjustedQuery] {
                packAndIndividualResults.append(contentsOf: exactMatch)
            }

            // Match terms associated with an emoji.
            allEmojisWithStickerMatches.keys.forEach { emoji in
                guard let terms = emojiSearchIndex?[emoji] else {
                    return
                }

                var unanchoredMatch = false
                for term in terms {
                    switch EmojiSearchIndex.matchForEmojiTerm(term: term, searchText: query) {
                    case .exact:
                        anchoredIndividualMatches.insert(contentsOf: allEmojisWithStickerMatches[emoji] ?? [], at: 0)
                        return
                    case .anchored:
                        anchoredIndividualMatches.append(contentsOf: allEmojisWithStickerMatches[emoji] ?? [])
                        return
                    case .unanchored:
                        unanchoredMatch = true
                    // Don't return here to continue to check for anchored matches
                    case nil:
                        continue
                    }
                }

                if unanchoredMatch {
                    unanchoredIndividualMatches.append(contentsOf: allEmojisWithStickerMatches[emoji] ?? [])
                }
            }
            packAndIndividualResults.append(contentsOf: anchoredIndividualMatches + unanchoredIndividualMatches)

            // Match pack title and author.
            for pack in stickerManager.installedStickerPacks(transaction: tx) {
                let packMatches = [pack.title, pack.author].contains {
                    $0?.localizedCaseInsensitiveContains(query) == true
                }
                if packMatches {
                    let installedStickersForPack = stickerManager.installedStickers(forStickerPack: pack, verifyExists: true, transaction: tx)
                    packAndIndividualResults.append(contentsOf: installedStickersForPack)
                }
            }

            // Remove duplicates, but keep ordering.
            return OrderedSet(packAndIndividualResults).orderedMembers
        }
    }

    // MARK: - UISearchBarDelegate

    public func searchBarTextDidBeginEditing(_ searchBar: UISearchBar) {
        closeSearchButton.isHidden = false
    }

    public func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSearching = !query.isEmpty

        stickerPickerView.isHidden = isSearching
        searchResultsView.isHidden = !isSearching

        guard isSearching else { return }
        searchResultsView.show(
            dataSource: SearchStickerPackDataSource(
                stickerInfos: searchResults(for: query),
                stickerManager: stickerManager,
                db: db,
            ),
        )
    }

    public func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        searchBar.resignFirstResponder()
    }
}

// MARK: StickerPickerViewDelegate

extension StickerPickerSheet: StickerPickerViewDelegate {
    public func presentManageStickersView(for stickerPickerView: StickerPickerView) {
        guard let sheetDelegate else { return }
        let manageStickersViewController = sheetDelegate.makeManageStickersViewController(for: self)
        presentFormSheet(manageStickersViewController, animated: true)
    }

    public func didSelectSticker(_ stickerMetadata: any StickerMetadata) {
        pickerDelegate?.didSelectSticker(stickerMetadata)
    }

    // MARK: - StickerPickerContextMenuDelegate

    public func viewStickerPack(_ stickerPackInfo: StickerPackInfo) {
        guard let sheetDelegate else { return }
        let packView = sheetDelegate.makeStickerPackViewController(for: self, stickerPack: stickerPackInfo)
        presentFormSheet(packView, animated: true)

    }

    public func stickerFavoriteDidChange(_ stickerInfo: StickerInfo, change: StickerFavoriteChange) {
        switch change {
        case .added:
            presentToast(
                text: StickerToastStrings.addedToFavorites,
                image: UIImage(named: "favorite"),
            )
        case .removed:
            presentToast(
                text: StickerToastStrings.removedFromFavorites,
                image: UIImage(named: "favorite-slash"),
            )
        case .limitReached:
            presentToast(
                text: StickerToastStrings.favoriteLimitReached,
            )
        }
    }

    public func sendSticker(_ stickerMetadata: any StickerMetadata) {
        self.sendStickerFlow = SendStickerFlow(stickerMetadata: stickerMetadata, stickerManager: stickerManager, db: db)
        self.sendStickerFlow?.present(from: self)
    }

    public func queueStickerPackForSending(_ stickerPackInfo: StickerPackInfo) {
        // StickerPickerSheet doesn't support section header context menus.
        owsFailDebug("StickerPickerSheet doesn't support section header context menus")
    }
}
