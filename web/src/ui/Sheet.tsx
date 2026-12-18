import { useEffect, useRef, type ReactElement, type ReactNode } from 'react'
import { IconClose } from './icons'

/** 모달 시트. iOS 의 present(sheet) 대응. ESC 로 닫힘, 포커스를 안으로 옮긴다. */
export function Sheet({ title, onClose, children, footer }: { readonly title: string; readonly onClose: () => void; readonly children: ReactNode; readonly footer?: ReactNode }): ReactElement {
  const ref = useRef<HTMLDivElement>(null)
  useEffect(() => {
    const prev = document.activeElement as HTMLElement | null
    ref.current?.focus()
    const onKey = (e: KeyboardEvent): void => {
      if (e.key === 'Escape') onClose()
    }
    window.addEventListener('keydown', onKey)
    return () => {
      window.removeEventListener('keydown', onKey)
      prev?.focus?.()
    }
  }, [onClose])
  return (
    <div className="scrim" onMouseDown={(e) => e.target === e.currentTarget && onClose()}>
      <div className="sheet" role="dialog" aria-modal="true" aria-label={title} tabIndex={-1} ref={ref}>
        <header className="sheet-head">
          <h2>{title}</h2>
          <button className="icon-btn" onClick={onClose} aria-label="닫기"><IconClose /></button>
        </header>
        <div className="sheet-body">{children}</div>
        {footer ? <footer className="sheet-foot">{footer}</footer> : null}
      </div>
    </div>
  )
}

export interface MenuItem {
  readonly label: string
  readonly icon?: ReactNode
  readonly danger?: boolean
  readonly onSelect: () => void
}

/** 컨텍스트 메뉴 (UIContextMenu 대응) */
export function Menu({ items, x, y, onClose, header }: { readonly items: readonly MenuItem[]; readonly x: number; readonly y: number; readonly onClose: () => void; readonly header?: ReactNode }): ReactElement {
  const ref = useRef<HTMLDivElement>(null)
  useEffect(() => {
    const first = ref.current?.querySelector('button')
    first?.focus()
    const onKey = (e: KeyboardEvent): void => {
      if (e.key === 'Escape') onClose()
    }
    window.addEventListener('keydown', onKey)
    return () => window.removeEventListener('keydown', onKey)
  }, [onClose])
  const left = Math.min(x, window.innerWidth - 240)
  const top = Math.min(y, window.innerHeight - items.length * 46 - (header ? 56 : 0) - 16)
  return (
    <div className="scrim clear" onMouseDown={(e) => e.target === e.currentTarget && onClose()} onContextMenu={(e) => { e.preventDefault(); onClose() }}>
      <div className="menu" role="menu" ref={ref} style={{ left: Math.max(8, left), top: Math.max(8, top) }}>
        {header}
        {items.map((it) => (
          <button key={it.label} role="menuitem" className={it.danger ? 'danger' : ''} onClick={() => { onClose(); it.onSelect() }}>
            <span>{it.label}</span>
            {it.icon}
          </button>
        ))}
      </div>
    </div>
  )
}

export function Toggle({ id, label, checked, onChange, note }: { readonly id: string; readonly label: string; readonly checked: boolean; readonly onChange: (v: boolean) => void; readonly note?: string }): ReactElement {
  return (
    <label className="row toggle" htmlFor={id}>
      <span className="grow">
        <span>{label}</span>
        {note ? <small>{note}</small> : null}
      </span>
      <input id={id} type="checkbox" role="switch" checked={checked} onChange={(e) => onChange(e.target.checked)} />
    </label>
  )
}
