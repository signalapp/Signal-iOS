// 원본: Signal/src/ViewControllers/HomeView/Chat List/CLVRenderState.swift, CLVLoader.swift,
//       SignalServiceKit/PinnedThreadManager/*, ChatListFilterStore.swift
// 채팅 목록의 섹션 구성(고정/일반/보관 진입점), 정렬, 읽지 않음 필터, 검색.

import type { Contact, ContactId, Message, Thread, ThreadId } from '../model/types'
import { t } from '../i18n/ko'
import { durationLabel } from './disappearing'

/** RemoteConfig.pinnedThreadLimit 의 기본값 */
export const MAX_PINNED_THREADS = 4

export interface ThreadSummary {
  readonly thread: Thread
  readonly displayName: string
  readonly snippet: string
  readonly lastMessageAt: number
  readonly unreadCount: number
  /** 읽지 않음 배지 표시 여부: 안 읽은 메시지가 있거나 수동 표시 */
  readonly hasUnread: boolean
  readonly isMuted: boolean
}

export interface ChatListState {
  readonly pinned: readonly ThreadSummary[]
  readonly unpinned: readonly ThreadSummary[]
  readonly archivedCount: number
}

export function contactName(contacts: ReadonlyMap<ContactId, Contact>, id: ContactId | 'self'): string {
  if (id === 'self') return t('YOU')
  return contacts.get(id)?.name ?? id
}

export function threadDisplayName(thread: Thread, contacts: ReadonlyMap<ContactId, Contact>): string {
  switch (thread.kind.kind) {
    case 'contact':
      return contactName(contacts, thread.kind.contactId)
    case 'group':
      return thread.kind.name
    case 'noteToSelf':
      return t('NOTE_TO_SELF')
    default: {
      const never: never = thread.kind
      throw new Error(`unknown thread kind ${JSON.stringify(never)}`)
    }
  }
}

export function isMuted(thread: Thread, nowMs: number): boolean {
  switch (thread.mute.kind) {
    case 'unmuted':
      return false
    case 'always':
      return true
    case 'until':
      return thread.mute.until > nowMs
    default: {
      const never: never = thread.mute
      throw new Error(`unknown mute ${JSON.stringify(never)}`)
    }
  }
}

export function messageSnippet(message: Message, contacts: ReadonlyMap<ContactId, Contact>, isGroup: boolean): string {
  switch (message.type) {
    case 'outgoing':
      return message.body
    case 'incoming':
      return isGroup ? `${contactName(contacts, message.authorId)}: ${message.body}` : message.body
    case 'info':
      return infoMessageText(message.info, contacts)
    default: {
      const never: never = message
      throw new Error(`unknown message ${JSON.stringify(never)}`)
    }
  }
}

export function infoMessageText(info: Extract<Message, { type: 'info' }>['info'], contacts: ReadonlyMap<ContactId, Contact>): string {
  switch (info.kind) {
    case 'disappearingTimerChanged':
      if (info.seconds <= 0) {
        return info.byId === 'self' ? t('DISAPPEARING_TIMER_DISABLED_BY_YOU') : t('DISAPPEARING_TIMER_DISABLED_BY', contactName(contacts, info.byId))
      }
      return info.byId === 'self'
        ? t('DISAPPEARING_TIMER_CHANGED_BY_YOU', durationLabel(info.seconds))
        : t('DISAPPEARING_TIMER_CHANGED_BY', contactName(contacts, info.byId), durationLabel(info.seconds))
    case 'groupCreated':
      return info.byId === 'self' ? t('GROUP_CREATED_BY_YOU') : t('GROUP_CREATED_INFO', contactName(contacts, info.byId))
    default: {
      const never: never = info
      throw new Error(`unknown info ${JSON.stringify(never)}`)
    }
  }
}

export function summarize(
  thread: Thread,
  messages: readonly Message[],
  contacts: ReadonlyMap<ContactId, Contact>,
  nowMs: number,
): ThreadSummary {
  let last: Message | undefined
  let unreadCount = 0
  for (const m of messages) {
    if (last === undefined || m.sortId > last.sortId) last = m
    if (m.type === 'incoming' && !m.isRead) unreadCount += 1
  }
  const isGroup = thread.kind.kind === 'group'
  return {
    thread,
    displayName: threadDisplayName(thread, contacts),
    snippet: last ? messageSnippet(last, contacts, isGroup) : '',
    lastMessageAt: last?.timestamp ?? thread.createdAt,
    unreadCount,
    hasUnread: unreadCount > 0 || thread.isMarkedUnread,
    isMuted: isMuted(thread, nowMs),
  }
}

