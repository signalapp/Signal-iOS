// 원본: Signal/src/ViewControllers/HomeView/Chat List/ChatListViewController*.swift, ChatListCell.swift
import { useMemo, useState, type ReactElement } from 'react'
import type { Contact, ThreadId } from '../model/types'
import { t } from '../i18n/ko'
import { buildChatListState, search, summarize, type ThreadSummary } from '../logic/chatList'
import { formatTimestampShort } from '../logic/dateUtil'
import { appStore } from '../store/appStore'
import { useApp } from './hooks'
import { Avatar, colorIndexForThreadId } from './Avatar'
import { Menu, type MenuItem } from './Sheet'
import { IconArchive, IconBack, IconCompose, IconFilter, IconMore, IconMute, IconPin, IconSearch, IconTrash, IconUnread, IconCheck } from './icons'

export function threadAvatar(s: ThreadSummary, contacts: ReadonlyMap<string, Contact>, size = 48): ReactElement {
  const k = s.thread.kind
  switch (k.kind) {
    case 'contact':
      return <Avatar name={s.displayName} colorIndex={contacts.get(k.contactId)?.colorIndex ?? 0} size={size} />
    case 'group':
      return <Avatar name={s.displayName} colorIndex={colorIndexForThreadId(s.thread.id)} size={size} group />
    case 'noteToSelf':
      return <Avatar name={s.displayName} colorIndex={9} size={size} self />
    default: {
      const never: never = k
      throw new Error(`unknown kind ${JSON.stringify(never)}`)
    }
  }
}

interface Props {
  readonly selectedThreadId: ThreadId | null
  readonly onSelect: (id: ThreadId) => void
  readonly onCompose: () => void
  readonly onToast: (msg: string) => void
  readonly onOpenSettings: () => void
}

