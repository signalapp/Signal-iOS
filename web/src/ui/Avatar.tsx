// 원본: SignalUI/Avatars (AvatarTheme). 색상 팔레트는 새로 정했다.
import type { ReactElement } from 'react'
import { IconGroup } from './icons'

export const AVATAR_COLOR_COUNT = 10

export function initials(name: string): string {
  const trimmed = name.trim()
  if (trimmed.length === 0) return '?'
  // 라틴 문자 이름은 두 단어 머리글자, 그 외(한글 등)는 첫 글자 하나
  const parts = trimmed.split(/\s+/)
  if (parts.length >= 2 && /^[A-Za-z]/.test(trimmed)) return ((parts[0]?.[0] ?? '') + (parts[1]?.[0] ?? '')).toUpperCase()
  return [...trimmed][0] ?? '?'
}

export function Avatar({ name, colorIndex, size = 44, group = false, self = false }: { readonly name: string; readonly colorIndex: number; readonly size?: number; readonly group?: boolean; readonly self?: boolean }): ReactElement {
  const idx = ((colorIndex % AVATAR_COLOR_COUNT) + AVATAR_COLOR_COUNT) % AVATAR_COLOR_COUNT
  return (
    <span className={`avatar av${idx}`} style={{ width: size, height: size, fontSize: size * 0.42 }} aria-hidden="true">
      {group ? <IconGroup size={size * 0.55} /> : self ? <svg width={size * 0.5} height={size * 0.5} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2"><path d="M6 3h9l3 3v15H6z" /><path d="M9 10h6M9 14h6" /></svg> : initials(name)}
    </span>
  )
}

export function colorIndexForThreadId(id: string): number {
  let h = 0
  for (const ch of id) h = (h * 31 + ch.codePointAt(0)!) >>> 0
  return h % AVATAR_COLOR_COUNT
}
