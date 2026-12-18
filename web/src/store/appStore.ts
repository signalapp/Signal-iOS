// 원본 대응: SignalServiceKit 의 MessageSender / MessageReceiver / ReceiptManager /
//   TypingIndicators / DisappearingMessagesJob / ThreadStore 를 한 곳에 단순화한 목(mock) 백엔드.
// 실제 네트워크, 암호화(libsignal), 서버 통신은 없다. 상태는 IndexedDB 에 보존한다.

import type {
  AppSettings, Contact, ContactId, IncomingMessage, Message, MessageId, MuteState, OutgoingMessage, Quote, RecipientStatus, Thread, ThreadId,
} from '../model/types'
import { Database, type WriteOp } from './db'
import { buildSeed, DEFAULT_SETTINGS, SEED_CONTACTS } from './seed'
import { nextPinOrder } from '../logic/chatList'
import { expiresAt } from '../logic/disappearing'

export interface AppState {
  readonly ready: boolean
  readonly contacts: ReadonlyMap<ContactId, Contact>
  readonly threads: ReadonlyMap<ThreadId, Thread>
  readonly messages: ReadonlyMap<ThreadId, readonly Message[]>
  readonly settings: AppSettings
  /** 입력 중인 상대 (threadId → contactId) */
  readonly typing: ReadonlyMap<ThreadId, ContactId>
  /** 1초마다 갱신되는 현재 시각. 상대 시간 표시와 자동 삭제에 사용 */
  readonly now: number
}

type Listener = () => void

const REPLIES = ['좋아요 😊', 'ㅋㅋㅋ 알겠어', '확인했어요', '잠깐만, 지금 이동 중이라 이따 볼게', '오 진짜?', '그거 좋은 생각이다', '내일 다시 얘기하자', '👍']

const STATUS_DELAYS: ReadonlyArray<{ readonly at: number; readonly status: RecipientStatus }> = [
  { at: 600, status: 'sent' },
  { at: 1600, status: 'delivered' },
  { at: 3600, status: 'read' },
]

export class AppStore {
  private state: AppState = {
    ready: false, contacts: new Map(), threads: new Map(), messages: new Map(), settings: DEFAULT_SETTINGS, typing: new Map(), now: Date.now(),
  }
  private listeners = new Set<Listener>()
  private db: Database | null = null
  private seq = 0
  private timers = new Set<ReturnType<typeof setTimeout>>()
  /** 화면에 열려 있는 대화. 여기로 들어온 메시지는 즉시 읽음 처리 */
  private activeThreadId: ThreadId | null = null

  getState = (): AppState => this.state
  subscribe = (l: Listener): (() => void) => {
    this.listeners.add(l)
    return () => this.listeners.delete(l)
  }

  private set(patch: Partial<AppState>): void {
    this.state = { ...this.state, ...patch }
    for (const l of this.listeners) l()
  }

  private persist(ops: WriteOp[]): void {
    if (!this.db) return
    this.db.write(ops).catch((e: unknown) => console.error('[signalize] IndexedDB 쓰기 실패', e))
  }

  private later(ms: number, fn: () => void): void {
    const id = setTimeout(() => {
      this.timers.delete(id)
      fn()
    }, ms)
    this.timers.add(id)
  }

  async init(factory?: IDBFactory): Promise<void> {
    try {
      this.db = await Database.open(factory)
      const snap = await this.db.loadAll()
      if (snap.settings === null) {
        await this.seed()
      } else {
        this.seq = snap.seq
        this.load(snap.contacts, snap.threads, snap.messages, snap.settings)
      }
    } catch (e) {
      // 사파리 사생활 보호 모드 등 IndexedDB 불가 환경: 메모리에서만 동작
      console.warn('[signalize] IndexedDB 사용 불가, 메모리 모드로 실행', e)
      this.db = null
      await this.seed()
    }
    setInterval(() => this.tick(), 1000)
  }

