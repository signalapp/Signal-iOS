//
// Copyright 2020 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import SafariServices
import SignalServiceKit
import SignalUI
import UIKit

extension ConversationSettingsViewController {

    // MARK: - Helpers

    private var iconSpacingSmall: CGFloat {
        return ContactCellView.avatarTextHSpacing
    }

    private var iconSpacingLarge: CGFloat {
        return OWSTableItem.iconSpacing
    }

    private var isContactThread: Bool {
        return !thread.isGroupThread
    }

    // MARK: - Table

    func updateTableContents(shouldReload: Bool = true) {
        let contents = OWSTableContents()

        let isNoteToSelf = thread.isNoteToSelf

        let mainSection = OWSTableSection()

        let firstSection: OWSTableSection
        if thread.isReleaseNotesThread {
            firstSection = createReleaseNoteSection()
            contents.add(firstSection)
        } else if let callDetailsSection = createCallSection() {
            firstSection = callDetailsSection
            contents.add(callDetailsSection)
        } else {
            firstSection = mainSection
        }

        let header = buildMainHeader()
        firstSection.customHeaderView = header

        // Main section.
        addDisappearingMessagesItemIfNecessary(to: mainSection)
        addNicknameItemIfNecessary(to: mainSection)
        addColorAndWallpaperSettingsItemIfNecessary(to: mainSection)
        if !isNoteToSelf { addSoundAndNotificationSettingsItem(to: mainSection) }
        addSafetyNumberItemIfNecessary(to: mainSection)

        contents.add(mainSection)

        // Middle sections
        addSystemContactSectionIfNecessary(to: contents)
        addAllMediaSectionIfNecessary(to: contents)
        addBadgesItemIfNecessary(to: contents)

        // Group sections
        if thread.shouldShowAsDeletedTombstone {
            buildTerminatedGroupSettingsSection(contents: contents)
        } else if let groupModel = currentGroupModel, !groupModel.isPlaceholder {
            contents.add(buildGroupMembershipSection(groupModel: groupModel, sectionIndex: contents.sections.count))

            if let groupModelV2 = groupModel as? TSGroupModelV2 {
                if groupModelV2.isTerminated {
                    buildTerminatedGroupSettingsSection(contents: contents)
                } else {
                    buildGroupSettingsSection(groupModelV2: groupModelV2, contents: contents)
                }
            }
        } else if isContactThread, hasGroupThreads, !isNoteToSelf {
            contents.add(buildMutualGroupsSection(sectionIndex: contents.sections.count))
        }

        // Bottom sections
        if
            !isNoteToSelf,
            !thread.isGroupV1Thread,
            !thread.isReleaseNotesThread
        {
            contents.add(buildBlockAndLeaveSection())
        }

        if
            let groupModelV2 = currentGroupModel as? TSGroupModelV2,
            groupModelV2.groupMembership.isLocalUserFullMemberAndAdministrator,
            !groupModelV2.isTerminated
        {
            contents.add(buildEndGroupSection())
        }

        if thread.isReleaseNotesThread {
            let helpSection = buildHelpSettingsSection()
            contents.add(helpSection)

            let donateSection = buildDonateSettingsSection()
            contents.add(donateSection)

            contents.add(buildBlockAndLeaveSection())
        }

        if DebugFlags.internalSettings {
            contents.add(buildInternalSection())
        }

        let emptySection = OWSTableSection()
        emptySection.customFooterHeight = 24
        contents.add(emptySection)

        let setContents = {
            self.setContents(contents, shouldReload: shouldReload)
        }

        if shouldReload {
            // This DispatchQueue.main.async remedies an issue (worsened on iOS 26)
            // where the contents of custom cells would grow from the corner during
            // transition animations.
            DispatchQueue.main.async(setContents)
        } else {
            setContents()
        }
    }

    func createReleaseNoteSection() -> OWSTableSection {
        func descriptionLine(icon: ThemeIcon, text: String) -> UIStackView {
            let stackView = UIStackView()
            stackView.axis = .horizontal
            stackView.spacing = 12
            stackView.alignment = .center

            let iconImage = Theme.iconImage(icon)
            let iconSize: CGFloat = 20
            let imageView = UIImageView(image: iconImage)
            imageView.contentMode = .scaleAspectFit
            imageView.tintColor = .Signal.label
            imageView.autoSetDimensions(to: .square(iconSize))
            stackView.addArrangedSubview(imageView)

            let label = UILabel()
            label.textAlignment = .natural
            label.numberOfLines = 0
            label.font = .dynamicTypeSubheadline
            label.text = text
            label.textColor = UIColor.Signal.label
            label.lineBreakMode = .byWordWrapping
            stackView.addArrangedSubview(label)

            return stackView
        }

        let section = OWSTableSection()
        section.add(.init(
            customCellBlock: {
                let cell = OWSTableItem.newCell()
                cell.isUserInteractionEnabled = false
                let outerStackView = UIStackView()
                outerStackView.axis = .vertical
                outerStackView.spacing = 12

                let firstDescription = descriptionLine(
                    icon: ThemeIcon.officialNoColor,
                    text: OWSLocalizedString(
                        "RELEASE_NOTES_SETTINGS_DESCRIPTION_ONLY_OFFICAL_CHAT",
                        comment: "Settings description label for the release notes thread telling a user this is the only official chat",
                    ),
                )

                let secondDescription = descriptionLine(
                    icon: ThemeIcon.settingsNotifications,
                    text: OWSLocalizedString(
                        "RELEASE_NOTES_DESCRIPTION_KEEP_UPDATED",
                        comment: "Settings description label for the release notes thread telling a user to keep up to date",
                    ),
                )
                outerStackView.addArrangedSubviews([firstDescription, secondDescription])
                cell.contentView.addSubview(outerStackView)
                outerStackView.autoPinEdgesToSuperviewMargins()
                return cell
            },
        ))
        return section
    }

    // MARK: Calls section

    private func createCallSection() -> OWSTableSection? {
        return Self.createCallHistorySection(
            callRecords: callRecords,
            callExpirations: callExpirations,
        )
    }

