//
// Copyright 2024 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import SignalUI

class ContactNoteSheet: NavTableSheetViewController, TextViewWithPlaceholderDelegate {
    struct Context {
        let db: any DB
        let recipientStore: RecipientStore
        let nicknameManager: any NicknameManager
    }

    private let thread: TSContactThread
    private let context: Context

    private weak var fromViewController: UIViewController?

    func present(from viewController: UIViewController) {
        fromViewController = viewController
        viewController.present(self.wrappedInSheet(), animated: true)
    }

    private func didTapEdit() {
        let nicknameEditor: NicknameEditorViewController? = self.context.db.read { tx in
            NicknameEditorViewController.create(
                for: self.thread.contactAddress,
                context: .init(
                    db: self.context.db,
                    nicknameManager: self.context.nicknameManager,
                ),
                tx: tx,
            )
        }
        guard let nicknameEditor else { return }
        let navigationController = OWSNavigationController(rootViewController: nicknameEditor)

        self.dismiss(animated: true) { [weak fromViewController = self.fromViewController] in
            fromViewController?.presentFormSheet(navigationController, animated: true)
        }
    }

    private let noteTextView: TextViewWithPlaceholder = {
        let textView = TextViewWithPlaceholder()
        textView.isEditable = false
        textView.linkTextAttributes = [
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
        return textView
    }()

    init(thread: TSContactThread, context: Context) {
        self.thread = thread
        self.context = context
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = OWSLocalizedString(
            "CONTACT_NOTE_TITLE",
            comment: "Title for a view showing the note that has been set for a profile.",
        )
        navigationItem.rightBarButtonItem = .systemItem(.edit) { [weak self] in
            self?.didTapEdit()
        }

        setContents(tableContents())
    }

    private func tableContents() -> OWSTableContents {
        let note: String? = self.context.db.read { tx in
            guard
                let recipient = self.context.recipientStore.fetchRecipient(
                    address: self.thread.contactAddress,
                    tx: tx,
                ),
                let nicknameRecord = self.context.nicknameManager.fetchNickname(
                    for: recipient,
                    tx: tx,
                )
            else { return nil }
            return nicknameRecord.note
        }

        self.noteTextView.text = note

        let section = OWSTableSection(
            items: [
                self.textViewItem(
                    self.noteTextView,
                    dataDetectorTypes: .all,
                ),
            ],
        )

        return OWSTableContents(sections: [section])
    }
}