  private load(contacts: Contact[], threads: Thread[], messages: Message[], settings: AppSettings): void {
    const byThread = new Map<ThreadId, Message[]>()
    for (const m of messages) {
      const list = byThread.get(m.threadId) ?? []
      list.push(m)
      byThread.set(m.threadId, list)
    }
    for (const list of byThread.values()) list.sort((a, b) => a.sortId - b.sortId)
    this.set({
      ready: true,
      contacts: new Map(contacts.map((c) => [c.id, c])),
      threads: new Map(threads.map((th) => [th.id, th])),
      messages: byThread,
      settings: { ...DEFAULT_SETTINGS, ...settings },
      now: Date.now(),
    })
  }

  private async seed(): Promise<void> {
    const now = Date.now()
    const { threads, messages, seq } = buildSeed(now)
    this.seq = seq
    const ops: WriteOp[] = [
      { kind: 'clear', store: 'contacts' }, { kind: 'clear', store: 'threads' }, { kind: 'clear', store: 'messages' },
      ...SEED_CONTACTS.map((value): WriteOp => ({ kind: 'put', store: 'contacts', value })),
      ...threads.map((value): WriteOp => ({ kind: 'put', store: 'threads', value })),
      ...messages.map((value): WriteOp => ({ kind: 'put', store: 'messages', value })),
      { kind: 'put', store: 'kv', key: 'settings', value: DEFAULT_SETTINGS },
      { kind: 'put', store: 'kv', key: 'seq', value: seq },
    ]
    if (this.db) await this.db.write(ops)
    this.load(SEED_CONTACTS, threads, messages, DEFAULT_SETTINGS)
  }

  async resetDemo(): Promise<void> {
    for (const id of this.timers) clearTimeout(id)
    this.timers.clear()
    this.set({ typing: new Map() })
    await this.seed()
  }

  private nextSeq(): number {
    this.seq += 1
    this.persist([{ kind: 'put', store: 'kv', key: 'seq', value: this.seq }])
    return this.seq
  }

  // ───────── 스레드 ─────────

  private putThread(thread: Thread): void {
    const threads = new Map(this.state.threads)
    threads.set(thread.id, thread)
    this.set({ threads })
    this.persist([{ kind: 'put', store: 'threads', value: thread }])
  }

  private updateThread(id: ThreadId, patch: Partial<Thread>): void {
    const th = this.state.threads.get(id)
    if (th) this.putThread({ ...th, ...patch })
  }

  setActiveThread(id: ThreadId | null): void {
    this.activeThreadId = id
    if (id) this.markRead(id)
  }

  /** 1:1 대화를 찾거나 새로 만든다 (TSContactThread.getOrCreateThread) */
  getOrCreateContactThread(contactId: ContactId): ThreadId {
    for (const th of this.state.threads.values()) {
      if (th.kind.kind === 'contact' && th.kind.contactId === contactId) return th.id
    }
    const now = Date.now()
    const thread: Thread = {
      id: `t-${crypto.randomUUID()}`, kind: { kind: 'contact', contactId }, createdAt: now, pinnedOrder: null, isArchived: false,
      isMarkedUnread: false, mute: { kind: 'unmuted' }, disappearingSeconds: 0, draft: '', lastActivityAt: now,
    }
    this.putThread(thread)
    return thread.id
  }

  getOrCreateNoteToSelf(): ThreadId {
    for (const th of this.state.threads.values()) if (th.kind.kind === 'noteToSelf') return th.id
    const now = Date.now()
    const thread: Thread = {
      id: `t-${crypto.randomUUID()}`, kind: { kind: 'noteToSelf' }, createdAt: now, pinnedOrder: null, isArchived: false,
      isMarkedUnread: false, mute: { kind: 'unmuted' }, disappearingSeconds: 0, draft: '', lastActivityAt: now,
    }
    this.putThread(thread)
    return thread.id
  }

