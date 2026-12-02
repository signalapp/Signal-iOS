//
// Copyright 2021 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import SignalUI

class SoundAndNotificationsSettingsViewController: OWSTableViewController2 {
    private let db = DependenciesBridge.shared.db
    private let notificationPreferencesManager = DependenciesBridge.shared.notificationPreferencesManager
    private let unreadReminderManager = DependenciesBridge.shared.unreadReminderManager

    let threadViewModel: ThreadViewModel
    init(threadViewModel: ThreadViewModel) {
        self.threadViewModel = threadViewModel
    }

    private lazy var muteContextButton = ContextMenuButton(empty: ())

    override func viewDidLoad() {
        super.viewDidLoad()

        title = OWSLocalizedString(
            "SOUND_AND_NOTIFICATION_SETTINGS",
            comment: "table cell label in conversation settings",
        )

        updateTableContents()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)

        updateTableContents()
    }

    func updateTableContents() {
        let contents = OWSTableContents()

        let section = OWSTableSection()

        section.add(OWSTableItem(
            customCellBlock: { [weak self] in
                guard let self else {
                    owsFailDebug("Missing self")
                    return OWSTableItem.newCell()
                }

                let sound = Sounds.notificationSoundWithSneakyTransaction(forThreadUniqueId: self.threadViewModel.threadRecord.uniqueId)
                let cell = OWSTableItem.buildCell(
                    icon: .chatSettingsMessageSound,
                    itemName: OWSLocalizedString(
                        "SETTINGS_ITEM_NOTIFICATION_SOUND",
                        comment: "Label for settings view that allows user to change the notification sound.",
                    ),
                    accessoryText: sound.displayName,
                    accessoryType: .disclosureIndicator,
                )
                cell.accessibilityIdentifier = UIView.accessibilityIdentifier(in: self, name: "notifications")
                return cell
            },
            actionBlock: { [weak self] in
                self?.showSoundSettingsView()
            },
        ))

        section.add(OWSTableItem(customCellBlock: { [weak self] in
            guard let self else {
                owsFailDebug("Missing self")
                return OWSTableItem.newCell()
            }

            var muteStatus = OWSLocalizedString(
                "CONVERSATION_SETTINGS_MUTE_NOT_MUTED",
                comment: "Indicates that the current thread is not muted.",
            )

            let now = Date()

            if self.threadViewModel.mutedUntilTimestamp == TSThread.alwaysMutedTimestamp {
                muteStatus = OWSLocalizedString(
                    "CONVERSATION_SETTINGS_MUTED_ALWAYS",
                    comment: "Indicates that this thread is muted forever.",
                )
            } else if let mutedUntilDate = self.threadViewModel.mutedUntilDate, mutedUntilDate > now {
                let calendar = Calendar.current
                let muteUntilComponents = calendar.dateComponents([.year, .month, .day], from: mutedUntilDate)
                let nowComponents = calendar.dateComponents([.year, .month, .day], from: now)
                let dateFormatter = DateFormatter()
                if
                    nowComponents.year != muteUntilComponents.year
                    || nowComponents.month != muteUntilComponents.month
                    || nowComponents.day != muteUntilComponents.day
                {

                    dateFormatter.dateStyle = .short
                    dateFormatter.timeStyle = .short
                } else {
                    dateFormatter.dateStyle = .none
                    dateFormatter.timeStyle = .short
                }

                let formatString = OWSLocalizedString(
                    "CONVERSATION_SETTINGS_MUTED_UNTIL_FORMAT",
                    comment: "Indicates that this thread is muted until a given date or time. Embeds {{The date or time which the thread is muted until}}.",
                )
                muteStatus = String.nonPluralLocalizedStringWithFormat(
                    formatString,
                    dateFormatter.string(from: mutedUntilDate),
                )
            }

            let cell = OWSTableItem.buildCell(
                icon: .chatSettingsMute,
                itemName: OWSLocalizedString(
                    "CONVERSATION_SETTINGS_MUTE_LABEL",
                    comment: "label for 'mute thread' cell in conversation settings",
                ),
                accessoryText: muteStatus,
                accessoryType: .disclosureIndicator,
            )

            // I wasn't able to get the button to present context menu by
            // invoking `sendActions(for:)`. Therefore the button is sized
            // to take the entire cell.
            muteContextButton.backgroundColor = .clear
            muteContextButton.menu = ConversationSettingsViewController.muteUnmuteMenu(
                for: threadViewModel,
                from: self,
                actionExecuted: { [weak self] in
                    self?.updateTableContents()
                },
            )
            cell.contentView.addSubview(muteContextButton)
            muteContextButton.autoPinEdgesToSuperviewEdges()

            // Select / deselect row.
            muteContextButton.addAction(UIAction(handler: { [weak self, weak cell] _ in
                guard let self, let cell else { return }
                self.tableView.selectRow(at: self.tableView.indexPath(for: cell)!, animated: true, scrollPosition: .none)
            }), for: .touchDown)
            muteContextButton.addAction(UIAction(handler: { [weak self, weak cell] _ in
                guard let self, let cell else { return }
                self.tableView.deselectRow(at: self.tableView.indexPath(for: cell)!, animated: true)
            }), for: [.touchUpInside, .touchUpOutside, .touchDragExit, .touchCancel])

            cell.accessibilityIdentifier = UIView.accessibilityIdentifier(in: self, name: "mute")

            return cell
        }))

        section.add(OWSTableItem(
            customCellBlock: { [weak self] in
                guard let self else {
                    return OWSTableItem.newCell()
                }

                let cell = OWSTableItem.buildCell(
                    icon: .settingsNotifications,
                    itemName: NotificationSettingsWhileMutedViewController.titleString,
                    accessoryText: self.db.read { tx in
                        self.notificationPreferencesManager.whileMutedEnabledString(
                            thread: self.threadViewModel.threadRecord,
                            tx: tx,
                        )
                    },
                    accessoryType: .disclosureIndicator,
                )

                return cell
            },
            actionBlock: { [weak self] in
                guard let self else { return }
                let vc = NotificationSettingsWhileMutedViewController(thread: self.threadViewModel.threadRecord)
                self.navigationController?.pushViewController(vc, animated: true)
            },
        ))

        contents.add(section)

        let thread = threadViewModel.threadRecord
        if !thread.isNoteToSelf, !thread.isReleaseNotesThread {
            contents.add(buildUnreadRemindersSection())
        }

        self.contents = contents
    }

    private func buildUnreadRemindersSection() -> OWSTableSection {
        let thread = threadViewModel.threadRecord
        let section = OWSTableSection()
        section.footerTitle = OWSLocalizedString(
            "SETTINGS_NOTIFICATIONS_UNREAD_REMINDERS_CHAT_FOOTER",
            comment: "Explanation for the switch controlling whether reminders about unread messages are shown in this chat while it is muted.",
        )
        section.add(.switch(
            withText: NotificationPreferencesManager.unreadRemindersTitle,
            image: UIImage(resource: .chatBadge).withTintColor(.Signal.label, renderingMode: .alwaysOriginal),
            isOn: { [db, notificationPreferencesManager] in
                db.read { tx in
                    notificationPreferencesManager.showUnreadReminders(thread: thread, tx: tx)
                }
            },
            actionBlock: { [db, unreadReminderManager] uiSwitch in
                db.write { tx in
                    unreadReminderManager.setShowUnreadReminders(
                        uiSwitch.isOn,
                        thread: thread,
                        updateStorageService: true,
                        tx: tx,
                    )
                }
            },
        ))
        return section
    }

    func showSoundSettingsView() {
        let vc = NotificationSettingsSoundViewController(thread: threadViewModel.threadRecord) { [weak self] in
            self?.updateTableContents()
        }
        presentFormSheet(OWSNavigationController(rootViewController: vc), animated: true)
    }
}
