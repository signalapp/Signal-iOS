// 원본: Signal/src/ViewControllers/AppSettings/*, HomeView/Stories/*, CallsList/*
import { useState, type ReactElement } from 'react'
import type { ThemeMode } from '../model/types'
import { t } from '../i18n/ko'
import { appStore } from '../store/appStore'
import { useApp } from './hooks'
import { Avatar, AVATAR_COLOR_COUNT } from './Avatar'
import { Toggle } from './Sheet'
import { IconBack, IconCalls, IconStories } from './icons'

export function SettingsView({ onBack, showBack }: { readonly onBack: () => void; readonly showBack: boolean }): ReactElement {
  const app = useApp()
  const s = app.settings
  const p = s.profile
  const [confirmReset, setConfirmReset] = useState(false)
  const themes: ReadonlyArray<{ readonly v: ThemeMode; readonly label: string }> = [
    { v: 'system', label: t('APPEARANCE_SETTINGS_SYSTEM_THEME_NAME') },
    { v: 'light', label: t('APPEARANCE_SETTINGS_LIGHT_THEME_NAME') },
    { v: 'dark', label: t('APPEARANCE_SETTINGS_DARK_THEME_NAME') },
  ]
  const fullName = `${p.familyName}${p.givenName}`
  return (
    <section className="pane settings-pane" aria-label={t('SETTINGS_NAV_BAR_TITLE')}>
      <header className="pane-head">
        {showBack ? <button className="icon-btn" onClick={onBack} aria-label="뒤로"><IconBack /></button> : null}
        <h1>{t('SETTINGS_NAV_BAR_TITLE')}</h1>
        <span className="spacer" />
      </header>
      <div className="settings-scroll">
        <div className="profile-head">
          <Avatar name={p.givenName || '?'} colorIndex={p.colorIndex} size={80} />
          <h2>{fullName || '이름 없음'}</h2>
          {p.about ? <p className="about">{p.about}</p> : null}
          <div className="swatches" role="radiogroup" aria-label="아바타 색상">
            {Array.from({ length: AVATAR_COLOR_COUNT }, (_, i) => (
              <button key={i} role="radio" aria-checked={p.colorIndex === i} aria-label={`색상 ${i + 1}`} className={`swatch av${i}${p.colorIndex === i ? ' on' : ''}`} onClick={() => appStore.updateSettings({ profile: { ...p, colorIndex: i } })} />
            ))}
          </div>
        </div>

        <section className="group-sec">
          <h3 className="sec">{t('PROFILE_VIEW_TITLE')}</h3>
          <div className="grid2">
            <label className="field" htmlFor="p-family"><span>{t('PROFILE_FAMILY_NAME')}</span><input id="p-family" value={p.familyName} maxLength={26} onChange={(e) => appStore.updateSettings({ profile: { ...p, familyName: e.target.value } })} /></label>
            <label className="field" htmlFor="p-given"><span>{t('PROFILE_GIVEN_NAME')}</span><input id="p-given" value={p.givenName} maxLength={26} onChange={(e) => appStore.updateSettings({ profile: { ...p, givenName: e.target.value } })} /></label>
          </div>
          <label className="field" htmlFor="p-about"><span>{t('PROFILE_ABOUT')}</span><input id="p-about" value={p.about} maxLength={140} onChange={(e) => appStore.updateSettings({ profile: { ...p, about: e.target.value } })} /></label>
        </section>

        <section className="group-sec">
          <h3 className="sec">{t('APPEARANCE_SETTINGS_TITLE')}</h3>
          <div className="seg" role="radiogroup" aria-label={t('APPEARANCE_SETTINGS_THEME')}>
            {themes.map((x) => <button key={x.v} role="radio" aria-checked={s.theme === x.v} className={s.theme === x.v ? 'on' : ''} onClick={() => appStore.updateSettings({ theme: x.v })}>{x.label}</button>)}
          </div>
        </section>

        <section className="group-sec">
          <h3 className="sec">{t('SETTINGS_PRIVACY_TITLE')}</h3>
          <Toggle id="set-rr" label={t('SETTINGS_READ_RECEIPT')} note="끄면 상대의 읽음 확인도 볼 수 없습니다." checked={s.readReceipts} onChange={(v) => appStore.updateSettings({ readReceipts: v })} />
          <Toggle id="set-ti" label={t('SETTINGS_TYPING_INDICATORS')} note="끄면 상대의 입력 상태도 볼 수 없습니다." checked={s.typingIndicators} onChange={(v) => appStore.updateSettings({ typingIndicators: v })} />
          <Toggle id="set-lp" label={t('SETTINGS_LINK_PREVIEWS')} note="이 프로토타입에서는 저장만 되고 동작하지 않습니다." checked={s.linkPreviews} onChange={(v) => appStore.updateSettings({ linkPreviews: v })} />
        </section>

        <section className="group-sec">
          <h3 className="sec">목 백엔드</h3>
          <Toggle id="set-fail" label="네트워크 오류 흉내" note="켜면 보내는 메시지가 실패 상태가 됩니다. 실패한 메시지는 눌러서 다시 보낼 수 있습니다." checked={s.simulateNetworkFailure} onChange={(v) => appStore.updateSettings({ simulateNetworkFailure: v })} />
          {confirmReset ? (
            <div className="confirm">
              <strong>모든 대화와 설정을 처음 상태로 되돌릴까요?</strong>
              <div className="btns">
                <button className="btn ghost" onClick={() => setConfirmReset(false)}>{t('TXT_CANCEL_TITLE')}</button>
                <button className="btn danger" onClick={() => { void appStore.resetDemo(); setConfirmReset(false) }}>초기화</button>
              </div>
            </div>
          ) : (
            <button className="row action danger" onClick={() => setConfirmReset(true)}>{t('SETTINGS_DATA_RESET')}</button>
          )}
        </section>
        <p className="fine">signalize 웹 프로토타입. Signal-iOS(AGPL-3.0)의 화면 구조와 로직을 참고해 다시 작성했으며 Signal 서버와 통신하지 않습니다. 모든 데이터는 이 브라우저의 IndexedDB에만 저장됩니다. 등장인물과 대화는 데모용 가상 데이터입니다.</p>
      </div>
    </section>
  )
}

