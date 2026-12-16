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

    /// The sticker keyboard is being resized.
    func stickerKeyboardDidPan(toHeight height: CGFloat, startHeight: CGFloat)

    /// The drag ended and the keyboard is animating to `height`.
    func stickerKeyboardWillSettle(toHeight height: CGFloat)

    /// The settle animation finished. The real keyboard frame can now be updated.
    func stickerKeyboardDidSettle()

    func didTapSearchStickerKeyboard()
}

class StickerKeyboard: CustomKeyboard, StickerPickerViewDelegate, ToastPresenter, UIGestureRecognizerDelegate, UISearchBarDelegate {

    weak var delegate: StickerKeyboardDelegate?

    private let handle = UIVisualEffectView()
    private let handleContainer = UIView()

    private let searchBarSpacer = UIView()

    private static var handleContainerHeight: CGFloat {
        InteractiveSheetViewController.Constants.handleSize.height
            + 2 * InteractiveSheetViewController.Constants.handleInsideMargin
    }

    private lazy var stickerPickerView = StickerPickerView(delegate: self, contextMenuActions: .all, toastPresenter: self)

    private lazy var toastViewController = ToastViewController(avoidsKeyboard: false)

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

        // Grabber handle

        updateHandleEffect()
        let handleSize = InteractiveSheetViewController.Constants.handleSize
        let handleInsideMargin = InteractiveSheetViewController.Constants.handleInsideMargin
        handle.layer.cornerRadius = handleSize.height / 2
        handle.clipsToBounds = true
        handle.translatesAutoresizingMaskIntoConstraints = false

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
        searchBar.directionalLayoutMargins = .init(margin: hMargin)

        searchBarSpacer.translatesAutoresizingMaskIntoConstraints = false
        searchBarSpacer.heightAnchor.constraint(equalToConstant: Self.handleContainerHeight).isActive = true

