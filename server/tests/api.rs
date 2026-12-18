//! 통합 테스트: 실제 TCP 로 서버를 띄우고 원본 클라이언트와 같은 형식으로 호출한다.
//! HTTP 클라이언트 의존성을 늘리지 않으려고 REST 는 WebSocket 경유 디스패치와 Router 직접 호출을 함께 쓴다.

use axum::{
    Router,
    body::{Body, to_bytes},
    extract::ConnectInfo,
    http::{Request, StatusCode},
};
use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use futures_util::{SinkExt, StreamExt};
use prost::Message as _;
use rusqlite::params;
use serde_json::{Value, json};
use signalize_server::{
    app,
    config::Config,
    crypto,
    db::{self, Db},
    proto::{Envelope, WebSocketMessage, WebSocketRequestMessage, WebSocketResponseMessage},
    state::{AppState, SharedState},
};
use std::net::SocketAddr;
use tokio_tungstenite::tungstenite::{self, Message as WsMsg, client::IntoClientRequest};
use tower::ServiceExt as _;
use uuid::Uuid;

fn ec_key(seed: u8) -> String {
    let mut k = vec![0x05u8];
    k.extend(std::iter::repeat_n(seed, 32));
    B64.encode(k)
}
fn kem_key(seed: u8) -> String {
    let mut k = vec![0x08u8];
    k.extend(std::iter::repeat_n(seed, 1568));
    B64.encode(k)
}
fn sig() -> String {
    B64.encode([7u8; 64])
}
fn signed_ec(id: u32) -> Value {
    json!({ "keyId": id, "publicKey": ec_key(id as u8), "signature": sig() })
}
fn signed_kem(id: u32) -> Value {
    json!({ "keyId": id, "publicKey": kem_key(id as u8), "signature": sig() })
}
fn basic(user: &str, pass: &str) -> String {
    format!("Basic {}", B64.encode(format!("{user}:{pass}")))
}

struct Server {
    state: SharedState,
    router: Router,
    addr: SocketAddr,
}

async fn start(mut cfg: Config) -> Server {
    cfg.rate_limits.registration_per_minute = 100;
    let db = Db::open_in_memory().unwrap();
    let state = AppState::new(cfg, db);
    let router = app(state.clone());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let r2 = router.clone();
    tokio::spawn(async move {
        axum::serve(
            listener,
            r2.into_make_service_with_connect_info::<SocketAddr>(),
        )
        .await
        .unwrap()
    });
    Server {
        state,
        router,
        addr,
    }
}

impl Server {
    fn invite(&self, uses: i64) -> String {
        let code = crypto::new_invite_code();
        let h = crypto::invite_hash(&code);
        self.state
            .db
            .blocking(|c| {
                Ok(c.execute(
                    "INSERT INTO invites VALUES (?1,?2,?3,?4,'')",
                    params![h, uses, db::now_ms() + 86_400_000, db::now_ms()],
                )?)
            })
            .unwrap();
        code
    }

    async fn call(
        &self,
        method: &str,
        path: &str,
        auth: Option<&str>,
        body: Option<Value>,
    ) -> (StatusCode, Value) {
        let mut b = Request::builder()
            .method(method)
            .uri(path)
            .extension(ConnectInfo(SocketAddr::from(([127, 0, 0, 1], 5555))));
        if let Some(a) = auth {
            b = b.header("authorization", a);
        }
        let req = match body {
            Some(v) => b
                .header("content-type", "application/json")
                .body(Body::from(v.to_string()))
                .unwrap(),
            None => b.body(Body::empty()).unwrap(),
        };
        let res = self.router.clone().oneshot(req).await.unwrap();
        let status = res.status();
        let bytes = to_bytes(res.into_body(), 1 << 20).await.unwrap();
        (
            status,
            serde_json::from_slice(&bytes).unwrap_or(Value::Null),
        )
    }