    static func createCallHistorySection(
        callRecords: [CallRecord],
        callExpirations: [CallRecord.ID: CallExpiration],
    ) -> OWSTableSection? {
        guard let callRecord = callRecords.first else {
            return nil
        }

        let section = OWSTableSection()

        let stackView = UIStackView()
        stackView.axis = .vertical
        stackView.spacing = 8

        let dateLabel = UILabel()
        dateLabel.font = .dynamicTypeBody
        dateLabel.textColor = .Signal.label
        // We always want to show the absolute date with year
        dateLabel.text = DateUtil.formatOldDate(callRecord.callBeganDate)
        stackView.addArrangedSubview(dateLabel)
        stackView.setCustomSpacing(10, after: dateLabel)

        typealias CallRow = (
            icon: ThemeIcon,
            description: String,
            timestamp: String,
            expiration: CallExpiration?,
        )
        let callRows: [CallRow] = callRecords.map { callRecord in
            let icon: ThemeIcon = {
                switch callRecord.callType {
                case .audioCall:
                    return .phone16
                case .adHocCall, .groupCall, .videoCall:
                    return .video16
                }
            }()

            let description: String = {
                enum CallMedium {
                    case audioCall
                    case videoCall
                }
                let callMedium: CallMedium
                switch callRecord.callType {
                case .adHocCall:
                    return CallStrings.callLink
                case .audioCall:
                    callMedium = .audioCall
                case .groupCall, .videoCall:
                    callMedium = .videoCall
                }
                if callRecord.callStatus.isMissedCall {
                    switch callMedium {
                    case .audioCall:
                        return OWSLocalizedString(
                            "CONVERSATION_SETTINGS_CALL_DETAILS_MISSED_VOICE_CALL",
                            comment: "A label indicating that a call was an missed voice call",
                        )
                    case .videoCall:
                        return OWSLocalizedString(
                            "CONVERSATION_SETTINGS_CALL_DETAILS_MISSED_VIDEO_CALL",
                            comment: "A label indicating that a call was an missed video call",
                        )
                    }
                }
                switch callRecord.callDirection {
                case .outgoing:
                    switch callMedium {
                    case .audioCall:
                        return OWSLocalizedString(
                            "CONVERSATION_SETTINGS_CALL_DETAILS_OUTGOING_VOICE_CALL",
                            comment: "A label indicating that a call was an outgoing voice call",
                        )
                    case .videoCall:
                        return OWSLocalizedString(
                            "CONVERSATION_SETTINGS_CALL_DETAILS_OUTGOING_VIDEO_CALL",
                            comment: "A label indicating that a call was an outgoing video call",
                        )
                    }
                case .incoming:
                    switch callMedium {
                    case .audioCall:
                        return OWSLocalizedString(
                            "CONVERSATION_SETTINGS_CALL_DETAILS_INCOMING_VOICE_CALL",
                            comment: "A label indicating that a call was an incoming voice call",
                        )
                    case .videoCall:
                        return OWSLocalizedString(
                            "CONVERSATION_SETTINGS_CALL_DETAILS_INCOMING_VIDEO_CALL",
                            comment: "A label indicating that a call was an incoming video call",
                        )
                    }
                }
            }()

            let timestamp = DateUtil.formatDateAsTime(callRecord.callBeganDate)
            let expiration = callExpirations[callRecord.id]

            return (icon, description, timestamp, expiration)
        }

        for callRow in callRows {
            stackView.addArrangedSubview({
                let hStack = UIStackView()
                hStack.axis = .horizontal
                hStack.spacing = 6
                hStack.alignment = .center
                hStack.addArrangedSubview(UIImageView.withTemplateIcon(
                    callRow.icon,
                    tintColor: .Signal.label,
                    constrainedTo: .square(16),
                ))
                hStack.tintColor = .Signal.label

                let descriptionLabel = UILabel()
                descriptionLabel.font = .dynamicTypeSubheadline
                descriptionLabel.textColor = .Signal.label
                descriptionLabel.text = callRow.description
                hStack.addArrangedSubview(descriptionLabel)

                if let expiration = callRow.expiration {
                    let timerView = MessageTimerView()
                    timerView.shouldDeactivateConstraints = false
                    timerView.configure(
                        expirationTimestampMs: expiration.expiresAtMs,
                        disappearingMessageInterval: expiration.disappearingMessageInterval,
                        tintColor: .Signal.label,
                    )
                    timerView.autoSetDimensions(to: MessageTimerView.measureSize)
                    hStack.addArrangedSubview(timerView)
                }

                hStack.addArrangedSubview(UIView.hStretchingSpacer())

                let timestampLabel = UILabel()
                timestampLabel.font = .dynamicTypeSubheadline
                timestampLabel.textColor = .Signal.secondaryLabel
                timestampLabel.text = callRow.timestamp
                hStack.addArrangedSubview(timestampLabel)

                return hStack
            }())
        }

        section.add(.init(customCellBlock: {
            let cell = OWSTableItem.newCell()
            cell.contentView.addSubview(stackView)
            stackView.autoPinEdgesToSuperviewMargins()
            return cell
        }))

        return section
    }

    // MARK: Middle sections

    private func mediaThumbnailButton(referencedAttachment: ReferencedAttachment) -> UIButton {
        let button = UIButton(
            configuration: .plain(),
            primaryAction: UIAction { [weak self] _ in
                self?.showMediaPageView(for: referencedAttachment)
            },
        )
        button.configuration?.cornerStyle = .fixed
        button.configuration?.background = {
            let imageView = createThumbnailView(for: referencedAttachment)
            var background = UIBackgroundConfiguration.clear()
            background.customView = imageView
            background.cornerRadius = imageView.layer.cornerRadius
            return background
        }()
        let receivedAtDate: Date? = switch referencedAttachment.reference.owner {
        case .message(let messageSource): Date(millisecondsSince1970: messageSource.receivedAtTimestamp)
        case .storyMessage, .thread: nil
        }
        button.accessibilityLabel = PhotoGridItemType(referencedAttachment: referencedAttachment)
            .accessibilityLabel(creationDate: receivedAtDate)
        return button
    }

