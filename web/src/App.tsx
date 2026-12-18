// 원본: Signal/src/ViewControllers/HomeView/HomeTabBarController.swift, ConversationSplitViewController.swift
// 넓은 화면은 iPad 의 분할 보기처럼 목록+대화 2단, 좁은 화면은 iPhone 처럼 단일 스택.
import { useCallback, useEffect, useState, type ReactElement } from 'react'
import type { ThreadId } from './model/types'
import { t } from './i18n/ko'
import { useApp, useIsNarrow } from './ui/hooks'
import { ChatList } from './ui/ChatList'
import { Conversation } from './ui/Conversation'
import { ComposeSheet, ConversationSettingsSheet } from './ui/Sheets'
import { CallsView, SettingsView, StoriesView } from './ui/Tabs'
import { IconCalls, IconChats, IconStories } from './ui/icons'

type Tab = 'chats' | 'calls' | 'stories'

export default function App(): ReactElement {
  const app = useApp()
  const narrow = useIsNarrow()
  const [tab, setTab] = useState<Tab>('chats')
  const [selectedRaw, setSelected] = useState<ThreadId | null>(null)
  // 삭제된 대화를 보고 있었다면 선택 해제로 간주
  const selected = selectedRaw !== null && app.threads.has(selectedRaw) ? selectedRaw : null
  const [showSettings, setShowSettings] = useState(false)
  const [sheet, setSheet] = useState<'compose' | 'convSettings' | null>(null)
  const [toast, setToast] = useState<string | null>(null)

  useEffect(() => {
    const mode = app.settings.theme
    const root = document.documentElement
    if (mode === 'system') root.removeAttribute('data-app-theme')
    else root.setAttribute('data-app-theme', mode)
  }, [app.settings.theme])

  useEffect(() => {
    if (!toast) return
    const id = setTimeout(() => setToast(null), 2600)
    return () => clearTimeout(id)
  }, [toast])

  const open = useCallback((id: ThreadId) => {
    setSelected(id)
    setShowSettings(false)
    setTab('chats')
    setSheet(null)
  }, [])

  const unread = [...app.messages.values()].flat().filter((m) => m.type === 'incoming' && !m.isRead).length

  if (!app.ready) return <div className="boot">불러오는 중…</div>

  const left = showSettings && narrow ? null : tab === 'chats' ? (
    <ChatList selectedThreadId={selected} onSelect={open} onCompose={() => setSheet('compose')} onToast={setToast} onOpenSettings={() => setShowSettings(true)} />
  ) : tab === 'calls' ? <CallsView /> : <StoriesView />

  const right = showSettings ? (
    <SettingsView onBack={() => setShowSettings(false)} showBack={narrow} />
  ) : selected && tab === 'chats' ? (
    <Conversation key={selected} threadId={selected} showBack={narrow} onBack={() => setSelected(null)} onOpenSettings={() => setSheet('convSettings')} />
  ) : narrow ? null : (
    <section className="pane placeholder"><div className="brand-mark" aria-hidden="true"><span /><span /><span /></div><h2>signalize</h2><p>왼쪽에서 대화를 고르거나 새 메시지를 시작하세요.</p><small>Signal-iOS 웹 포팅 프로토타입. 서버 없이 이 브라우저 안에서만 동작합니다.</small></section>
  )

  const showRightOnly = narrow && right !== null
  const tabs: ReadonlyArray<{ readonly id: Tab; readonly label: string; readonly icon: ReactElement; readonly badge?: number }> = [
    { id: 'chats', label: t('CHATS_TAB'), icon: <IconChats />, badge: unread },
    { id: 'calls', label: t('CALLS_LIST_TITLE'), icon: <IconCalls /> },
    { id: 'stories', label: t('STORIES_TITLE'), icon: <IconStories /> },
  ]

  return (
    <div className={`shell${narrow ? ' narrow' : ''}`}>
      {!showRightOnly ? (
        <div className="side">
          {left}
          <nav className="tabbar" aria-label="탭">
            {tabs.map((x) => (
              <button key={x.id} className={tab === x.id && !showSettings ? 'on' : ''} aria-current={tab === x.id ? 'page' : undefined} onClick={() => { setTab(x.id); setShowSettings(false); if (x.id !== 'chats' && narrow) setSelected(null) }}>
                <span className="tab-ic">{x.icon}{x.badge ? <span className="badge">{x.badge}</span> : null}</span>
                <span>{x.label}</span>
              </button>
            ))}
          </nav>
        </div>
      ) : null}
      {right ? <main className="main">{right}</main> : null}
      {sheet === 'compose' ? <ComposeSheet onClose={() => setSheet(null)} onOpen={open} /> : null}
      {sheet === 'convSettings' && selected ? <ConversationSettingsSheet threadId={selected} onClose={() => setSheet(null)} onDeleted={() => { setSheet(null); setSelected(null) }} onToast={setToast} /> : null}
      {toast ? <div className="toast" role="status">{toast}</div> : null}
    </div>
  )
}