export interface BuildOptions {
  readonly mode: 'inbox' | 'archive'
  readonly unreadOnly: boolean
  /** 읽지 않음 필터 중이라도 현재 열린 대화는 목록에서 빼지 않는다 (ChatListFilterStore 동작) */
  readonly selectedThreadId: ThreadId | null
}

/** 대화가 하나도 없는 빈 스레드는 목록에 표시하지 않는다 (shouldThreadBeVisible) */
function isVisible(s: ThreadSummary, messageCount: number): boolean {
  return messageCount > 0 || s.thread.draft.length > 0 || s.thread.pinnedOrder !== null
}

export function buildChatListState(
  summaries: readonly ThreadSummary[],
  messageCounts: ReadonlyMap<ThreadId, number>,
  opts: BuildOptions,
): ChatListState {
  const visible = summaries.filter((s) => isVisible(s, messageCounts.get(s.thread.id) ?? 0))
  const archivedCount = visible.filter((s) => s.thread.isArchived).length
  const inMode = visible.filter((s) => (opts.mode === 'archive' ? s.thread.isArchived : !s.thread.isArchived))
  const filtered = opts.unreadOnly ? inMode.filter((s) => s.hasUnread || s.thread.id === opts.selectedThreadId) : inMode
  const byRecency = (a: ThreadSummary, b: ThreadSummary): number => b.thread.lastActivityAt - a.thread.lastActivityAt
  // 보관함에는 고정 섹션이 없다
  if (opts.mode === 'archive') return { pinned: [], unpinned: [...filtered].sort(byRecency), archivedCount }
  const pinned = filtered.filter((s) => s.thread.pinnedOrder !== null).sort((a, b) => (a.thread.pinnedOrder ?? 0) - (b.thread.pinnedOrder ?? 0))
  const unpinned = filtered.filter((s) => s.thread.pinnedOrder === null).sort(byRecency)
  return { pinned, unpinned, archivedCount }
}

export type PinResult = { readonly ok: true; readonly order: number } | { readonly ok: false; readonly reason: 'limit' }

/** PinnedThreadManagerImpl.pinThread : 한도 초과 시 거부, 새로 고정한 대화는 맨 뒤 */
export function nextPinOrder(threads: readonly Thread[]): PinResult {
  const pinned = threads.filter((th) => th.pinnedOrder !== null)
  if (pinned.length >= MAX_PINNED_THREADS) return { ok: false, reason: 'limit' }
  const max = pinned.reduce((acc, th) => Math.max(acc, th.pinnedOrder ?? 0), 0)
  return { ok: true, order: max + 1 }
}

export interface SearchResults {
  readonly conversations: readonly ThreadSummary[]
  readonly contacts: readonly Contact[]
  readonly messages: ReadonlyArray<{ readonly summary: ThreadSummary; readonly message: Message; readonly text: string }>
}

/** FullTextSearcher 단순 대체: 대소문자 무시 부분 일치 */
export function search(
  query: string,
  summaries: readonly ThreadSummary[],
  contacts: readonly Contact[],
  messagesByThread: ReadonlyMap<ThreadId, readonly Message[]>,
  contactMap: ReadonlyMap<ContactId, Contact>,
): SearchResults {
  const q = query.trim().toLocaleLowerCase('ko-KR')
  if (q.length === 0) return { conversations: [], contacts: [], messages: [] }
  const has = (s: string): boolean => s.toLocaleLowerCase('ko-KR').includes(q)
  const conversations = summaries.filter((s) => has(s.displayName))
  const contactsWithThread = new Set(
    summaries.flatMap((s) => (s.thread.kind.kind === 'contact' ? [s.thread.kind.contactId] : [])),
  )
  const otherContacts = contacts.filter((c) => !contactsWithThread.has(c.id) && (has(c.name) || c.phone.replace(/\D/g, '').includes(q.replace(/\D/g, '') || '\u0000')))
  const messages: Array<{ summary: ThreadSummary; message: Message; text: string }> = []
  for (const summary of summaries) {
    for (const m of messagesByThread.get(summary.thread.id) ?? []) {
      if (m.type === 'info') continue
      if (has(m.body)) messages.push({ summary, message: m, text: messageSnippet(m, contactMap, summary.thread.kind.kind === 'group') })
    }
  }
  messages.sort((a, b) => b.message.timestamp - a.message.timestamp)
  return { conversations, contacts: otherContacts, messages }
}
