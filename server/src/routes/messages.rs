//! PUT /v1/messages/{destination}
//! 원본: controllers/MessageController.java (sendMessage), entities/IncomingMessage(List).java
//! 응답 계약: 200 {needsSync} / 404 수신자 없음 / 409 MismatchedDevices / 410 StaleDevices / 429 제한

use axum::{
    Json,
    extract::{Path, State},
    http::StatusCode,
};
use prost::Message as _;
use std::collections::BTreeSet;

use crate::{
    auth::AuthenticatedDevice,
    crypto::{decode_b64, random_bytes},
    db::{self, now_ms},
    entities::{IncomingMessageList, MismatchedDevices, SendMessageResponse, StaleDevices},
    error::{ApiError, ApiResult},
    ids::{IdentityType, ServiceId},
    proto::{Envelope, EnvelopeType},
    ratelimit::Bucket,
    state::SharedState,
};

pub async fn send_message(
    State(state): State<SharedState>,
    auth: AuthenticatedDevice,
    Path(destination): Path<String>,
    Json(req): Json<IncomingMessageList>,
) -> ApiResult<Json<SendMessageResponse>> {
    state
        .limiter
        .check(
            Bucket::Messages,
            &auth.aci.to_string(),
            state.per_minute(Bucket::Messages),
        )
        .map_err(ApiError::rate_limited)?;
    let dest = ServiceId::parse(&destination).ok_or_else(ApiError::not_found)?;
    if req.messages.is_empty() {
        return Err(ApiError::unprocessable("messages 비어 있음"));
    }

    // 형식 검사 (DB 접근 전)
    let max_content = state.cfg.limits.max_message_content_bytes;
    let mut seen = BTreeSet::new();
    let mut parsed = Vec::with_capacity(req.messages.len());
    for m in &req.messages {
        let ty = EnvelopeType::client_sendable(m.r#type)
            .ok_or_else(|| ApiError::bad_request("지원하지 않는 envelope type"))?;
        if !seen.insert(m.destination_device_id) {
            return Err(ApiError::bad_request("같은 장치에 중복 전송"));
        }
        let content = decode_b64(&m.content)
            .ok_or_else(|| ApiError::unprocessable("content: base64 형식 아님"))?;
        if content.is_empty() || content.len() > max_content {
            return Err(ApiError::with_body(
                StatusCode::PAYLOAD_TOO_LARGE,
                serde_json::json!({ "code": 413, "message": "content too large" }),
            ));
        }
        parsed.push((
            ty,
            m.destination_device_id,
            m.destination_registration_id,
            content,
        ));
    }

    let ttl_ms = (state.cfg.storage.message_ttl_days * 86_400_000) as i64;
    let max_queue = state.cfg.limits.max_queue_per_device;
    let online_only = req.online;
    let urgent = req.urgent;
    let client_ts = req.timestamp;
    let state2 = state.clone();

    let (delivered_to, needs_sync) = state
        .db
        .call(move |c| {
            let tx = c.transaction()?;
            let dest_aci = match dest.kind {
                IdentityType::Aci => dest.uuid,
                IdentityType::Pni => {
                    db::aci_for_pni(&tx, &dest.uuid)?.ok_or_else(ApiError::not_found)?
                }
            };
            if db::find_account(&tx, &dest_aci)?.is_none() {
                return Err(ApiError::not_found());
            }
            let is_self = dest_aci == auth.aci;
            let devices = db::devices(&tx, &dest_aci)?;
            // 자기 자신에게 보낼 때(동기화 메시지)는 보내는 장치를 제외 (원본 동작)
            let expected: BTreeSet<u8> = devices
                .iter()
                .map(|d| d.device_id)
                .filter(|id| !(is_self && *id == auth.device_id))
                .collect();
            let provided: BTreeSet<u8> = parsed.iter().map(|p| p.1).collect();
            let missing: Vec<u8> = expected.difference(&provided).copied().collect();
            let extra: Vec<u8> = provided.difference(&expected).copied().collect();
            if !missing.is_empty() || !extra.is_empty() {
                return Err(ApiError::with_body(
                    StatusCode::CONFLICT,
                    serde_json::to_value(MismatchedDevices {
                        missing_devices: missing,
                        extra_devices: extra,
                    })
                    .unwrap_or_default(),
                ));
            }
            let stale: Vec<u8> = parsed
                .iter()
                .filter(|(_, dev, reg, _)| {
                    devices
                        .iter()
                        .find(|d| d.device_id == *dev)
                        .is_some_and(|d| {
                            let expected_reg = match dest.kind {
                                IdentityType::Aci => d.registration_id,
                                IdentityType::Pni => d.pni_registration_id,
                            };
                            expected_reg != *reg
                        })
                })
                .map(|p| p.1)
                .collect();
            if !stale.is_empty() {
                return Err(ApiError::with_body(
                    StatusCode::GONE,
                    serde_json::to_value(StaleDevices {
                        stale_devices: stale,
                    })
                    .unwrap_or_default(),
                ));
            }

            let now = now_ms();
            let mut delivered = Vec::new();
            for (ty, dev, _, content) in parsed {
                if online_only && !state2.registry.is_online(dest_aci, dev) {
                    continue; // 온라인 전용 메시지는 오프라인 장치에 저장하지 않는다
                }
                if db::queue_len(&tx, &dest_aci, dev)? >= max_queue {
                    return Err(ApiError::rate_limited(60));
                }
                let guid = random_bytes::<16>().to_vec();
                let sealed = ty == EnvelopeType::UnidentifiedSender;
                let env = Envelope {
                    r#type: Some(ty as i32),
                    // 봉인 발신자(sealed sender)는 서버가 발신자를 기록하지 않는다
                    source_service_id: (!sealed)
                        .then(|| ServiceId::aci(auth.aci).to_compact_bytes()),
                    source_device: (!sealed).then_some(auth.device_id as u32),
                    client_timestamp: Some(client_ts),
                    content: Some(content),
                    server_timestamp: Some(now as u64),
                    ephemeral: Some(online_only),
                    urgent: Some(urgent),
                    story: Some(false),
                    destination_service_id: Some(dest.to_compact_bytes()),
                    server_guid: Some(guid.clone()),
                    ..Default::default()
                };
                db::enqueue(
                    &tx,
                    &dest_aci,
                    dev,
                    &guid,
                    now,
                    now + ttl_ms,
                    &env.encode_to_vec(),
                )?;
                delivered.push(dev);
            }
            tx.commit()?;
            // 원본: 동기화 메시지가 아니고 보낸 계정에 다른 장치가 있으면 needsSync
            let sender_devices = if is_self {
                devices.len()
            } else {
                db::devices(c, &auth.aci)?.len()
            };
            Ok(((dest_aci, delivered), !is_self && sender_devices > 1))
        })
        .await?;

    let (dest_aci, devs) = delivered_to;
    for d in devs {
        state.registry.notify(dest_aci, d);
    }
    Ok(Json(SendMessageResponse { needs_sync }))
}