    private func addAllMediaSectionIfNecessary(to contents: OWSTableContents) {
        guard !recentMedia.isEmpty else { return }

        let section = OWSTableSection()
        section.headerTitle = OWSLocalizedString(
            "CONVERSATION_SETTINGS_ALL_MEDIA_HEADER",
            comment: "Header title for the section showing all media in conversation settings",
        )

        section.add(.init(
            customCellBlock: { [weak self] in
                let cell = OWSTableItem.newCell()
                guard let self else { return cell }

                let stackView = UIStackView()
                stackView.axis = .horizontal
                stackView.spacing = 5
                cell.contentView.addSubview(stackView)
                stackView.autoPinEdges(toSuperviewMarginsExcludingEdge: .bottom)

                let totalSpacerSize = CGFloat(self.maximumRecentMedia - 1) * stackView.spacing
                let availableWidth = self.tableViewContentWidth - Self.cellHInnerMargin * 2
                let imageWidth = (availableWidth - totalSpacerSize) / CGFloat(self.maximumRecentMedia)

                for referencedAttachment in self.recentMedia {
                    let button = mediaThumbnailButton(referencedAttachment: referencedAttachment)
                    stackView.addArrangedSubview(button)
                    button.autoSetDimensions(to: CGSize(square: imageWidth))
                }

                if self.recentMedia.count < self.maximumRecentMedia {
                    stackView.addArrangedSubview(.hStretchingSpacer())
                    stackView.autoPinEdge(toSuperviewMargin: .bottom)
                } else {
                    let seeAllLabel = UILabel()
                    seeAllLabel.textColor = .Signal.label
                    seeAllLabel.font = OWSTableItem.primaryLabelFont
                    seeAllLabel.text = CommonStrings.seeAllButton

                    seeAllLabel.autoSetDimension(.height, toSize: OWSTableItem.primaryLabelFont.lineHeight)
                    cell.contentView.addSubview(seeAllLabel)
                    seeAllLabel.autoPinEdges(toSuperviewMarginsExcludingEdge: .top)
                    seeAllLabel.autoPinEdge(.top, to: .bottom, of: stackView, withOffset: 14)
                }

                return cell
            },
            actionBlock: { [weak self] in
                self?.showMediaGallery()
            },
        ))

        contents.add(section)
    }

    private func addBadgesItemIfNecessary(to contents: OWSTableContents) {
        guard !thread.isNoteToSelf, isContactThread else { return }
        guard let contactAddress = (thread as? TSContactThread)?.contactAddress else { return }

        let (visibleBadges, shortName) = SSKEnvironment.shared.databaseStorageRef.read { tx -> ([OWSUserProfileBadgeInfo], String) in
            let visibleBadges: [OWSUserProfileBadgeInfo] = {
                let tsAccountManager = DependenciesBridge.shared.tsAccountManager
                guard let localIdentifiers = tsAccountManager.localIdentifiers(tx: tx) else {
                    return []
                }
                let address = OWSUserProfile.internalAddress(for: contactAddress, localIdentifiers: localIdentifiers)
                guard let userProfile = OWSUserProfile.getUserProfile(for: address, tx: tx) else {
                    return []
                }
                return userProfile.visibleBadges
            }()
            let shortName = SSKEnvironment.shared.contactManagerRef.displayName(for: contactAddress, tx: tx).resolvedValue(useShortNameIfAvailable: true)
            return (visibleBadges, shortName)
        }
        guard !visibleBadges.isEmpty else { return }

        availableBadges = visibleBadges
        contents.add(
            .init(
                title: OWSLocalizedString("CONVERSATION_SETTINGS_BADGES_HEADER", comment: "Header title for a contact's badges in conversation settings"),
                items: [
                    OWSTableItem(customCellBlock: { [weak self] in
                        let cell = OWSTableItem.newCell()
                        guard let self else { return cell }
                        let collectionView = BadgeCollectionView(dataSource: self)
                        collectionView.badgeSelectionMode = .detailsSheet(owner: .remote(shortName: shortName))

                        cell.contentView.addSubview(collectionView)
                        collectionView.autoPinEdgesToSuperviewMargins()

                        // Pre-layout the collection view so the UITableView caches the correct resolved
                        // autolayout height.
                        collectionView.layoutIfNeeded()

                        return cell
                    }, actionBlock: nil),
                ],
                footerTitle: OWSLocalizedString("CONVERSATION_SETTINGS_BADGES_FOOTER", comment: "Footer string for a contact's badges in conversation settings"),
            ),
        )
    }

    // MARK: Main section

    private func addSafetyNumberItemIfNecessary(to section: OWSTableSection) {
        guard !thread.isNoteToSelf, !isGroupThread, thread.hasSafetyNumbers() else { return }

        section.add(
            OWSTableItem.disclosureItem(
                icon: .contactInfoSafetyNumber,
                withText: OWSLocalizedString(
                    "VERIFY_PRIVACY",
                    comment: "Label for button or row which allows users to verify the safety number of another user.",
                ),
                actionBlock: { [weak self] in
                    self?.showVerificationView()
                },
            ),
        )
    }

    private func addSystemContactSectionIfNecessary(to contents: OWSTableContents) {
        guard !thread.isNoteToSelf, let contactThread = thread as? TSContactThread else { return }

        let section = OWSTableSection()

        if isSystemContact {
            section.add(
                OWSTableItem.disclosureItem(
                    icon: .contactInfoUserInContacts,
                    withText: OWSLocalizedString(
                        "CONVERSATION_SETTINGS_VIEW_IS_SYSTEM_CONTACT",
                        comment: "Indicates that user is in the system contacts list.",
                    ),
                    actionBlock: { [weak self] in
                        self?.presentCreateOrEditContactViewController(
                            address: contactThread.contactAddress,
                            editImmediately: false,
                        )
                    },
                ),
            )
        } else if contactThread.contactAddress.phoneNumber != nil {
            section.add(
                OWSTableItem.disclosureItem(
                    icon: .contactInfoAddToContacts,
                    withText: OWSLocalizedString(
                        "CONVERSATION_SETTINGS_ADD_TO_SYSTEM_CONTACTS",
                        comment: "button in conversation settings view.",
                    ),
                    actionBlock: { [weak self] in
                        self?.showAddToSystemContactsActionSheet(contactThread: contactThread)
                    },
                ),
            )
        }

        contents.add(section)
    }