export function CallsView(): ReactElement {
  return (
    <section className="pane list-pane" aria-label={t('CALLS_LIST_TITLE')}>
      <header className="pane-head"><h1>{t('CALLS_LIST_TITLE')}</h1><span className="spacer" /></header>
      <div className="empty tall">
        <IconCalls size={40} />
        <p>{t('CALLS_EMPTY')}</p>
        <small>{t('WEB_PORT_NOT_SUPPORTED')} 원본은 RingRTC(WebRTC 기반)로 1:1/그룹 통화를 구현합니다.</small>
      </div>
    </section>
  )
}

export function StoriesView(): ReactElement {
  const app = useApp()
  const p = app.settings.profile
  return (
    <section className="pane list-pane" aria-label={t('STORIES_TITLE')}>
      <header className="pane-head"><h1>{t('STORIES_TITLE')}</h1><span className="spacer" /></header>
      <ul className="chats">
        <li>
          <div className="chat-row static">
            <Avatar name={p.givenName} colorIndex={p.colorIndex} size={48} />
            <span className="chat-main"><span className="chat-name">{t('MY_STORIES_TITLE')}</span><span className="chat-snippet">{t('MY_STORY_TAP_TO_ADD')}</span></span>
          </div>
        </li>
      </ul>
      <div className="empty tall">
        <IconStories size={40} />
        <p>{t('MY_STORIES_NO_STORIES')}</p>
        <small>{t('WEB_PORT_NOT_SUPPORTED')}</small>
      </div>
    </section>
  )
}
