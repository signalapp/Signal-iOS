//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Combine
import SignalServiceKit

/// Equivalent of ``NavStackSheetViewController`` for table content.
open class NavTableSheetViewController: OWSTableViewController2, SheetNavigationPage {

    // MARK: - Properties

    private var contentSizeSubscription: AnyCancellable?
    private var previousSheetHeight: CGFloat?

    open var prefersNavigationBarHidden: Bool { false }

    // This exists to support being pushed in a non-sheet nav stack for views
    // that are used in multiple contexts.
    private var isInSheet = false

    // MARK: - Layout

    override open func viewDidLoad() {
        isInSheet = navigationController is SheetNavigationController

        if #available(iOS 26, *), isInSheet {
            backgroundStyle = .none
        }

        super.viewDidLoad()

        guard isInSheet else { return }

        if prefersNavigationBarHidden {
            tableView.contentInset.top = InteractiveSheetViewController.Constants.handleHeight
        }

        contentSizeSubscription = tableView
            .publisher(for: \.contentSize)
            .removeDuplicates()
            .sink { [weak self] _ in
                self?.reloadSheetHeight()
            }
    }

    override open func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        // The detent is computed before the table has been laid out.
        // Reload after the current layout pass has completed.
        reloadSheetHeight()
    }

    override open func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        guard isInSheet else { return }

        if tableView.contentInset.bottom == 0 {
            // Without a bottom footer, tables already have a bunch of extra
            // space at the bottom that we can extend into the safe area.
            tableView.contentInset.bottom = -view.safeAreaInsets.bottom
        }

        let sheetHeight = customSheetHeight()
        if sheetHeight != previousSheetHeight {
            previousSheetHeight = sheetHeight
            reloadSheetHeight()
        }
    }

    // MARK: - Sheet height

    open func customSheetHeight() -> CGFloat {
        // Having a `topHeader` makes the table view no longer extend below the
        // nav bar (top safe area).
        max(view.safeAreaInsets.top, tableView.frame.minY)
            + tableView.contentInset.top
            + tableView.contentSize.height
            + tableView.contentInset.bottom
    }
}
