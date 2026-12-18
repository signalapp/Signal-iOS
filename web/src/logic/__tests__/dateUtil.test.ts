// 원본 SignalTests/Utils/DateUtilTest.swift 의 testDateComparators 케이스를 그대로 옮김 + 포맷 규칙 검증
import { describe, expect, it } from 'vitest'
import {
  dateIsOlderThanOneWeek,
  dateIsOlderThanToday,
  dateIsToday,
  dateIsYesterday,
  formatDateHeaderForCVC,
  formatDuration,
  formatMessageTimestampForCVC,
  formatTimestampShort,
} from '../dateUtil'

const SECOND = 1000
const MINUTE = 60 * SECOND
const DAY = 24 * 60 * MINUTE
const YEAR = 365 * DAY // NSTimeInterval.year 상수와 같이 365일

describe('DateUtilTest.testDateComparators (2015-08-31 08:00 로컬)', () => {
  const now = new Date(2015, 7, 31, 8)
  const at = (deltaMs: number): Date => new Date(now.getTime() + deltaMs)
  const ago = { s1: at(-SECOND), m1: at(-MINUTE), d1: at(-DAY), d3: at(-3 * DAY), d10: at(-10 * DAY), y1: at(-YEAR), y2: at(-2 * YEAR) }
  const ahead = { s1: at(SECOND), m1: at(MINUTE), d1: at(DAY), d3: at(3 * DAY), d10: at(10 * DAY), y1: at(YEAR), y2: at(2 * YEAR) }

  it('dateIsToday', () => {
    expect([ago.s1, ago.m1, ago.d1, ago.d3, ago.d10, ago.y1, ago.y2].map((d) => dateIsToday(d, now))).toEqual([true, true, false, false, false, false, false])
    expect([ahead.s1, ahead.m1, ahead.d1, ahead.d3, ahead.d10, ahead.y1, ahead.y2].map((d) => dateIsToday(d, now))).toEqual([true, true, false, false, false, false, false])
  })
  it('dateIsYesterday', () => {
    expect([ago.s1, ago.m1, ago.d1, ago.d3, ago.d10, ago.y1, ago.y2].map((d) => dateIsYesterday(d, now))).toEqual([false, false, true, false, false, false, false])
    expect([ahead.s1, ahead.m1, ahead.d1, ahead.d3, ahead.d10, ahead.y1, ahead.y2].map((d) => dateIsYesterday(d, now))).toEqual([false, false, false, false, false, false, false])
  })
  it('dateIsOlderThanToday', () => {
    expect([ago.s1, ago.m1, ago.d1, ago.d3, ago.d10, ago.y1, ago.y2].map((d) => dateIsOlderThanToday(d, now))).toEqual([false, false, true, true, true, true, true])
    expect([ahead.s1, ahead.m1, ahead.d1, ahead.d3, ahead.d10, ahead.y1, ahead.y2].map((d) => dateIsOlderThanToday(d, now))).toEqual([false, false, false, false, false, false, false])
  })
  it('dateIsOlderThanOneWeek', () => {
    expect([ago.s1, ago.m1, ago.d1, ago.d3, ago.d10, ago.y1, ago.y2].map((d) => dateIsOlderThanOneWeek(d, now))).toEqual([false, false, false, false, true, true, true])
  })
})

describe('formatDuration (원본 분기 경계)', () => {
  it.each([
    [0, '0초'],
    [59, '59초'],
    [60, '1분'],
    [89, '1분'],
    [90, '1분'],
    [3599, '59분'],
    [3600, '1시간'],
    [5399, '1시간'],
    [5400, '1시간'],
    [86399, '23시간'],
    [86400, '1일'],
    [129600, '1일'],
    [604799, '6일'],
    [604800, '1주'],
    [907200, '1주'],
    [2419200, '4주'],
  ])('%d초 → %s', (s, expected) => {
    expect(formatDuration(s, false)).toBe(expected)
  })
})

describe('formatMessageTimestampForCVC / formatTimestampShort / formatDateHeaderForCVC', () => {
  const now = new Date(2026, 11, 18, 15, 0) // 2026-12-18(금) 15:00 KST
  it('1분 미만은 "방금 전", 미래 시각도 now 로 고정', () => {
    expect(formatMessageTimestampForCVC(now.getTime() - 30 * SECOND, false, now)).toBe('방금 전')
    expect(formatMessageTimestampForCVC(now.getTime() + 5 * MINUTE, false, now)).toBe('방금 전')
  })
  it('60분 미만은 분 단위', () => {
    expect(formatMessageTimestampForCVC(now.getTime() - 5 * MINUTE, false, now)).toBe('5분')
    expect(formatMessageTimestampForCVC(now.getTime() - 5 * MINUTE, true, now)).toBe('5분 전')
  })
  it('60분 이상은 시각', () => {
    expect(formatMessageTimestampForCVC(now.getTime() - 61 * MINUTE, false, now)).toBe('오후 1:59')
  })
  it('목록 타임스탬프: 오늘 → 상대, 이번 주 → 요일, 올해 → 월/일, 작년 → 날짜', () => {
    expect(formatTimestampShort(new Date(2026, 11, 18, 9, 5).getTime(), now)).toBe('오전 9:05')
    expect(formatTimestampShort(new Date(2026, 11, 15, 9, 5).getTime(), now)).toBe('화')
    expect(formatTimestampShort(new Date(2026, 10, 2, 9, 5).getTime(), now)).toBe('11. 2.')
    expect(formatTimestampShort(new Date(2025, 10, 2, 9, 5).getTime(), now)).toBe('25. 11. 2.')
  })
  it('날짜 구분선: 오늘/어제 → 상대, 6개월 미만 → 요일 포함, 6개월 이상 → medium', () => {
    expect(formatDateHeaderForCVC(new Date(2026, 11, 18, 1), now)).toBe('오늘')
    expect(formatDateHeaderForCVC(new Date(2026, 11, 17, 23), now)).toBe('어제')
    expect(formatDateHeaderForCVC(new Date(2026, 11, 10), now)).toBe('12월 10일 (목)')
    expect(formatDateHeaderForCVC(new Date(2026, 5, 17), now)).toBe('2026. 6. 17.')
  })
})
