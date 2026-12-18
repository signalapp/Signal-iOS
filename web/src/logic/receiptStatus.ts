// 원본: SignalServiceKit/Messages/Interactions/TSMessage+RecipientState.swift
//       SignalUI/Utils/MessageRecipientStatusUtils.swift

import type { OutgoingMessage, RecipientState } from '../model/types'
import { t } from '../i18n/ko'
import { formatPastTimestampRelativeToNow } from './dateUtil'

/** TSOutgoingMessageState */
export type OutgoingMessageState = 'sending' | 'failed' | 'sent' | 'pending'

/** MessageReceiptStatus */
export type MessageReceiptStatus =
  | 'uploading'
  | 'sending'
  | 'sent'
  | 'delivered'
  | 'read'
  | 'viewed'
  | 'failed'
  | 'skipped'
  | 'pending'

/** TSMessage.messageStateForRecipientStates */
export function messageStateForRecipientStates(states: readonly RecipientState[]): OutgoingMessageState {
  let hasSending = false
  let hasPending = false
  let hasFailed = false
  for (const s of states) {
    switch (s.status) {
      case 'sending':
        hasSending = true
        break
      case 'pending':
        hasPending = true
        break
      case 'failed':
        hasFailed = true
        break
      case 'skipped':
      case 'sent':
      case 'delivered':
      case 'read':
      case 'viewed':
        break
      default: {
        const never: never = s.status
        throw new Error(`unknown status ${String(never)}`)
      }
    }
  }
  if (hasSending) return 'sending'
  if (hasPending) return 'pending'
  if (hasFailed) return 'failed'
  return 'sent'
}

export function messageState(message: OutgoingMessage): OutgoingMessageState {
  return messageStateForRecipientStates(Object.values(message.recipientStates))
}

/** MessageRecipientStatusUtils.receiptStatusAndMessage (첨부 없음 가정) */
export function receiptStatusAndMessage(message: OutgoingMessage): { status: MessageReceiptStatus; message: string } {
  const states = Object.values(message.recipientStates)
  const state = messageState(message)
  switch (state) {
    case 'failed':
      return { status: 'failed', message: t('MESSAGE_STATUS_FAILED') }
    case 'pending':
      return { status: 'pending', message: t('MESSAGE_STATUS_PENDING') }
    case 'sending':
      return { status: 'sending', message: t('MESSAGE_STATUS_SENDING') }
    case 'sent':
      if (states.some((s) => s.status === 'viewed')) return { status: 'viewed', message: t('MESSAGE_STATUS_VIEWED') }
      if (states.some((s) => s.status === 'read')) return { status: 'read', message: t('MESSAGE_STATUS_READ') }
      // wasDeliveredToAnyRecipient: delivered 이상(read/viewed 포함)이면 true
      if (states.some((s) => s.status === 'delivered')) return { status: 'delivered', message: t('MESSAGE_STATUS_DELIVERED') }
      return { status: 'sent', message: t('MESSAGE_STATUS_SENT') }
    default: {
      const never: never = state
      throw new Error(`unknown state ${String(never)}`)
    }
  }
}

export function recipientStatus(message: OutgoingMessage): MessageReceiptStatus {
  return receiptStatusAndMessage(message).status
}

/** MessageRecipientStatusUtils.recipientStatusAndStatusMessage : 수신자별 상세 */
export function recipientStatusAndStatusMessage(
  message: OutgoingMessage,
  recipient: RecipientState,
  now: Date,
): { status: MessageReceiptStatus; short: string; long: string } {
  switch (recipient.status) {
    case 'failed':
      return { status: 'failed', short: t('MESSAGE_STATUS_FAILED_SHORT'), long: t('MESSAGE_STATUS_FAILED') }
    case 'pending':
      return { status: 'pending', short: t('MESSAGE_STATUS_PENDING_SHORT'), long: t('MESSAGE_STATUS_PENDING') }
    case 'sending':
      return { status: 'sending', short: t('MESSAGE_STATUS_SENDING'), long: t('MESSAGE_STATUS_SENDING') }
    case 'sent': {
      const ts = formatPastTimestampRelativeToNow(message.timestamp, now)
      return { status: 'sent', short: ts, long: `${t('MESSAGE_STATUS_SENT')} ${ts}` }
    }
    case 'delivered': {
      const ts = formatPastTimestampRelativeToNow(recipient.statusTimestamp, now)
      return { status: 'delivered', short: ts, long: `${t('MESSAGE_STATUS_DELIVERED')} ${ts}` }
    }
    case 'read': {
      const ts = formatPastTimestampRelativeToNow(recipient.statusTimestamp, now)
      return { status: 'read', short: ts, long: `${t('MESSAGE_STATUS_READ')} ${ts}` }
    }
    case 'viewed': {
      const ts = formatPastTimestampRelativeToNow(recipient.statusTimestamp, now)
      return { status: 'viewed', short: ts, long: `${t('MESSAGE_STATUS_VIEWED')} ${ts}` }
    }
    case 'skipped':
      return { status: 'skipped', short: t('MESSAGE_STATUS_RECIPIENT_SKIPPED'), long: t('MESSAGE_STATUS_RECIPIENT_SKIPPED') }
    default: {
      const never: never = recipient.status
      throw new Error(`unknown status ${String(never)}`)
    }
  }
}
