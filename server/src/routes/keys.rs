//! /v2/keys
//! 원본: controllers/KeysController.java
//! 서버는 키를 해석하지 않고 형식(길이/타입 바이트)만 검사해 보관/전달한다.
//! [차이] 서명 검증은 하지 않는다. 받는 쪽 libsignal 이 세션 수립 때 검증한다(명세 6.4).

use axum::{
    Json,
    extract::{Path, Query, State},
    http::StatusCode,
};
use serde::Deserialize;

use crate::{
    auth::AuthenticatedDevice,
    db::{self, KeyRow},
    entities::{
        EcPreKey, PreKeyCount, PreKeyResponse, PreKeyResponseItem, SetKeysRequest, SignedPreKey,
        ValidKey, enc,
    },
    error::{ApiError, ApiResult},
    ids::{IdentityType, ServiceId},
    ratelimit::Bucket,
    state::SharedState,
};

#[derive(Deserialize)]
pub struct IdentityQuery {
    identity: Option<String>,
}

fn identity_of(q: &IdentityQuery) -> ApiResult<IdentityType> {
    IdentityType::from_query(q.identity.as_deref())
        .ok_or_else(|| ApiError::bad_request("identity: aci|pni"))
}

fn to_row(k: ValidKey) -> KeyRow {
    KeyRow {
        key_id: k.key_id,
        public_key: k.public_key,
        signature: k.signature,
    }
}

/// GET /v2/keys?identity=aci|pni
pub async fn get_count(
    State(state): State<SharedState>,
    auth: AuthenticatedDevice,
    Query(q): Query<IdentityQuery>,
) -> ApiResult<Json<PreKeyCount>> {
    let identity = identity_of(&q)?;
    let (count, pq_count) = state
        .db
        .call(move |c| {
            Ok((
                db::count_one_time(c, &auth.aci, auth.device_id, identity, "ec")?,
                db::count_one_time(c, &auth.aci, auth.device_id, identity, "kem")?,
            ))
        })
        .await?;
    Ok(Json(PreKeyCount { count, pq_count }))
}

/// PUT /v2/keys?identity=aci|pni
pub async fn set_keys(
    State(state): State<SharedState>,
    auth: AuthenticatedDevice,
    Query(q): Query<IdentityQuery>,
    Json(req): Json<SetKeysRequest>,
) -> ApiResult<StatusCode> {
    let identity = identity_of(&q)?;
    let max = state.cfg.limits.max_prekeys_per_upload;
    let ec: Option<Vec<KeyRow>> = match req.pre_keys.filter(|v| !v.is_empty()) {
        Some(v) if v.len() > max => return Err(ApiError::unprocessable("preKeys 개수 초과")),
        Some(v) => Some(
            v.iter()
                .map(|k| k.validate("preKeys").map(to_row))
                .collect::<Result<_, _>>()?,
        ),
        None => None,
    };
    let kem: Option<Vec<KeyRow>> = match req.pq_pre_keys.filter(|v| !v.is_empty()) {
        Some(v) if v.len() > max => return Err(ApiError::unprocessable("pqPreKeys 개수 초과")),
        Some(v) => Some(
            v.iter()
                .map(|k| k.validate_kem("pqPreKeys").map(to_row))
                .collect::<Result<_, _>>()?,
        ),
        None => None,
    };
    let signed = req
        .signed_pre_key
        .map(|k| k.validate_ec("signedPreKey").map(to_row))
        .transpose()?;
    let last_resort = req
        .pq_last_resort_pre_key
        .map(|k| k.validate_kem("pqLastResortPreKey").map(to_row))
        .transpose()?;

    state
        .db
        .call(move |c| {
            let tx = c.transaction()?;
            if let Some(v) = &ec {
                db::replace_one_time(&tx, &auth.aci, auth.device_id, identity, "ec", v)?;
            }
            if let Some(v) = &kem {
                db::replace_one_time(&tx, &auth.aci, auth.device_id, identity, "kem", v)?;
            }
            if let Some(k) = &signed {
                db::put_signed(&tx, &auth.aci, auth.device_id, identity, "ec", k)?;
            }
            if let Some(k) = &last_resort {
                db::put_signed(
                    &tx,
                    &auth.aci,
                    auth.device_id,
                    identity,
                    "kem_last_resort",
                    k,
                )?;
            }
            tx.commit()?;
            Ok(())
        })
        .await?;
    Ok(StatusCode::OK)
}

/// GET /v2/keys/{identifier}/{device_id}   device_id 는 숫자 또는 "*"
/// 일회용 EC/KEM 키는 조회 시 소비(삭제)된다. KEM 일회용 키가 없으면 last-resort 키를 준다.
pub async fn get_bundle(
    State(state): State<SharedState>,
    auth: AuthenticatedDevice,
    Path((identifier, device)): Path<(String, String)>,
) -> ApiResult<Json<PreKeyResponse>> {
    state
        .limiter
        .check(
            Bucket::PrekeyFetch,
            &auth.aci.to_string(),
            state.per_minute(Bucket::PrekeyFetch),
        )
        .map_err(ApiError::rate_limited)?;
    let target = ServiceId::parse(&identifier).ok_or_else(ApiError::not_found)?;
    let device_filter: Option<u8> = match device.as_str() {
        "*" => None,
        d => Some(
            d.parse::<u8>()
                .map_err(|_| ApiError::bad_request("device_id"))?,
        ),
    };
    let resp = state
        .db
        .call(move |c| {
            let tx = c.transaction()?;
            let aci = match target.kind {
                IdentityType::Aci => target.uuid,
                IdentityType::Pni => {
                    db::aci_for_pni(&tx, &target.uuid)?.ok_or_else(ApiError::not_found)?
                }
            };
            let identity = target.kind;
            let identity_key =
                db::identity_key(&tx, &aci, identity)?.ok_or_else(ApiError::not_found)?;
            let mut items = Vec::new();
            for d in db::devices(&tx, &aci)? {
                if device_filter.is_some_and(|f| f != d.device_id) {
                    continue;
                }
                let signed = db::get_signed(&tx, &aci, d.device_id, identity, "ec")?;
                let pre = db::take_one_time(&tx, &aci, d.device_id, identity, "ec")?;
                let pq = match db::take_one_time(&tx, &aci, d.device_id, identity, "kem")? {
                    Some(k) => Some(k),
                    None => db::get_signed(&tx, &aci, d.device_id, identity, "kem_last_resort")?,
                };
                items.push(PreKeyResponseItem {
                    device_id: d.device_id,
                    registration_id: match identity {
                        IdentityType::Aci => d.registration_id,
                        IdentityType::Pni => d.pni_registration_id,
                    },
                    signed_pre_key: signed.map(|k| {
                        SignedPreKey::from_row(
                            k.key_id,
                            &k.public_key,
                            k.signature.as_deref().unwrap_or_default(),
                        )
                    }),
                    pre_key: pre.map(|k| EcPreKey {
                        key_id: k.key_id,
                        public_key: enc(&k.public_key),
                    }),
                    pq_pre_key: pq.map(|k| {
                        SignedPreKey::from_row(
                            k.key_id,
                            &k.public_key,
                            k.signature.as_deref().unwrap_or_default(),
                        )
                    }),
                });
            }
            if items.is_empty() {
                return Err(ApiError::not_found());
            }
            tx.commit()?;
            Ok(PreKeyResponse {
                identity_key: enc(&identity_key),
                devices: items,
            })
        })
        .await?;
    Ok(Json(resp))
}
