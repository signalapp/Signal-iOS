// 원본 대응: SignalServiceKit/Storage (GRDB + SQLCipher)
// 웹에서는 IndexedDB 로 대체. 암호화는 하지 않는다(데모 데이터 전용).

import type { AppSettings, Contact, Message, Thread } from '../model/types'

const DB_NAME = 'signalize-web'
const DB_VERSION = 1

export type StoreName = 'contacts' | 'threads' | 'messages' | 'kv'

export interface Snapshot {
  readonly contacts: Contact[]
  readonly threads: Thread[]
  readonly messages: Message[]
  readonly settings: AppSettings | null
  readonly seq: number
}

function req<T>(r: IDBRequest<T>): Promise<T> {
  return new Promise((resolve, reject) => {
    r.onsuccess = () => resolve(r.result)
    r.onerror = () => reject(r.error ?? new Error('IndexedDB request failed'))
  })
}

function done(tx: IDBTransaction): Promise<void> {
  return new Promise((resolve, reject) => {
    tx.oncomplete = () => resolve()
    tx.onerror = () => reject(tx.error ?? new Error('IndexedDB transaction failed'))
    tx.onabort = () => reject(tx.error ?? new Error('IndexedDB transaction aborted'))
  })
}

export class Database {
  private readonly db: IDBDatabase
  private constructor(db: IDBDatabase) {
    this.db = db
  }

  static async open(factory: IDBFactory = indexedDB): Promise<Database> {
    const openReq = factory.open(DB_NAME, DB_VERSION)
    openReq.onupgradeneeded = () => {
      const db = openReq.result
      db.createObjectStore('contacts', { keyPath: 'id' })
      db.createObjectStore('threads', { keyPath: 'id' })
      const messages = db.createObjectStore('messages', { keyPath: 'id' })
      messages.createIndex('threadId', 'threadId')
      db.createObjectStore('kv')
    }
    return new Database(await req(openReq))
  }

  async loadAll(): Promise<Snapshot> {
    const tx = this.db.transaction(['contacts', 'threads', 'messages', 'kv'], 'readonly')
    const [contacts, threads, messages, settings, seq] = await Promise.all([
      req(tx.objectStore('contacts').getAll() as IDBRequest<Contact[]>),
      req(tx.objectStore('threads').getAll() as IDBRequest<Thread[]>),
      req(tx.objectStore('messages').getAll() as IDBRequest<Message[]>),
      req(tx.objectStore('kv').get('settings') as IDBRequest<AppSettings | undefined>),
      req(tx.objectStore('kv').get('seq') as IDBRequest<number | undefined>),
    ])
    return { contacts, threads, messages, settings: settings ?? null, seq: seq ?? 0 }
  }

  /** 여러 쓰기를 한 트랜잭션으로 */
  async write(ops: ReadonlyArray<WriteOp>): Promise<void> {
    if (ops.length === 0) return
    const tx = this.db.transaction(['contacts', 'threads', 'messages', 'kv'], 'readwrite')
    for (const op of ops) {
      const store = tx.objectStore(op.store)
      switch (op.kind) {
        case 'put':
          if (op.store === 'kv') store.put(op.value, op.key)
          else store.put(op.value)
          break
        case 'delete':
          store.delete(op.key)
          break
        case 'clear':
          store.clear()
          break
        default: {
          const never: never = op
          throw new Error(`unknown op ${JSON.stringify(never)}`)
        }
      }
    }
    await done(tx)
  }
}

export type WriteOp =
  | { readonly kind: 'put'; readonly store: Exclude<StoreName, 'kv'>; readonly value: Contact | Thread | Message }
  | { readonly kind: 'put'; readonly store: 'kv'; readonly key: string; readonly value: unknown }
  | { readonly kind: 'delete'; readonly store: StoreName; readonly key: string }
  | { readonly kind: 'clear'; readonly store: StoreName }