    private func addColorAndWallpaperSettingsItemIfNecessary(to section: OWSTableSection) {
        guard !thread.isReleaseNotesThread else { return }

        section.add(OWSTableItem(
            customCellBlock: { [weak self] in
                guard let self else {
                    owsFailDebug("Missing self")
                    return OWSTableItem.newCell()
                }

                let cell = OWSTableItem.buildCell(
                    icon: .chatSettingsWallpaper,
                    itemName: OWSLocalizedString(
                        "SETTINGS_ITEM_COLOR_AND_WALLPAPER",
                        comment: "Label for settings view that allows user to change the chat color and wallpaper.",
                    ),
                    accessoryType: .disclosureIndicator,
                    accessibilityIdentifier: UIView.accessibilityIdentifier(in: self, name: "color_and_wallpaper"),
                )
                return cell
            },
            actionBlock: { [weak self] in
                self?.showColorAndWallpaperSettingsView()
            },
        ))
    }

    private func addSoundAndNotificationSettingsItem(to section: OWSTableSection) {
        section.add(OWSTableItem(
            customCellBlock: { [weak self] in
                guard let self else {
                    owsFailDebug("Missing self")
                    return OWSTableItem.newCell()
                }

                let cell = OWSTableItem.buildCell(
                    icon: .chatSettingsMessageSound,
                    itemName: OWSLocalizedString(
                        "SOUND_AND_NOTIFICATION_SETTINGS",
                        comment: "table cell label in conversation settings",
                    ),
                    accessoryType: .disclosureIndicator,
                    accessibilityIdentifier: UIView.accessibilityIdentifier(in: self, name: "sound_and_notifications"),
                )
                return cell
            },
            actionBlock: { [weak self] in
                self?.showSoundAndNotificationsSettingsView()
            },
        ))
    }

    private func buildDonateSettingsSection() -> OWSTableSection {
        let donateSection = OWSTableSection()
        donateSection.add(OWSTableItem(
            customCellBlock: {
                let cell = OWSTableItem.buildCell(
                    icon: .settingsDonate,
                    itemName: OWSLocalizedString(
                        "SETTINGS_DONATE",
                        comment: "Title for the 'donate to signal' link in settings.",
                    ),
                    accessoryType: .disclosureIndicator,
                )
                return cell
            },
            actionBlock: { [weak self] in
                self?.navigationController?.pushViewController(
                    DonationSettingsViewController(),
                    animated: true,
                )
            },
        ))
        return donateSection
    }

    private func buildHelpSettingsSection() -> OWSTableSection {
        let helpSection = OWSTableSection(title: CommonStrings.help)
        helpSection.add(items: [
            OWSTableItem(
                customCellBlock: {
                    let cell = OWSTableItem.buildCell(
                        icon: .settingsHelp,
                        itemName: OWSLocalizedString(
                            "HELP_SUPPORT_CENTER",
                            comment: "Help item that takes the user to the Signal support website",
                        ),
                        accessoryType: .disclosureIndicator,
                    )
                    return cell
                },
                actionBlock: {
                    let vc = SFSafariViewController(url: URL.Support.generic)
                    self.present(vc, animated: true, completion: nil)
                },
            ),
            OWSTableItem(
                customCellBlock: {
                    let cell = OWSTableItem.buildCell(
                        icon: .settingsInvite,
                        itemName: OWSLocalizedString(
                            "HELP_CONTACT_US",
                            comment: "Help item allowing the user to file a support request",
                        ),
                        accessoryType: .disclosureIndicator,
                    )
                    return cell
                },
                actionBlock: {
                    guard ComposeSupportEmailOperation.canSendEmails else {
                        let localizedSheetTitle = OWSLocalizedString(
                            "EMAIL_SIGNAL_TITLE",
                            comment: "Title for the fallback support sheet if user cannot send email",
                        )
                        let localizedSheetMessage = OWSLocalizedString(
                            "EMAIL_SIGNAL_MESSAGE",
                            comment: "Description for the fallback support sheet if user cannot send email",
                        )
                        let fallbackSheet = ActionSheetController(
                            title: localizedSheetTitle,
                            message: localizedSheetMessage,
                        )
                        let buttonTitle = CommonStrings.okButton
                        fallbackSheet.addAction(ActionSheetAction(title: buttonTitle, style: .default))
                        self.presentActionSheet(fallbackSheet)
                        return
                    }
                    let supportVC = ContactSupportViewController()
                    let navVC = OWSNavigationController(rootViewController: supportVC)
                    self.presentFormSheet(navVC, animated: true)
                },
            ),
        ])
        return helpSection
    }

    private func addDisappearingMessagesItemIfNecessary(to section: OWSTableSection) {
        guard !thread.isReleaseNotesThread, !thread.shouldShowAsDeletedTombstone else { return }

        let canEditConversationAttributes = self.canEditConversationAttributes
        let disappearingMessagesConfiguration = self.disappearingMessagesConfiguration
        let thread = self.thread

        section.add(.init(
            customCellBlock: { [weak self] in
                guard let self else { return UITableViewCell() }
                let cell = OWSTableItem.buildCell(
                    icon: disappearingMessagesConfiguration.isEnabled
                        ? .chatSettingsTimerOn
                        : .chatSettingsTimerOff,
                    itemName: OWSLocalizedString(
                        "DISAPPEARING_MESSAGES",
                        comment: "table cell label in conversation settings",
                    ),
                    accessoryText: disappearingMessagesConfiguration.isEnabled
                        ? DateUtil.formatDuration(seconds: disappearingMessagesConfiguration.durationSeconds, useShortFormat: true)
                        : CommonStrings.switchOff,
                    accessoryAccessibilityLabel: disappearingMessagesConfiguration.isEnabled
                        ? DateUtil.formatDuration(seconds: disappearingMessagesConfiguration.durationSeconds, useShortFormat: false)
                        : nil,
                    accessoryType: .disclosureIndicator,
                    customColor: canEditConversationAttributes && !isTerminatedGroup ? nil : .Signal.secondaryLabel,
                    accessibilityIdentifier: UIView.accessibilityIdentifier(in: self, name: "disappearing_messages"),
                )
                cell.isUserInteractionEnabled = canEditConversationAttributes && !isTerminatedGroup
                return cell
            },
            actionBlock: { [weak self] in
                guard let self else { return }

                DisappearingMessagesTimerSettingsViewController.present(
                    fromViewController: self,
                    initialConfiguration: disappearingMessagesConfiguration,
                    settingsMode: .chat(thread: thread),
                ) { [weak self] configuration in
                    self?.disappearingMessagesConfiguration = configuration
                    self?.updateTableContents()
                    NotificationCenter.default.post(name: ChatListViewController.clearSearch, object: nil)
                }
            },
        ))
    }

