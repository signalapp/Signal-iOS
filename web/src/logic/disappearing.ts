// 원본: SignalServiceKit/Contacts/DisappearingMessagesConfigurationRecord.swift
//       SignalServiceKit/DisappearingMessages/* (만료 시각 계산)

import type { IncomingMessage, OutgoingMessage } from '../model/types'
import { formatDuration } from './dateUtil'

const SECOND = 1
const MINUTE = 60 * SECOND
const HOUR = 60 * MINUTE
const WEEK = 7 * 24 * HOUR

/** DisappearingMessagesConfigurationRecord.presetDurationsSeconds() */
export const PRESET_DURATIONS_SECONDS: readonly number[] = [30 * SECOND, 5 * MINUTE, 1 * HOUR, 8 * HOUR, 24 * HOUR, 1 * WEEK, 4 * WEEK]

export function durationLabel(seconds: number): string {
  return formatDuration(seconds, false)
}

/** 만료 시각(ms). 타이머 미시작/비활성이면 null */
export function expiresAt(message: OutgoingMessage | IncomingMessage): number | null {
  if (message.expiresInSeconds <= 0 || message.expireStartedAt <= 0) return null
  return message.expireStartedAt + message.expiresInSeconds * 1000
}

/** 남은 비율 0..1 (말풍선 하단 타이머 아이콘용) */
export function remainingFraction(message: OutgoingMessage | IncomingMessage, nowMs: number): number | null {
  const end = expiresAt(message)
  if (end === null) return null
  const total = message.expiresInSeconds * 1000
  return Math.min(1, Math.max(0, (end - nowMs) / total))
}