    async fn register(
        &self,
        number: &str,
        password: &str,
        invite: &str,
        reg_id: u32,
    ) -> (StatusCode, Value) {
        let body = json!({
            "sessionId": invite,
            "accountAttributes": { "registrationId": reg_id, "pniRegistrationId": reg_id + 1, "fetchesMessages": true },
            "skipDeviceTransfer": true,
            "aciIdentityKey": ec_key(1), "pniIdentityKey": ec_key(2),
            "aciSignedPreKey": signed_ec(10), "pniSignedPreKey": signed_ec(11),
            "aciPqLastResortPreKey": signed_kem(20), "pniPqLastResortPreKey": signed_kem(21),
        });
        self.call(
            "POST",
            "/v1/registration",
            Some(&basic(number, password)),
            Some(body),
        )
        .await
    }

    async fn ws(
        &self,
        auth: Option<&str>,
        query: &str,
    ) -> Result<
        tokio_tungstenite::WebSocketStream<
            tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>,
        >,
        tungstenite::Error,
    > {
        let mut req = format!("ws://{}/v1/websocket/{query}", self.addr)
            .into_client_request()
            .unwrap();
        if let Some(a) = auth {
            req.headers_mut()
                .insert("authorization", a.parse().unwrap());
        }
        tokio_tungstenite::connect_async(req).await.map(|(s, _)| s)
    }
}

type Ws =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

async fn next_frame(ws: &mut Ws) -> WebSocketMessage {
    loop {
        let m = tokio::time::timeout(std::time::Duration::from_secs(5), ws.next())
            .await
            .expect("timeout")
            .expect("closed")
            .expect("ws error");
        if let WsMsg::Binary(b) = m {
            return WebSocketMessage::decode(b.as_ref()).unwrap();
        }
    }
}

async fn respond(ws: &mut Ws, id: u64, status: u32) {
    let m = WebSocketMessage {
        r#type: Some(2),
        request: None,
        response: Some(WebSocketResponseMessage {
            id: Some(id),
            status: Some(status),
            message: Some("OK".into()),
            headers: vec![],
            body: None,
        }),
    };
    ws.send(WsMsg::Binary(m.encode_to_vec().into()))
        .await
        .unwrap();
}