    private func addNicknameItemIfNecessary(to section: OWSTableSection) {
        guard
            !self.thread.isNoteToSelf,
            let thread = self.thread as? TSContactThread
        else { return }
        section.add(.item(
            icon: .buttonEdit,
            name: OWSLocalizedString(
                "NICKNAME_BUTTON_TITLE",
                comment: "Title for the table cell in conversation settings for presenting the profile nickname editor.",
            ),
            accessoryType: .disclosureIndicator,
            actionBlock: { [weak self] in
                guard let self else { return }
                let db = DependenciesBridge.shared.db

                let nicknameEditor = db.read { tx in
                    NicknameEditorViewController.create(
                        for: thread.contactAddress,
                        context: .init(
                            db: db,
                            nicknameManager: DependenciesBridge.shared.nicknameManager,
                        ),
                        tx: tx,
                    )
                }
                guard let nicknameEditor else { return }
                let navigationController = OWSNavigationController(rootViewController: nicknameEditor)
                self.presentFormSheet(navigationController, animated: true)
            },
        ))
    }

    // MARK: Bottom sections

    private func buildBlockAndLeaveSection() -> OWSTableSection {
        let section = OWSTableSection()

        if isGroupThread, isLocalUserFullOrInvitedMember, !isTerminatedGroup {
            section.add(OWSTableItem(
                customCellBlock: { [weak self] in
                    guard let self else {
                        owsFailDebug("Missing self")
                        return OWSTableItem.newCell()
                    }

                    return OWSTableItem.buildCell(
                        icon: .groupInfoLeaveGroup,
                        itemName: OWSLocalizedString(
                            "LEAVE_GROUP_ACTION",
                            comment: "table cell label in conversation settings",
                        ),
                        customColor: .Signal.red,
                        accessibilityIdentifier: UIView.accessibilityIdentifier(in: self, name: "leave_group"),
                    )
                },
                actionBlock: { [weak self] in
                    self?.didTapLeaveGroup()
                },
            ))
        }

        if !isTerminatedGroup {
            let isGroup = thread.isGroupThread
            let isBlocked = threadViewModel.isBlocked
            let isReleaseNotes = thread.isReleaseNotesThread
            section.add(OWSTableItem(
                customCellBlock: {
                    let cellTitle: String
                    var customColor: UIColor?
                    if isBlocked {
                        if isGroup {
                            cellTitle = OWSLocalizedString(
                                "CONVERSATION_SETTINGS_UNBLOCK_GROUP",
                                comment: "Label for 'unblock group' action in conversation settings view.",
                            )
                        } else if isReleaseNotes {
                            cellTitle = OWSLocalizedString(
                                "CONVERSATION_SETTINGS_UNBLOCK_RELEASE_NOTES",
                                comment: "Label for 'unblock release notes' action in conversation settings view.",
                            )
                        } else {
                            cellTitle = OWSLocalizedString(
                                "CONVERSATION_SETTINGS_UNBLOCK_USER",
                                comment: "Label for 'unblock user' action in conversation settings view.",
                            )
                        }
                    } else {
                        if isGroup {
                            cellTitle = OWSLocalizedString(
                                "CONVERSATION_SETTINGS_BLOCK_GROUP",
                                comment: "Label for 'block group' action in conversation settings view.",
                            )
                        } else if isReleaseNotes {
                            cellTitle = OWSLocalizedString(
                                "CONVERSATION_SETTINGS_BLOCK_RELEASE_NOTES",
                                comment: "Label for 'block release notes' action in conversation settings view.",
                            )
                        } else {
                            cellTitle = OWSLocalizedString(
                                "CONVERSATION_SETTINGS_BLOCK_USER",
                                comment: "Label for 'block user' action in conversation settings view.",
                            )
                        }
                        customColor = .Signal.red
                    }
                    let cell = OWSTableItem.buildCell(
                        icon: .chatSettingsBlock,
                        itemName: cellTitle,
                        customColor: customColor,
                    )
                    return cell
                },
                actionBlock: { [weak self] in
                    if isBlocked {
                        self?.didTapUnblockThread()
                    } else {
                        self?.didTapBlockThread()
                    }
                },
            ))
        }

        let hasReportedSpam = SSKEnvironment.shared.databaseStorageRef.read { tx in
            return InteractionFinder(threadUniqueId: thread.uniqueId).hasUserReportedSpam(transaction: tx)
        }

        if !hasReportedSpam, !thread.isReleaseNotesThread {
            section.add(OWSTableItem(
                customCellBlock: { [weak self] in
                    guard let self else {
                        owsFailDebug("Missing self")
                        return OWSTableItem.newCell()
                    }

                    return OWSTableItem.buildCell(
                        icon: .spam,
                        itemName: OWSLocalizedString(
                            "CONVERSATION_SETTINGS_REPORT_SPAM",
                            comment: "Label for 'report spam' action in conversation settings view.",
                        ),
                        customColor: .Signal.red,
                        accessibilityIdentifier: UIView.accessibilityIdentifier(in: self, name: "report_spam"),
                    )
                },
                actionBlock: { [weak self] in
                    self?.didTapReportSpam()
                },
            ))
        }

        return section
    }

    private func buildEndGroupSection() -> OWSTableSection {
        let section = OWSTableSection()

        section.add(OWSTableItem(
            customCellBlock: { [weak self] in
                guard let self else {
                    owsFailDebug("Missing self")
                    return OWSTableItem.newCell()
                }

                return OWSTableItem.buildCell(
                    icon: .xCircle,
                    itemName: OWSLocalizedString(
                        "END_GROUP_LABEL",
                        comment: "Label in conversation settings to end a group",
                    ),
                    customColor: .Signal.red,
                    accessibilityIdentifier: UIView.accessibilityIdentifier(in: self, name: "end_group"),
                )
            },
            actionBlock: { [weak self] in
                self?.didTapEndGroup()
            },
        ))

        return section
    }

