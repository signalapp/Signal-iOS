// 원본: Signal/ConversationView/* (ConversationViewController, CVComponentMessage, CVComponentFooter,
//       CVComponentDateHeader, CVComponentUnreadIndicator, ConversationInputToolbar)
import { useEffect, useLayoutEffect, useMemo, useRef, useState, type ReactElement } from 'react'
import type { IncomingMessage, Message, OutgoingMessage, Quote, ThreadId } from '../model/types'
import { t } from '../i18n/ko'
import { contactName, infoMessageText, summarize } from '../logic/chatList'
import { formatDateHeaderForCVC, formatLongDateTime, formatMessageTimestampForCVC } from '../logic/dateUtil'
import { durationLabel, remainingFraction } from '../logic/disappearing'
import { buildDisplayItems, buildItemViewStates, type RenderItem } from '../logic/itemViewState'
import { messageState, receiptStatusAndMessage, recipientStatusAndStatusMessage } from '../logic/receiptStatus'
import { appStore } from '../store/appStore'
import { useApp } from './hooks'
import { Avatar } from './Avatar'
import { threadAvatar } from './ChatList'
import { Menu, Sheet, type MenuItem } from './Sheet'
import { IconBack, IconClose, IconCopy, IconInfo, IconMore, IconMute, IconReply, IconSend, IconTimer, IconTrash, StatusIcon, TimerPie } from './icons'

/** 원본 기본 반응 이모지 (ReactionManager.defaultEmojiSet) */
const QUICK_REACTIONS = ['❤️', '👍', '👎', '😂', '😮', '😢']

type BodyMessage = OutgoingMessage | IncomingMessage

const NO_MESSAGES: readonly Message[] = []

