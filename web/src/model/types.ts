// 원본: SignalServiceKit/Messages/Interactions/*, SignalServiceKit/Threads/*
// iOS의 TSThread / TSInteraction 계층을 판별 유니언으로 옮긴 데이터 모델.

export type ContactId = string
export type ThreadId = string
export type MessageId = string

export interface Contact {
  readonly id: ContactId
  readonly name: string
  readonly phone: string
  readonly about: string
  /** 아바타 색상 인덱스(0..AVATAR_COLOR_COUNT-1) */
  readonly colorIndex: number
}

/** TSContactThread / TSGroupThread / Note to Self */
export type ThreadKind =
  | { readonly kind: 'contact'; readonly contactId: ContactId }
  | { readonly kind: 'group'; readonly name: string; readonly memberIds: readonly ContactId[] }
  | { readonly kind: 'noteToSelf' }

/** mutedUntil 값. 'always' 는 iOS의 ThreadAssociatedData.alwaysMutedTimestamp 에 대응 */
export type MuteState = { readonly kind: 'unmuted' } | { readonly kind: 'until'; readonly until: number } | { readonly kind: 'always' }

export interface Thread {
  readonly id: ThreadId
  readonly kind: ThreadKind
  readonly createdAt: number
  /** 고정 순서. null 이면 고정 안 됨 (PinnedThreadManager) */
  readonly pinnedOrder: number | null
  readonly isArchived: boolean
  readonly isMarkedUnread: boolean
  readonly mute: MuteState
  /** 0 = 자동 삭제 꺼짐. DisappearingMessagesConfigurationRecord.durationSeconds */
  readonly disappearingSeconds: number
  readonly draft: string
  /** 마지막으로 활동이 있었던 시각(목록 정렬 기준). lastInteractionRowId 대체 */
  readonly lastActivityAt: number
}

/** TSOutgoingMessageRecipientState.status (OWSOutgoingMessageRecipientStatus) */
export type RecipientStatus = 'failed' | 'sending' | 'skipped' | 'sent' | 'pending' | 'delivered' | 'read' | 'viewed'

export interface RecipientState {
  readonly status: RecipientStatus
  readonly statusTimestamp: number
}

export interface Reaction {
  readonly emoji: string
  /** 'self' 는 로컬 사용자 */
  readonly reactorId: ContactId | 'self'
  readonly sentAt: number
}

export interface Quote {
  readonly messageId: MessageId
  readonly authorId: ContactId | 'self'
  readonly body: string
}

interface MessageBase {
  readonly id: MessageId
  readonly threadId: ThreadId
  /** 삽입 순서. iOS의 sortId(SQLite rowid)에 대응 */
  readonly sortId: number
  /** 보낸 측 타임스탬프 */
  readonly timestamp: number
  /** 수신(로컬 저장) 타임스탬프 */
  readonly receivedAt: number
}

export interface OutgoingMessage extends MessageBase {
  readonly type: 'outgoing'
  readonly body: string
  readonly quote: Quote | null
  readonly reactions: readonly Reaction[]
  readonly expiresInSeconds: number
  /** 자동 삭제 타이머 시작 시각. 0 이면 아직 시작 안 함 */
  readonly expireStartedAt: number
  readonly recipientStates: Readonly<Record<ContactId, RecipientState>>
}

export interface IncomingMessage extends MessageBase {
  readonly type: 'incoming'
  readonly authorId: ContactId
  readonly body: string
  readonly quote: Quote | null
  readonly reactions: readonly Reaction[]
  readonly expiresInSeconds: number
  readonly expireStartedAt: number
  readonly isRead: boolean
}

/** TSInfoMessage 중 이 포팅에서 쓰는 종류만 */
export type InfoKind =
  | { readonly kind: 'disappearingTimerChanged'; readonly seconds: number; readonly byId: ContactId | 'self' }
  | { readonly kind: 'groupCreated'; readonly byId: ContactId | 'self' }

export interface InfoMessage extends MessageBase {
  readonly type: 'info'
  readonly info: InfoKind
}

export type Message = OutgoingMessage | IncomingMessage | InfoMessage

export type ThemeMode = 'system' | 'light' | 'dark'

export interface LocalProfile {
  readonly givenName: string
  readonly familyName: string
  readonly about: string
  readonly colorIndex: number
}

export interface AppSettings {
  readonly theme: ThemeMode
  readonly readReceipts: boolean
  readonly typingIndicators: boolean
  readonly linkPreviews: boolean
  readonly profile: LocalProfile
  /** [포팅 추가] 목 백엔드: 켜면 전송이 실패한다 */
  readonly simulateNetworkFailure: boolean
}