    private func buildInternalSection() -> OWSTableSection {
        let section = OWSTableSection()

        section.add(OWSTableItem(
            customCellBlock: { [weak self] in
                guard let self else {
                    owsFailDebug("Missing self")
                    return OWSTableItem.newCell()
                }

                return OWSTableItem.buildCell(
                    icon: .settingsAdvanced,
                    itemName: "Internal",
                    accessoryType: .disclosureIndicator,
                    accessibilityIdentifier: UIView.accessibilityIdentifier(in: self, name: "internal"),
                )
            },
            actionBlock: { [weak self] in
                self?.didTapInternalSettings()
            },
        ))

        return section
    }

    // MARK: Group sections

    private func buildGroupMembershipSection(groupModel: TSGroupModel, sectionIndex: Int) -> OWSTableSection {
        let section = OWSTableSection()
        section.separatorInsetLeading = Self.cellHInnerMargin + CGFloat(AvatarBuilder.smallAvatarSizePoints) + ContactCellView.avatarTextHSpacing

        let groupMembership = groupModel.groupMembership

        // "Add Members" cell.
        if canEditConversationMembership, !isTerminatedGroup {
            section.add(OWSTableItem(customCellBlock: { [weak self] in
                guard let self else {
                    owsFailDebug("Missing self")
                    return OWSTableItem.newCell()
                }
                let cell = OWSTableItem.newCell()
                cell.preservesSuperviewLayoutMargins = true
                cell.contentView.preservesSuperviewLayoutMargins = true

                let iconView = OWSTableItem.buildIconInCircleView(
                    icon: .groupInfoAddMembers,
                    iconSize: AvatarBuilder.smallAvatarSizePoints,
                    innerIconSize: 20,
                    iconTintColor: .Signal.label,
                )

                let rowLabel = UILabel()
                rowLabel.text = OWSLocalizedString(
                    "CONVERSATION_SETTINGS_ADD_MEMBERS",
                    comment: "Label for 'add members' button in conversation settings view.",
                )
                rowLabel.textColor = .Signal.label
                rowLabel.font = OWSTableItem.primaryLabelFont
                rowLabel.lineBreakMode = .byTruncatingTail

                let contentRow = UIStackView(arrangedSubviews: [iconView, rowLabel])
                contentRow.spacing = self.iconSpacingSmall

                cell.contentView.addSubview(contentRow)
                contentRow.autoPinWidthToSuperviewMargins()
                contentRow.autoPinHeightToSuperview(withMargin: 7)

                return cell
            }, actionBlock: { [weak self] in
                self?.showAddMembersView()
            }))
        }

        let totalMemberCount = sortedGroupMembers.count

        let format: String
        if isTerminatedGroup {
            format = OWSLocalizedString(
                "CONVERSATION_SETTINGS_FORMER_MEMBERS_SECTION_TITLE_%d",
                tableName: "PluralAware",
                comment: "Format for the section title of the 'members' section in conversation settings view after a group has been terminated. Embeds: {{ the number of former group members }}.",
            )
        } else {
            format = OWSLocalizedString(
                "CONVERSATION_SETTINGS_MEMBERS_SECTION_TITLE_%d",
                tableName: "PluralAware",
                comment: "Format for the section title of the 'members' section in conversation settings view. Embeds: {{ the number of group members }}.",
            )
        }
        let headerTitle = String.localizedStringWithFormat(format, totalMemberCount)
        if groupModel is TSGroupModelV2 {
            section.customHeaderView = buildGroupMembershipSectionHeader(title: headerTitle)
        } else {
            section.headerTitle = headerTitle
        }

        var membersToRender = sortedGroupMembers

        let maxMembersToShow = 6
        let hasMoreMembers = !isShowingAllGroupMembers && membersToRender.count > maxMembersToShow
        if hasMoreMembers {
            membersToRender = Array(membersToRender.prefix(maxMembersToShow - 1))
        }

        let groupNameColors = GroupNameColors.forThread(self.thread)

        for memberAddress in membersToRender {
            guard let verificationState = groupMemberStateMap[memberAddress] else {
                owsFailDebug("Missing verificationState.")
                continue
            }

            let isLocalUser = memberAddress.isLocalAddress

            var memberLabel: MemberLabelForRendering?
            if
                let memberAci = memberAddress.aci,
                let memberLabelString = groupModel.groupMembership.memberLabel(for: memberAci)?.labelForRendering()
            {
                memberLabel = MemberLabelForRendering(
                    label: memberLabelString,
                    groupNameColor: groupNameColors.color(
                        for: memberAddress.aci,
                    ),
                )
            }

            let showAddMemberLabel = isLocalUser && memberLabel == nil && self.groupViewHelper.canEditMemberLabels && !isTerminatedGroup

            section.add(OWSTableItem(customCellBlock: { [weak self] in
                guard let self else {
                    owsFailDebug("Missing self")
                    return OWSTableItem.newCell()
                }
                guard let cell = self.tableView.dequeueReusableCell(withIdentifier: ContactTableViewCell.reuseIdentifier) as? ContactTableViewCell else {
                    owsFailDebug("Missing cell.")
                    return UITableViewCell()
                }

                cell.selectionStyle = isLocalUser ? .none : .default

                SSKEnvironment.shared.databaseStorageRef.read { transaction in
                    let configuration = ContactCellView.Configuration.groupMember(
                        address: memberAddress,
                        groupMembership: groupMembership,
                        verificationState: verificationState,
                        memberLabel: memberLabel,
                        showAddMemberLabel: showAddMemberLabel,
                        tx: transaction,
                    )
                    cell.configure(configuration: configuration, transaction: transaction)
                }

                return cell
            }, actionBlock: { [weak self] in
                if showAddMemberLabel {
                    self?.memberLabelCoordinator?.presenter = self
                    self?.memberLabelCoordinator?.present()
                } else {
                    self?.didSelectGroupMember(memberAddress)
                }
            }))
        }

        if hasMoreMembers {
            let offset = canEditConversationMembership && !isTerminatedGroup ? 1 : 0
            let expandedMemberIndices = ((membersToRender.count + offset)..<(totalMemberCount + offset)).map {
                IndexPath(row: $0, section: sectionIndex)
            }

            section.add(OWSTableItem(
                customCellBlock: { [weak self] in
                    guard let self else {
                        owsFailDebug("Missing self")
                        return OWSTableItem.newCell()
                    }
                    let cell = OWSTableItem.newCell()
                    cell.preservesSuperviewLayoutMargins = true
                    cell.contentView.preservesSuperviewLayoutMargins = true

                    let iconView = OWSTableItem.buildIconInCircleView(
                        icon: .groupInfoShowAllMembers,
                        iconSize: AvatarBuilder.smallAvatarSizePoints,
                        innerIconSize: 20,
                        iconTintColor: .Signal.label,
                    )

                    let rowLabel = UILabel()
                    rowLabel.text = CommonStrings.seeAllButton
                    rowLabel.textColor = .Signal.label
                    rowLabel.font = OWSTableItem.primaryLabelFont
                    rowLabel.lineBreakMode = .byTruncatingTail

                    let contentRow = UIStackView(arrangedSubviews: [iconView, rowLabel])
                    contentRow.spacing = self.iconSpacingSmall

                    cell.contentView.addSubview(contentRow)
                    contentRow.autoPinWidthToSuperviewMargins()
                    contentRow.autoPinHeightToSuperview(withMargin: 7)

                    return cell
                },
                actionBlock: { [weak self] in
                    self?.showAllGroupMembers(revealingIndices: expandedMemberIndices)
                },
            ))
        }

        return section
    }