export function Conversation({ threadId, onBack, onOpenSettings, showBack }: { readonly threadId: ThreadId; readonly onBack: () => void; readonly onOpenSettings: () => void; readonly showBack: boolean }): ReactElement {
  const app = useApp()
  const thread = app.threads.get(threadId)
  const messages = app.messages.get(threadId) ?? NO_MESSAGES

  // 대화를 연 시점의 첫 미읽음 위치를 고정 (MessageLoader.oldestUnreadSortId)
  const [oldestUnreadSortId] = useState<number | null>(() => messages.find((m) => m.type === 'incoming' && !m.isRead)?.sortId ?? null)
  useEffect(() => {
    appStore.setActiveThread(threadId)
    const onVis = (): void => { if (document.visibilityState === 'visible') appStore.markRead(threadId) }
    document.addEventListener('visibilitychange', onVis)
    return () => {
      document.removeEventListener('visibilitychange', onVis)
      appStore.setActiveThread(null)
    }
  }, [threadId])
  // 열려 있는 동안 들어온 메시지는 바로 읽음
  const unreadNow = messages.some((m) => m.type === 'incoming' && !m.isRead)
  useEffect(() => { if (unreadNow && document.visibilityState === 'visible') appStore.markRead(threadId) }, [unreadNow, threadId])

  const minuteNow = Math.floor(app.now / 60_000) * 60_000
  const isGroup = thread?.kind.kind === 'group'
  const items = useMemo(() => {
    const now = new Date(minuteNow + 59_999)
    return buildItemViewStates(buildDisplayItems(messages, oldestUnreadSortId, now), { isGroup, now, collapseCutoffMs: now.getTime() })
  }, [messages, oldestUnreadSortId, isGroup, minuteNow])

  const [replyTo, setReplyTo] = useState<Quote | null>(null)
  const [details, setDetails] = useState<BodyMessage | null>(null)
  const [menu, setMenu] = useState<{ readonly m: BodyMessage; readonly x: number; readonly y: number } | null>(null)

  const scroller = useRef<HTMLDivElement>(null)
  const stick = useRef(true)
  const typingContact = app.typing.get(threadId)
  useLayoutEffect(() => {
    const el = scroller.current
    if (el && stick.current) el.scrollTop = el.scrollHeight
  }, [items.length, typingContact])

  if (!thread) return <section className="pane conv-pane"><div className="empty"><p>대화를 찾을 수 없습니다.</p></div></section>

  const summary = summarize(thread, messages, app.contacts, app.now)
  const subtitle = thread.kind.kind === 'group'
    ? thread.kind.memberIds.map((id) => contactName(app.contacts, id)).join(', ')
    : thread.kind.kind === 'contact' ? (app.contacts.get(thread.kind.contactId)?.phone ?? '') : ''

  const openMenu = (m: BodyMessage, x: number, y: number): void => setMenu({ m, x, y })
  const menuItems = (m: BodyMessage): MenuItem[] => [
    { label: t('MESSAGE_ACTION_REPLY'), icon: <IconReply size={18} />, onSelect: () => setReplyTo({ messageId: m.id, authorId: m.type === 'outgoing' ? 'self' : m.authorId, body: m.body }) },
    { label: t('MESSAGE_ACTION_COPY_TEXT'), icon: <IconCopy size={18} />, onSelect: () => { navigator.clipboard?.writeText(m.body).catch(() => undefined) } },
    { label: t('MESSAGE_ACTION_DETAILS'), icon: <IconInfo size={18} />, onSelect: () => setDetails(m) },
    { label: t('MESSAGE_ACTION_DELETE_MESSAGE'), icon: <IconTrash size={18} />, danger: true, onSelect: () => appStore.deleteMessage(threadId, m.id) },
  ]

  return (
    <section className="pane conv-pane" aria-label={`${summary.displayName} 대화`}>
      <header className="pane-head conv-head">
        {showBack ? <button className="icon-btn" onClick={onBack} aria-label="뒤로"><IconBack /></button> : null}
        <button className="conv-title" onClick={onOpenSettings}>
          {threadAvatar(summary, app.contacts, 36)}
          <span className="chat-main">
            <span className="chat-name">
              {summary.displayName}
              {summary.isMuted ? <IconMute size={14} /> : null}
            </span>
            {typingContact ? <span className="sub typing-sub">{t('TYPING_INDICATOR_LABEL')}…</span> : subtitle ? <span className="sub">{subtitle}</span> : null}
          </span>
        </button>
        {thread.disappearingSeconds > 0 ? <span className="timer-chip" title={t('DISAPPEARING_MESSAGES')}><IconTimer size={16} />{durationLabel(thread.disappearingSeconds)}</span> : null}
        <button className="icon-btn" onClick={onOpenSettings} aria-label={t('CONVERSATION_SETTINGS')}><IconMore /></button>
      </header>

      <div className="messages" ref={scroller} onScroll={(e) => { const el = e.currentTarget; stick.current = el.scrollHeight - el.scrollTop - el.clientHeight < 80 }} role="log" aria-live="polite">
        {items.length === 0 ? <div className="conv-empty">{threadAvatar(summary, app.contacts, 72)}<h2>{summary.displayName}</h2><p>{subtitle}</p></div> : null}
        {items.map((it) => <Item key={it.key} item={it} isGroup={isGroup} onMenu={openMenu} onReact={(m, e) => appStore.toggleReaction(threadId, m.id, e)} />)}
        {typingContact ? (
          <div className="msg in first last">
            {isGroup ? <Avatar name={contactName(app.contacts, typingContact)} colorIndex={app.contacts.get(typingContact)?.colorIndex ?? 0} size={28} /> : null}
            <div className="bubble typing" aria-label={t('TYPING_INDICATOR_LABEL')}><i /><i /><i /></div>
          </div>
        ) : null}
      </div>

      <Composer
        key={threadId}
        threadId={threadId}
        initialDraft={thread.draft}
        replyTo={replyTo}
        onClearReply={() => setReplyTo(null)}
        onSent={() => { stick.current = true; setReplyTo(null) }}
      />

      {menu ? (
        <Menu
          items={menuItems(menu.m)}
          x={menu.x}
          y={menu.y}
          onClose={() => setMenu(null)}
          header={
            // 원본: 길게 누르면 뜨는 메뉴 상단의 반응 바 (MessageReactionPicker)
            <div className="menu-react" role="group" aria-label="반응 선택">
              {QUICK_REACTIONS.map((e) => <button key={e} onClick={() => { appStore.toggleReaction(threadId, menu.m.id, e); setMenu(null) }}>{e}</button>)}
            </div>
          }
        />
      ) : null}
      {details ? <DetailsSheet message={details} onClose={() => setDetails(null)} /> : null}
    </section>
  )
}

