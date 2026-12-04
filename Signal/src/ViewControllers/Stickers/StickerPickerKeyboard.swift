//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import SignalUI

// MARK: - StickerKeyboard

protocol StickerKeyboardDelegate: StickerPickerContextMenuDelegate {

    func stickerKeyboardDidRequestPresentManageStickersView(_ stickerKeyboard: StickerKeyboard)

    func stickerKeyboard(_: StickerKeyboard, didSelect stickerMetadata: any StickerMetadata)

    func stickerKeyboardDidChangeHeight()

    func didTapSearchStickerKeyboard()
}

class StickerKeyboard: CustomKeyboard, StickerPickerViewDelegate, UIGestureRecognizerDelegate, UISearchBarDelegate {

    weak var delegate: StickerKeyboardDelegate?

    private lazy var stickerPickerView = StickerPickerView(delegate: self, contextMenuActions: .all)

    lazy var searchBar: UISearchBar = {
        let searchBar = UISearchBar()
        searchBar.placeholder = OWSLocalizedString("STICKER_KEYBOARD_SEARCHBAR_PLACEHOLDER", comment: "Placeholder text for search bar for the sticker keyboard.")
        searchBar.delegate = self
        searchBar.searchBarStyle = .minimal
        searchBar.searchTextField.backgroundColor = .Signal.quaternaryFill
        return searchBar
    }()

    init(delegate: StickerKeyboardDelegate?) {
        self.delegate = delegate

        super.init()

        backgroundColor = if #available(iOS 26, *) { .clear } else { .Signal.background }

        // Match rounded corners of the keyboard backdrop view.
        if #available(iOS 26, *) {
            contentView.clipsToBounds = true
            contentView.cornerConfiguration = .uniformTopRadius(.fixed(26))
        }

        searchBar.isHidden = true
        self.searchBar.alpha = 0

        // Grabber handle

        let handle = UIView()
        let handleSize = InteractiveSheetViewController.Constants.handleSize
        let handleInsideMargin = InteractiveSheetViewController.Constants.handleInsideMargin
        handle.backgroundColor = UIColor.Signal.primaryFill
        handle.layer.cornerRadius = handleSize.height / 2
        handle.translatesAutoresizingMaskIntoConstraints = false

        let handleContainer = UIView()
        handleContainer.addSubview(handle)

        NSLayoutConstraint.activate([
            handle.widthAnchor.constraint(equalToConstant: handleSize.width),
            handle.heightAnchor.constraint(equalToConstant: handleSize.height),
            handle.centerXAnchor.constraint(equalTo: handleContainer.centerXAnchor),
            handle.topAnchor.constraint(equalTo: handleContainer.topAnchor, constant: handleInsideMargin),
            handle.bottomAnchor.constraint(equalTo: handleContainer.bottomAnchor, constant: -handleInsideMargin),
        ])