    private func buildGroupMembershipSectionHeader(title: String) -> UIView {
        let headerView = UIStackView()
        headerView.axis = .horizontal
        headerView.alignment = .center
        headerView.isLayoutMarginsRelativeArrangement = true
        headerView.layoutMargins = UIEdgeInsets(
            top: (defaultSpacingBetweenSections ?? 0),
            leading: OWSTableViewController2.defaultHeaderTextHorizontalInset,
            bottom: 1,
            trailing: 0,
        )
        headerView.layoutMargins.left += tableView.safeAreaInsets.left
        headerView.layoutMargins.right += tableView.safeAreaInsets.right

        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.textColor = OWSTableViewController2.defaultHeaderTextColor
        titleLabel.font = OWSTableViewController2.defaultHeaderFont
        titleLabel.numberOfLines = 0
        titleLabel.accessibilityTraits = .header
        headerView.addArrangedSubview(titleLabel)

        headerView.addArrangedSubview(.hStretchingSpacer())

        let searchButton = UIButton(
            configuration: .plain(),
            primaryAction: UIAction { [weak self] _ in
                self?.showGroupMemberSearch()
            },
        )
        searchButton.configuration?.image = UIImage(resource: .search)
        searchButton.tintColor = OWSTableViewController2.defaultHeaderTextColor
        searchButton.accessibilityLabel = OWSLocalizedString(
            "GROUP_MEMBER_SEARCH_BUTTON_ACCESSIBILITY_LABEL",
            comment: "Accessibility label for the button that opens the group member search sheet.",
        )
        searchButton.accessibilityTraits = .button
        headerView.addArrangedSubview(searchButton)

        headerView.accessibilityElements = [titleLabel, searchButton]

        return headerView
    }

    private func buildGroupSettingsSection(
        groupModelV2: TSGroupModelV2,
        contents: OWSTableContents,
    ) {
        let section = OWSTableSection()

        let groupLinkStatus: String
        switch groupModelV2.inviteLinkConfiguration() {
        case .enabled:
            groupLinkStatus = CommonStrings.switchOn
        case .disabled:
            groupLinkStatus = CommonStrings.switchOff
        }
        section.add(
            OWSTableItem.disclosureItem(
                icon: .groupInfoGroupLink,
                withText: OWSLocalizedString(
                    "CONVERSATION_SETTINGS_GROUP_LINK",
                    comment: "Label for 'group link' action in conversation settings view.",
                ),
                accessoryText: groupLinkStatus,
                actionBlock: { [weak self] in
                    self?.showGroupLinkView()
                },
            ),
        )

        let canEditMemberLabel = groupViewHelper.canEditMemberLabels
        var iconAndTextColor = UIColor.Signal.label
        if !canEditMemberLabel {
            iconAndTextColor = iconAndTextColor.withAlphaComponent(0.3)
        }
        section.add(
            OWSTableItem.disclosureItem(
                icon: .memberLabel,
                tintColor: iconAndTextColor,
                withText: OWSLocalizedString(
                    "CONVERSATION_SETTINGS_MEMBER_TAG",
                    comment: "Label for 'member label' action in conversation settings view.",
                ),
                textColor: iconAndTextColor,
                actionBlock: { [weak self] in
                    guard let self else { return }
                    if canEditMemberLabel {
                        memberLabelCoordinator?.presenter = self
                        memberLabelCoordinator?.present()
                    } else {
                        presentToast(
                            text: OWSLocalizedString(
                                "MEMBER_LABEL_ADMIN_ONLY_WARNING_TOAST",
                                comment: "Toast indicating that only admins can set a member label.",
                            ),
                        )
                    }
                },
            ),
        )

        let itemTitle = OWSLocalizedString(
            "CONVERSATION_SETTINGS_MEMBER_REQUESTS_AND_INVITES",
            comment: "Label for 'member requests & invites' action in conversation settings view.",
        )
        let invitedOrRequestingCount = groupModelV2.groupMembership.invitedMembers.count + groupModelV2.groupMembership.requestingMembers.count
        section.add(
            OWSTableItem.disclosureItem(
                icon: .groupInfoRequestAndInvites,
                withText: itemTitle,
                accessoryText: OWSFormat.formatInt(invitedOrRequestingCount),
                actionBlock: { [weak self] in
                    self?.showMemberRequestsAndInvitesView()
                },
            ),
        )

        if canEditPermissions {
            let itemTitle = OWSLocalizedString(
                "CONVERSATION_SETTINGS_PERMISSIONS",
                comment: "Label for 'permissions' action in conversation settings view.",
            )
            section.add(OWSTableItem.disclosureItem(
                icon: .groupInfoPermissions,
                withText: itemTitle,
                actionBlock: { [weak self] in
                    self?.showPermissionsSettingsView()
                },
            ))
        }

        contents.add(section)
    }