  createGroup(name: string, memberIds: readonly ContactId[]): ThreadId {
    const now = Date.now()
    const thread: Thread = {
      id: `t-${crypto.randomUUID()}`, kind: { kind: 'group', name, memberIds: [...memberIds] }, createdAt: now, pinnedOrder: null,
      isArchived: false, isMarkedUnread: false, mute: { kind: 'unmuted' }, disappearingSeconds: 0, draft: '', lastActivityAt: now,
    }
    this.putThread(thread)
    this.appendMessage({ type: 'info', id: `m-${crypto.randomUUID()}`, threadId: thread.id, sortId: this.nextSeq(), timestamp: now, receivedAt: now, info: { kind: 'groupCreated', byId: 'self' } })
    return thread.id
  }

  /** PinnedThreadManager.pinThread. 한도 초과면 false */
  setPinned(id: ThreadId, pinned: boolean): boolean {
    if (!pinned) {
      this.updateThread(id, { pinnedOrder: null })
      return true
    }
    const r = nextPinOrder([...this.state.threads.values()])
    if (!r.ok) return false
    // 고정하면 보관 해제 (iOS 동작)
    this.updateThread(id, { pinnedOrder: r.order, isArchived: false })
    return true
  }

  /** 보관하면 고정도 해제된다 (ThreadAssociatedData.updateWith(isArchived:)) */
  setArchived(id: ThreadId, archived: boolean): void {
    this.updateThread(id, archived ? { isArchived: true, pinnedOrder: null } : { isArchived: false })
  }

  setMarkedUnread(id: ThreadId, unread: boolean): void {
    if (unread) this.updateThread(id, { isMarkedUnread: true })
    else this.markRead(id)
  }

  setMute(id: ThreadId, mute: MuteState): void {
    this.updateThread(id, { mute })
  }

  setDraft(id: ThreadId, draft: string): void {
    const th = this.state.threads.get(id)
    if (th && th.draft !== draft) this.putThread({ ...th, draft })
  }

  setDisappearing(id: ThreadId, seconds: number): void {
    const th = this.state.threads.get(id)
    if (!th || th.disappearingSeconds === seconds) return
    this.updateThread(id, { disappearingSeconds: seconds })
    const now = Date.now()
    this.appendMessage({ type: 'info', id: `m-${crypto.randomUUID()}`, threadId: id, sortId: this.nextSeq(), timestamp: now, receivedAt: now, info: { kind: 'disappearingTimerChanged', seconds, byId: 'self' } })
  }

  deleteThread(id: ThreadId): void {
    const threads = new Map(this.state.threads)
    threads.delete(id)
    const messages = new Map(this.state.messages)
    const removed = messages.get(id) ?? []
    messages.delete(id)
    this.set({ threads, messages })
    this.persist([{ kind: 'delete', store: 'threads', key: id }, ...removed.map((m): WriteOp => ({ kind: 'delete', store: 'messages', key: m.id }))])
  }

  // ───────── 메시지 ─────────

  private putMessages(threadId: ThreadId, list: readonly Message[], ops: WriteOp[]): void {
    const messages = new Map(this.state.messages)
    messages.set(threadId, [...list].sort((a, b) => a.sortId - b.sortId))
    this.set({ messages })
    this.persist(ops)
  }

  private appendMessage(message: Message): void {
    const list = [...(this.state.messages.get(message.threadId) ?? []), message]
    this.putMessages(message.threadId, list, [{ kind: 'put', store: 'messages', value: message }])
    // 새 메시지가 오면 보관함에서 꺼낸다 (알림 끈 대화는 보관 유지)
    const th = this.state.threads.get(message.threadId)
    if (th) {
      const unarchive = th.isArchived && message.type === 'incoming' && th.mute.kind === 'unmuted'
      this.updateThread(th.id, { lastActivityAt: Math.max(th.lastActivityAt, message.timestamp), ...(unarchive ? { isArchived: false } : {}) })
    }
  }