        let stackView = UIStackView(arrangedSubviews: [searchBarSpacer, searchBar, stickerPickerView])
        stackView.axis = .vertical
        stackView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stackView)

        handleContainer.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(handleContainer)

        NSLayoutConstraint.activate([
            stackView.topAnchor.constraint(equalTo: contentView.topAnchor),
            stackView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            stackView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            handleContainer.topAnchor.constraint(equalTo: contentView.topAnchor),
            handleContainer.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            handleContainer.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
        ])

        setSearchBarVisible(false)

        // Pan gesture for growing sticker keyboard
        let panGesture = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        panGesture.delegate = self
        self.addGestureRecognizer(panGesture)
    }

    private func updateHandleEffect() {
        let isDark = traitCollection.userInterfaceStyle == .dark
        handle.effect = UIBlurEffect(
            style: isDark ? .systemUltraThinMaterialLight : .systemUltraThinMaterialDark,
        )
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)

        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            updateHandleEffect()
        }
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
        setSearchBarVisible(false)
        super.willDismiss()
    }

    private func setSearchBarVisible(_ isVisible: Bool) {
        searchBarSpacer.isHidden = !isVisible
        searchBar.isHidden = !isVisible
        searchBar.alpha = isVisible ? 1 : 0

        // If search bar is visible, we've already considered the
        // handleContainerHeight and don't need to add it again.
        stickerPickerView.directionalLayoutMargins.top = isVisible ? 8 : Self.handleContainerHeight + 8
    }

    // MARK: ToastPresenter

    // Sticker toasts go inside the keyboard rather than in the toast window
    func presentToast(_ toast: Toast) {
        toastViewController.presentToast(toast, in: self)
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

    var isExpanded: Bool {
        let minHeight = minHeight()
        return minHeight > 0 && heightConstraint.constant > minHeight
    }

    func collapse(completion: (() -> Void)? = nil) {
        heightBeforeContextMenu = nil
        guard isExpanded else {
            completion?()
            return
        }
        animateHeightChange(to: minHeight(), completion: completion)
    }

    private func animateHeightChange(to height: CGFloat, completion: (() -> Void)? = nil) {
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
        } completion: { _ in
            completion?()
        }
    }

    // MARK: - Growing keyboard

    private var pendingPanAction: PanAction?
    private var panStartHeight: CGFloat = 0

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
        case resize
        case showSearch
        case hideSearch
    }

    private func panAction(for sender: UIPanGestureRecognizer) -> PanAction? {
        if panIsOnGrabber(sender) {
            return .resize
        }

        let velocity = sender.velocity(in: self)

        guard abs(velocity.y) > abs(velocity.x) else {
            // Ignore horizontal scrolling and leave it for the paging view.
            return nil
        }

        if velocity.y < 0 {
            // Dragging up on the non-grabber area. Let gesture fallthrough if we're already at the top.
            // Or if the search bar is visible, hide it.
            if !searchBar.isHidden {
                return .hideSearch
            }
            return nil
        }

        // Dragging down on the non-grabber area. Require user to be scrolled to the top before showing the search bar.
        guard stickerPickerView.currentCollectionIsScrolledToTop else { return nil }
        return searchBar.isHidden ? .showSearch : nil
    }

    private func panIsOnGrabber(_ sender: UIPanGestureRecognizer) -> Bool {
        // Current location of the finger minus how far its panned tells
        // us if the pan started in the vicinity of the grabber.
        let location = sender.location(in: handleContainer)
        let translation = sender.translation(in: handleContainer)
        let startPoint = CGPoint(
            x: location.x - translation.x,
            y: location.y - translation.y,
        )

        // Some vertical leeway for grabbing to make it easier.
        let grabberVerticalPadding: CGFloat = 12
        let grabbableArea = handleContainer.bounds.insetBy(dx: 0, dy: -grabberVerticalPadding)
        return grabbableArea.contains(startPoint)
    }

    private func heightWithResistance(_ proposedHeight: CGFloat) -> CGFloat {
        let resistanceDivisor: CGFloat = 3
        let minHeight = minHeight()
        let maxHeight = maxHeight()

        if proposedHeight > maxHeight {
            return maxHeight + (proposedHeight - maxHeight) / resistanceDivisor
        }
        if proposedHeight < minHeight {
            return minHeight - (minHeight - proposedHeight) / resistanceDivisor
        }
        return proposedHeight
    }

    private func handleResize(_ sender: UIPanGestureRecognizer) {
        switch sender.state {
        case .began:
            panStartHeight = heightConstraint.constant
            fallthrough
        case .changed:
            let proposedHeight = panStartHeight - sender.translation(in: self).y
            heightConstraint.constant = heightWithResistance(proposedHeight)
            delegate?.stickerKeyboardDidPan(toHeight: heightConstraint.constant, startHeight: panStartHeight)
        case .ended, .cancelled, .failed:
            let currentHeight = heightConstraint.constant
            let finalHeight: CGFloat
            if currentHeight >= maxHeight() {
                finalHeight = maxHeight()
            } else if currentHeight <= minHeight() {
                finalHeight = minHeight()
            } else {
                let velocity = sender.velocity(in: self).y
                finalHeight = velocity < 0 ? maxHeight() : minHeight()
            }
            heightConstraint.constant = finalHeight

            UIView.animate(
                withDuration: 0.35,
                delay: 0,
                usingSpringWithDamping: 1,
                initialSpringVelocity: 0,
                options: [.beginFromCurrentState, .allowUserInteraction],
            ) {
                self.delegate?.stickerKeyboardWillSettle(toHeight: finalHeight)
                self.window?.layoutIfNeeded()
            } completion: { _ in
                self.delegate?.stickerKeyboardDidSettle()
            }
        default:
            break
        }
    }

    @objc
    private func handlePan(_ sender: UIPanGestureRecognizer) {
        guard let action = pendingPanAction else { return }

        switch action {
        case .resize:
            handleResize(sender)
            return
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
            case .resize:
                break
            case .showSearch:
                self.setSearchBarVisible(true)
            case .hideSearch:
                self.setSearchBarVisible(false)
            }
            self.window?.layoutIfNeeded()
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
