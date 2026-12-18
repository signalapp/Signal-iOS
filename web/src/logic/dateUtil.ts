// 원본: SignalServiceKit/Util/DateUtil.swift
// 차이점: 원본은 내부에서 Date()로 현재 시각을 읽지만, 여기서는 테스트를 위해 now 를 인자로 받는다.
// 로캘은 ko-KR 고정. 시간대는 실행 환경(브라우저)의 로컬 시간대.

import { t } from '../i18n/ko'

const LOCALE = 'ko-KR'

const MINUTE_MS = 60_000

const dateFormatter = new Intl.DateTimeFormat(LOCALE, { dateStyle: 'short' })
const timeFormatter = new Intl.DateTimeFormat(LOCALE, { timeStyle: 'short' })
const monthAndDayFormatter = new Intl.DateTimeFormat(LOCALE, { month: 'numeric', day: 'numeric' })
const shortDayOfWeekFormatter = new Intl.DateTimeFormat(LOCALE, { weekday: 'short' })
const dateHeaderRecentDateFormatter = new Intl.DateTimeFormat(LOCALE, { weekday: 'short', month: 'short', day: 'numeric' })
const dateHeaderOldDateFormatter = new Intl.DateTimeFormat(LOCALE, { dateStyle: 'medium' })
const longDateTimeFormatter = new Intl.DateTimeFormat(LOCALE, { dateStyle: 'long', timeStyle: 'medium' })

/** 로컬 달력 기준 날짜를 UTC 자정 일수로 환산 (DST 영향 제거) */
function localDayNumber(d: Date): number {
  return Math.floor(Date.UTC(d.getFullYear(), d.getMonth(), d.getDate()) / 86_400_000)
}

/** Calendar.dateComponents([.day], from: startOfDay(a), to: startOfDay(b)).day */
export function daysFrom(firstDate: Date, secondDate: Date): number {
  return localDayNumber(secondDate) - localDayNumber(firstDate)
}

export const dateIsOlderThanToday = (date: Date, now: Date): boolean => daysFrom(date, now) > 0
export const dateIsOlderThanYesterday = (date: Date, now: Date): boolean => daysFrom(date, now) > 1
export const dateIsOlderThanOneWeek = (date: Date, now: Date): boolean => daysFrom(date, now) > 6
export const dateIsToday = (date: Date, now: Date): boolean => daysFrom(date, now) === 0
export const dateIsYesterday = (date: Date, now: Date): boolean => daysFrom(date, now) === 1
export const dateIsThisYear = (date: Date, now: Date): boolean => date.getFullYear() === now.getFullYear()

export function isSameDay(a: number, b: number): boolean {
  return daysFrom(new Date(a), new Date(b)) === 0
}

function clampBeforeNow(date: Date, now: Date): Date {
  return date < now ? date : now
}

/** Calendar.dateComponents([.minute]).minute (0 쪽으로 버림) */
function wholeMinutesBetween(from: Date, to: Date): number {
  return Math.trunc((to.getTime() - from.getTime()) / MINUTE_MS)
}

/** Calendar.dateComponents([.month]).month : 완전히 지난 달 수 */
function wholeMonthsBetween(from: Date, to: Date): number {
  let months = (to.getFullYear() - from.getFullYear()) * 12 + (to.getMonth() - from.getMonth())
  const anchor = new Date(from.getTime())
  anchor.setMonth(anchor.getMonth() + months)
  if (anchor > to) months -= 1
  return months
}

export function formatPastTimestampRelativeToNow(pastTimestamp: number, now: Date): string {
  const isFuture = pastTimestamp >= now.getTime()
  const pastDate = new Date(pastTimestamp)
  let dateString: string
  if (isFuture || dateIsToday(pastDate, now)) dateString = t('DATE_TODAY')
  else if (dateIsYesterday(pastDate, now)) dateString = t('DATE_YESTERDAY')
  else dateString = dateFormatter.format(pastDate)
  return `${dateString} ${timeFormatter.format(pastDate)}`
}

/** 채팅 목록 타임스탬프 등에 쓰는 짧은 표기 */
export function formatTimestampShort(timestamp: number, now: Date): string {
  return formatDateShort(new Date(timestamp), now)
}

export function formatDateShort(date: Date, now: Date): string {
  const dayDifference = daysFrom(date, now)
  if (!dateIsThisYear(date, now)) return dateFormatter.format(date)
  if (dayDifference > 6) return monthAndDayFormatter.format(date)
  if (dayDifference > 0) return shortDayOfWeekFormatter.format(date)
  return formatMessageTimestampForCVC(date.getTime(), false, now)
}

