//! 공유 상태와 WebSocket 연결 레지스트리.

use axum::http::HeaderMap;
use std::{
    collections::HashMap,
    net::{IpAddr, SocketAddr},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
};
use tokio::sync::mpsc;
use uuid::Uuid;

use crate::{
    config::Config,
    db::Db,
    ratelimit::{Bucket, RateLimiter},
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConnSignal {
    /// 새 메시지가 큐에 들어옴
    NewMessage,
    /// 같은 장치의 새 연결이 생겨 이 연결을 닫아야 함 (원본 DisconnectionRequestManager 대응)
    Displaced,
}

/// (계정 ACI, 장치 ID)
type DeviceKey = (Uuid, u8);
/// (연결 ID, 신호 송신기). 연결 ID 는 오래된 연결이 새 연결을 지우지 않게 하는 세대 번호.
type ConnEntry = (u64, mpsc::Sender<ConnSignal>);

#[derive(Default)]
pub struct Registry {
    next_id: AtomicU64,
    conns: Mutex<HashMap<DeviceKey, ConnEntry>>,
}

impl Registry {
    pub fn register(&self, aci: Uuid, device: u8, tx: mpsc::Sender<ConnSignal>) -> u64 {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        if let Ok(mut m) = self.conns.lock()
            && let Some((_, old)) = m.insert((aci, device), (id, tx))
        {
            let _ = old.try_send(ConnSignal::Displaced);
        }
        id
    }
    pub fn unregister(&self, aci: Uuid, device: u8, id: u64) {
        if let Ok(mut m) = self.conns.lock()
            && m.get(&(aci, device)).is_some_and(|(cid, _)| *cid == id)
        {
            m.remove(&(aci, device));
        }
    }
    pub fn is_online(&self, aci: Uuid, device: u8) -> bool {
        self.conns
            .lock()
            .map(|m| m.contains_key(&(aci, device)))
            .unwrap_or(false)
    }
    pub fn notify(&self, aci: Uuid, device: u8) {
        if let Ok(m) = self.conns.lock()
            && let Some((_, tx)) = m.get(&(aci, device))
        {
            // 채널이 차 있으면 이미 깨울 신호가 대기 중이므로 버려도 된다
            let _ = tx.try_send(ConnSignal::NewMessage);
        }
    }
}

pub struct AppState {
    pub cfg: Config,
    pub db: Db,
    pub limiter: RateLimiter,
    pub registry: Registry,
}

pub type SharedState = Arc<AppState>;

impl AppState {
    pub fn new(cfg: Config, db: Db) -> SharedState {
        Arc::new(Self {
            cfg,
            db,
            limiter: RateLimiter::default(),
            registry: Registry::default(),
        })
    }

    pub fn per_minute(&self, b: Bucket) -> u32 {
        let r = &self.cfg.rate_limits;
        match b {
            Bucket::Registration => r.registration_per_minute,
            Bucket::AuthFailure => r.auth_failures_per_minute,
            Bucket::PrekeyFetch => r.prekey_fetch_per_minute,
            Bucket::Messages => r.messages_per_minute,
        }
    }

    /// 클라이언트 IP. trust_proxy_headers 일 때만 X-Forwarded-For 첫 값을 신뢰
    pub fn client_ip(&self, headers: &HeaderMap, peer: Option<SocketAddr>) -> String {
        if self.cfg.server.trust_proxy_headers
            && let Some(ip) = headers
                .get("x-forwarded-for")
                .and_then(|v| v.to_str().ok())
                .and_then(|v| v.split(',').next())
                .and_then(|v| v.trim().parse::<IpAddr>().ok())
        {
            return ip.to_string();
        }
        peer.map(|p| p.ip().to_string())
            .unwrap_or_else(|| "unknown".into())
    }
}