export function ChatList({ selectedThreadId, onSelect, onCompose, onToast, onOpenSettings }: Props): ReactElement {
  const app = useApp()
  const [mode, setMode] = useState<'inbox' | 'archive'>('inbox')
  const [unreadOnly, setUnreadOnly] = useState(false)
  const [query, setQuery] = useState('')
  const [menu, setMenu] = useState<{ readonly items: readonly MenuItem[]; readonly x: number; readonly y: number } | null>(null)

  // 1초 tick 마다 다시 계산하지 않도록 분 단위로 now 를 고정
  const minuteNow = Math.floor(app.now / 60_000) * 60_000
  const summaries = useMemo(
    () => [...app.threads.values()].map((th) => summarize(th, app.messages.get(th.id) ?? [], app.contacts, minuteNow)),
    [app.threads, app.messages, app.contacts, minuteNow],
  )
  const counts = useMemo(() => new Map([...app.messages].map(([id, l]) => [id, l.length])), [app.messages])
  const state = buildChatListState(summaries, counts, { mode, unreadOnly, selectedThreadId })
  const results = useMemo(
    () => search(query, summaries, [...app.contacts.values()], app.messages, app.contacts),
    [query, summaries, app.contacts, app.messages],
  )
  const now = new Date(app.now)
  const totalUnread = summaries.filter((s) => !s.thread.isArchived && !s.isMuted).reduce((a, s) => a + s.unreadCount, 0)

  const openMenu = (s: ThreadSummary, x: number, y: number): void => {
    const th = s.thread
    const items: MenuItem[] = [
      th.pinnedOrder === null
        ? { label: t('PIN_ACTION'), icon: <IconPin size={18} />, onSelect: () => { if (!appStore.setPinned(th.id, true)) onToast(t('PINNED_LIMIT_REACHED', 4)) } }
        : { label: t('UNPIN_ACTION'), icon: <IconPin size={18} />, onSelect: () => appStore.setPinned(th.id, false) },
      s.hasUnread
        ? { label: t('MARK_AS_READ'), icon: <IconCheck size={18} />, onSelect: () => appStore.setMarkedUnread(th.id, false) }
        : { label: t('MARK_AS_UNREAD'), icon: <IconUnread size={18} />, onSelect: () => appStore.setMarkedUnread(th.id, true) },
      s.isMuted
        ? { label: t('CONVERSATION_SETTINGS_UNMUTE_ACTION'), icon: <IconMute size={18} />, onSelect: () => appStore.setMute(th.id, { kind: 'unmuted' }) }
        : { label: t('CONVERSATION_SETTINGS_MUTE_LABEL'), icon: <IconMute size={18} />, onSelect: () => appStore.setMute(th.id, { kind: 'always' }) },
      th.isArchived
        ? { label: t('UNARCHIVE_ACTION'), icon: <IconArchive size={18} />, onSelect: () => appStore.setArchived(th.id, false) }
        : { label: t('ARCHIVE_ACTION'), icon: <IconArchive size={18} />, onSelect: () => appStore.setArchived(th.id, true) },
      { label: t('MESSAGE_REQUEST_DELETE_CONVERSATION_ACTION'), icon: <IconTrash size={18} />, danger: true, onSelect: () => appStore.deleteThread(th.id) },
    ]
    setMenu({ items, x, y })
  }

  const row = (s: ThreadSummary): ReactElement => (
    <li key={s.thread.id}>
      <button
        className={`chat-row${s.thread.id === selectedThreadId ? ' selected' : ''}`}
        onClick={() => onSelect(s.thread.id)}
        onContextMenu={(e) => { e.preventDefault(); openMenu(s, e.clientX, e.clientY) }}
      >
        {threadAvatar(s, app.contacts)}
        <span className="chat-main">
          <span className="chat-top">
            <span className="chat-name">{s.displayName}</span>
            {s.isMuted ? <span className="muted-ic" title={t('MUTED_BADGE')}><IconMute size={14} /></span> : null}
            <span className={`chat-time${s.hasUnread ? ' strong' : ''}`}>{formatTimestampShort(s.lastMessageAt, now)}</span>
          </span>
          <span className="chat-bottom">
            <span className="chat-snippet">
              {s.thread.draft && s.thread.id !== selectedThreadId ? <><em className="draft">임시 저장: </em>{s.thread.draft}</> : s.snippet}
            </span>
            {s.unreadCount > 0 ? <span className={`badge${s.isMuted ? ' dim' : ''}`}>{s.unreadCount}</span> : s.thread.isMarkedUnread ? <span className="badge dot" aria-label="읽지 않음" /> : null}
          </span>
        </span>
      </button>
      <button className="row-more icon-btn" aria-label={`${s.displayName} 메뉴`} onClick={(e) => { const r = e.currentTarget.getBoundingClientRect(); openMenu(s, r.left - 180, r.bottom) }}>
        <IconMore size={18} />
      </button>
    </li>
  )

  const isSearching = query.trim().length > 0
  const empty = state.pinned.length === 0 && state.unpinned.length === 0

  return (
    <section className="pane list-pane" aria-label="채팅 목록">
      <header className="pane-head">
        {mode === 'archive' ? (
          <>
            <button className="icon-btn" onClick={() => setMode('inbox')} aria-label="뒤로"><IconBack /></button>
            <h1>{t('HOME_VIEW_ARCHIVED_CONVERSATIONS')}</h1>
            <span className="spacer" />
          </>
        ) : (
          <>
            <button className="me-btn" onClick={onOpenSettings} aria-label={t('SETTINGS_NAV_BAR_TITLE')}>
              <Avatar name={app.settings.profile.givenName} colorIndex={app.settings.profile.colorIndex} size={32} />
            </button>
            <h1>{t('CHATS_TAB')}{totalUnread > 0 ? <span className="sr">, 안 읽은 메시지 {totalUnread}개</span> : null}</h1>
            <button className={`icon-btn${unreadOnly ? ' on' : ''}`} aria-pressed={unreadOnly} onClick={() => setUnreadOnly((v) => !v)} title={t('CHAT_LIST_UNREAD_FILTER_MENU_ACTION')} aria-label={t('CHAT_LIST_UNREAD_FILTER_MENU_ACTION')}><IconFilter /></button>
            <button className="icon-btn" onClick={onCompose} aria-label={t('MESSAGE_COMPOSEVIEW_TITLE')} title={t('MESSAGE_COMPOSEVIEW_TITLE')}><IconCompose /></button>
          </>
        )}
      </header>
      <div className="search">
        <IconSearch size={18} />
        <input id="chat-search" type="search" placeholder={t('HOME_VIEW_CONVERSATION_SEARCHBAR_PLACEHOLDER')} value={query} onChange={(e) => setQuery(e.target.value)} aria-label={t('HOME_VIEW_CONVERSATION_SEARCHBAR_PLACEHOLDER')} />
      </div>
      {unreadOnly && !isSearching ? (
        <button className="filter-chip" onClick={() => setUnreadOnly(false)}>{t('CHAT_LIST_FILTERED_BY_UNREAD_CLEAR_BUTTON')} <span aria-hidden="true">×</span></button>
      ) : null}

      <div className="list-scroll">
        {isSearching ? (
          <SearchView query={query} results={results} now={now} onSelect={(id) => { setQuery(''); onSelect(id) }} onPickContact={(c) => { setQuery(''); onSelect(appStore.getOrCreateContactThread(c.id)) }} />
        ) : (
          <>
            {state.pinned.length > 0 ? (
              <>
                <h3 className="sec">{t('PINNED_SECTION_TITLE')}</h3>
                <ul className="chats">{state.pinned.map(row)}</ul>
                {state.unpinned.length > 0 ? <h3 className="sec">{t('CHATS_SECTION_TITLE')}</h3> : null}
              </>
            ) : null}
            <ul className="chats">{state.unpinned.map(row)}</ul>
            {empty ? (
              <div className="empty">
                <p>{unreadOnly ? t('CHAT_LIST_UNREAD_FILTER_NO_CHATS') : '대화가 없습니다.'}</p>
                {unreadOnly ? <button className="btn ghost" onClick={() => setUnreadOnly(false)}>{t('CHAT_LIST_EMPTY_FILTER_CLEAR_BUTTON')}</button> : null}
              </div>
            ) : null}
            {mode === 'inbox' && state.archivedCount > 0 && !unreadOnly ? (
              <button className="archived-row" onClick={() => setMode('archive')}>
                <IconArchive size={18} /> {t('HOME_VIEW_ARCHIVED_CONVERSATIONS')} ({state.archivedCount})
              </button>
            ) : null}
          </>
        )}
      </div>
      {menu ? <Menu items={menu.items} x={menu.x} y={menu.y} onClose={() => setMenu(null)} /> : null}
    </section>
  )
}

