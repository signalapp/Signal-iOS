//
// Copyright 2025 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import LibSignalClient

final class BackupArchivePollTerminateChatUpdateArchiver {
    typealias Details = BackupArchive.InteractionArchiveDetails
    typealias ArchiveChatUpdateMessageResult = BackupArchive.ArchiveInteractionResult<Details>
    typealias RestoreChatUpdateMessageResult = BackupArchive.RestoreInteractionResult<Void>

    private typealias ArchiveFrameError = BackupArchive.ArchiveFrameError
    private typealias RestoreFrameError = BackupArchive.RestoreFrameError

    private let interactionStore: BackupArchiveInteractionStore

    init(interactionStore: BackupArchiveInteractionStore) {
        self.interactionStore = interactionStore
    }

    // MARK: -

    func archivePollTerminateChatUpdate(
        infoMessage: TSInfoMessage,
        threadInfo: BackupArchive.ChatArchivingContext.CachedThreadInfo,
        context: BackupArchive.ChatArchivingContext,
    ) -> ArchiveChatUpdateMessageResult {
        func messageFailure(
            _ errorType: ArchiveFrameError.ErrorType,
            line: UInt = #line,
        ) -> ArchiveChatUpdateMessageResult {
            return .messageFailure([.archiveFrameError(errorType, line: line)])
        }

        guard let endPollItem: PersistableEndPollItem = infoMessage.infoMessageValue(forKey: .endPoll) else {
            return messageFailure(.pollEndMissingPersistableData)
        }

        guard let question = endPollItem.question else {
            return messageFailure(.pollEndMissingQuestion)
        }

        let chatUpdateAuthorAddress: BackupArchive.InteractionArchiveDetails.AuthorAddress
        do {
            chatUpdateAuthorAddress = BackupArchive.InteractionArchiveDetails.AuthorAddress.contact(
                BackupArchive.ContactAddress(
                    aci: try Aci.parseFrom(
                        serviceIdBinary: endPollItem.authorServiceIdBinary,
                    ),
                ),
            )
        } catch {
            return messageFailure(.endPollUpdateInvalidAuthorAci)
        }

        var pollTerminateChatUpdate = BackupProto_PollTerminateUpdate()
        pollTerminateChatUpdate.question = question
        guard
            let targetSentTimestamp = UInt64(exactly: endPollItem.timestamp),
            BackupArchive.Timestamps.isValid(targetSentTimestamp)
        else {
            return .skippableInteraction(.timestampTooLarge)
        }
        pollTerminateChatUpdate.targetSentTimestamp = targetSentTimestamp

        var chatUpdateMessage = BackupProto_ChatUpdateMessage()
        chatUpdateMessage.update = .pollTerminate(pollTerminateChatUpdate)

        return Details.validateAndBuild(
            interactionUniqueId: infoMessage.uniqueInteractionId,
            author: chatUpdateAuthorAddress,
            directionalDetails: .directionless(BackupProto_ChatItem.DirectionlessMessageDetails()),
            dateCreated: infoMessage.timestamp,
            isSealedSender: false,
            chatItemType: .updateMessage(chatUpdateMessage),
            isSmsPreviouslyRestoredFromBackup: false,
            threadInfo: threadInfo,
            pinMessageDetails: nil,
            context: context.recipientContext,
        )
    }

    // MARK: -

    func restorePollTerminateChatUpdate(
        _ pollTerminateUpdateProto: BackupProto_PollTerminateUpdate,
        chatItem: BackupProto_ChatItem,
        chatThread: BackupArchive.ChatThread,
        context: BackupArchive.ChatItemRestoringContext,
    ) -> RestoreChatUpdateMessageResult {
        func invalidProtoData(
            _ error: RestoreFrameError.ErrorType.InvalidProtoDataError,
            line: UInt = #line,
        ) -> RestoreChatUpdateMessageResult {
            return .messageFailure([.restoreFrameError(.invalidProtoData(error), line: line)])
        }

        let recipientId = BackupArchive.RecipientId(value: chatItem.authorID)
        let authorAddress: SignalServiceAddress
        switch context.recipientContext[recipientId] {
        case .localAddress:
            authorAddress = context.recipientContext.localIdentifiers.aciAddress
        case .none, .group, .distributionList, .releaseNotesChannel, .callLink:
            // Groups and distritibution lists cannot be an authors of a message!
            return invalidProtoData(.pollTerminateAuthorNotContact)
        case .contact(let contactAddress):
            guard contactAddress.aci != nil || contactAddress.e164 != nil else {
                return invalidProtoData(.incomingMessageNotFromAciOrE164)
            }
            authorAddress = contactAddress.asSignalServiceAddress()
        }
        guard let aci = authorAddress.aci else {
            return invalidProtoData(.recipientIdNotFound(recipientId))
        }

        var userInfoForNewMessage: [InfoMessageUserInfoKey: Any] = [:]
        userInfoForNewMessage[.endPoll] = PersistableEndPollItem(
            question: pollTerminateUpdateProto.question,
            authorServiceIdBinary: aci.serviceIdBinary,
            timestamp: Int64(pollTerminateUpdateProto.targetSentTimestamp),
        )

        let expirationDetails = BackupArchive.ChatItemExpirationDetails(
            chatItem: chatItem,
            editState: .none,
            // Info messages start their expire timer as soon as they're
            // inserted.
            shouldStartUnstartedTimer: true,
            restoreStartTimestamp: context.startDate.ows_millisecondsSince1970,
        )
        guard let expirationDetails else {
            return .messageFailure([.restoreFrameError(.invalidProtoData(.expirationTimerOverflowedLocalType))])
        }

        let infoMessage = TSInfoMessage(
            thread: chatThread.tsThread,
            messageType: .typeEndPoll,
            timestamp: chatItem.dateSent,
            // Backed up messages don't set the chat timer; version is irrelevant.
            expireTimerVersion: nil,
            expiresInSeconds: expirationDetails.expiresInSeconds,
            expireStartedAt: expirationDetails.expireStartedAt,
            infoMessageUserInfo: userInfoForNewMessage,
        )

        do {
            try interactionStore.insert(
                infoMessage,
                in: chatThread,
                chatId: chatItem.typedChatId,
                context: context,
            )
        } catch let error {
            return .messageFailure([.restoreFrameError(.databaseInsertionFailed(error))])
        }

        return .success(())
    }
}