  private updateMessage(threadId: ThreadId, id: MessageId, fn: (m: Message) => Message): void {
    const list = this.state.messages.get(threadId)
    if (!list) return
    let changed: Message | null = null
    const next = list.map((m) => {
      if (m.id !== id) return m
      changed = fn(m)
      return changed
    })
    if (changed) this.putMessages(threadId, next, [{ kind: 'put', store: 'messages', value: changed }])
  }

  private recipientsOf(thread: Thread): ContactId[] {
    switch (thread.kind.kind) {
      case 'contact':
        return [thread.kind.contactId]
      case 'group':
        return [...thread.kind.memberIds]
      case 'noteToSelf':
        return []
      default: {
        const never: never = thread.kind
        throw new Error(`unknown kind ${JSON.stringify(never)}`)
      }
    }
  }

  sendMessage(threadId: ThreadId, body: string, quote: Quote | null): void {
    const thread = this.state.threads.get(threadId)
    const text = body.trim()
    if (!thread || text.length === 0) return
    const now = Date.now()
    const recipients = this.recipientsOf(thread)
    const message: OutgoingMessage = {
      type: 'outgoing', id: `m-${crypto.randomUUID()}`, threadId, sortId: this.nextSeq(), timestamp: now, receivedAt: now, body: text, quote,
      reactions: [], expiresInSeconds: thread.disappearingSeconds,
      // 보낸 메시지의 자동 삭제 타이머는 전송 시점부터 (OWSDisappearingMessagesJob)
      expireStartedAt: thread.disappearingSeconds > 0 ? now : 0,
      recipientStates: Object.fromEntries(recipients.map((r) => [r, { status: 'sending' as const, statusTimestamp: now }])),
    }
    this.appendMessage(message)
    this.updateThread(threadId, { draft: '', isArchived: false })
    this.simulateDelivery(message, recipients)
  }

  resend(threadId: ThreadId, id: MessageId): void {
    const m = this.state.messages.get(threadId)?.find((x) => x.id === id)
    if (m?.type !== 'outgoing') return
    const recipients = Object.keys(m.recipientStates)
    const now = Date.now()
    this.updateMessage(threadId, id, (x) =>
      x.type === 'outgoing'
        ? { ...x, recipientStates: Object.fromEntries(Object.entries(x.recipientStates).map(([k, v]) => [k, v.status === 'failed' ? { status: 'sending' as const, statusTimestamp: now } : v])) }
        : x,
    )
    this.simulateDelivery(m, recipients)
  }

  private setRecipientStatus(threadId: ThreadId, id: MessageId, contactId: ContactId, status: RecipientStatus): void {
    this.updateMessage(threadId, id, (m) => {
      if (m.type !== 'outgoing') return m
      const cur = m.recipientStates[contactId]
      if (!cur) return m
      return { ...m, recipientStates: { ...m.recipientStates, [contactId]: { status, statusTimestamp: Date.now() } } }
    })
  }

  /** 서버 응답(sent) → 배달 확인(delivered) → 읽음 확인(read) 순서를 시간차로 흉내 */
  private simulateDelivery(message: OutgoingMessage, recipients: readonly ContactId[]): void {
    if (this.state.settings.simulateNetworkFailure) {
      this.later(1200, () => recipients.forEach((r) => this.setRecipientStatus(message.threadId, message.id, r, 'failed')))
      return
    }
    recipients.forEach((r, i) => {
      for (const step of STATUS_DELAYS) {
        // 읽음 확인은 상호적: 내가 끄면 상대 읽음도 표시하지 않는다
        if (step.status === 'read' && !this.state.settings.readReceipts) continue
        this.later(step.at + i * 250, () => this.setRecipientStatus(message.threadId, message.id, r, step.status))
      }
    })
    const thread = this.state.threads.get(message.threadId)
    if (!thread || recipients.length === 0) return
    // 상대 응답: 1:1 은 항상, 그룹은 임의의 한 명
    const responder = recipients[Math.floor(Math.random() * recipients.length)]
    if (responder === undefined) return
    this.later(4200, () => {
      if (this.state.settings.typingIndicators) this.setTyping(message.threadId, responder)
      this.later(2400, () => {
        this.setTyping(message.threadId, null)
        this.receiveMessage(message.threadId, responder, REPLIES[Math.floor(Math.random() * REPLIES.length)] ?? '👍')
      })
    })
  }