function highlight(text: string, query: string): ReactElement {
  const q = query.trim()
  const i = text.toLocaleLowerCase('ko-KR').indexOf(q.toLocaleLowerCase('ko-KR'))
  if (q.length === 0 || i < 0) return <>{text}</>
  return <>{text.slice(0, i)}<mark>{text.slice(i, i + q.length)}</mark>{text.slice(i + q.length)}</>
}

function SearchView({ query, results, now, onSelect, onPickContact }: {
  readonly query: string
  readonly results: ReturnType<typeof search>
  readonly now: Date
  readonly onSelect: (id: ThreadId) => void
  readonly onPickContact: (c: Contact) => void
}): ReactElement {
  const app = useApp()
  const none = results.conversations.length === 0 && results.contacts.length === 0 && results.messages.length === 0
  if (none) return <div className="empty"><p>{t('HOME_VIEW_SEARCH_NO_RESULTS_FORMAT', query.trim())}</p></div>
  return (
    <>
      {results.conversations.length > 0 ? <h3 className="sec">{t('SEARCH_SECTION_CONVERSATIONS')}</h3> : null}
      <ul className="chats">
        {results.conversations.map((s) => (
          <li key={s.thread.id}><button className="chat-row" onClick={() => onSelect(s.thread.id)}>{threadAvatar(s, app.contacts, 40)}<span className="chat-main"><span className="chat-name">{highlight(s.displayName, query)}</span></span></button></li>
        ))}
      </ul>
      {results.contacts.length > 0 ? <h3 className="sec">{t('SEARCH_SECTION_CONTACTS')}</h3> : null}
      <ul className="chats">
        {results.contacts.map((c) => (
          <li key={c.id}><button className="chat-row" onClick={() => onPickContact(c)}><Avatar name={c.name} colorIndex={c.colorIndex} size={40} /><span className="chat-main"><span className="chat-name">{highlight(c.name, query)}</span><span className="chat-snippet">{c.phone}</span></span></button></li>
        ))}
      </ul>
      {results.messages.length > 0 ? <h3 className="sec">{t('SEARCH_SECTION_MESSAGES')}</h3> : null}
      <ul className="chats">
        {results.messages.map(({ summary, message, text }) => (
          <li key={message.id}>
            <button className="chat-row" onClick={() => onSelect(summary.thread.id)}>
              {threadAvatar(summary, app.contacts, 40)}
              <span className="chat-main">
                <span className="chat-top"><span className="chat-name">{summary.displayName}</span><span className="chat-time">{formatTimestampShort(message.timestamp, now)}</span></span>
                <span className="chat-snippet">{highlight(text, query)}</span>
              </span>
            </button>
          </li>
        ))}
      </ul>
    </>
  )
}
