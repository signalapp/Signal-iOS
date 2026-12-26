//
// Copyright 2024 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

public struct BadgeCount {
    // The app icon may count chats or include manually marked threads.
    // Keep actual message counts from the same snapshot for the back button.
    fileprivate(set) var messageCount: UInt = 0
    fileprivate(set) var messagesByThread = [String: UInt]()

    public func unreadMessages(excluding threadId: String) -> UInt {
        messageCount - messagesByThread[threadId, default: 0]
    }

    public fileprivate(set) var unreadChatCount: UInt = 0
    public let unreadCallsCount: UInt
    public fileprivate(set) var unreadCountsByChatFolder = [UUID: UInt]()

    public var unreadTotalCount: UInt {
        unreadChatCount + unreadCallsCount
    }
}

public struct BadgeCountFetcher {
    private let chatFolderManager: ChatFolderManager
    private let notificationPreferencesManager: NotificationPreferencesManager
    private let callRecordMissedCallManager: CallRecordMissedCallManager
    private let threadFinder = ThreadFinder()

    init(
        chatFolderManager: ChatFolderManager,
        notificationPreferencesManager: NotificationPreferencesManager,
        callRecordMissedCallManager: CallRecordMissedCallManager,
    ) {
        self.chatFolderManager = chatFolderManager
        self.notificationPreferencesManager = notificationPreferencesManager
        self.callRecordMissedCallManager = callRecordMissedCallManager
    }

    public func fetchBadgeCount(includingChatFolders: Bool, tx: DBReadTransaction) -> BadgeCount {
        let badgeCountType = notificationPreferencesManager.badgeCountType(tx: tx)

        let chatFolders: [ChatFolder]
        if includingChatFolders, BuildFlags.chatFolders {
            chatFolders = chatFolderManager.fetchFoldersForDisplay(tx: tx)
        } else {
            chatFolders = []
        }

        let unreadThreads = threadFinder.unreadInboxThreads(tx: tx)
        return Self.unreadCounts(
            unreadThreads: unreadThreads,
            badgeCountType: badgeCountType,
            includeMutedThreads: notificationPreferencesManager.includeMutedThreadsInBadgeCount(tx: tx),
            // If there's only one folder, it's the All Chats folder alone
            chatFolders: chatFolders.count > 1 ? chatFolders : [],
            nowMs: Date.ows_millisecondTimestamp(),
            unreadCallsCount: callRecordMissedCallManager.countUnreadMissedCalls(tx: tx),
        )
    }

    static func unreadCounts(
        unreadThreads: [ThreadFinder.UnreadInboxThread],
        badgeCountType: BadgeCountType,
        includeMutedThreads: Bool,
        chatFolders: [ChatFolder],
        nowMs: UInt64,
        unreadCallsCount: UInt = 0,
    ) -> BadgeCount {
        var counts = BadgeCount(unreadCallsCount: unreadCallsCount)
        for unreadThread in unreadThreads {
            let unreadCount: UInt = switch badgeCountType {
            case .unreadMessages:
                max(unreadThread.unreadMessageCount, 1)
            case .unreadChats:
                1
            }
            let isMuted = UInt64(bitPattern: unreadThread.inboxThread.mutedUntilTimestamp) > nowMs
            if includeMutedThreads || !isMuted {
                counts.unreadChatCount += unreadCount
                counts.messageCount += unreadThread.unreadMessageCount
                counts.messagesByThread[unreadThread.inboxThread.uniqueId] = unreadThread.unreadMessageCount
            }

            // Chat folders badge included muted chats
            for folder in chatFolders where folder.contains(unreadThread.inboxThread, nowMs: nowMs) {
                counts.unreadCountsByChatFolder[folder.chatFolderId, default: 0] += unreadCount
            }
        }
        return counts
    }
}