  private setTyping(threadId: ThreadId, contactId: ContactId | null): void {
    const typing = new Map(this.state.typing)
    if (contactId) typing.set(threadId, contactId)
    else typing.delete(threadId)
    this.set({ typing })
  }

  receiveMessage(threadId: ThreadId, authorId: ContactId, body: string): void {
    const thread = this.state.threads.get(threadId)
    if (!thread) return
    const now = Date.now()
    const isActive = this.activeThreadId === threadId && document.visibilityState === 'visible'
    const message: IncomingMessage = {
      type: 'incoming', id: `m-${crypto.randomUUID()}`, threadId, sortId: this.nextSeq(), timestamp: now, receivedAt: now, authorId, body, quote: null,
      reactions: [], expiresInSeconds: thread.disappearingSeconds, expireStartedAt: isActive && thread.disappearingSeconds > 0 ? now : 0, isRead: isActive,
    }
    this.appendMessage(message)
  }

  /** OWSReceiptManager.markAsReadLocally: 미읽음 해제 + 받은 자동 삭제 메시지 타이머 시작 */
  markRead(threadId: ThreadId): void {
    const list = this.state.messages.get(threadId) ?? []
    const now = Date.now()
    const changed: Message[] = []
    const next = list.map((m) => {
      if (m.type !== 'incoming' || m.isRead) return m
      const u: IncomingMessage = { ...m, isRead: true, expireStartedAt: m.expiresInSeconds > 0 ? now : 0 }
      changed.push(u)
      return u
    })
    if (changed.length > 0) this.putMessages(threadId, next, changed.map((value): WriteOp => ({ kind: 'put', store: 'messages', value })))
    const th = this.state.threads.get(threadId)
    if (th?.isMarkedUnread) this.updateThread(threadId, { isMarkedUnread: false })
  }

  /** 반응은 1인 1개. 같은 이모지를 다시 누르면 취소 */
  toggleReaction(threadId: ThreadId, id: MessageId, emoji: string): void {
    this.updateMessage(threadId, id, (m) => {
      if (m.type === 'info') return m
      const mine = m.reactions.find((r) => r.reactorId === 'self')
      const others = m.reactions.filter((r) => r.reactorId !== 'self')
      const reactions = mine?.emoji === emoji ? others : [...others, { emoji, reactorId: 'self' as const, sentAt: Date.now() }]
      return { ...m, reactions }
    })
  }

  deleteMessage(threadId: ThreadId, id: MessageId): void {
    const list = this.state.messages.get(threadId)
    if (!list) return
    this.putMessages(threadId, list.filter((m) => m.id !== id), [{ kind: 'delete', store: 'messages', key: id }])
  }

  updateSettings(patch: Partial<AppSettings>): void {
    const settings = { ...this.state.settings, ...patch }
    this.set({ settings })
    this.persist([{ kind: 'put', store: 'kv', key: 'settings', value: settings }])
  }

  /** DisappearingMessagesJob: 만료된 메시지 삭제 + 시계 갱신 */
  private tick(): void {
    const now = Date.now()
    const ops: WriteOp[] = []
    let messages: Map<ThreadId, readonly Message[]> | null = null
    for (const [threadId, list] of this.state.messages) {
      const kept = list.filter((m) => {
        if (m.type === 'info') return true
        const end = expiresAt(m)
        const expired = end !== null && end <= now
        if (expired) ops.push({ kind: 'delete', store: 'messages', key: m.id })
        return !expired
      })
      if (kept.length !== list.length) {
        messages ??= new Map(this.state.messages)
        messages.set(threadId, kept)
      }
    }
    this.set(messages ? { now, messages } : { now })
    this.persist(ops)
  }
}

export const appStore = new AppStore()
