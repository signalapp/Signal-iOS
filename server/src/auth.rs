//! HTTP Basic 인증. 원본: auth/AccountAuthenticator, auth/BasicAuthorizationHeader
//! username 형식: "<aci>" (장치 1) 또는 "<aci>.<deviceId>". password: 가입 시 클라이언트가 정한 토큰.

use axum::{
    extract::{ConnectInfo, FromRequestParts},
    http::{header::AUTHORIZATION, request::Parts},
};
use base64::Engine as _;
use std::net::SocketAddr;
use uuid::Uuid;

use crate::{
    crypto::{b64, verify_password},
    db,
    error::ApiError,
    ratelimit::Bucket,
    state::SharedState,
};

#[derive(Debug, Clone, Copy)]
pub struct AuthenticatedDevice {
    pub aci: Uuid,
    pub device_id: u8,
}

/// "Basic base64(user:pass)" → (user, pass)
pub fn parse_basic(value: &str) -> Option<(String, String)> {
    let encoded = value
        .strip_prefix("Basic ")
        .or_else(|| value.strip_prefix("basic "))?;
    let decoded = b64().decode(encoded.trim()).ok()?;
    let s = String::from_utf8(decoded).ok()?;
    let (u, p) = s.split_once(':')?;
    Some((u.to_owned(), p.to_owned()))
}

/// "aci" 또는 "aci.device"
pub fn parse_username(user: &str) -> Option<(Uuid, u8)> {
    match user.split_once('.') {
        Some((a, d)) => Some((
            Uuid::parse_str(a).ok()?,
            d.parse::<u8>().ok().filter(|d| *d >= 1)?,
        )),
        None => Some((Uuid::parse_str(user).ok()?, 1)),
    }
}

/// 자격 증명 검증. 실패는 IP 별로 집계해 무차별 대입을 막는다.
pub async fn authenticate(
    state: &SharedState,
    user: &str,
    password: &str,
    ip: &str,
) -> Result<AuthenticatedDevice, ApiError> {
    let limit = state.per_minute(Bucket::AuthFailure);
    if state.limiter.is_exhausted(Bucket::AuthFailure, ip, limit) {
        return Err(ApiError::rate_limited(60));
    }
    let fail = |state: &SharedState| {
        let _ = state.limiter.check(Bucket::AuthFailure, ip, limit);
        ApiError::unauthorized()
    };
    let Some((aci, device_id)) = parse_username(user) else {
        return Err(fail(state));
    };
    if password.is_empty() || password.len() > 512 {
        return Err(fail(state));
    }
    let password = password.to_owned();
    let ok = state
        .db
        .call(move |c| {
            let Some((hash, salt)) = db::device_auth(c, &aci, device_id)? else {
                return Ok(false);
            };
            let ok = verify_password(&password, &hash, &salt);
            if ok {
                db::touch_device(c, &aci, device_id)?;
            }
            Ok(ok)
        })
        .await?;
    if ok {
        Ok(AuthenticatedDevice { aci, device_id })
    } else {
        Err(fail(state))
    }
}

impl FromRequestParts<SharedState> for AuthenticatedDevice {
    type Rejection = ApiError;

    async fn from_request_parts(
        parts: &mut Parts,
        state: &SharedState,
    ) -> Result<Self, Self::Rejection> {
        let peer = parts
            .extensions
            .get::<ConnectInfo<SocketAddr>>()
            .map(|c| c.0);
        let ip = state.client_ip(&parts.headers, peer);
        let header = parts
            .headers
            .get(AUTHORIZATION)
            .and_then(|v| v.to_str().ok())
            .ok_or_else(ApiError::unauthorized)?;
        let (user, pass) = parse_basic(header).ok_or_else(ApiError::unauthorized)?;
        authenticate(state, &user, &pass, &ip).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn usernames() {
        let u = Uuid::new_v4();
        assert_eq!(parse_username(&u.to_string()), Some((u, 1)));
        assert_eq!(parse_username(&format!("{u}.3")), Some((u, 3)));
        assert_eq!(parse_username(&format!("{u}.0")), None);
        assert_eq!(parse_username("+821012345678"), None);
    }
    #[test]
    fn basic() {
        let h = format!("Basic {}", b64().encode("a:b:c"));
        assert_eq!(parse_basic(&h), Some(("a".into(), "b:c".into())));
    }
}
