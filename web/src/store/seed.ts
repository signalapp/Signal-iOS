// 데모용 가상 데이터. 실존 인물과 무관.
import type { AppSettings, Contact, Message, OutgoingMessage, IncomingMessage, Thread } from '../model/types'

export const DEFAULT_SETTINGS: AppSettings = {
  theme: 'system',
  readReceipts: true,
  typingIndicators: true,
  linkPreviews: true,
  profile: { givenName: '지우', familyName: '한', about: '웹 프로토타입 사용 중', colorIndex: 3 },
  simulateNetworkFailure: false,
}

export const SEED_CONTACTS: Contact[] = [
  { id: 'c-minjun', name: '김민준', phone: '+82 10-1234-0001', about: '커피 좋아함', colorIndex: 0 },
  { id: 'c-seoyeon', name: '이서연', phone: '+82 10-1234-0002', about: '출장 중', colorIndex: 1 },
  { id: 'c-jiho', name: '박지호', phone: '+82 10-1234-0003', about: '', colorIndex: 2 },
  { id: 'c-yuna', name: '최유나', phone: '+82 10-1234-0004', about: '주말엔 산', colorIndex: 4 },
  { id: 'c-haneul', name: '정하늘', phone: '+82 10-1234-0005', about: '', colorIndex: 5 },
  { id: 'c-doyun', name: '강도윤', phone: '+82 10-1234-0006', about: '바쁨', colorIndex: 6 },
  { id: 'c-seoa', name: '윤서아', phone: '+82 10-1234-0007', about: '', colorIndex: 7 },
  { id: 'c-taeyang', name: '임태양', phone: '+82 10-1234-0008', about: '', colorIndex: 8 },
]

const MIN = 60_000
const HOUR = 60 * MIN
const DAY = 24 * HOUR

