// UI 아이콘 (인라인 SVG). Signal 의 아이콘 에셋은 사용하지 않았다.
import type { ReactElement } from 'react'

type P = { readonly size?: number; readonly title?: string }

function svg(path: ReactElement, { size = 22, title }: P, viewBox = '0 0 24 24'): ReactElement {
  return (
    <svg width={size} height={size} viewBox={viewBox} fill="none" stroke="currentColor" strokeWidth={1.8} strokeLinecap="round" strokeLinejoin="round" aria-hidden={title ? undefined : true} role={title ? 'img' : undefined}>
      {title ? <title>{title}</title> : null}
      {path}
    </svg>
  )
}

export const IconCompose = (p: P) => svg(<><path d="M4 20h4L19 9l-4-4L4 16v4z" /><path d="M13.5 6.5l4 4" /></>, p)
export const IconSearch = (p: P) => svg(<><circle cx="11" cy="11" r="6.5" /><path d="M20 20l-4.2-4.2" /></>, p)
export const IconBack = (p: P) => svg(<path d="M15 5l-7 7 7 7" />, p)
export const IconMore = (p: P) => svg(<><circle cx="5" cy="12" r="1.3" fill="currentColor" /><circle cx="12" cy="12" r="1.3" fill="currentColor" /><circle cx="19" cy="12" r="1.3" fill="currentColor" /></>, p)
export const IconSend = (p: P) => svg(<><path d="M12 19V5" /><path d="M6 11l6-6 6 6" /></>, p)
export const IconClose = (p: P) => svg(<path d="M6 6l12 12M18 6L6 18" />, p)
export const IconChats = (p: P) => svg(<path d="M4 18.5V7a3 3 0 013-3h10a3 3 0 013 3v7a3 3 0 01-3 3H8l-4 3.5z" />, p)
export const IconCalls = (p: P) => svg(<path d="M6.5 3.5l3 .5 1.5 4-2 1.5a11 11 0 005.5 5.5L16 13l4 1.5.5 3a2 2 0 01-2 2.2C10.3 19.3 4.7 13.7 4.3 5.5a2 2 0 012.2-2z" />, p)
export const IconStories = (p: P) => svg(<><circle cx="12" cy="12" r="8.5" strokeDasharray="3 2.2" /><circle cx="12" cy="12" r="4.5" /></>, p)
export const IconPin = (p: P) => svg(<><path d="M9 3h6l-1 6 3 3H7l3-3-1-6z" /><path d="M12 12v8" /></>, p)
export const IconArchive = (p: P) => svg(<><rect x="3.5" y="4" width="17" height="4.5" rx="1" /><path d="M5 8.5V19a1 1 0 001 1h12a1 1 0 001-1V8.5M10 12h4" /></>, p)
export const IconMute = (p: P) => svg(<><path d="M6 16V11a6 6 0 019.3-5" /><path d="M18 11v5l1.5 2H6.5" /><path d="M10 20.5a2 2 0 004 0" /><path d="M4 4l16 16" /></>, p)
export const IconTimer = (p: P) => svg(<><circle cx="12" cy="13" r="7.5" /><path d="M12 9v4l2.5 2M10 2.5h4" /></>, p)
export const IconSettings = (p: P) => svg(<><circle cx="12" cy="12" r="3" /><path d="M12 2.5v3M12 18.5v3M2.5 12h3M18.5 12h3M5.3 5.3l2.1 2.1M16.6 16.6l2.1 2.1M5.3 18.7l2.1-2.1M16.6 7.4l2.1-2.1" /></>, p)
export const IconReply = (p: P) => svg(<><path d="M10 6L4 12l6 6" /><path d="M4 12h10a6 6 0 016 6" /></>, p)
export const IconCopy = (p: P) => svg(<><rect x="8" y="8" width="12" height="12" rx="2" /><path d="M16 8V6a2 2 0 00-2-2H6a2 2 0 00-2 2v8a2 2 0 002 2h2" /></>, p)
export const IconInfo = (p: P) => svg(<><circle cx="12" cy="12" r="8.5" /><path d="M12 11v5M12 8v.01" /></>, p)
export const IconTrash = (p: P) => svg(<><path d="M4 7h16M9 7V4.5h6V7M6 7l1 13h10l1-13" /></>, p)
export const IconUnread = (p: P) => svg(<><path d="M4 18.5V7a3 3 0 013-3h7" /><circle cx="18.5" cy="5.5" r="2.5" fill="currentColor" /><path d="M20 10v4a3 3 0 01-3 3H8l-4 3.5" /></>, p)
export const IconFilter = (p: P) => svg(<path d="M4 6h16M7 12h10M10 18h4" />, p)
export const IconGroup = (p: P) => svg(<><circle cx="9" cy="9" r="3.2" /><path d="M3 19a6 6 0 0112 0" /><circle cx="17" cy="8" r="2.5" /><path d="M16 13.5a5 5 0 015 5" /></>, p)
export const IconCheck = (p: P) => svg(<path d="M5 12.5l4.5 4.5L19 7.5" />, p)

/** 메시지 수신 상태 아이콘: sending / sent / delivered / read / failed */
export function StatusIcon({ status }: { readonly status: 'sending' | 'sent' | 'delivered' | 'read' | 'viewed' | 'failed' | 'pending' | 'uploading' | 'skipped' }): ReactElement | null {
  const common = { width: 16, height: 12, viewBox: '0 0 18 12', fill: 'none', stroke: 'currentColor', strokeWidth: 1.6, strokeLinecap: 'round' as const, strokeLinejoin: 'round' as const, 'aria-hidden': true }
  switch (status) {
    case 'sending':
    case 'uploading':
    case 'pending':
      return <svg {...common} className="st-sending"><circle cx="9" cy="6" r="4.5" strokeDasharray="2.5 2" /></svg>
    case 'sent':
    case 'skipped':
      return <svg {...common}><circle cx="9" cy="6" r="4.8" /><path d="M6.8 6.2l1.6 1.5 2.9-3" /></svg>
    case 'delivered':
      return <svg {...common}><circle cx="6.5" cy="6" r="4.8" /><path d="M10.5 1.6a4.8 4.8 0 010 8.8" /><path d="M4.4 6.2l1.6 1.5 2.9-3" /></svg>
    case 'read':
    case 'viewed':
      return <svg {...common}><circle cx="6.5" cy="6" r="4.8" fill="currentColor" /><path d="M10.5 1.6a4.8 4.8 0 010 8.8" /><path d="M4.4 6.2l1.6 1.5 2.9-3" stroke="var(--bubble-out)" /></svg>
    case 'failed':
      return <svg {...common} className="st-failed"><circle cx="9" cy="6" r="5" /><path d="M9 3.6v3M9 8.4v.01" /></svg>
    default: {
      const never: never = status
      throw new Error(`unknown status ${String(never)}`)
    }
  }
}

/** 자동 삭제 남은 시간 원형 표시 (원본: DisappearingTimerConfigurationView 의 애니메이션 아이콘) */
export function TimerPie({ fraction }: { readonly fraction: number }): ReactElement {
  const r = 4.5
  const c = 2 * Math.PI * r
  return (
    <svg width="13" height="13" viewBox="0 0 13 13" aria-hidden="true">
      <circle cx="6.5" cy="6.5" r="5.6" fill="none" stroke="currentColor" strokeWidth="1.2" />
      <circle cx="6.5" cy="6.5" r={r / 2} fill="none" stroke="currentColor" strokeWidth={r} strokeDasharray={`${(c / 2) * fraction} ${c}`} transform="rotate(-90 6.5 6.5)" />
    </svg>
  )
}
