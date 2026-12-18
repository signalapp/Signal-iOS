// 원본: Signal/src/ViewControllers/ThreadSettings/ConversationSettingsViewController.swift,
//       DisappearingMessagesTimerSettingsViewController.swift, ComposeViewController.swift, NewGroupView/*
import { useState, type ReactElement } from 'react'
import type { ContactId, MuteState, ThreadId } from '../model/types'
import { t } from '../i18n/ko'
import { contactName, isMuted, summarize } from '../logic/chatList'
import { formatLongDateTime } from '../logic/dateUtil'
import { durationLabel, PRESET_DURATIONS_SECONDS } from '../logic/disappearing'
import { appStore } from '../store/appStore'
import { useApp } from './hooks'
import { Avatar } from './Avatar'
import { threadAvatar } from './ChatList'
import { Sheet } from './Sheet'
import { IconArchive, IconCheck, IconGroup, IconPin, IconTimer, IconTrash } from './icons'

const HOUR = 3_600_000
const MUTE_OPTIONS: ReadonlyArray<{ readonly label: string; readonly make: (now: number) => MuteState }> = [
  { label: t('CONVERSATION_SETTINGS_MUTE_ONE_HOUR_ACTION'), make: (n) => ({ kind: 'until', until: n + HOUR }) },
  { label: t('CONVERSATION_SETTINGS_MUTE_EIGHT_HOUR_ACTION'), make: (n) => ({ kind: 'until', until: n + 8 * HOUR }) },
  { label: t('CONVERSATION_SETTINGS_MUTE_ONE_DAY_ACTION'), make: (n) => ({ kind: 'until', until: n + 24 * HOUR }) },
  { label: t('CONVERSATION_SETTINGS_MUTE_ONE_WEEK_ACTION'), make: (n) => ({ kind: 'until', until: n + 7 * 24 * HOUR }) },
  { label: t('CONVERSATION_SETTINGS_MUTE_ALWAYS_ACTION'), make: () => ({ kind: 'always' }) },
]

