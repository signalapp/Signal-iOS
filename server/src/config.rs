//! 설정. TOML 파일 + 일부 환경변수 덮어쓰기.
//! 모든 키에 기본값이 있으므로 빈 파일로도 기동된다. 키 설명은 docs/SERVER_SPEC.md 7장.

use serde::Deserialize;
use std::{net::SocketAddr, path::PathBuf};

#[derive(Debug, Clone, Deserialize)]
#[serde(default, deny_unknown_fields)]
#[derive(Default)]
pub struct Config {
    pub server: ServerConfig,
    pub storage: StorageConfig,
    pub limits: LimitsConfig,
    pub rate_limits: RateLimitsConfig,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct ServerConfig {
    /// 기본 127.0.0.1:8080. 외부 노출은 리버스 프록시/Tailscale 뒤에서만 권장
    pub bind: SocketAddr,
    /// X-Forwarded-For 를 신뢰할지. 프록시 뒤에서만 true
    pub trust_proxy_headers: bool,
    /// 브라우저 클라이언트 허용 Origin 목록. 비우면 CORS 헤더를 내보내지 않음
    pub cors_allowed_origins: Vec<String>,
    /// WebSocket 에서 ?login=&password= 인증 허용 (브라우저는 WS 에 헤더를 못 붙임)
    pub allow_query_auth_for_websocket: bool,
    /// 요청 처리 제한 시간(초)
    pub request_timeout_secs: u64,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct StorageConfig {
    pub database_path: PathBuf,
    /// 큐에 쌓인 메시지 보관 기간(일). 원본 서버의 메시지 TTL 에 대응
    pub message_ttl_days: u64,
    /// 만료 메시지 정리 주기(초)
    pub purge_interval_secs: u64,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct LimitsConfig {
    pub max_body_bytes: usize,
    /// 메시지 1건(content) 최대 바이트
    pub max_message_content_bytes: usize,
    /// 장치 1개당 대기 메시지 최대 건수. 초과 시 송신자에게 429
    pub max_queue_per_device: u64,
    /// 계정당 최대 장치 수 (원본 MaxDeviceConfiguration 기본값 6)
    pub max_devices_per_account: u32,
    /// 한 번에 올릴 수 있는 일회용 프리키 최대 개수 (원본 100)
    pub max_prekeys_per_upload: usize,
    /// WebSocket 핑 주기(초)
    pub websocket_ping_secs: u64,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct RateLimitsConfig {
    /// IP 당 가입 시도 (분당)
    pub registration_per_minute: u32,
    /// IP 당 인증 실패 허용 (분당). 넘으면 해당 IP 의 모든 인증 요청 429
    pub auth_failures_per_minute: u32,
    /// 계정당 프리키 번들 조회 (분당)
    pub prekey_fetch_per_minute: u32,
    /// 계정당 메시지 전송 요청 (분당)
    pub messages_per_minute: u32,
}

impl Default for ServerConfig {
    fn default() -> Self {
        Self {
            bind: "127.0.0.1:8080".parse().expect("literal addr"),
            trust_proxy_headers: false,
            cors_allowed_origins: Vec::new(),
            allow_query_auth_for_websocket: true,
            request_timeout_secs: 30,
        }
    }
}
impl Default for StorageConfig {
    fn default() -> Self {
        Self {
            database_path: PathBuf::from("signalize.sqlite3"),
            message_ttl_days: 30,
            purge_interval_secs: 600,
        }
    }
}
impl Default for LimitsConfig {
    fn default() -> Self {
        Self {
            max_body_bytes: 1024 * 1024,
            max_message_content_bytes: 256 * 1024,
            max_queue_per_device: 10_000,
            max_devices_per_account: 6,
            max_prekeys_per_upload: 100,
            websocket_ping_secs: 30,
        }
    }
}
impl Default for RateLimitsConfig {
    fn default() -> Self {
        Self {
            registration_per_minute: 5,
            auth_failures_per_minute: 10,
            prekey_fetch_per_minute: 60,
            messages_per_minute: 600,
        }
    }
}

impl Config {
    pub fn load(path: Option<&std::path::Path>) -> Result<Self, String> {
        let mut cfg = match path {
            Some(p) => {
                let text = std::fs::read_to_string(p)
                    .map_err(|e| format!("설정 파일을 읽을 수 없음 {}: {e}", p.display()))?;
                toml::from_str::<Config>(&text).map_err(|e| format!("설정 파일 형식 오류: {e}"))?
            }
            None => Config::default(),
        };
        if let Ok(v) = std::env::var("SIGNALIZE_BIND") {
            cfg.server.bind = v
                .parse()
                .map_err(|e| format!("SIGNALIZE_BIND 형식 오류: {e}"))?;
        }
        if let Ok(v) = std::env::var("SIGNALIZE_DB") {
            cfg.storage.database_path = PathBuf::from(v);
        }
        cfg.validate()?;
        Ok(cfg)
    }

    pub fn validate(&self) -> Result<(), String> {
        if self.limits.max_message_content_bytes >= self.limits.max_body_bytes {
            return Err("limits.max_message_content_bytes 는 max_body_bytes 보다 작아야 함".into());
        }
        if self.limits.max_devices_per_account == 0 || self.limits.max_devices_per_account > 127 {
            return Err("limits.max_devices_per_account 는 1..=127".into());
        }
        if self.storage.message_ttl_days == 0 {
            return Err("storage.message_ttl_days 는 1 이상".into());
        }
        Ok(())
    }
}
