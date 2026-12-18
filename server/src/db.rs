//! SQLite 저장소. 원본의 DynamoDB(계정/키) + Redis/FoundationDB(메시지 큐)를 파일 하나로 대체.
//! 모든 쿼리는 이 모듈에만 둔다. 스키마 변경은 MIGRATIONS 에 항목을 추가하는 방식(명세 5.3).

use rusqlite::{Connection, OptionalExtension, params};
use std::{
    path::Path,
    sync::{Arc, Mutex},
};
use uuid::Uuid;

use crate::{error::ApiError, ids::IdentityType};

/// 버전 순서대로 적용. 이미 배포된 항목은 절대 고치지 말고 새 항목을 추가한다.
const MIGRATIONS: &[&str] = &[
    // v1
    r#"
    CREATE TABLE accounts (
        aci TEXT PRIMARY KEY,
        pni TEXT NOT NULL UNIQUE,
        number TEXT NOT NULL UNIQUE,
        aci_identity_key BLOB NOT NULL,
        pni_identity_key BLOB NOT NULL,
        created_at INTEGER NOT NULL
    ) STRICT;
    CREATE TABLE devices (
        aci TEXT NOT NULL REFERENCES accounts(aci) ON DELETE CASCADE,
        device_id INTEGER NOT NULL,
        registration_id INTEGER NOT NULL,
        pni_registration_id INTEGER NOT NULL,
        auth_hash BLOB NOT NULL,
        auth_salt BLOB NOT NULL,
        fetches_messages INTEGER NOT NULL,
        created_at INTEGER NOT NULL,
        last_seen INTEGER NOT NULL,
        PRIMARY KEY (aci, device_id)
    ) STRICT;
    CREATE TABLE signed_prekeys (
        aci TEXT NOT NULL,
        device_id INTEGER NOT NULL,
        identity TEXT NOT NULL CHECK (identity IN ('aci','pni')),
        kind TEXT NOT NULL CHECK (kind IN ('ec','kem_last_resort')),
        key_id INTEGER NOT NULL,
        public_key BLOB NOT NULL,
        signature BLOB NOT NULL,
        PRIMARY KEY (aci, device_id, identity, kind),
        FOREIGN KEY (aci, device_id) REFERENCES devices(aci, device_id) ON DELETE CASCADE
    ) STRICT;
    CREATE TABLE one_time_prekeys (
        aci TEXT NOT NULL,
        device_id INTEGER NOT NULL,
        identity TEXT NOT NULL CHECK (identity IN ('aci','pni')),
        kind TEXT NOT NULL CHECK (kind IN ('ec','kem')),
        key_id INTEGER NOT NULL,
        public_key BLOB NOT NULL,
        signature BLOB,
        PRIMARY KEY (aci, device_id, identity, kind, key_id),
        FOREIGN KEY (aci, device_id) REFERENCES devices(aci, device_id) ON DELETE CASCADE
    ) STRICT;
    CREATE TABLE messages (
        seq INTEGER PRIMARY KEY AUTOINCREMENT,
        guid BLOB NOT NULL UNIQUE,
        aci TEXT NOT NULL,
        device_id INTEGER NOT NULL,
        server_ts INTEGER NOT NULL,
        expires_at INTEGER NOT NULL,
        envelope BLOB NOT NULL,
        FOREIGN KEY (aci, device_id) REFERENCES devices(aci, device_id) ON DELETE CASCADE
    ) STRICT;
    CREATE INDEX messages_by_device ON messages(aci, device_id, seq);
    CREATE INDEX messages_by_expiry ON messages(expires_at);
    CREATE TABLE invites (
        code_hash BLOB PRIMARY KEY,
        uses_left INTEGER NOT NULL,
        expires_at INTEGER NOT NULL,
        created_at INTEGER NOT NULL,
        note TEXT NOT NULL DEFAULT ''
    ) STRICT;
    "#,
];

#[derive(Clone)]
pub struct Db {
    conn: Arc<Mutex<Connection>>,
}

pub fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

impl Db {
    pub fn open(path: &Path) -> Result<Self, String> {
        if let Some(dir) = path.parent().filter(|d| !d.as_os_str().is_empty()) {
            std::fs::create_dir_all(dir).map_err(|e| format!("데이터 디렉터리 생성 실패: {e}"))?;
        }
        let conn = Connection::open(path).map_err(|e| format!("DB 열기 실패: {e}"))?;
        restrict_permissions(path);
        Self::init(conn)
    }