function Item({ item, isGroup, onMenu, onReact }: {
  readonly item: RenderItem
  readonly isGroup: boolean
  readonly onMenu: (m: BodyMessage, x: number, y: number) => void
  readonly onReact: (m: BodyMessage, emoji: string) => void
}): ReactElement {
  const app = useApp()
  const now = new Date(app.now)
  switch (item.kind) {
    case 'dateHeader':
      return <div className="date-header" role="separator"><span>{formatDateHeaderForCVC(new Date(item.timestamp), now)}</span></div>
    case 'unreadIndicator':
      return <div className="unread-indicator" role="separator"><span>{t('MESSAGES_VIEW_UNREAD_INDICATOR')}</span></div>
    case 'message':
      return <MessageRow message={item.message} view={item.view} isGroup={isGroup} now={now} onMenu={onMenu} onReact={onReact} />
    default: {
      const never: never = item
      throw new Error(`unknown item ${JSON.stringify(never)}`)
    }
  }
}

function MessageRow({ message, view, isGroup, now, onMenu, onReact }: {
  readonly message: Message
  readonly view: RenderItem['view']
  readonly isGroup: boolean
  readonly now: Date
  readonly onMenu: (m: BodyMessage, x: number, y: number) => void
  readonly onReact: (m: BodyMessage, emoji: string) => void
}): ReactElement {
  const app = useApp()
  const [picker, setPicker] = useState(false)
  if (message.type === 'info') {
    return <div className={`info-msg${view.isFirstInCluster ? ' first' : ''}`}><IconTimer size={14} /> {infoMessageText(message.info, app.contacts)}</div>
  }
  const out = message.type === 'outgoing'
  const state = out ? messageState(message) : null
  const status = out ? receiptStatusAndMessage(message) : null
  const fraction = remainingFraction(message, now.getTime())
  const author = message.type === 'incoming' ? app.contacts.get(message.authorId) : undefined
  const cls = ['msg', out ? 'out' : 'in', view.isFirstInCluster ? 'first' : '', view.isLastInCluster ? 'last' : '', isGroup && !out ? 'group' : ''].join(' ')
  const failed = state === 'failed'

  const reactionCounts = new Map<string, { count: number; mine: boolean }>()
  for (const r of message.reactions) {
    const c = reactionCounts.get(r.emoji) ?? { count: 0, mine: false }
    reactionCounts.set(r.emoji, { count: c.count + 1, mine: c.mine || r.reactorId === 'self' })
  }

  return (
    <div className={cls} onContextMenu={(e) => { e.preventDefault(); onMenu(message, e.clientX, e.clientY) }}>
      {isGroup && !out ? (
        <span className="av-slot">{view.shouldShowSenderAvatar && author ? <Avatar name={author.name} colorIndex={author.colorIndex} size={28} /> : null}</span>
      ) : null}
      <div className="stack">
        <div className="bubble-line">
          <div
            className={`bubble${failed ? ' failed' : ''}`}
            onClick={(e) => {
              // 터치 기기에는 hover 버튼이 없으므로 말풍선 탭으로 메뉴를 연다
              if (window.matchMedia('(hover: none)').matches) onMenu(message, e.clientX - 100, e.clientY)
            }}
          >
            {view.shouldShowSenderName && author ? <span className={`sender c${author.colorIndex % 10}`}>{author.name}</span> : null}
            {message.quote ? (
              <span className="quote">
                <b>{contactName(app.contacts, message.quote.authorId)}</b>
                <span>{message.quote.body}</span>
              </span>
            ) : null}
            <span className="body">{message.body}</span>
            {!view.shouldHideFooter ? (
              <span className="footer">
                <time dateTime={new Date(message.timestamp).toISOString()} title={formatLongDateTime(message.timestamp)}>
                  {failed ? t('MESSAGE_STATUS_FAILED_SHORT') : formatMessageTimestampForCVC(message.timestamp, false, now)}
                </time>
                {fraction !== null ? <TimerPie fraction={fraction} /> : null}
                {status ? <span title={status.message}><StatusIcon status={status.status} /></span> : null}
              </span>
            ) : null}
          </div>
          <div className="msg-actions">
            <button className="icon-btn sm" aria-label="반응" onClick={() => setPicker((v) => !v)}>☺</button>
            <button className="icon-btn sm" aria-label="메시지 메뉴" onClick={(e) => { const r = e.currentTarget.getBoundingClientRect(); onMenu(message, r.left - 120, r.bottom) }}><IconMore size={16} /></button>
          </div>
        </div>
        {picker ? (
          <div className="react-picker" role="toolbar" aria-label="반응 선택">
            {QUICK_REACTIONS.map((e) => <button key={e} onClick={() => { onReact(message, e); setPicker(false) }}>{e}</button>)}
          </div>
        ) : null}
        {reactionCounts.size > 0 ? (
          <div className="reactions">
            {[...reactionCounts].map(([emoji, { count, mine }]) => (
              <button key={emoji} className={mine ? 'mine' : ''} onClick={() => onReact(message, emoji)} aria-label={`${emoji} ${count}`}>{emoji}{count > 1 ? <small>{count}</small> : null}</button>
            ))}
          </div>
        ) : null}
        {failed ? <button className="resend" onClick={() => appStore.resend(message.threadId, message.id)}>{t('MESSAGE_STATUS_SEND_FAILED')}. 눌러서 다시 보내기</button> : null}
      </div>
    </div>
  )
}