#[tokio::test]
async fn full_flow() {
    let s = start(Config::default()).await;
    let inv = s.invite(2);
    let (st, alice) = s
        .register("+821000000001", "alice-password-0001", &inv, 100)
        .await;
    assert_eq!(st, StatusCode::OK, "{alice}");
    let (st, bob) = s
        .register("+821000000002", "bob-password-000002", &inv, 200)
        .await;
    assert_eq!(st, StatusCode::OK);
    // 초대 2회 소진 → 403
    let (st, _) = s
        .register("+821000000003", "carol-password-0003", &inv, 300)
        .await;
    assert_eq!(st, StatusCode::FORBIDDEN);
    assert_eq!(alice["reregistration"], false);
    let a_aci = alice["uuid"].as_str().unwrap().to_owned();
    let b_aci = bob["uuid"].as_str().unwrap().to_owned();
    let a_auth = basic(&a_aci, "alice-password-0001");
    let b_auth = basic(&format!("{b_aci}.1"), "bob-password-000002");

    // whoami / 잘못된 비밀번호
    let (st, me) = s
        .call("GET", "/v1/accounts/whoami", Some(&a_auth), None)
        .await;
    assert_eq!(
        (st, me["number"].as_str()),
        (StatusCode::OK, Some("+821000000001"))
    );
    let (st, _) = s
        .call(
            "GET",
            "/v1/accounts/whoami",
            Some(&basic(&a_aci, "wrong-password-xxxx")),
            None,
        )
        .await;
    assert_eq!(st, StatusCode::UNAUTHORIZED);

    // 프리키 업로드/개수
    let body = json!({
        "preKeys": [ { "keyId": 3, "publicKey": ec_key(3) }, { "keyId": 1, "publicKey": ec_key(1) }, { "keyId": 2, "publicKey": ec_key(2) } ],
        "pqPreKeys": [ signed_kem(31) ],
    });
    assert_eq!(
        s.call("PUT", "/v2/keys?identity=aci", Some(&a_auth), Some(body))
            .await
            .0,
        StatusCode::OK
    );
    let (_, cnt) = s.call("GET", "/v2/keys", Some(&a_auth), None).await;
    assert_eq!(cnt, json!({ "count": 3, "pqCount": 1 }));
    // 잘못된 키 형식 → 422
    let bad = json!({ "preKeys": [ { "keyId": 9, "publicKey": B64.encode([1u8; 33]) } ] });
    assert_eq!(
        s.call("PUT", "/v2/keys", Some(&a_auth), Some(bad)).await.0,
        StatusCode::UNPROCESSABLE_ENTITY
    );

    // 번들 조회: 가장 작은 keyId 소비, pq 일회용 → 다음엔 last resort
    let (st, b1) = s
        .call("GET", &format!("/v2/keys/{a_aci}/*"), Some(&b_auth), None)
        .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(b1["identityKey"], ec_key(1));
    assert_eq!(b1["devices"][0]["registrationId"], 100);
    assert_eq!(b1["devices"][0]["preKey"]["keyId"], 1);
    assert_eq!(b1["devices"][0]["pqPreKey"]["keyId"], 31);
    assert_eq!(b1["devices"][0]["signedPreKey"]["keyId"], 10);
    let (_, b2) = s
        .call("GET", &format!("/v2/keys/{a_aci}/1"), Some(&b_auth), None)
        .await;
    assert_eq!(b2["devices"][0]["preKey"]["keyId"], 2);
    assert_eq!(
        b2["devices"][0]["pqPreKey"]["keyId"], 20,
        "last resort 로 대체"
    );
    // PNI 쪽 번들
    let a_pni = alice["pni"].as_str().unwrap();
    let (_, bp) = s
        .call(
            "GET",
            &format!("/v2/keys/PNI:{a_pni}/*"),
            Some(&b_auth),
            None,
        )
        .await;
    assert_eq!(
        (
            bp["identityKey"].clone(),
            bp["devices"][0]["registrationId"].clone()
        ),
        (json!(ec_key(2)), json!(101))
    );
    assert_eq!(
        s.call(
            "GET",
            &format!("/v2/keys/{}/*", Uuid::new_v4()),
            Some(&b_auth),
            None
        )
        .await
        .0,
        StatusCode::NOT_FOUND
    );

    // 메시지: 409 / 410 / 200
    let msg = |dev: u8, reg: u32, ty: i32, text: &str| json!({ "messages": [ { "type": ty, "destinationDeviceId": dev, "destinationRegistrationId": reg, "content": B64.encode(text) } ], "online": false, "urgent": true, "timestamp": 1_700_000_000_000u64 });
    let (st, body) = s
        .call(
            "PUT",
            &format!("/v1/messages/{a_aci}"),
            Some(&b_auth),
            Some(msg(2, 100, 1, "x")),
        )
        .await;
    assert_eq!(
        (st, body),
        (
            StatusCode::CONFLICT,
            json!({ "missingDevices": [1], "extraDevices": [2] })
        )
    );
    let (st, body) = s
        .call(
            "PUT",
            &format!("/v1/messages/{a_aci}"),
            Some(&b_auth),
            Some(msg(1, 999, 1, "x")),
        )
        .await;
    assert_eq!(
        (st, body),
        (StatusCode::GONE, json!({ "staleDevices": [1] }))
    );
    let (st, body) = s
        .call(
            "PUT",
            &format!("/v1/messages/{a_aci}"),
            Some(&b_auth),
            Some(msg(1, 100, 1, "hello-1")),
        )
        .await;
    assert_eq!((st, body), (StatusCode::OK, json!({ "needsSync": false })));
    assert_eq!(
        s.call(
            "PUT",
            &format!("/v1/messages/{a_aci}"),
            Some(&b_auth),
            Some(msg(1, 100, 2, "x"))
        )
        .await
        .0,
        StatusCode::BAD_REQUEST,
        "reserved type"
    );

    // WebSocket: 인증 없으면 거부
    assert!(s.ws(None, "").await.is_err());
    let mut ws = s.ws(Some(&a_auth), "").await.unwrap();
    // 대기 중이던 메시지 푸시
    let f = next_frame(&mut ws).await;
    let req = f.request.unwrap();
    assert_eq!(
        (req.verb.as_deref(), req.path.as_deref()),
        (Some("PUT"), Some("/api/v1/message"))
    );
    assert!(
        req.headers
            .iter()
            .any(|h| h.starts_with("X-Signal-Timestamp:"))
    );
    let env = Envelope::decode(req.body.as_deref().unwrap()).unwrap();
    assert_eq!(env.content.as_deref(), Some(&b"hello-1"[..]));
    assert_eq!(
        env.source_service_id.as_deref(),
        Some(Uuid::parse_str(&b_aci).unwrap().as_bytes().as_slice())
    );
    assert_eq!(env.source_device, Some(1));
    assert_eq!(env.r#type, Some(1));
    assert_eq!(env.server_guid.as_ref().map(Vec::len), Some(16));
    let first_id = req.id.unwrap();
    // 이어서 queue/empty
    let qe = next_frame(&mut ws).await.request.unwrap();
    assert_eq!(qe.path.as_deref(), Some("/api/v1/queue/empty"));
    // ack 전에는 큐에 남아 있다
    let aci = Uuid::parse_str(&a_aci).unwrap();
    let qlen = |s: &Server| {
        s.state
            .db
            .blocking(|c| Ok(db::queue_len(c, &aci, 1)?))
            .unwrap()
    };
    assert_eq!(qlen(&s), 1);
    respond(&mut ws, first_id, 200).await;
    tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    assert_eq!(qlen(&s), 0, "ack 후 삭제");

    // 연결 중 실시간 푸시 + 봉인 발신자
    s.call(
        "PUT",
        &format!("/v1/messages/{a_aci}"),
        Some(&b_auth),
        Some(msg(1, 100, 6, "sealed")),
    )
    .await;
    let live = next_frame(&mut ws).await.request.unwrap();
    let env = Envelope::decode(live.body.as_deref().unwrap()).unwrap();
    assert_eq!(
        (env.r#type, env.source_service_id, env.source_device),
        (Some(6), None, None)
    );
    respond(&mut ws, live.id.unwrap(), 200).await;

    // WS 경유 REST 호출
    let call = WebSocketMessage {
        r#type: Some(1),
        response: None,
        request: Some(WebSocketRequestMessage {
            verb: Some("GET".into()),
            path: Some("/v1/accounts/whoami".into()),
            body: None,
            headers: vec![],
            id: Some(77),
        }),
    };
    ws.send(WsMsg::Binary(call.encode_to_vec().into()))
        .await
        .unwrap();
    let r = next_frame(&mut ws).await.response.unwrap();
    assert_eq!((r.id, r.status), (Some(77), Some(200)));
    let who: Value = serde_json::from_slice(r.body.as_deref().unwrap()).unwrap();
    assert_eq!(who["uuid"], a_aci);
    // WS 안에서 다른 자격 증명 헤더는 무시되고 연결 계정으로 처리
    let call = WebSocketMessage {
        r#type: Some(1),
        response: None,
        request: Some(WebSocketRequestMessage {
            verb: Some("GET".into()),
            path: Some("/v1/accounts/whoami".into()),
            body: None,
            headers: vec![format!("Authorization:{b_auth}")],
            id: Some(78),
        }),
    };
    ws.send(WsMsg::Binary(call.encode_to_vec().into()))
        .await
        .unwrap();
    let r = next_frame(&mut ws).await.response.unwrap();
    let who: Value = serde_json::from_slice(r.body.as_deref().unwrap()).unwrap();
    assert_eq!(who["uuid"], a_aci);

    // 온라인 전용 메시지: 오프라인 장치(bob)에는 저장 안 함
    let mut online = msg(1, 200, 1, "typing");
    online["online"] = json!(true);
    s.call(
        "PUT",
        &format!("/v1/messages/{b_aci}"),
        Some(&a_auth),
        Some(online),
    )
    .await;
    let bq = s
        .state
        .db
        .blocking(|c| Ok(db::queue_len(c, &Uuid::parse_str(&b_aci).unwrap(), 1)?))
        .unwrap();
    assert_eq!(bq, 0);

    // 쿼리 인증 + 중복 연결 시 이전 연결 4409 로 종료
    let mut ws2 = s
        .ws(
            None,
            &format!("?login={a_aci}&password=alice-password-0001"),
        )
        .await
        .unwrap();
    let _ = next_frame(&mut ws2).await; // queue/empty
    let closed = loop {
        match tokio::time::timeout(std::time::Duration::from_secs(5), ws.next())
            .await
            .unwrap()
        {
            Some(Ok(WsMsg::Close(Some(cf)))) => break u16::from(cf.code),
            Some(Ok(_)) => continue,
            other => panic!("unexpected {other:?}"),
        }
    };
    assert_eq!(closed, 4409);

    // 재가입: ACI 유지, reregistration=true, 기존 비밀번호 무효
    let inv2 = s.invite(1);
    let (st, again) = s
        .register("+821000000001", "alice-new-password-01", &inv2, 150)
        .await;
    assert_eq!(
        (
            st,
            again["uuid"].as_str(),
            again["reregistration"].as_bool()
        ),
        (StatusCode::OK, Some(a_aci.as_str()), Some(true))
    );
    assert_eq!(
        s.call("GET", "/v1/accounts/whoami", Some(&a_auth), None)
            .await
            .0,
        StatusCode::UNAUTHORIZED
    );

    // 계정 삭제
    let new_auth = basic(&a_aci, "alice-new-password-01");
    assert_eq!(
        s.call("DELETE", "/v1/accounts/me", Some(&new_auth), None)
            .await
            .0,
        StatusCode::NO_CONTENT
    );
    assert_eq!(
        s.call("GET", &format!("/v2/keys/{a_aci}/*"), Some(&b_auth), None)
            .await
            .0,
        StatusCode::NOT_FOUND
    );
}

#[tokio::test]
async fn auth_failures_are_rate_limited() {
    let mut cfg = Config::default();
    cfg.rate_limits.auth_failures_per_minute = 3;
    let s = start(cfg).await;
    let bogus = basic(&Uuid::new_v4().to_string(), "nope-nope-nope-nope");
    for _ in 0..3 {
        assert_eq!(
            s.call("GET", "/v1/accounts/whoami", Some(&bogus), None)
                .await
                .0,
            StatusCode::UNAUTHORIZED
        );
    }
    let (st, _) = s
        .call("GET", "/v1/accounts/whoami", Some(&bogus), None)
        .await;
    assert_eq!(st, StatusCode::TOO_MANY_REQUESTS);
}

#[tokio::test]
async fn registration_validation() {
    let s = start(Config::default()).await;
    let inv = s.invite(5);
    assert_eq!(
        s.register("01012345678", "long-enough-password", &inv, 1)
            .await
            .0,
        StatusCode::UNPROCESSABLE_ENTITY,
        "E.164 아님"
    );
    assert_eq!(
        s.register("+821012345678", "short", &inv, 1).await.0,
        StatusCode::UNPROCESSABLE_ENTITY,
        "비밀번호 짧음"
    );
    assert_eq!(
        s.register("+821012345678", "long-enough-password", "WRONG-CODE", 1)
            .await
            .0,
        StatusCode::FORBIDDEN,
        "초대 코드 틀림"
    );
    assert_eq!(
        s.register("+821012345678", "long-enough-password", &inv, 0)
            .await
            .0,
        StatusCode::UNPROCESSABLE_ENTITY,
        "registrationId 0"
    );
    // 초대 코드는 대소문자/하이픈 무시
    assert_eq!(
        s.register(
            "+821012345678",
            "long-enough-password",
            &inv.to_lowercase().replace('-', ""),
            5
        )
        .await
        .0,
        StatusCode::OK
    );
}

#[tokio::test]
async fn security_headers_and_body_limit() {
    let mut cfg = Config::default();
    cfg.limits.max_body_bytes = 4096;
    cfg.limits.max_message_content_bytes = 1024;
    let s = start(cfg).await;
    let res = s
        .router
        .clone()
        .oneshot(
            Request::get("/healthz")
                .extension(ConnectInfo(SocketAddr::from(([127, 0, 0, 1], 1))))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(res.headers()["x-content-type-options"], "nosniff");
    assert_eq!(res.headers()["cache-control"], "no-store");
    let big = json!({ "sessionId": "x".repeat(10_000) });
    let (st, _) = s
        .call(
            "POST",
            "/v1/registration",
            Some(&basic("+821000000009", "long-enough-password")),
            Some(big),
        )
        .await;
    assert_eq!(st, StatusCode::PAYLOAD_TOO_LARGE);
}