export function ConversationSettingsSheet({ threadId, onClose, onDeleted, onToast }: { readonly threadId: ThreadId; readonly onClose: () => void; readonly onDeleted: () => void; readonly onToast: (m: string) => void }): ReactElement | null {
  const app = useApp()
  const thread = app.threads.get(threadId)
  const [confirmDelete, setConfirmDelete] = useState(false)
  if (!thread) return null
  const s = summarize(thread, app.messages.get(threadId) ?? [], app.contacts, app.now)
  const muted = isMuted(thread, app.now)
  const muteText = thread.mute.kind === 'always' ? t('CONVERSATION_SETTINGS_MUTED_ALWAYS') : thread.mute.kind === 'until' && muted ? t('CONVERSATION_SETTINGS_MUTED_UNTIL_FORMAT', formatLongDateTime(thread.mute.until)) : t('CONVERSATION_SETTINGS_MUTE_NOT_MUTED')

  return (
    <Sheet title={t('CONVERSATION_SETTINGS')} onClose={onClose}>
      <div className="profile-head">
        {threadAvatar(s, app.contacts, 80)}
        <h2>{s.displayName}</h2>
        {thread.kind.kind === 'contact' ? <p>{app.contacts.get(thread.kind.contactId)?.phone}</p> : null}
        {thread.kind.kind === 'contact' && app.contacts.get(thread.kind.contactId)?.about ? <p className="about">{app.contacts.get(thread.kind.contactId)?.about}</p> : null}
      </div>

      <section className="group-sec">
        <h3 className="sec"><IconTimer size={16} /> {t('DISAPPEARING_MESSAGES')}</h3>
        <p className="note">{t('DISAPPEARING_MESSAGES_DESCRIPTION')}</p>
        <div className="chips" role="radiogroup" aria-label={t('DISAPPEARING_MESSAGES')}>
          {[0, ...PRESET_DURATIONS_SECONDS].map((sec) => (
            <button key={sec} role="radio" aria-checked={thread.disappearingSeconds === sec} className={thread.disappearingSeconds === sec ? 'chip on' : 'chip'} onClick={() => appStore.setDisappearing(threadId, sec)}>
              {sec === 0 ? t('DISAPPEARING_MESSAGES_OFF') : durationLabel(sec)}
            </button>
          ))}
        </div>
      </section>

      <section className="group-sec">
        <h3 className="sec">{t('CONVERSATION_SETTINGS_MUTE_LABEL')} <small>{muteText}</small></h3>
        <div className="chips">
          {muted ? <button className="chip" onClick={() => appStore.setMute(threadId, { kind: 'unmuted' })}>{t('CONVERSATION_SETTINGS_UNMUTE_ACTION')}</button> : MUTE_OPTIONS.map((o) => <button key={o.label} className="chip" onClick={() => appStore.setMute(threadId, o.make(Date.now()))}>{o.label}</button>)}
        </div>
      </section>

      {thread.kind.kind === 'group' ? (
        <section className="group-sec">
          <h3 className="sec">{t('GROUP_MEMBERS_SECTION_TITLE_MEMBERS')} {thread.kind.memberIds.length + 1}</h3>
          <ul className="plain">
            <li className="row"><Avatar name={app.settings.profile.givenName} colorIndex={app.settings.profile.colorIndex} size={32} /><span className="grow">{t('YOU')}</span></li>
            {thread.kind.memberIds.map((id) => <li key={id} className="row"><Avatar name={contactName(app.contacts, id)} colorIndex={app.contacts.get(id)?.colorIndex ?? 0} size={32} /><span className="grow">{contactName(app.contacts, id)}</span></li>)}
          </ul>
        </section>
      ) : null}

      <section className="group-sec actions">
        <button className="row action" onClick={() => { if (thread.pinnedOrder !== null) appStore.setPinned(threadId, false); else if (!appStore.setPinned(threadId, true)) onToast(t('PINNED_LIMIT_REACHED', 4)) }}>
          <IconPin size={20} /><span className="grow">{thread.pinnedOrder !== null ? t('UNPIN_ACTION') : t('PIN_ACTION')}</span>
        </button>
        <button className="row action" onClick={() => { appStore.setArchived(threadId, !thread.isArchived); onClose() }}>
          <IconArchive size={20} /><span className="grow">{thread.isArchived ? t('UNARCHIVE_ACTION') : t('CONVERSATION_SETTINGS_ARCHIVE_CHAT')}</span>
        </button>
        {confirmDelete ? (
          <div className="confirm">
            <strong>{t('CONVERSATION_DELETE_CONFIRMATION_ALERT_TITLE')}</strong>
            <p>{t('CONVERSATION_DELETE_CONFIRMATION_ALERT_MESSAGE')}</p>
            <div className="btns">
              <button className="btn ghost" onClick={() => setConfirmDelete(false)}>{t('TXT_CANCEL_TITLE')}</button>
              <button className="btn danger" onClick={() => { appStore.deleteThread(threadId); onDeleted() }}>{t('MESSAGE_REQUEST_DELETE_CONVERSATION_ACTION')}</button>
            </div>
          </div>
        ) : (
          <button className="row action danger" onClick={() => setConfirmDelete(true)}><IconTrash size={20} /><span className="grow">{t('MESSAGE_REQUEST_DELETE_CONVERSATION_ACTION')}</span></button>
        )}
      </section>
    </Sheet>
  )
}