    pub fn open_in_memory() -> Result<Self, String> {
        Self::init(Connection::open_in_memory().map_err(|e| e.to_string())?)
    }

    fn init(mut conn: Connection) -> Result<Self, String> {
        conn.execute_batch(
            "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON; PRAGMA busy_timeout=5000; PRAGMA secure_delete=ON;",
        )
        .map_err(|e| e.to_string())?;
        let version: i64 = conn
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .map_err(|e| e.to_string())?;
        if version as usize > MIGRATIONS.len() {
            return Err(format!(
                "DB 스키마 v{version} 가 이 바이너리(v{})보다 새로움. 바이너리를 업데이트할 것",
                MIGRATIONS.len()
            ));
        }
        for (i, sql) in MIGRATIONS.iter().enumerate().skip(version as usize) {
            let tx = conn.transaction().map_err(|e| e.to_string())?;
            tx.execute_batch(sql)
                .map_err(|e| format!("마이그레이션 v{} 실패: {e}", i + 1))?;
            tx.pragma_update(None, "user_version", (i + 1) as i64)
                .map_err(|e| e.to_string())?;
            tx.commit().map_err(|e| e.to_string())?;
        }
        Ok(Self {
            conn: Arc::new(Mutex::new(conn)),
        })
    }

    /// 블로킹 SQLite 작업을 tokio 블로킹 스레드에서 실행
    pub async fn call<T, F>(&self, f: F) -> Result<T, ApiError>
    where
        T: Send + 'static,
        F: FnOnce(&mut Connection) -> Result<T, ApiError> + Send + 'static,
    {
        let conn = self.conn.clone();
        tokio::task::spawn_blocking(move || {
            let mut guard = conn.lock().map_err(|_| ApiError::internal())?;
            f(&mut guard)
        })
        .await
        .map_err(|_| ApiError::internal())?
    }

    /// CLI 처럼 런타임 밖에서 쓰는 동기 접근
    pub fn blocking<T>(
        &self,
        f: impl FnOnce(&mut Connection) -> Result<T, ApiError>,
    ) -> Result<T, ApiError> {
        let mut guard = self.conn.lock().map_err(|_| ApiError::internal())?;
        f(&mut guard)
    }
}

#[cfg(unix)]
fn restrict_permissions(path: &Path) {
    use std::os::unix::fs::PermissionsExt;
    // 메시지 큐와 인증 해시가 들어 있으므로 소유자만 읽기/쓰기
    let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600));
}
#[cfg(not(unix))]
fn restrict_permissions(_: &Path) {}

// ───────────── 도메인 행 타입 ─────────────

#[derive(Debug, Clone)]
pub struct DeviceRow {
    pub device_id: u8,
    pub registration_id: u32,
    pub pni_registration_id: u32,
}

#[derive(Debug, Clone)]
pub struct KeyRow {
    pub key_id: u32,
    pub public_key: Vec<u8>,
    pub signature: Option<Vec<u8>>,
}

pub struct AccountRow {
    pub aci: Uuid,
    pub pni: Uuid,
    pub number: String,
}

pub fn find_account_by_number(
    c: &Connection,
    number: &str,
) -> rusqlite::Result<Option<AccountRow>> {
    c.query_row(
        "SELECT aci, pni, number FROM accounts WHERE number=?1",
        [number],
        |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
            ))
        },
    )
    .optional()
    .map(|o| {
        o.and_then(|(a, p, n)| {
            Some(AccountRow {
                aci: Uuid::parse_str(&a).ok()?,
                pni: Uuid::parse_str(&p).ok()?,
                number: n,
            })
        })
    })
}

pub fn find_account(c: &Connection, aci: &Uuid) -> rusqlite::Result<Option<AccountRow>> {
    c.query_row(
        "SELECT aci, pni, number FROM accounts WHERE aci=?1",
        [aci.to_string()],
        |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
            ))
        },
    )
    .optional()
    .map(|o| {
        o.and_then(|(a, p, n)| {
            Some(AccountRow {
                aci: Uuid::parse_str(&a).ok()?,
                pni: Uuid::parse_str(&p).ok()?,
                number: n,
            })
        })
    })
}

