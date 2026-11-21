//
// Copyright 2024 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import LibSignalClient
import SignalServiceKit

class CallLinkProfileKeySharingManager {
    @MainActor
    private var sentAcis = Set<Aci>()

    private let db: any DB
    private let messageSenderJobQueue: MessageSenderJobQueue
    private let profileManager: any ProfileManager
    private let tsAccountManager: any TSAccountManager

    init(
        db: any DB,
        messageSenderJobQueue: MessageSenderJobQueue,
        profileManager: any ProfileManager,
        tsAccountManager: any TSAccountManager,
    ) {
        self.db = db
        self.messageSenderJobQueue = messageSenderJobQueue
        self.profileManager = profileManager
        self.tsAccountManager = tsAccountManager
    }

    @MainActor
    func sendProfileKeyToCallMembers(acis: [Aci]) async {
        guard let registeredState = try? tsAccountManager.registeredStateWithMaybeSneakyTransaction() else {
            owsFailDebug("can't send profile key during call while unregistered")
            return
        }

        var newAcis = Set(acis).subtracting(sentAcis)
        newAcis.remove(registeredState.localIdentifiers.aci)
        sentAcis.formUnion(newAcis)

        if newAcis.isEmpty {
            return
        }

        let profileKeyMessagePromises = await db.awaitableWrite { tx in
            let profileKey = profileManager.localProfileKey(tx: tx).owsFailUnwrap("must exist when registered")
            return newAcis.map {
                return ($0, enqueueProfileKeyMessage(toAci: $0, profileKey: profileKey, tx: tx))
            }
        }

        for (aci, sendPromise) in profileKeyMessagePromises {
            Task { @MainActor [weak self] in
                do {
                    try await sendPromise.awaitable()
                } catch is SpamChallengeRequiredError {
                    Logger.warn("couldn't send profile key during call due to captcha; marking \(aci) as eligible for another attempt")
                    self?.sentAcis.remove(aci)
                } catch {
                    Logger.warn("couldn't send profile key during call: \(error)")
                }
            }
        }
    }

    private func enqueueProfileKeyMessage(toAci aci: Aci, profileKey: ProfileKey, tx: DBWriteTransaction) -> Promise<Void> {
        let thread = TSContactThread.getOrCreateThread(withContactAddress: SignalServiceAddress(aci), transaction: tx)
        let profileKeyMessage = ProfileKeyMessage(
            thread: thread,
            profileKey: profileKey,
            tx: tx,
        )
        let preparedMessage = PreparedOutgoingMessage.preprepared(
            transientMessageWithoutAttachments: profileKeyMessage,
        )
        return messageSenderJobQueue.add(.promise, message: preparedMessage, transaction: tx)
    }
}

extension CallLinkProfileKeySharingManager: GroupCallObserver {
    func groupCallPeekChanged(_ call: GroupCall) {
        sendProfileKeyToParticipants(ofCall: call)
    }

    @MainActor
    func sendProfileKeyToParticipants(ofCall call: GroupCall) {
        switch call.concreteType {
        case .groupThread:
            return
        case .callLink(let callLinkCall):
            guard callLinkCall.localUserHasConsentedToJoin() else {
                return
            }
            let acis = callLinkCall.ringRtcCall.peekInfo?.joinedMembers.map({ Aci(fromUUID: $0) }) ?? []
            Task {
                await sendProfileKeyToCallMembers(acis: acis)
            }
        }
    }
}

private extension CallLinkCall {
    func localUserHasConsentedToJoin() -> Bool {
        switch self.joinState {
        case .notJoined:
            return false
        case .joining, .pending, .joined:
            return true
        }
    }
}