export function ComposeSheet({ onClose, onOpen }: { readonly onClose: () => void; readonly onOpen: (id: ThreadId) => void }): ReactElement {
  const app = useApp()
  const [step, setStep] = useState<'pick' | 'members' | 'name'>('pick')
  const [query, setQuery] = useState('')
  const [members, setMembers] = useState<ReadonlySet<ContactId>>(new Set())
  const [groupName, setGroupName] = useState('')
  const [error, setError] = useState('')
  const contacts = [...app.contacts.values()]
    .filter((c) => c.name.includes(query.trim()) || c.phone.replace(/\D/g, '').includes(query.replace(/\D/g, '') || '\u0000'))
    .sort((a, b) => a.name.localeCompare(b.name, 'ko-KR'))
  const groups = [...app.threads.values()].filter((th) => th.kind.kind === 'group' && th.kind.name.includes(query.trim()))

  if (step === 'name') {
    return (
      <Sheet title={t('NEW_GROUP_NAME_GROUP_VIEW_TITLE')} onClose={onClose} footer={
        <button className="btn" onClick={() => {
          if (groupName.trim().length === 0) { setError(t('NEW_GROUP_CREATION_MISSING_NAME_ALERT_MESSAGE')); return }
          onOpen(appStore.createGroup(groupName.trim(), [...members]))
        }}>{t('NEW_GROUP_CREATE_BUTTON')}</button>
      }>
        <label className="field" htmlFor="group-name">
          <span>그룹 이름</span>
          <input id="group-name" value={groupName} onChange={(e) => { setGroupName(e.target.value); setError('') }} autoFocus maxLength={32} />
        </label>
        {error ? <p className="err" role="alert">{error}</p> : null}
        <h3 className="sec">{t('GROUP_MEMBERS_SECTION_TITLE_MEMBERS')} {members.size}</h3>
        <ul className="plain">{[...members].map((id) => <li key={id} className="row"><Avatar name={contactName(app.contacts, id)} colorIndex={app.contacts.get(id)?.colorIndex ?? 0} size={32} /><span className="grow">{contactName(app.contacts, id)}</span></li>)}</ul>
      </Sheet>
    )
  }

  const picking = step === 'members'
  return (
    <Sheet title={picking ? t('NEW_GROUP_SELECT_MEMBERS_VIEW_TITLE') : t('MESSAGE_COMPOSEVIEW_TITLE')} onClose={onClose} footer={picking ? <button className="btn" disabled={members.size === 0} onClick={() => setStep('name')}>다음 ({members.size})</button> : undefined}>
      <input id="compose-search" className="input" type="search" placeholder="이름 또는 번호 검색" value={query} onChange={(e) => setQuery(e.target.value)} autoFocus aria-label="이름 또는 번호 검색" />
      {!picking ? (
        <ul className="plain">
          <li><button className="row action" onClick={() => setStep('members')}><span className="avatar av9" style={{ width: 40, height: 40 }}><IconGroup size={22} /></span><span className="grow">{t('NEW_GROUP_BUTTON')}</span></button></li>
          <li><button className="row action" onClick={() => onOpen(appStore.getOrCreateNoteToSelf())}><Avatar name="" colorIndex={9} size={40} self /><span className="grow">{t('NOTE_TO_SELF')}</span></button></li>
        </ul>
      ) : null}
      <h3 className="sec">{t('COMPOSE_MESSAGE_CONTACT_SECTION_TITLE')}</h3>
      <ul className="plain">
        {contacts.map((c) => {
          const on = members.has(c.id)
          return (
            <li key={c.id}>
              <button
                className="row action"
                aria-pressed={picking ? on : undefined}
                onClick={() => {
                  if (!picking) { onOpen(appStore.getOrCreateContactThread(c.id)); return }
                  const next = new Set(members)
                  if (on) next.delete(c.id)
                  else next.add(c.id)
                  setMembers(next)
                }}
              >
                <Avatar name={c.name} colorIndex={c.colorIndex} size={40} />
                <span className="grow"><span>{c.name}</span><small>{c.phone}</small></span>
                {picking ? <span className={`check${on ? ' on' : ''}`}>{on ? <IconCheck size={16} /> : null}</span> : null}
              </button>
            </li>
          )
        })}
      </ul>
      {!picking && groups.length > 0 ? (
        <>
          <h3 className="sec">{t('COMPOSE_MESSAGE_GROUP_SECTION_TITLE')}</h3>
          <ul className="plain">
            {groups.map((g) => {
              const s = summarize(g, [], app.contacts, app.now)
              return <li key={g.id}><button className="row action" onClick={() => onOpen(g.id)}>{threadAvatar(s, app.contacts, 40)}<span className="grow">{s.displayName}</span></button></li>
            })}
          </ul>
        </>
      ) : null}
    </Sheet>
  )
}