/// PNI 로 ACI 찾기
pub fn aci_for_pni(c: &Connection, pni: &Uuid) -> rusqlite::Result<Option<Uuid>> {
    c.query_row(
        "SELECT aci FROM accounts WHERE pni=?1",
        [pni.to_string()],
        |r| r.get::<_, String>(0),
    )
    .optional()
    .map(|o| o.and_then(|s| Uuid::parse_str(&s).ok()))
}

pub fn identity_key(
    c: &Connection,
    aci: &Uuid,
    identity: IdentityType,
) -> rusqlite::Result<Option<Vec<u8>>> {
    let col = match identity {
        IdentityType::Aci => "aci_identity_key",
        IdentityType::Pni => "pni_identity_key",
    };
    c.query_row(
        &format!("SELECT {col} FROM accounts WHERE aci=?1"),
        [aci.to_string()],
        |r| r.get(0),
    )
    .optional()
}

pub fn devices(c: &Connection, aci: &Uuid) -> rusqlite::Result<Vec<DeviceRow>> {
    let mut st = c.prepare_cached("SELECT device_id, registration_id, pni_registration_id FROM devices WHERE aci=?1 ORDER BY device_id")?;
    let rows = st.query_map([aci.to_string()], |r| {
        Ok(DeviceRow {
            device_id: r.get(0)?,
            registration_id: r.get(1)?,
            pni_registration_id: r.get(2)?,
        })
    })?;
    rows.collect()
}

pub fn device_auth(
    c: &Connection,
    aci: &Uuid,
    device_id: u8,
) -> rusqlite::Result<Option<(Vec<u8>, Vec<u8>)>> {
    c.query_row(
        "SELECT auth_hash, auth_salt FROM devices WHERE aci=?1 AND device_id=?2",
        params![aci.to_string(), device_id],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )
    .optional()
}

pub fn touch_device(c: &Connection, aci: &Uuid, device_id: u8) -> rusqlite::Result<()> {
    // 하루 단위로만 갱신해 쓰기 횟수와 활동 기록의 정밀도를 줄인다
    let day = now_ms() / 86_400_000 * 86_400_000;
    c.execute(
        "UPDATE devices SET last_seen=?3 WHERE aci=?1 AND device_id=?2 AND last_seen<?3",
        params![aci.to_string(), device_id, day],
    )?;
    Ok(())
}

pub fn get_signed(
    c: &Connection,
    aci: &Uuid,
    device_id: u8,
    identity: IdentityType,
    kind: &str,
) -> rusqlite::Result<Option<KeyRow>> {
    c.query_row(
        "SELECT key_id, public_key, signature FROM signed_prekeys WHERE aci=?1 AND device_id=?2 AND identity=?3 AND kind=?4",
        params![aci.to_string(), device_id, identity.as_str(), kind],
        |r| Ok(KeyRow { key_id: r.get(0)?, public_key: r.get(1)?, signature: Some(r.get(2)?) }),
    )
    .optional()
}

pub fn put_signed(
    c: &Connection,
    aci: &Uuid,
    device_id: u8,
    identity: IdentityType,
    kind: &str,
    k: &KeyRow,
) -> rusqlite::Result<()> {
    c.execute(
        "INSERT INTO signed_prekeys (aci, device_id, identity, kind, key_id, public_key, signature) VALUES (?1,?2,?3,?4,?5,?6,?7)
         ON CONFLICT(aci, device_id, identity, kind) DO UPDATE SET key_id=excluded.key_id, public_key=excluded.public_key, signature=excluded.signature",
        params![aci.to_string(), device_id, identity.as_str(), kind, k.key_id, k.public_key, k.signature],
    )?;
    Ok(())
}

/// 일회용 키 목록 전체 교체 (원본: "If present and not empty, replaces all stored")
pub fn replace_one_time(
    c: &Connection,
    aci: &Uuid,
    device_id: u8,
    identity: IdentityType,
    kind: &str,
    keys: &[KeyRow],
) -> rusqlite::Result<()> {
    c.execute(
        "DELETE FROM one_time_prekeys WHERE aci=?1 AND device_id=?2 AND identity=?3 AND kind=?4",
        params![aci.to_string(), device_id, identity.as_str(), kind],
    )?;
    let mut st = c.prepare_cached(
        "INSERT OR REPLACE INTO one_time_prekeys (aci, device_id, identity, kind, key_id, public_key, signature) VALUES (?1,?2,?3,?4,?5,?6,?7)",
    )?;
    for k in keys {
        st.execute(params![
            aci.to_string(),
            device_id,
            identity.as_str(),
            kind,
            k.key_id,
            k.public_key,
            k.signature
        ])?;
    }
    Ok(())
}

