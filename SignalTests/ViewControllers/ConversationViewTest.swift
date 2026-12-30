//
// Copyright 2020 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import LibSignalClient
import XCTest

@testable import Signal
@testable import SignalServiceKit
@testable import SignalUI

class ConversationViewTest: SignalBaseTest {
    func testConversationStyleComparison() throws {
        let thread = ContactThreadFactory().create()

        Theme.setIsDarkThemeEnabledForTests(false)
        XCTAssertFalse(Theme.isDarkThemeEnabled)

        let style1 = ConversationStyle(
            type: .`default`,
            thread: thread,
            viewWidth: 100,
            hasWallpaper: false,
            shouldDimWallpaperInDarkMode: false,
            chatColor: ChatColorSettingStore.Constants.defaultColor.colorSetting,
        )
        let style2 = ConversationStyle(
            type: .`default`,
            thread: thread,
            viewWidth: 100,
            hasWallpaper: false,
            shouldDimWallpaperInDarkMode: false,
            chatColor: ChatColorSettingStore.Constants.defaultColor.colorSetting,
        )
        let style3 = ConversationStyle(
            type: .`default`,
            thread: thread,
            viewWidth: 101,
            hasWallpaper: false,
            shouldDimWallpaperInDarkMode: false,
            chatColor: ChatColorSettingStore.Constants.defaultColor.colorSetting,
        )

        XCTAssertFalse(style1.isDarkThemeEnabled)
        XCTAssertFalse(style2.isDarkThemeEnabled)
        XCTAssertFalse(style3.isDarkThemeEnabled)

        XCTAssertTrue(style1 == style2)
        XCTAssertFalse(style1 == style3)
        XCTAssertFalse(style2 == style3)

        Theme.setIsDarkThemeEnabledForTests(true)
        XCTAssertTrue(Theme.isDarkThemeEnabled)

        let style4 = ConversationStyle(
            type: .`default`,
            thread: thread,
            viewWidth: 100,
            hasWallpaper: false,
            shouldDimWallpaperInDarkMode: false,
            chatColor: ChatColorSettingStore.Constants.defaultColor.colorSetting,
        )

        XCTAssertFalse(style1.isDarkThemeEnabled)
        XCTAssertFalse(style2.isDarkThemeEnabled)
        XCTAssertFalse(style3.isDarkThemeEnabled)
        XCTAssertTrue(style4.isDarkThemeEnabled)

        XCTAssertTrue(style1 == style2)
        XCTAssertFalse(style1 == style3)
        XCTAssertFalse(style2 == style3)

        XCTAssertFalse(style4 == style1)
        XCTAssertFalse(style4 == style2)
        XCTAssertFalse(style4 == style3)
    }

    @MainActor
    func testClusteringMessagesReceivedTogether() throws {
        let local = LocalIdentifiers.forUnitTests
        let thread = try write { tx in
            let registration = try XCTUnwrap(DependenciesBridge.shared.registrationStateChangeManager as? RegistrationStateChangeManagerImpl)
            registration.registerForTests(localIdentifiers: local, tx: tx)
            return ContactThreadFactory().create(transaction: tx)
        }
        let recipient = try XCTUnwrap(thread.contactAddress.aci)
        // Yesterday, away from midnight. The first two sends share a minute.
        let start = Calendar.current.startOfDay(for: Date()).ows_millisecondsSince1970 - 12 * .hourInMs
        let times = [start, start + .secondInMs, start + 45 * .minuteInMs]
        let outgoing = OutgoingMessageFactory()
        outgoing.threadCreator = { _ in thread }
        outgoing.receivedAtTimestampBuilder = { start + .hourInMs }
        outgoing.messageBodyBuilder = { "Hello" }
        let incoming = IncomingMessageFactory()
        incoming.threadCreator = { _ in thread }
        incoming.receivedAtTimestampBuilder = { start + 2 * .hourInMs }
        incoming.messageBodyBuilder = { "Hi" }

        let messages: [TSInteraction] = write { tx in
            var result: [TSInteraction] = []
            for time in times {
                outgoing.timestampBuilder = { time }
                let message = outgoing.create(transaction: tx)
                message.updateWithSentRecipients([recipient], wasSentByUD: false, tx: tx)
                result.append(message)
            }
            for time in times {
                incoming.timestampBuilder = { time + .hourInMs }
                result.append(incoming.create(transaction: tx))
            }
            return result
        }

        let items = try buildItems(for: messages, in: thread, localAci: local.aci)
        XCTAssertEqual(items.map(\.interaction.uniqueId), messages.map(\.uniqueId))
        XCTAssertEqual(items.map(\.itemViewState.isFirstInCluster), [true, false, true, true, false, true])
        XCTAssertEqual(items.map(\.itemViewState.isLastInCluster), [false, true, true, false, true, true])
        XCTAssertEqual(items.map(\.itemViewState.shouldHideFooter), [true, false, false, true, false, false])
    }

    @MainActor
    private func buildItems(for messages: [TSInteraction], in thread: TSThread, localAci: Aci) throws -> [CVItemModel] {
        var requestBuilder = CVLoadRequest.Builder()
        requestBuilder.loadInitialMapping(focusMessageIdOnOpen: nil)
        let request = try XCTUnwrap(requestBuilder.build())
        let spoilerState = SpoilerRenderState()
        let style = ConversationStyle(
            type: .default,
            thread: thread,
            viewWidth: 320,
            hasWallpaper: false,
            shouldDimWallpaperInDarkMode: false,
            chatColor: ChatColorSettingStore.Constants.defaultColor.colorSetting,
        )
        let snapshot = CVViewStateSnapshot.mockSnapshotForStandaloneItems(
            coreState: CVCoreState(
                conversationStyle: style,
                mediaCache: CVMediaCache(),
                loopingPlaybackState: CVLoopingPlaybackState(),
            ),
            spoilerReveal: spoilerState.revealState,
        )
        return read { tx in
            let threadViewModel = ThreadViewModel(thread: thread, forChatList: false, transaction: tx)
            let context = CVLoadContext(
                loadRequest: request,
                threadViewModel: threadViewModel,
                viewStateSnapshot: snapshot,
                spoilerState: spoilerState,
                messageLoader: MessageLoader(
                    cursorFactory: ConversationViewCursorFactory(interactionFinder: InteractionFinder(threadUniqueId: thread.uniqueId)),
                    interactionFetchers: [SDSInteractionFetcherImpl()],
                    editMessageStore: DependenciesBridge.shared.editMessageStore,
                ),
                prevRenderState: .defaultRenderState(
                    threadViewModel: threadViewModel,
                    conversationViewModel: ConversationViewModel(
                        groupCallInProgress: false,
                        isSystemContact: false,
                        badgeType: nil,
                        unreadMentionMessageIds: [],
                    ),
                    viewStateSnapshot: snapshot,
                ),
                localAci: localAci,
                loopingMediaAutoplaySetting: .off,
                transaction: tx,
            )
            var builder = CVItemModelBuilder(loadContext: context)
            return builder.buildItems(localAci: localAci, interactions: messages)
        }
    }
}