function Composer({ threadId, initialDraft, replyTo, onClearReply, onSent }: {
  readonly threadId: ThreadId
  readonly initialDraft: string
  readonly replyTo: Quote | null
  readonly onClearReply: () => void
  readonly onSent: () => void
}): ReactElement {
  const app = useApp()
  const [text, setText] = useState(initialDraft)
  const ref = useRef<HTMLTextAreaElement>(null)
  useEffect(() => { ref.current?.focus() }, [threadId, replyTo])
  // 입력 내용은 임시 저장(draft)으로 보존 (InputToolbar 의 draft 저장 대응)
  useEffect(() => {
    const id = setTimeout(() => appStore.setDraft(threadId, text), 400)
    return () => clearTimeout(id)
  }, [text, threadId])
  useLayoutEffect(() => {
    const el = ref.current
    if (!el) return
    el.style.height = 'auto'
    el.style.height = `${Math.min(el.scrollHeight, 160)}px`
  }, [text])
  const send = (): void => {
    if (text.trim().length === 0) return
    appStore.sendMessage(threadId, text, replyTo)
    setText('')
    onSent()
  }
  return (
    <form className="composer" onSubmit={(e) => { e.preventDefault(); send() }}>
      {replyTo ? (
        <div className="reply-preview">
          <span className="quote">
            <b>{contactName(app.contacts, replyTo.authorId)}</b>
            <span>{replyTo.body}</span>
          </span>
          <button type="button" className="icon-btn sm" onClick={onClearReply} aria-label="답장 취소"><IconClose size={16} /></button>
        </div>
      ) : null}
      <div className="composer-row">
        <textarea
          id="composer-input"
          ref={ref}
          rows={1}
          value={text}
          placeholder={t('INPUT_TOOLBAR_MESSAGE_PLACEHOLDER')}
          aria-label={t('INPUT_TOOLBAR_MESSAGE_PLACEHOLDER')}
          onChange={(e) => setText(e.target.value)}
          onKeyDown={(e) => {
            // 데스크톱 관례: Enter 전송, Shift+Enter 줄바꿈. 한글 IME 조합 중에는 무시
            if (e.key === 'Enter' && !e.shiftKey && !e.nativeEvent.isComposing) { e.preventDefault(); send() }
            if (e.key === 'Escape' && replyTo) onClearReply()
          }}
        />
        <button type="submit" className="send-btn" disabled={text.trim().length === 0} aria-label="보내기"><IconSend size={20} /></button>
      </div>
    </form>
  )
}

