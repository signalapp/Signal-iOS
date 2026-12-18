// 원본: Signal/ConversationView/Loading/MessageLoader.swift (날짜 구분선, 새 메시지 구분선 삽입)
//       Signal/ConversationView/Loading/CVItemViewState.swift (말풍선 묶음, 하단 정보 숨김, 발신자 이름/아바타)
// 차이점: 편집 메시지, 결제, 첨부, 접기 세트(collapse set), 오류/통화 메시지는 이 포팅 범위 밖이라 분기 생략.

import type { ContactId, Message } from '../model/types'
import { daysFrom, formatTimestampShort } from './dateUtil'
import { messageState, recipientStatus } from './receiptStatus'

/** MessageLoader 가 만드는 표시용 항목 */
export type DisplayItem =
  | { readonly kind: 'dateHeader'; readonly key: string; readonly timestamp: number }
  | { readonly kind: 'unreadIndicator'; readonly key: string }
  | { readonly kind: 'message'; readonly key: string; readonly message: Message }

export interface ItemViewState {
  readonly isFirstInCluster: boolean
  readonly isLastInCluster: boolean
  readonly shouldHideFooter: boolean
  readonly shouldShowSenderName: boolean
  readonly shouldShowSenderAvatar: boolean
}

export type RenderItem = DisplayItem & { readonly view: ItemViewState }

const MINUTE_MS = 60_000
/** maxClusterTimeDifferenceMs = minuteInMs * 3 */
export const MAX_CLUSTER_TIME_DIFFERENCE_MS = MINUTE_MS * 3

/** MessageLoader: 날짜가 바뀌는 지점에 날짜 구분선, 첫 미읽음 앞에 '새 메시지' 구분선 1회 */
export function buildDisplayItems(messages: readonly Message[], oldestUnreadSortId: number | null, now: Date): DisplayItem[] {
  const result: DisplayItem[] = []
  let shouldShowDateOnNextViewItem = true
  let previousDaysBeforeToday: number | null = null
  let pastUnreadIndicator = false
  for (const m of messages) {
    const daysBeforeToday = daysFrom(new Date(m.timestamp), now)
    if (previousDaysBeforeToday !== null && daysBeforeToday !== previousDaysBeforeToday) shouldShowDateOnNextViewItem = true
    // canShowDateHeader: incoming/outgoing/info(일반) 모두 true
    if (shouldShowDateOnNextViewItem) {
      result.push({ kind: 'dateHeader', key: `date-${m.id}`, timestamp: m.timestamp })
      shouldShowDateOnNextViewItem = false
    }
    previousDaysBeforeToday = daysBeforeToday
    if (!pastUnreadIndicator && oldestUnreadSortId !== null && oldestUnreadSortId <= m.sortId) {
      result.push({ kind: 'unreadIndicator', key: `unread-${m.id}` })
      pastUnreadIndicator = true
    }
    result.push({ kind: 'message', key: m.id, message: m })
  }
  return result
}

function asMessage(item: DisplayItem | undefined): Message | null {
  return item?.kind === 'message' ? item.message : null
}

function hasReactions(m: Message): boolean {
  return m.type !== 'info' && m.reactions.length > 0
}

/** canClusterMessages: 먼저 받은 쪽에 반응이 있으면 묶지 않고, 3분 미만 간격이면 묶는다 */
export function canClusterMessages(left: Message, right: Message): boolean {
  if (right.receivedAt < left.receivedAt) return canClusterMessages(right, left)
  if (hasReactions(left)) return false
  return right.receivedAt - left.receivedAt < MAX_CLUSTER_TIME_DIFFERENCE_MS
}

function isDisappearing(m: Message): boolean {
  return m.type !== 'info' && m.expiresInSeconds > 0
}

/** CVItemViewState.Builder 의 묶음/하단 정보 계산부 */
export function buildItemViewStates(
  items: readonly DisplayItem[],
  opts: { readonly isGroup: boolean; readonly now: Date; readonly collapseCutoffMs: number },
): RenderItem[] {
  return items.map((item, index): RenderItem => {
    const base: ItemViewState = {
      isFirstInCluster: true,
      isLastInCluster: true,
      shouldHideFooter: false,
      shouldShowSenderName: false,
      shouldShowSenderAvatar: false,
    }
    if (item.kind !== 'message') return { ...item, view: base }

    const message = item.message
    const prev = asMessage(items[index - 1])
    const next = asMessage(items[index + 1])
    const timestampText = formatTimestampShort(message.timestamp, opts.now)
    let view: ItemViewState = base

    switch (message.type) {
      case 'outgoing': {
        const isFirstInCluster = !(prev?.type === 'outgoing' && canClusterMessages(prev, message))
        let isLastInCluster = true
        let shouldHideFooter = false
        if (next?.type === 'outgoing' && canClusterMessages(message, next)) {
          isLastInCluster = false
          const state = messageState(message)
          shouldHideFooter =
            timestampText === formatTimestampShort(next.timestamp, opts.now) &&
            recipientStatus(message) === recipientStatus(next) &&
            state !== 'failed' &&
            state !== 'sending' &&
            state !== 'pending' &&
            !isDisappearing(message)
        }
        view = { ...base, isFirstInCluster, isLastInCluster, shouldHideFooter }
        break
      }
      case 'incoming': {
        const sameAuthor = (other: Message | null): other is Extract<Message, { type: 'incoming' }> =>
          other?.type === 'incoming' && other.authorId === message.authorId
        const isFirstInCluster = !(sameAuthor(prev) && canClusterMessages(prev, message))
        let isLastInCluster = true
        let shouldHideFooter = false
        if (sameAuthor(next) && canClusterMessages(message, next)) {
          isLastInCluster = false
          shouldHideFooter = timestampText === formatTimestampShort(next.timestamp, opts.now) && !isDisappearing(message)
        }
        let shouldShowSenderName = false
        let shouldShowSenderAvatar = false
        if (opts.isGroup) {
          // 직전 항목이 같은 발신자의 수신 메시지가 아니면 이름 표시(날짜 구분선이 끼면 다시 표시)
          const prevAuthor: ContactId | null = prev?.type === 'incoming' ? prev.authorId : null
          shouldShowSenderName = prevAuthor !== message.authorId
          const nextAuthor: ContactId | null = next?.type === 'incoming' ? next.authorId : null
          shouldShowSenderAvatar = nextAuthor !== message.authorId
        }
        view = { ...base, isFirstInCluster, isLastInCluster, shouldHideFooter, shouldShowSenderName, shouldShowSenderAvatar }
        break
      }
      case 'info': {
        // info 메시지는 종류가 같을 때만 묶는다
        const sameKind = (other: Message | null): boolean => other?.type === 'info' && other.info.kind === message.info.kind
        view = { ...base, isFirstInCluster: !sameKind(prev), isLastInCluster: !sameKind(next) }
        break
      }
      default: {
        const never: never = message
        throw new Error(`unknown message ${JSON.stringify(never)}`)
      }
    }

    if (message.receivedAt > opts.collapseCutoffMs) view = { ...view, shouldHideFooter: false }
    return { ...item, view }
  })
}
