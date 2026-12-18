//! POST /v1/registration
//! 원본: controllers/RegistrationController.java
//! [차이] 전화번호 SMS 인증 대신 관리자가 발급한 초대 코드(sessionId 자리)로 가입을 허가한다.

use axum::{
    Json,
    extract::{ConnectInfo, State},
    http::{HeaderMap, header::AUTHORIZATION},
};
use rusqlite::params;
use std::net::SocketAddr;
use uuid::Uuid;

use crate::{
    auth::parse_basic,
    crypto::{hash_password, invite_hash},
    db::{self, KeyRow, now_ms},
    entities::{
        AccountIdentityResponse, Entitlements, RegistrationRequest, ValidKey, decode_ec_public,
    },
    error::{ApiError, ApiResult},
    ids::{IdentityType, short},
    ratelimit::Bucket,
    state::SharedState,
};

/// E.164: + 다음 7~15자리
pub fn is_e164(s: &str) -> bool {
    let Some(d) = s.strip_prefix('+') else {
        return false;
    };
    (7..=15).contains(&d.len()) && d.bytes().all(|b| b.is_ascii_digit()) && !d.starts_with('0')
}

fn to_row(k: ValidKey) -> KeyRow {
    KeyRow {
        key_id: k.key_id,
        public_key: k.public_key,
        signature: k.signature,
    }
}

pub async fn register(
    State(state): State<SharedState>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Json(req): Json<RegistrationRequest>,
) -> ApiResult<Json<AccountIdentityResponse>> {
    let ip = state.client_ip(&headers, Some(peer));
    state
        .limiter
        .check(
            Bucket::Registration,
            &ip,
            state.per_minute(Bucket::Registration),
        )
        .map_err(ApiError::rate_limited)?;

    // 원본과 같이 Authorization: Basic base64("+E164:password")
    let (number, password) = headers
        .get(AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(parse_basic)
        .ok_or_else(ApiError::unauthorized)?;
    if !is_e164(&number) {
        return Err(ApiError::unprocessable("number: E.164 형식 아님"));
    }
    if password.len() < 16 || password.len() > 512 {
        return Err(ApiError::unprocessable("password: 16~512자"));
    }
    let invite = req
        .session_id
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(|| ApiError::unprocessable("sessionId(초대 코드) 필요"))?;
    let invite = invite_hash(invite);

    let aci_identity = decode_ec_public("aciIdentityKey", &req.aci_identity_key)?;
    let pni_identity = decode_ec_public("pniIdentityKey", &req.pni_identity_key)?;
    let aci_signed = to_row(req.aci_signed_pre_key.validate_ec("aciSignedPreKey")?);
    let pni_signed = to_row(req.pni_signed_pre_key.validate_ec("pniSignedPreKey")?);
    let aci_kem = to_row(
        req.aci_pq_last_resort_pre_key
            .validate_kem("aciPqLastResortPreKey")?,
    );
    let pni_kem = to_row(
        req.pni_pq_last_resort_pre_key
            .validate_kem("pniPqLastResortPreKey")?,
    );
    let attrs = req.account_attributes;
    // 원본 RegistrationIdValidator: 1..=16380 (0x3ffc)
    let valid_reg = |r: u32| (1..=0x3ffc).contains(&r);
    if !valid_reg(attrs.registration_id) || !valid_reg(attrs.pni_registration_id) {
        return Err(ApiError::unprocessable("registrationId 범위 오류"));
    }
    let _ = req.skip_device_transfer; // 장치 이전 기능이 없으므로 의미 없음

    let (hash, salt) = hash_password(&password);
    let res = state
        .db
        .call(move |c| {
            let tx = c.transaction()?;
            let now = now_ms();
            let used = tx.execute(
                "UPDATE invites SET uses_left=uses_left-1 WHERE code_hash=?1 AND uses_left>0 AND expires_at>?2",
                params![invite, now],
            )?;
            if used == 0 {
                return Err(ApiError::forbidden());
            }
            let existing = db::find_account_by_number(&tx, &number)?;
            let reregistration = existing.is_some();
            let (aci, pni) = match &existing {
                Some(a) => {
                    // 재가입: ACI/PNI 유지, 장치/키/큐는 모두 초기화 (원본 동작과 같음)
                    tx.execute("DELETE FROM devices WHERE aci=?1", [a.aci.to_string()])?;
                    tx.execute(
                        "UPDATE accounts SET aci_identity_key=?2, pni_identity_key=?3 WHERE aci=?1",
                        params![a.aci.to_string(), aci_identity, pni_identity],
                    )?;
                    (a.aci, a.pni)
                }
                None => {
                    let (aci, pni) = (Uuid::new_v4(), Uuid::new_v4());
                    tx.execute(
                        "INSERT INTO accounts (aci, pni, number, aci_identity_key, pni_identity_key, created_at) VALUES (?1,?2,?3,?4,?5,?6)",
                        params![aci.to_string(), pni.to_string(), number, aci_identity, pni_identity, now],
                    )?;
                    (aci, pni)
                }
            };
            tx.execute(
                "INSERT INTO devices (aci, device_id, registration_id, pni_registration_id, auth_hash, auth_salt, fetches_messages, created_at, last_seen)
                 VALUES (?1, 1, ?2, ?3, ?4, ?5, ?6, ?7, ?7)",
                params![aci.to_string(), attrs.registration_id, attrs.pni_registration_id, hash, salt, attrs.fetches_messages, now],
            )?;
            db::put_signed(&tx, &aci, 1, IdentityType::Aci, "ec", &aci_signed)?;
            db::put_signed(&tx, &aci, 1, IdentityType::Pni, "ec", &pni_signed)?;
            db::put_signed(&tx, &aci, 1, IdentityType::Aci, "kem_last_resort", &aci_kem)?;
            db::put_signed(&tx, &aci, 1, IdentityType::Pni, "kem_last_resort", &pni_kem)?;
            tx.commit()?;
            Ok((aci, pni, number, reregistration))
        })
        .await?;

    let (aci, pni, number, reregistration) = res;
    tracing::info!(aci = %short(&aci), reregistration, "account registered");
    Ok(Json(AccountIdentityResponse {
        uuid: aci.to_string(),
        number,
        pni: pni.to_string(),
        username_hash: None,
        username_link_handle: None,
        storage_capable: false,
        entitlements: Entitlements {
            badges: vec![],
            backup: None,
        },
        reregistration,
    }))
}
