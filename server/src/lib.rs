//! signalize-server: Signal-Server 의 메시지 중계 핵심만 Rust 로 옮긴 경량 홈서버.
//! 명세: docs/SERVER_SPEC.md

pub mod auth;
pub mod config;
pub mod crypto;
pub mod db;
pub mod entities;
pub mod error;
pub mod ids;
pub mod proto;
pub mod ratelimit;
pub mod routes;
pub mod state;
pub mod ws;

use axum::{
    Router,
    http::{HeaderName, HeaderValue, Method, Request, header},
    routing::{delete, get, post, put},
};
use std::time::Duration;
use tower_http::{
    cors::{AllowOrigin, CorsLayer},
    limit::RequestBodyLimitLayer,
    set_header::SetResponseHeaderLayer,
    timeout::TimeoutLayer,
    trace::TraceLayer,
};

use state::SharedState;

/// REST 라우트 (WS 내부 디스패치에도 같은 것을 쓴다)
pub fn api_router(state: SharedState) -> Router {
    let limits = &state.cfg.limits;
    Router::new()
        .route("/v1/registration", post(routes::registration::register))
        .route("/v1/accounts/whoami", get(routes::accounts::whoami))
        .route("/v1/accounts/me", delete(routes::accounts::delete_me))
        .route("/v1/devices", get(routes::accounts::list_devices))
        .route("/v1/keepalive", get(routes::accounts::keepalive))
        .route(
            "/v2/keys",
            get(routes::keys::get_count).put(routes::keys::set_keys),
        )
        .route(
            "/v2/keys/{identifier}/{device_id}",
            get(routes::keys::get_bundle),
        )
        .route(
            "/v1/messages/{destination}",
            put(routes::messages::send_message),
        )
        .layer(RequestBodyLimitLayer::new(limits.max_body_bytes))
        .with_state(state)
}

/// 전체 앱: REST + WebSocket + 공통 레이어
pub fn app(state: SharedState) -> Router {
    let api = api_router(state.clone());
    let timeout = Duration::from_secs(state.cfg.server.request_timeout_secs);
    let mut router = Router::new()
        .route("/healthz", get(|| async { "ok" }))
        .merge(api.clone().layer(TimeoutLayer::with_status_code(axum::http::StatusCode::REQUEST_TIMEOUT, timeout)))
        .merge(ws::router(state.clone(), api))
        .layer(SetResponseHeaderLayer::overriding(header::X_CONTENT_TYPE_OPTIONS, HeaderValue::from_static("nosniff")))
        .layer(SetResponseHeaderLayer::overriding(header::CACHE_CONTROL, HeaderValue::from_static("no-store")))
        .layer(SetResponseHeaderLayer::overriding(header::REFERRER_POLICY, HeaderValue::from_static("no-referrer")))
        // 요청 로그에는 경로만 남긴다. 쿼리(WS 비밀번호 가능)와 헤더는 기록하지 않는다.
        .layer(TraceLayer::new_for_http().make_span_with(|req: &Request<_>| tracing::info_span!("http", method = %req.method(), path = %req.uri().path())));
    let origins: Vec<HeaderValue> = state
        .cfg
        .server
        .cors_allowed_origins
        .iter()
        .filter_map(|o| HeaderValue::from_str(o).ok())
        .collect();
    if !origins.is_empty() {
        router = router.layer(
            CorsLayer::new()
                .allow_origin(AllowOrigin::list(origins))
                .allow_methods([Method::GET, Method::PUT, Method::POST, Method::DELETE])
                .allow_headers([
                    header::AUTHORIZATION,
                    header::CONTENT_TYPE,
                    HeaderName::from_static("x-signal-agent"),
                ])
                .max_age(Duration::from_secs(600)),
        );
    }
    router
}

/// 주기 작업: 만료 메시지 정리, 레이트리밋 버킷 정리
pub fn spawn_maintenance(state: SharedState) {
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(Duration::from_secs(
            state.cfg.storage.purge_interval_secs.max(10),
        ));
        loop {
            tick.tick().await;
            match state.db.call(|c| Ok(db::purge_expired(c)?)).await {
                Ok(n) if n > 0 => tracing::info!(purged = n, "expired messages purged"),
                Ok(_) => {}
                Err(_) => tracing::warn!("purge failed"),
            }
            let s = state.clone();
            state.limiter.sweep(move |b| s.per_minute(b));
        }
    });
}