    private func buildMutualGroupsSection(sectionIndex: Int) -> OWSTableSection {
        let section = OWSTableSection()
        section.separatorInsetLeading = Self.cellHInnerMargin + CGFloat(AvatarBuilder.smallAvatarSizePoints) + ContactCellView.avatarTextHSpacing

        // "Add to a Group" cell.
        section.add(OWSTableItem(
            customCellBlock: { [weak self] in
                guard let self else {
                    owsFailDebug("Missing self")
                    return OWSTableItem.newCell()
                }
                let cell = OWSTableItem.newCell()
                cell.preservesSuperviewLayoutMargins = true
                cell.contentView.preservesSuperviewLayoutMargins = true

                let iconView = OWSTableItem.buildIconInCircleView(
                    icon: .groupInfoAddMembers,
                    iconSize: AvatarBuilder.smallAvatarSizePoints,
                    innerIconSize: 20,
                    iconTintColor: .Signal.label,
                )

                let rowLabel = UILabel()
                rowLabel.text = OWSLocalizedString("ADD_TO_GROUP_TITLE", comment: "Title of the 'add to group' view.")
                rowLabel.textColor = .Signal.label
                rowLabel.font = OWSTableItem.primaryLabelFont
                rowLabel.lineBreakMode = .byTruncatingTail

                let contentRow = UIStackView(arrangedSubviews: [iconView, rowLabel])
                contentRow.spacing = self.iconSpacingSmall

                cell.contentView.addSubview(contentRow)
                contentRow.autoPinWidthToSuperviewMargins()
                contentRow.autoPinHeightToSuperview(withMargin: 7)

                return cell
            },
            actionBlock: { [weak self] in
                self?.showAddToGroupView()
            },
        ))

        if mutualGroupThreads.count > 0 {
            let headerFormat = OWSLocalizedString(
                "CONVERSATION_SETTINGS_MUTUAL_GROUPS_SECTION_TITLE_%d",
                tableName: "PluralAware",
                comment: "Format for the section title of the 'mutual groups' section in conversation settings view. Embeds: {{ the number of shared groups }}.",
            )
            section.headerTitle = String.localizedStringWithFormat(headerFormat, mutualGroupThreads.count)
        } else {
            section.headerTitle = OWSLocalizedString(
                "CONVERSATION_SETTINGS_NO_MUTUAL_GROUPS_SECTION_TITLE",
                comment: "Section title of the 'mutual groups' section in conversation settings view when the contact shares no mutual groups.",
            )
        }

        let maxGroupsToShow = 6
        let hasMoreGroups = !isShowingAllMutualGroups && mutualGroupThreads.count > maxGroupsToShow
        let groupThreadsToRender: [TSGroupThread]
        if hasMoreGroups {
            groupThreadsToRender = Array(mutualGroupThreads.prefix(maxGroupsToShow - 1))
        } else {
            groupThreadsToRender = mutualGroupThreads
        }

        let db = DependenciesBridge.shared.db
        let groups = db.read { tx in
            groupThreadsToRender.map { thread in
                (thread, GroupViewUtils.membersNamesPreview(for: thread, tx: tx))
            }
        }

        for (groupThread, subtitle) in groups {
            section.add(OWSTableItem(
                customCellBlock: {
                    let cell = GroupTableViewCell()
                    cell.configure(thread: groupThread, customSubtitle: subtitle)
                    return cell
                },
                actionBlock: {
                    SignalApp.shared.dismissAllModals(animated: true, completion: {
                        SignalApp.shared.presentConversationForThread(
                            threadUniqueId: groupThread.uniqueId,
                            animated: true,
                        )
                    })
                },
            ))
        }

        if hasMoreGroups {
            let expandedGroupIndices = ((groupThreadsToRender.count + 1)..<(mutualGroupThreads.count + 1)).map {
                IndexPath(row: $0, section: sectionIndex)
            }

            section.add(OWSTableItem(
                customCellBlock: { [weak self] in
                    guard let self else {
                        owsFailDebug("Missing self")
                        return OWSTableItem.newCell()
                    }
                    let cell = OWSTableItem.newCell()
                    cell.preservesSuperviewLayoutMargins = true
                    cell.contentView.preservesSuperviewLayoutMargins = true

                    let iconView = OWSTableItem.buildIconInCircleView(
                        icon: .groupInfoShowAllMembers,
                        iconSize: AvatarBuilder.smallAvatarSizePoints,
                        innerIconSize: 20,
                        iconTintColor: .Signal.label,
                    )

                    let rowLabel = UILabel()
                    rowLabel.text = CommonStrings.seeAllButton
                    rowLabel.textColor = .Signal.label
                    rowLabel.font = OWSTableItem.primaryLabelFont
                    rowLabel.lineBreakMode = .byTruncatingTail

                    let contentRow = UIStackView(arrangedSubviews: [iconView, rowLabel])
                    contentRow.spacing = self.iconSpacingSmall

                    cell.contentView.addSubview(contentRow)
                    contentRow.autoPinWidthToSuperviewMargins()
                    contentRow.autoPinHeightToSuperview(withMargin: 7)

                    return cell
                },
                actionBlock: { [weak self] in
                    self?.showAllMutualGroups(revealingIndices: expandedGroupIndices)
                },
            ))
        }

        return section
    }

    private func buildTerminatedGroupSettingsSection(contents: OWSTableContents) {
        let section = OWSTableSection()

        let itemName: String
        if threadViewModel.isArchived {
            itemName = OWSLocalizedString(
                "CONVERSATION_SETTINGS_UNARCHIVE_CHAT",
                comment: "Label for 'unarchive chat' action in conversation settings view.",
            )
        } else {
            itemName = OWSLocalizedString(
                "CONVERSATION_SETTINGS_ARCHIVE_CHAT",
                comment: "Label for 'archive chat' action in conversation settings view.",
            )
        }

        section.add(OWSTableItem(
            customCellBlock: {
                return OWSTableItem.buildCell(
                    icon: .contextMenuArchive,
                    itemName: itemName,
                )
            },
            actionBlock: { [weak self] in
                self?.conversationSettingsViewDelegate?.toggleConversationArchived()
            },
        ))

        section.add(OWSTableItem(
            customCellBlock: {
                return OWSTableItem.buildCell(
                    icon: .contextMenuDelete,
                    itemName: OWSLocalizedString(
                        "CONVERSATION_SETTINGS_DELETE_CHAT",
                        comment: "Label for 'delete chat' action in conversation settings view.",
                    ),
                    customColor: .Signal.red,
                )
            },
            actionBlock: { [weak self] in
                self?.conversationSettingsViewDelegate?.deleteConversation()
            },
        ))

        contents.add(section)
    }
}