        // Need to set horizontal margins explicitly because they can't be inherited from the parent.
        let hMargin = OWSTableViewController2.cellHInnerMargin
        stickerPickerView.directionalLayoutMargins = .init(margin: hMargin)
        stickerPickerView.directionalLayoutMargins.top = 8
        searchBar.directionalLayoutMargins = .init(margin: hMargin)
        let stackView = UIStackView(arrangedSubviews: [handleContainer, searchBar, stickerPickerView])
        stackView.axis = .vertical
        stackView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stackView)
        NSLayoutConstraint.activate([
            stackView.topAnchor.constraint(equalTo: contentView.topAnchor),
            stackView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            stackView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])

        // Pan gesture for growing sticker keyboard
        let panGesture = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        panGesture.delegate = self
        self.addGestureRecognizer(panGesture)
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func willPresent() {
        super.willPresent()
        stickerPickerView.willBePresented()
    }

    override func wasPresented() {
        super.wasPresented()
        stickerPickerView.wasPresented()
    }

    override func willDismiss() {
        searchBar.isHidden = true
        searchBar.alpha = 0
        super.willDismiss()
    }

    // MARK: StickerPickerViewDelegate

    func presentManageStickersView(for stickerPickerView: StickerPickerView) {
        delegate?.stickerKeyboardDidRequestPresentManageStickersView(self)
    }

    func didSelectSticker(_ stickerMetadata: any StickerMetadata) {
        delegate?.stickerKeyboard(self, didSelect: stickerMetadata)
        collapse()
    }

    func select(page: StickerPickerPage, bouncingSticker: StickerInfo? = nil) {
        stickerPickerView.select(page: page, bouncingSticker: bouncingSticker)
    }

    // MARK: - StickerPickerContextMenuDelegate

    func viewStickerPack(_ stickerPackInfo: StickerPackInfo) {
        delegate?.viewStickerPack(stickerPackInfo)
    }

    func stickerFavoriteDidChange(_ stickerInfo: StickerInfo, change: StickerFavoriteChange) {
        delegate?.stickerFavoriteDidChange(stickerInfo, change: change)
    }

    func sendSticker(_ stickerMetadata: any StickerMetadata) {
        delegate?.sendSticker(stickerMetadata)
        collapse()
    }

    func queueStickerPackForSending(_ stickerPackInfo: StickerPackInfo) {
        delegate?.queueStickerPackForSending(stickerPackInfo)
    }

    /// The expanded height to restore once a sticker's context menu closes.
    private var heightBeforeContextMenu: CGFloat?

    func stickerContextMenuWillDisplay() {
        // Collapse an expanded keyboard so the context menu has room above it.
        let minHeight = minHeight()
        guard minHeight > 0, heightConstraint.constant > minHeight else { return }
        heightBeforeContextMenu = heightConstraint.constant
        animateHeightChange(to: minHeight)
    }

    func stickerContextMenuWillEnd() {
        guard let heightBeforeContextMenu else { return }
        self.heightBeforeContextMenu = nil
        animateHeightChange(to: heightBeforeContextMenu)
    }

    private func collapse() {
        heightBeforeContextMenu = nil
        let minHeight = minHeight()
        guard minHeight > 0, heightConstraint.constant > minHeight else { return }
        animateHeightChange(to: minHeight)
    }

    private func animateHeightChange(to height: CGFloat) {
        heightConstraint.constant = height
        UIView.animate(
            withDuration: 0.35,
            delay: 0,
            usingSpringWithDamping: 1,
            initialSpringVelocity: 0,
            options: [.beginFromCurrentState, .allowUserInteraction],
        ) {
            self.window?.layoutIfNeeded()
            self.delegate?.stickerKeyboardDidChangeHeight()
        }
    }

    // MARK: - Growing keyboard

    private var pendingPanAction: PanAction?

    // Requires the scroll views inside the sticker keyboard to ignore
    // scrolling until we've handled the pan gesture.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer,
    ) -> Bool {
        guard let scrollView = otherGestureRecognizer.view as? UIScrollView else { return false }
        return otherGestureRecognizer === scrollView.panGestureRecognizer
            && scrollView.isDescendant(of: self)
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        pendingPanAction = panAction(for: pan)
        return pendingPanAction != nil
    }

    func maxHeight() -> CGFloat {
        guard let window else { return heightConstraint.constant }
        return window.bounds.height * 2 / 3
    }

    func minHeight() -> CGFloat {
        return regularHeight ?? 0
    }

    private enum PanAction {
        case expand
        case collapse
        case showSearch
        case hideSearch
    }

    private func panAction(for sender: UIPanGestureRecognizer) -> PanAction? {
        let velocity = sender.velocity(in: self)

        guard abs(velocity.y) > abs(velocity.x) else {
            // Ignore horizontal scrolling and leave it for the paging view.
            return nil
        }

        let isExpanded = heightConstraint.constant >= maxHeight()
        if velocity.y < 0 {
            // Dragging up. Let gesture fallthrough if we're already at the top.
            // Or if the search bar is visible, so we can hide it.
            if !searchBar.isHidden {
                return .hideSearch
            }

            return isExpanded ? nil : .expand
        }

        // Dragging down. Require user to be scrolled to the top before accepting the gesture.
        guard stickerPickerView.currentCollectionIsScrolledToTop else { return nil }
        if isExpanded {
            return searchBar.isHidden ? .showSearch : .collapse
        }
        return searchBar.isHidden ? .showSearch : nil
    }

    @objc
    private func handlePan(_ sender: UIPanGestureRecognizer) {
        guard sender.state == .began else { return }
        guard let action = pendingPanAction else { return }

        switch action {
        case .expand:
            heightConstraint.constant = maxHeight()
        case .collapse:
            heightConstraint.constant = minHeight()
        case .showSearch, .hideSearch:
            break
        }

        UIView.animate(
            withDuration: 0.35,
            delay: 0,
            usingSpringWithDamping: 1,
            initialSpringVelocity: 0,
            options: [.beginFromCurrentState, .allowUserInteraction],
        ) {
            switch action {
            case .expand, .collapse:
                break
            case .showSearch:
                self.searchBar.isHidden = false
                self.searchBar.alpha = 1
            case .hideSearch:
                self.searchBar.isHidden = true
                self.searchBar.alpha = 0
            }
            self.window?.layoutIfNeeded()
            self.delegate?.stickerKeyboardDidChangeHeight()
        }
    }

    // MARK: - UISearchBarDelegate

    func searchBarShouldBeginEditing(_: UISearchBar) -> Bool {
        delegate?.didTapSearchStickerKeyboard()

        // Don't focus the search bar.
        // The sheet will open with its own search bar focused.
        return false
    }
}