export function buildSeed(now: number): { threads: Thread[]; messages: Message[]; seq: number } {
  let seq = 0
  const messages: Message[] = []
  const thread = (id: string, kind: Thread['kind'], extra: Partial<Thread> = {}): Thread => ({
    id, kind, createdAt: now - 30 * DAY, pinnedOrder: null, isArchived: false, isMarkedUnread: false,
    mute: { kind: 'unmuted' }, disappearingSeconds: 0, draft: '', lastActivityAt: 0, ...extra,
  })
  const out = (threadId: string, at: number, body: string, recipients: string[], status: 'read' | 'delivered' | 'sent' = 'read', extra: Partial<OutgoingMessage> = {}): void => {
    seq += 1
    messages.push({
      type: 'outgoing', id: `m${seq}`, threadId, sortId: seq, timestamp: at, receivedAt: at, body, quote: null, reactions: [],
      expiresInSeconds: 0, expireStartedAt: 0,
      recipientStates: Object.fromEntries(recipients.map((r) => [r, { status, statusTimestamp: at + MIN }])), ...extra,
    })
  }
  const inc = (threadId: string, at: number, authorId: string, body: string, isRead = true, extra: Partial<IncomingMessage> = {}): void => {
    seq += 1
    messages.push({ type: 'incoming', id: `m${seq}`, threadId, sortId: seq, timestamp: at, receivedAt: at, authorId, body, quote: null, reactions: [], expiresInSeconds: 0, expireStartedAt: 0, isRead, ...extra })
  }

  const threads: Thread[] = [
    thread('t-minjun', { kind: 'contact', contactId: 'c-minjun' }, { pinnedOrder: 1 }),
    thread('t-hiking', { kind: 'group', name: '주말 등산 모임', memberIds: ['c-yuna', 'c-jiho', 'c-haneul'] }, { pinnedOrder: 2 }),
    thread('t-seoyeon', { kind: 'contact', contactId: 'c-seoyeon' }),
    thread('t-jiho', { kind: 'contact', contactId: 'c-jiho' }, { disappearingSeconds: 5 * 60 }),
    thread('t-note', { kind: 'noteToSelf' }),
    thread('t-doyun', { kind: 'contact', contactId: 'c-doyun' }, { mute: { kind: 'always' } }),
    thread('t-seoa', { kind: 'contact', contactId: 'c-seoa' }, { isArchived: true }),
  ]

  // 김민준: 오늘, 3분 내 묶음 + 3분 넘는 간격 + 반응
  const m0 = now - 3 * HOUR
  inc('t-minjun', m0 - DAY, 'c-minjun', '내일 점심 같이 할래?')
  out('t-minjun', m0 - DAY + 2 * MIN, '좋아! 12시 반 어때?', ['c-minjun'])
  inc('t-minjun', m0 - DAY + 3 * MIN, 'c-minjun', '콜', true, { reactions: [{ emoji: '👍', reactorId: 'self', sentAt: m0 - DAY + 4 * MIN }] })
  inc('t-minjun', m0, 'c-minjun', '오늘 회의 자료 봤어?')
  inc('t-minjun', m0 + 20_000, 'c-minjun', '3번 슬라이드 숫자가 좀 이상한 것 같아')
  out('t-minjun', m0 + 10 * MIN, '방금 확인했어. 합계가 안 맞네', ['c-minjun'])
  out('t-minjun', m0 + 10 * MIN + 15_000, '수정해서 다시 올릴게', ['c-minjun'])
  inc('t-minjun', now - 4 * MIN, 'c-minjun', '고마워 👍', false)

  // 등산 모임: 그룹, 발신자 이름/아바타 규칙
  seq += 1
  messages.push({ type: 'info', id: `m${seq}`, threadId: 't-hiking', sortId: seq, timestamp: now - 5 * DAY, receivedAt: now - 5 * DAY, info: { kind: 'groupCreated', byId: 'c-yuna' } })
  const h0 = now - 5 * DAY + 5 * MIN
  inc('t-hiking', h0, 'c-yuna', '이번 주 토요일 북한산 어때요?')
  inc('t-hiking', h0 + 30_000, 'c-yuna', '아침 8시 구파발역 집합')
  inc('t-hiking', h0 + 2 * MIN, 'c-jiho', '저 참석이요')
  out('t-hiking', h0 + 5 * MIN, '저도 갈게요!', ['c-yuna', 'c-jiho', 'c-haneul'])
  inc('t-hiking', now - 50 * MIN, 'c-haneul', '날씨 예보 보니 토요일 오전에 비 소식 있네요', false)
  inc('t-hiking', now - 49 * MIN, 'c-yuna', '그럼 일요일로 미룰까요?', false)

  // 이서연: 지난주
  const s0 = now - 9 * DAY
  out('t-seoyeon', s0, '출장 잘 다녀와', ['c-seoyeon'])
  inc('t-seoyeon', s0 + 30 * MIN, 'c-seoyeon', '고마워! 다음 주 수요일에 돌아가')

  // 박지호: 자동 삭제 5분
  seq += 1
  messages.push({ type: 'info', id: `m${seq}`, threadId: 't-jiho', sortId: seq, timestamp: now - 2 * DAY, receivedAt: now - 2 * DAY, info: { kind: 'disappearingTimerChanged', seconds: 5 * 60, byId: 'c-jiho' } })
  inc('t-jiho', now - 2 * DAY + MIN, 'c-jiho', '이 메시지는 읽고 5분 뒤 사라져', false, { expiresInSeconds: 5 * 60 })

  // 개인 메모
  out('t-note', now - 6 * HOUR, '장보기: 우유, 계란, 두부', [], 'sent')

  // 강도윤: 알림 끔
  inc('t-doyun', now - 2 * DAY - 3 * HOUR, 'c-doyun', '보고서 마감 금요일로 연기됐어요')

  // 윤서아: 보관됨
  inc('t-seoa', now - 40 * DAY, 'c-seoa', '사진 보내줘서 고마워요')

  const last = new Map<string, number>()
  for (const m of messages) last.set(m.threadId, Math.max(last.get(m.threadId) ?? 0, m.timestamp))
  return { threads: threads.map((th) => ({ ...th, lastActivityAt: last.get(th.id) ?? th.createdAt })), messages, seq }
}
