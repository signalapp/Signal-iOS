//! GET /v1/websocket/  인증된 메시지 수신 채널.
//! 원본: websocket/WebSocketConnection.java, websocket-resources (WebSocketResourceProvider)
//!
//! 프레임: 바이너리 WebSocketMessage(protobuf).
//!  서버→클라: REQUEST PUT /api/v1/message (body = Envelope), 클라가 RESPONSE 200 으로 응답하면 큐에서 삭제
//!            초기 큐를 다 보낸 뒤 REQUEST PUT /api/v1/queue/empty 1회
//!  클라→서버: REQUEST verb/path/body 는 같은 REST 라우터로 넘겨 처리하고 RESPONSE 로 돌려준다
//!            (원본 클라이언트는 대부분의 API 를 이 경로로 호출한다)

use axum::{
    Router,
    body::{Body, to_bytes},
    extract::{
        ConnectInfo, Query, State,
        ws::{CloseFrame, Message, WebSocket, WebSocketUpgrade},
    },
    http::{HeaderMap, HeaderName, HeaderValue, Method, Request, header::AUTHORIZATION},
    response::Response,
};
use base64::Engine as _;
use prost::Message as _;
use serde::Deserialize;
use std::{collections::HashMap, net::SocketAddr, time::Duration};
use tokio::sync::mpsc;
use tower::ServiceExt as _;

use crate::{
    auth::{AuthenticatedDevice, authenticate, parse_basic},
    crypto::b64,
    db::{self, now_ms},
    error::ApiError,
    ids::short,
    proto::{
        WebSocketMessage, WebSocketMessageType, WebSocketRequestMessage, WebSocketResponseMessage,
    },
    state::{ConnSignal, SharedState},
};

/// 한 번에 큐에서 읽는 메시지 수
const BATCH: u32 = 100;
/// 클라이언트 요청 본문/응답 최대 (REST 와 같은 한도를 router 가 다시 적용)
const MAX_INTERNAL_RESPONSE: usize = 8 * 1024 * 1024;

#[derive(Clone)]
pub struct WsState {
    pub app: SharedState,
    /// 클라이언트가 WS 로 보낸 REST 요청을 처리할 라우터 (WS 경로는 제외된 것)
    pub api: Router,
}

#[derive(Deserialize)]
pub struct WsAuthQuery {
    login: Option<String>,
    password: Option<String>,
}

