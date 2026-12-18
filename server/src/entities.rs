//! JSON 요청/응답 엔티티. 필드 이름은 원본 서버(Jackson camelCase)와 같다.
//! 원본: service/src/main/java/org/whispersystems/textsecuregcm/entities/*
//! 바이트 필드는 base64 문자열.

use serde::{Deserialize, Serialize};

use crate::{
    crypto::{b64, decode_b64},
    error::ApiError,
};
use base64::Engine as _;

/// libsignal 직렬화 키 길이 (타입 바이트 포함). 바뀌면 여기만 고친다.
pub mod key_format {
    /// Curve25519 공개키: 0x05 + 32바이트
    pub const EC_PUBLIC_LEN: usize = 33;
    pub const EC_TYPE: u8 = 0x05;
    /// Kyber1024 공개키: 0x08 + 1568바이트
    pub const KEM_PUBLIC_LEN: usize = 1569;
    pub const KEM_TYPE: u8 = 0x08;
    /// XEdDSA 서명
    pub const SIGNATURE_LEN: usize = 64;
}

fn decode_field(name: &str, v: &str) -> Result<Vec<u8>, ApiError> {
    decode_b64(v).ok_or_else(|| ApiError::unprocessable(&format!("{name}: base64 형식 아님")))
}

pub fn decode_ec_public(name: &str, v: &str) -> Result<Vec<u8>, ApiError> {
    let b = decode_field(name, v)?;
    if b.len() != key_format::EC_PUBLIC_LEN || b[0] != key_format::EC_TYPE {
        return Err(ApiError::unprocessable(&format!(
            "{name}: EC 공개키 형식 아님"
        )));
    }
    Ok(b)
}

fn decode_kem_public(name: &str, v: &str) -> Result<Vec<u8>, ApiError> {
    let b = decode_field(name, v)?;
    if b.len() != key_format::KEM_PUBLIC_LEN || b[0] != key_format::KEM_TYPE {
        return Err(ApiError::unprocessable(&format!(
            "{name}: KEM 공개키 형식 아님"
        )));
    }
    Ok(b)
}

fn decode_signature(name: &str, v: &str) -> Result<Vec<u8>, ApiError> {
    let b = decode_field(name, v)?;
    if b.len() != key_format::SIGNATURE_LEN {
        return Err(ApiError::unprocessable(&format!("{name}: 서명 길이 오류")));
    }
    Ok(b)
}

pub fn enc(b: &[u8]) -> String {
    b64().encode(b)
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct EcPreKey {
    pub key_id: u32,
    pub public_key: String,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SignedPreKey {
    pub key_id: u32,
    pub public_key: String,
    pub signature: String,
}

/// 검증된 키 (DB 저장용)
pub struct ValidKey {
    pub key_id: u32,
    pub public_key: Vec<u8>,
    pub signature: Option<Vec<u8>>,
}

impl EcPreKey {
    pub fn validate(&self, name: &str) -> Result<ValidKey, ApiError> {
        Ok(ValidKey {
            key_id: self.key_id,
            public_key: decode_ec_public(name, &self.public_key)?,
            signature: None,
        })
    }
}

impl SignedPreKey {
    pub fn validate_ec(&self, name: &str) -> Result<ValidKey, ApiError> {
        Ok(ValidKey {
            key_id: self.key_id,
            public_key: decode_ec_public(name, &self.public_key)?,
            signature: Some(decode_signature(name, &self.signature)?),
        })
    }
    pub fn validate_kem(&self, name: &str) -> Result<ValidKey, ApiError> {
        Ok(ValidKey {
            key_id: self.key_id,
            public_key: decode_kem_public(name, &self.public_key)?,
            signature: Some(decode_signature(name, &self.signature)?),
        })
    }
    pub fn from_row(key_id: u32, public_key: &[u8], signature: &[u8]) -> Self {
        Self {
            key_id,
            public_key: enc(public_key),
            signature: enc(signature),
        }
    }
}

/// PUT /v2/keys 본문. 원본 SetKeysRequest
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SetKeysRequest {
    #[serde(default)]
    pub pre_keys: Option<Vec<EcPreKey>>,
    #[serde(default)]
    pub signed_pre_key: Option<SignedPreKey>,
    #[serde(default)]
    pub pq_pre_keys: Option<Vec<SignedPreKey>>,
    #[serde(default)]
    pub pq_last_resort_pre_key: Option<SignedPreKey>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PreKeyCount {
    pub count: u64,
    pub pq_count: u64,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PreKeyResponseItem {
    pub device_id: u8,
    pub registration_id: u32,
    pub signed_pre_key: Option<SignedPreKey>,
    pub pre_key: Option<EcPreKey>,
    pub pq_pre_key: Option<SignedPreKey>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PreKeyResponse {
    pub identity_key: String,
    pub devices: Vec<PreKeyResponseItem>,
}

/// POST /v1/registration 의 accountAttributes. 쓰지 않는 필드는 무시(serde 기본 동작)
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountAttributes {
    pub registration_id: u32,
    pub pni_registration_id: u32,
    #[serde(default)]
    pub fetches_messages: bool,
}

/// POST /v1/registration 본문. 원본 RegistrationRequest.
/// [차이] sessionId 에 SMS 인증 세션 대신 초대 코드를 넣는다.
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RegistrationRequest {
    pub session_id: Option<String>,
    pub account_attributes: AccountAttributes,
    #[serde(default)]
    pub skip_device_transfer: bool,
    pub aci_identity_key: String,
    pub pni_identity_key: String,
    pub aci_signed_pre_key: SignedPreKey,
    pub pni_signed_pre_key: SignedPreKey,
    pub aci_pq_last_resort_pre_key: SignedPreKey,
    pub pni_pq_last_resort_pre_key: SignedPreKey,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Entitlements {
    pub badges: Vec<serde_json::Value>,
    pub backup: Option<serde_json::Value>,
}

/// 원본 AccountIdentityResponse
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountIdentityResponse {
    pub uuid: String,
    pub number: String,
    pub pni: String,
    pub username_hash: Option<String>,
    pub username_link_handle: Option<String>,
    pub storage_capable: bool,
    pub entitlements: Entitlements,
    pub reregistration: bool,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IncomingMessage {
    pub r#type: i32,
    pub destination_device_id: u8,
    pub destination_registration_id: u32,
    pub content: String,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IncomingMessageList {
    pub messages: Vec<IncomingMessage>,
    #[serde(default)]
    pub online: bool,
    #[serde(default = "default_true")]
    pub urgent: bool,
    pub timestamp: u64,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SendMessageResponse {
    pub needs_sync: bool,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MismatchedDevices {
    pub missing_devices: Vec<u8>,
    pub extra_devices: Vec<u8>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct StaleDevices {
    pub stale_devices: Vec<u8>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceInfo {
    pub id: u8,
    pub last_seen: i64,
    pub created: i64,
}

#[derive(Debug, Serialize)]
pub struct DeviceInfoList {
    pub devices: Vec<DeviceInfo>,
}
