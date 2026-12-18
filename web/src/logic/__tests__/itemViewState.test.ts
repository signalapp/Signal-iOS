import { describe, expect, it } from 'vitest'
import type { IncomingMessage, Message, OutgoingMessage } from '../../model/types'
import { buildDisplayItems, buildItemViewStates, canClusterMessages, MAX_CLUSTER_TIME_DIFFERENCE_MS } from '../itemViewState'
import { messageStateForRecipientStates, recipientStatus } from '../receiptStatus'

const now = new Date(2026, 11, 18, 15, 0)
let seq = 0
function out(ts: number, status: OutgoingMessage['recipientStates'][string]['status'] = 'delivered', extra: Partial<OutgoingMessage> = {}): OutgoingMessage {
  seq += 1
  return {
    type: 'outgoing', id: `o${seq}`, threadId: 't', sortId: seq, timestamp: ts, receivedAt: ts, body: 'x', quote: null,
    reactions: [], expiresInSeconds: 0, expireStartedAt: 0, recipientStates: { a: { status, statusTimestamp: ts } }, ...extra,
  }
}
function inc(ts: number, authorId = 'a', extra: Partial<IncomingMessage> = {}): IncomingMessage {
  seq += 1
  return { type: 'incoming', id: `i${seq}`, threadId: 't', sortId: seq, timestamp: ts, receivedAt: ts, authorId, body: 'y', quote: null, reactions: [], expiresInSeconds: 0, expireStartedAt: 0, isRead: true, ...extra }
}
const views = (ms: Message[], isGroup = false, unread: number | null = null) =>
  buildItemViewStates(buildDisplayItems(ms, unread, now), { isGroup, now, collapseCutoffMs: now.getTime() })

describe('messageStateForRecipientStates (우선순위 sending > pending > failed > sent)', () => {
  const s = (status: OutgoingMessage['recipientStates'][string]['status']) => ({ status, statusTimestamp: 0 })
  it('혼합 상태', () => {
    expect(messageStateForRecipientStates([s('failed'), s('sending')])).toBe('sending')
    expect(messageStateForRecipientStates([s('failed'), s('pending')])).toBe('pending')
    expect(messageStateForRecipientStates([s('failed'), s('read')])).toBe('failed')
    expect(messageStateForRecipientStates([s('skipped'), s('delivered')])).toBe('sent')
  })
  it('sent 계열은 viewed > read > delivered > sent 순으로 표시 상태 결정', () => {
    const m = out(0, 'sent', { recipientStates: { a: s('delivered'), b: s('read') } })
    expect(recipientStatus(m)).toBe('read')
  })
})

describe('canClusterMessages', () => {
  const base = now.getTime() - 60 * 60_000
  it('3분 미만이면 묶고 3분 이상이면 분리', () => {
    expect(canClusterMessages(out(base), out(base + MAX_CLUSTER_TIME_DIFFERENCE_MS - 1))).toBe(true)
    expect(canClusterMessages(out(base), out(base + MAX_CLUSTER_TIME_DIFFERENCE_MS))).toBe(false)
  })
  it('먼저 받은 메시지에 반응이 있으면 분리', () => {
    const left = out(base, 'delivered', { reactions: [{ emoji: '👍', reactorId: 'a', sentAt: base }] })
    expect(canClusterMessages(left, out(base + 1000))).toBe(false)
    expect(canClusterMessages(out(base + 1000), left)).toBe(false)
  })
})

describe('buildDisplayItems / buildItemViewStates', () => {
  it('날짜가 바뀌면 구분선, 첫 미읽음 앞에 새 메시지 구분선 1회', () => {
    const a = out(new Date(2026, 11, 17, 10).getTime())
    const b = inc(new Date(2026, 11, 18, 10).getTime(), 'a', { isRead: false })
    const c = inc(new Date(2026, 11, 18, 10, 1).getTime(), 'a', { isRead: false })
    const items = buildDisplayItems([a, b, c], b.sortId, now)
    expect(items.map((i) => i.kind)).toEqual(['dateHeader', 'message', 'dateHeader', 'unreadIndicator', 'message', 'message'])
  })
  it('같은 분·같은 상태의 연속 발신은 앞 메시지 하단 정보를 숨김, 전송 중은 항상 표시', () => {
    const t0 = now.getTime() - 2 * 60 * 60_000
    const v = views([out(t0), out(t0 + 1000), out(t0 + 2000, 'sending')])
    const msgs = v.filter((x) => x.kind === 'message')
    expect(msgs.map((x) => [x.view.isFirstInCluster, x.view.isLastInCluster, x.view.shouldHideFooter])).toEqual([
      [true, false, true],
      [false, false, false], // 다음 메시지와 상태가 달라 숨기지 않음
      [false, true, false],
    ])
  })
  it('그룹: 발신자 바뀌면 이름 표시, 같은 발신자 마지막에만 아바타', () => {
    const t0 = now.getTime() - 2 * 60 * 60_000
    const v = views([inc(t0, 'a'), inc(t0 + 1000, 'a'), inc(t0 + 2000, 'b')], true).filter((x) => x.kind === 'message')
    expect(v.map((x) => [x.view.shouldShowSenderName, x.view.shouldShowSenderAvatar])).toEqual([
      [true, false],
      [false, true],
      [true, true],
    ])
  })
  it('자동 삭제 메시지는 하단 정보를 숨기지 않음', () => {
    const t0 = now.getTime() - 2 * 60 * 60_000
    const v = views([out(t0, 'read', { expiresInSeconds: 30 }), out(t0 + 1000, 'read')]).filter((x) => x.kind === 'message')
    expect(v[0]?.view.shouldHideFooter).toBe(false)
  })
})
