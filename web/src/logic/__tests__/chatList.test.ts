import { describe, expect, it } from 'vitest'
import type { Thread } from '../../model/types'
import { buildChatListState, MAX_PINNED_THREADS, nextPinOrder, type ThreadSummary } from '../chatList'

function th(id: string, extra: Partial<Thread> = {}): Thread {
  return { id, kind: { kind: 'noteToSelf' }, createdAt: 0, pinnedOrder: null, isArchived: false, isMarkedUnread: false, mute: { kind: 'unmuted' }, disappearingSeconds: 0, draft: '', lastActivityAt: 0, ...extra }
}
const sum = (thread: Thread, unread = 0): ThreadSummary => ({ thread, displayName: thread.id, snippet: '', lastMessageAt: 0, unreadCount: unread, hasUnread: unread > 0 || thread.isMarkedUnread, isMuted: false })

describe('chat list', () => {
  const threads = [th('a', { lastActivityAt: 1 }), th('b', { lastActivityAt: 3 }), th('c', { lastActivityAt: 2, pinnedOrder: 2 }), th('d', { lastActivityAt: 9, pinnedOrder: 1 }), th('e', { lastActivityAt: 5, isArchived: true })]
  const counts = new Map(threads.map((x) => [x.id, 1]))
  it('고정은 고정 순서, 나머지는 최근 활동순, 보관은 개수만', () => {
    const s = buildChatListState(threads.map((x) => sum(x, x.id === 'a' ? 2 : 0)), counts, { mode: 'inbox', unreadOnly: false, selectedThreadId: null })
    expect(s.pinned.map((x) => x.thread.id)).toEqual(['d', 'c'])
    expect(s.unpinned.map((x) => x.thread.id)).toEqual(['b', 'a'])
    expect(s.archivedCount).toBe(1)
  })
  it('읽지 않음 필터는 선택된 대화를 유지', () => {
    const s = buildChatListState(threads.map((x) => sum(x, x.id === 'a' ? 2 : 0)), counts, { mode: 'inbox', unreadOnly: true, selectedThreadId: 'b' })
    expect(s.unpinned.map((x) => x.thread.id)).toEqual(['b', 'a'])
    expect(s.pinned).toEqual([])
  })
  it('메시지 없는 대화는 숨김', () => {
    const s = buildChatListState([sum(th('z'))], new Map(), { mode: 'inbox', unreadOnly: false, selectedThreadId: null })
    expect(s.unpinned).toEqual([])
  })
  it(`고정 한도 ${MAX_PINNED_THREADS}개`, () => {
    expect(nextPinOrder([th('1', { pinnedOrder: 1 }), th('2', { pinnedOrder: 4 })])).toEqual({ ok: true, order: 5 })
    expect(nextPinOrder([1, 2, 3, 4].map((n) => th(String(n), { pinnedOrder: n })))).toEqual({ ok: false, reason: 'limit' })
  })
})