/// 일회용 키 하나를 꺼내고 삭제 (가장 작은 key_id 부터)
pub fn take_one_time(
    c: &Connection,
    aci: &Uuid,
    device_id: u8,
    identity: IdentityType,
    kind: &str,
) -> rusqlite::Result<Option<KeyRow>> {
    let row = c
        .query_row(
            "DELETE FROM one_time_prekeys WHERE rowid = (SELECT rowid FROM one_time_prekeys WHERE aci=?1 AND device_id=?2 AND identity=?3 AND kind=?4 ORDER BY key_id LIMIT 1)
             RETURNING key_id, public_key, signature",
            params![aci.to_string(), device_id, identity.as_str(), kind],
            |r| Ok(KeyRow { key_id: r.get(0)?, public_key: r.get(1)?, signature: r.get(2)? }),
        )
        .optional()?;
    Ok(row)
}

pub fn count_one_time(
    c: &Connection,
    aci: &Uuid,
    device_id: u8,
    identity: IdentityType,
    kind: &str,
) -> rusqlite::Result<u64> {
    c.query_row(
        "SELECT COUNT(*) FROM one_time_prekeys WHERE aci=?1 AND device_id=?2 AND identity=?3 AND kind=?4",
        params![aci.to_string(), device_id, identity.as_str(), kind],
        |r| r.get::<_, i64>(0),
    )
    .map(|n| n.max(0) as u64)
}

pub struct QueuedMessage {
    pub seq: i64,
    pub guid: Vec<u8>,
    pub envelope: Vec<u8>,
}

pub fn queue_len(c: &Connection, aci: &Uuid, device_id: u8) -> rusqlite::Result<u64> {
    c.query_row(
        "SELECT COUNT(*) FROM messages WHERE aci=?1 AND device_id=?2",
        params![aci.to_string(), device_id],
        |r| r.get::<_, i64>(0),
    )
    .map(|n| n.max(0) as u64)
}

pub fn enqueue(
    c: &Connection,
    aci: &Uuid,
    device_id: u8,
    guid: &[u8],
    server_ts: i64,
    expires_at: i64,
    envelope: &[u8],
) -> rusqlite::Result<()> {
    c.execute(
        "INSERT INTO messages (guid, aci, device_id, server_ts, expires_at, envelope) VALUES (?1,?2,?3,?4,?5,?6)",
        params![guid, aci.to_string(), device_id, server_ts, expires_at, envelope],
    )?;
    Ok(())
}

pub fn fetch_queue(
    c: &Connection,
    aci: &Uuid,
    device_id: u8,
    after_seq: i64,
    limit: u32,
) -> rusqlite::Result<Vec<QueuedMessage>> {
    let mut st = c.prepare_cached("SELECT seq, guid, envelope FROM messages WHERE aci=?1 AND device_id=?2 AND seq>?3 ORDER BY seq LIMIT ?4")?;
    let rows = st.query_map(params![aci.to_string(), device_id, after_seq, limit], |r| {
        Ok(QueuedMessage {
            seq: r.get(0)?,
            guid: r.get(1)?,
            envelope: r.get(2)?,
        })
    })?;
    rows.collect()
}

pub fn ack(c: &Connection, aci: &Uuid, device_id: u8, guid: &[u8]) -> rusqlite::Result<bool> {
    Ok(c.execute(
        "DELETE FROM messages WHERE aci=?1 AND device_id=?2 AND guid=?3",
        params![aci.to_string(), device_id, guid],
    )? > 0)
}

pub fn purge_expired(c: &Connection) -> rusqlite::Result<usize> {
    c.execute("DELETE FROM messages WHERE expires_at<=?1", [now_ms()])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_newer_schema() {
        let dir = std::env::temp_dir().join(format!("signalize-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("newer.sqlite3");
        let _ = std::fs::remove_file(&path);
        {
            let c = Connection::open(&path).unwrap();
            c.pragma_update(None, "user_version", (MIGRATIONS.len() + 1) as i64)
                .unwrap();
        }
        let err = Db::open(&path).err().expect("must reject");
        assert!(err.contains("새로움"), "{err}");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