function DetailsSheet({ message, onClose }: { readonly message: BodyMessage; readonly onClose: () => void }): ReactElement {
  const app = useApp()
  const now = new Date(app.now)
  // 원본 MessageDetailViewController: 상태별로 수신자를 묶어 표시
  const live = app.messages.get(message.threadId)?.find((m) => m.id === message.id)
  const m = live && live.type !== 'info' ? live : message
  const groups = new Map<string, Array<{ name: string; short: string }>>()
  if (m.type === 'outgoing') {
    for (const [id, st] of Object.entries(m.recipientStates)) {
      const r = recipientStatusAndStatusMessage(m, st, now)
      const key = r.status
      const list = groups.get(key) ?? []
      list.push({ name: contactName(app.contacts, id), short: r.short })
      groups.set(key, list)
    }
  }
  const sectionTitle: Record<string, string> = {
    read: t('MESSAGE_METADATA_VIEW_MESSAGE_STATUS_READ'),
    viewed: t('MESSAGE_METADATA_VIEW_MESSAGE_STATUS_VIEWED'),
    delivered: t('MESSAGE_METADATA_VIEW_MESSAGE_STATUS_DELIVERED'),
    sent: t('MESSAGE_METADATA_VIEW_MESSAGE_STATUS_SENT'),
    sending: t('MESSAGE_METADATA_VIEW_MESSAGE_STATUS_SENDING'),
    uploading: t('MESSAGE_METADATA_VIEW_MESSAGE_STATUS_UPLOADING'),
    pending: t('MESSAGE_METADATA_VIEW_MESSAGE_STATUS_PAUSED'),
    failed: t('MESSAGE_METADATA_VIEW_MESSAGE_STATUS_FAILED'),
    skipped: t('MESSAGE_METADATA_VIEW_MESSAGE_STATUS_SKIPPED'),
  }
  const order = ['read', 'viewed', 'delivered', 'sent', 'uploading', 'sending', 'pending', 'failed', 'skipped']
  return (
    <Sheet title={t('MESSAGE_METADATA_VIEW_TITLE')} onClose={onClose}>
      <div className={`detail-bubble ${m.type === 'outgoing' ? 'out' : 'in'}`}><span>{m.body}</span></div>
      <dl className="kv">
        <dt>{t('MESSAGE_METADATA_VIEW_SENT_DATE_TIME')}</dt><dd>{formatLongDateTime(m.timestamp)}</dd>
        {m.type === 'incoming' ? <><dt>{t('MESSAGE_METADATA_VIEW_RECEIVED_DATE_TIME')}</dt><dd>{formatLongDateTime(m.receivedAt)}</dd></> : null}
        {m.expiresInSeconds > 0 ? <><dt>{t('DISAPPEARING_MESSAGES')}</dt><dd>{durationLabel(m.expiresInSeconds)}</dd></> : null}
      </dl>
      {order.filter((k) => groups.has(k)).map((k) => (
        <section key={k} className="group-sec">
          <h3 className="sec">{sectionTitle[k]}</h3>
          <ul className="plain">{groups.get(k)?.map((r) => <li key={r.name} className="row"><span className="grow">{r.name}</span><small>{r.short}</small></li>)}</ul>
        </section>
      ))}
    </Sheet>
  )
}