export function formatDateAsTime(date: Date): string {
  return timeFormatter.format(date)
}

export function formatLongDateTime(timestamp: number): string {
  return longDateTimeFormatter.format(new Date(timestamp))
}

/** 말풍선 하단 타임스탬프 */
export function formatMessageTimestampForCVC(timestamp: number, shouldUseLongFormat: boolean, now: Date): string {
  const date = clampBeforeNow(new Date(timestamp), now)
  const minutesDiff = wholeMinutesBetween(date, now)
  if (minutesDiff < 1) return t('DATE_NOW')
  if (minutesDiff < 60) return t(shouldUseLongFormat ? 'DATE_MINUTES_AGO_LONG' : 'DATE_MINUTES_AGO', minutesDiff)
  return timeFormatter.format(date)
}

/** 대화 화면 날짜 구분선 */
export function formatDateHeaderForCVC(input: Date, now: Date): string {
  const date = clampBeforeNow(input, now)
  if (wholeMonthsBetween(date, now) >= 6) return dateHeaderOldDateFormatter.format(date)
  if (dateIsOlderThanYesterday(date, now)) return dateHeaderRecentDateFormatter.format(date)
  // 원본은 doesRelativeDateFormatting=true 인 short 포맷터. 이 분기에 오는 날짜는 오늘/어제뿐.
  return dateIsYesterday(date, now) ? t('DATE_YESTERDAY') : t('DATE_TODAY')
}

const SECONDS_PER_MINUTE = 60
const SECONDS_PER_HOUR = SECONDS_PER_MINUTE * 60
const SECONDS_PER_DAY = SECONDS_PER_HOUR * 24
const SECONDS_PER_WEEK = SECONDS_PER_DAY * 7

/** DateUtil.formatDuration(seconds:useShortFormat:). 정수 나눗셈은 UInt32 와 같이 버림 */
export function formatDuration(seconds: number, useShortFormat: boolean): string {
  const s = Math.max(0, Math.floor(seconds))
  const div = (n: number): number => Math.floor(s / n)
  if (s < SECONDS_PER_MINUTE) return t(useShortFormat ? 'TIME_AMOUNT_SECONDS_SHORT_FORMAT' : 'TIME_AMOUNT_SECONDS', s)
  if (s < (SECONDS_PER_MINUTE * 3) / 2)
    return t(useShortFormat ? 'TIME_AMOUNT_MINUTES_SHORT_FORMAT' : 'TIME_AMOUNT_SINGLE_MINUTE', div(SECONDS_PER_MINUTE))
  if (s < SECONDS_PER_HOUR) return t(useShortFormat ? 'TIME_AMOUNT_MINUTES_SHORT_FORMAT' : 'TIME_AMOUNT_MINUTES', div(SECONDS_PER_MINUTE))
  if (s < (SECONDS_PER_HOUR * 3) / 2)
    return t(useShortFormat ? 'TIME_AMOUNT_HOURS_SHORT_FORMAT' : 'TIME_AMOUNT_SINGLE_HOUR', div(SECONDS_PER_HOUR))
  if (s < SECONDS_PER_DAY) return t(useShortFormat ? 'TIME_AMOUNT_HOURS_SHORT_FORMAT' : 'TIME_AMOUNT_HOURS', div(SECONDS_PER_HOUR))
  if (s < (SECONDS_PER_DAY * 3) / 2)
    return t(useShortFormat ? 'TIME_AMOUNT_DAYS_SHORT_FORMAT' : 'TIME_AMOUNT_SINGLE_DAY', div(SECONDS_PER_DAY))
  if (s < SECONDS_PER_WEEK) return t(useShortFormat ? 'TIME_AMOUNT_DAYS_SHORT_FORMAT' : 'TIME_AMOUNT_DAYS', div(SECONDS_PER_DAY))
  if (s < (SECONDS_PER_WEEK * 3) / 2)
    return t(useShortFormat ? 'TIME_AMOUNT_WEEKS_SHORT_FORMAT' : 'TIME_AMOUNT_SINGLE_WEEK', div(SECONDS_PER_WEEK))
  return t(useShortFormat ? 'TIME_AMOUNT_WEEKS_SHORT_FORMAT' : 'TIME_AMOUNT_WEEKS', div(SECONDS_PER_WEEK))
}

/** DateUtil.formatTimestampRelatively */
export function formatTimestampRelatively(timestamp: number, now: Date): string {
  const date = clampBeforeNow(new Date(timestamp), now)
  if (wholeMinutesBetween(date, now) < 1) return t('DATE_NOW')
  return formatDuration(Math.trunc((now.getTime() - date.getTime()) / 1000), true)
}