pub async fn upgrade(
    State(ws): State<WsState>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Query(q): Query<WsAuthQuery>,
    upgrade: WebSocketUpgrade,
) -> Result<Response, ApiError> {
    let ip = ws.app.client_ip(&headers, Some(peer));
    let creds = match headers
        .get(AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(parse_basic)
    {
        Some(c) => c,
        None if ws.app.cfg.server.allow_query_auth_for_websocket => match (q.login, q.password) {
            (Some(l), Some(p)) => (l, p),
            _ => return Err(ApiError::unauthorized()),
        },
        None => return Err(ApiError::unauthorized()),
    };
    let device = authenticate(&ws.app, &creds.0, &creds.1, &ip).await?;
    let auth_header = format!("Basic {}", b64().encode(format!("{}:{}", creds.0, creds.1)));
    Ok(upgrade
        .max_message_size(ws.app.cfg.limits.max_body_bytes + 4096)
        .on_upgrade(move |socket| async move {
            Connection::run(ws, socket, device, auth_header, peer).await;
        }))
}

struct Connection {
    ws: WsState,
    device: AuthenticatedDevice,
    auth_header: String,
    peer: SocketAddr,
    next_id: u64,
    /// 서버가 보낸 요청 id → 메시지 guid (응답 대기 중)
    in_flight: HashMap<u64, Vec<u8>>,
    last_seq: i64,
    sent_queue_empty: bool,
}

impl Connection {
    async fn run(
        ws: WsState,
        mut socket: WebSocket,
        device: AuthenticatedDevice,
        auth_header: String,
        peer: SocketAddr,
    ) {
        let (sig_tx, mut sig_rx) = mpsc::channel::<ConnSignal>(4);
        let conn_id = ws
            .app
            .registry
            .register(device.aci, device.device_id, sig_tx);
        tracing::info!(aci = %short(&device.aci), device = device.device_id, "websocket connected");
        // 비동기 작업(클라 요청 처리) 결과를 소켓으로 내보내는 채널
        let (out_tx, mut out_rx) = mpsc::channel::<Vec<u8>>(64);
        let mut c = Connection {
            ws: ws.clone(),
            device,
            auth_header,
            peer,
            next_id: 1,
            in_flight: HashMap::new(),
            last_seq: 0,
            sent_queue_empty: false,
        };
        let mut ping = tokio::time::interval(Duration::from_secs(
            ws.app.cfg.limits.websocket_ping_secs.max(5),
        ));
        ping.tick().await;
        let mut missed_pongs = 0u8;

        let close_reason: Option<(u16, &'static str)> = 'outer: {
            if c.deliver(&mut socket).await.is_err() {
                break 'outer None;
            }
            loop {
                tokio::select! {
                    sig = sig_rx.recv() => match sig {
                        Some(ConnSignal::NewMessage) => if c.deliver(&mut socket).await.is_err() { break 'outer None },
                        // 원본도 같은 장치의 중복 연결은 이전 연결을 4409 로 닫는다
                        Some(ConnSignal::Displaced) => break 'outer Some((4409, "Connected elsewhere")),
                        None => break 'outer None,
                    },
                    Some(frame) = out_rx.recv() => {
                        if socket.send(Message::Binary(frame.into())).await.is_err() { break 'outer None }
                    }
                    _ = ping.tick() => {
                        missed_pongs += 1;
                        if missed_pongs > 3 { break 'outer Some((1000, "idle")) }
                        if socket.send(Message::Ping(Default::default())).await.is_err() { break 'outer None }
                    }
                    msg = socket.recv() => match msg {
                        Some(Ok(Message::Binary(b))) => {
                            missed_pongs = 0;
                            match WebSocketMessage::decode(b.as_ref()) {
                                Ok(m) => if c.on_frame(m, &out_tx, &mut socket).await.is_err() { break 'outer None },
                                Err(_) => break 'outer Some((1003, "bad frame")),
                            }
                        }
                        Some(Ok(Message::Pong(_))) | Some(Ok(Message::Ping(_))) => missed_pongs = 0,
                        Some(Ok(Message::Text(_))) => break 'outer Some((1003, "binary only")),
                        Some(Ok(Message::Close(_))) | None | Some(Err(_)) => break 'outer None,
                    }
                }
            }
        };
        if let Some((code, reason)) = close_reason {
            let _ = socket
                .send(Message::Close(Some(CloseFrame {
                    code,
                    reason: reason.into(),
                })))
                .await;
        }
        ws.app
            .registry
            .unregister(device.aci, device.device_id, conn_id);
        tracing::info!(aci = %short(&device.aci), device = device.device_id, "websocket closed");
    }

    /// 큐에 남은 메시지를 밀어 넣는다. 처음 큐를 비우면 queue/empty 를 1회 보낸다.
    async fn deliver(&mut self, socket: &mut WebSocket) -> Result<(), axum::Error> {
        loop {
            let (aci, dev, after) = (self.device.aci, self.device.device_id, self.last_seq);
            let batch = match self
                .ws
                .app
                .db
                .call(move |c| Ok(db::fetch_queue(c, &aci, dev, after, BATCH)?))
                .await
            {
                Ok(b) => b,
                Err(_) => return Ok(()), // DB 오류는 다음 신호 때 재시도
            };
            let n = batch.len();
            for m in batch {
                self.last_seq = m.seq;
                let id = self.next_id;
                self.next_id += 1;
                self.in_flight.insert(id, m.guid);
                let req = WebSocketRequestMessage {
                    verb: Some("PUT".into()),
                    path: Some("/api/v1/message".into()),
                    body: Some(m.envelope),
                    headers: vec![format!("X-Signal-Timestamp:{}", now_ms())],
                    id: Some(id),
                };
                socket
                    .send(Message::Binary(frame_request(req).into()))
                    .await?;
            }
            if (n as u32) < BATCH {
                break;
            }
        }
        if !self.sent_queue_empty {
            self.sent_queue_empty = true;
            let id = self.next_id;
            self.next_id += 1;
            let req = WebSocketRequestMessage {
                verb: Some("PUT".into()),
                path: Some("/api/v1/queue/empty".into()),
                body: None,
                headers: vec![format!("X-Signal-Timestamp:{}", now_ms())],
                id: Some(id),
            };
            socket
                .send(Message::Binary(frame_request(req).into()))
                .await?;
        }
        Ok(())
    }

    async fn on_frame(
        &mut self,
        m: WebSocketMessage,
        out: &mpsc::Sender<Vec<u8>>,
        _socket: &mut WebSocket,
    ) -> Result<(), axum::Error> {
        match WebSocketMessageType::try_from(m.r#type.unwrap_or(0)) {
            Ok(WebSocketMessageType::Response) => {
                let Some(r) = m.response else { return Ok(()) };
                let Some(guid) = r.id.and_then(|id| self.in_flight.remove(&id)) else {
                    return Ok(());
                };
                if (200..300).contains(&r.status.unwrap_or(0)) {
                    let (aci, dev) = (self.device.aci, self.device.device_id);
                    let _ = self
                        .ws
                        .app
                        .db
                        .call(move |c| Ok(db::ack(c, &aci, dev, &guid)?))
                        .await;
                }
            }
            Ok(WebSocketMessageType::Request) => {
                let Some(req) = m.request else { return Ok(()) };
                // 요청은 병렬로 처리하고 결과만 out 채널로 보낸다
                let api = self.ws.api.clone();
                let auth = self.auth_header.clone();
                let peer = self.peer;
                let out = out.clone();
                tokio::spawn(async move {
                    let resp = dispatch(api, req, &auth, peer).await;
                    let _ = out.send(frame_response(resp)).await;
                });
            }
            _ => {}
        }
        Ok(())
    }
}

fn frame_request(req: WebSocketRequestMessage) -> Vec<u8> {
    WebSocketMessage {
        r#type: Some(WebSocketMessageType::Request as i32),
        request: Some(req),
        response: None,
    }
    .encode_to_vec()
}

fn frame_response(resp: WebSocketResponseMessage) -> Vec<u8> {
    WebSocketMessage {
        r#type: Some(WebSocketMessageType::Response as i32),
        request: None,
        response: Some(resp),
    }
    .encode_to_vec()
}

/// WS 로 들어온 REST 요청을 라우터에 그대로 태운다. 인증은 연결 자격 증명으로 대체.
async fn dispatch(
    api: Router,
    req: WebSocketRequestMessage,
    auth: &str,
    peer: SocketAddr,
) -> WebSocketResponseMessage {
    let id = req.id;
    let fail = |status: u16, msg: &str| WebSocketResponseMessage {
        id,
        status: Some(status as u32),
        message: Some(msg.into()),
        headers: vec![],
        body: None,
    };
    let Ok(method) = Method::from_bytes(req.verb.as_deref().unwrap_or("GET").as_bytes()) else {
        return fail(400, "bad verb");
    };
    let path = req.path.unwrap_or_default();
    if !path.starts_with('/') || path.starts_with("/v1/websocket") {
        return fail(404, "Not Found");
    }
    let mut builder = Request::builder().method(method).uri(&path);
    for h in &req.headers {
        if let Some((k, v)) = h.split_once(':') {
            let (Ok(k), Ok(v)) = (
                HeaderName::from_bytes(k.trim().as_bytes()),
                HeaderValue::from_str(v.trim()),
            ) else {
                continue;
            };
            if k == AUTHORIZATION {
                continue; // 연결 인증 외의 자격 증명은 받지 않는다
            }
            builder = builder.header(k, v);
        }
    }
    builder = builder
        .header(AUTHORIZATION, auth)
        .extension(ConnectInfo(peer));
    let Ok(http_req) = builder.body(Body::from(req.body.unwrap_or_default())) else {
        return fail(400, "bad request");
    };
    let Ok(res) = api.oneshot(http_req).await;
    let status = res.status();
    let headers: Vec<String> = res
        .headers()
        .iter()
        .filter(|(k, _)| *k == "content-type" || *k == "retry-after")
        .filter_map(|(k, v)| v.to_str().ok().map(|v| format!("{k}:{v}")))
        .collect();
    let body = to_bytes(res.into_body(), MAX_INTERNAL_RESPONSE)
        .await
        .ok()
        .map(|b| b.to_vec())
        .filter(|b| !b.is_empty());
    WebSocketResponseMessage {
        id,
        status: Some(status.as_u16() as u32),
        message: Some(status.canonical_reason().unwrap_or("").into()),
        headers,
        body,
    }
}

pub fn router(app: SharedState, api: Router) -> Router {
    let st = WsState { app, api };
    Router::new()
        .route("/v1/websocket/", axum::routing::get(upgrade))
        .route("/v1/websocket", axum::routing::get(upgrade))
        .with_state(st)
}
