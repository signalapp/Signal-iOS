//! /v1/accounts, /v1/devices, /v1/keepalive 일부
//! 원본: controllers/AccountController.java, DeviceController.java, KeepAliveController.java

use axum::{Json, extract::State, http::StatusCode};
use rusqlite::params;

use crate::{
    auth::AuthenticatedDevice,
    db,
    entities::{AccountIdentityResponse, DeviceInfo, DeviceInfoList, Entitlements},
    error::{ApiError, ApiResult},
    ids::short,
    state::SharedState,
};

/// GET /v1/accounts/whoami
pub async fn whoami(
    State(state): State<SharedState>,
    auth: AuthenticatedDevice,
) -> ApiResult<Json<AccountIdentityResponse>> {
    let acc = state
        .db
        .call(move |c| Ok(db::find_account(c, &auth.aci)?))
        .await?
        .ok_or_else(ApiError::unauthorized)?;
    Ok(Json(AccountIdentityResponse {
        uuid: acc.aci.to_string(),
        number: acc.number,
        pni: acc.pni.to_string(),
        username_hash: None,
        username_link_handle: None,
        storage_capable: false,
        entitlements: Entitlements {
            badges: vec![],
            backup: None,
        },
        reregistration: false,
    }))
}

/// DELETE /v1/accounts/me : 주 장치만 가능
pub async fn delete_me(
    State(state): State<SharedState>,
    auth: AuthenticatedDevice,
) -> ApiResult<StatusCode> {
    if auth.device_id != 1 {
        return Err(ApiError::forbidden());
    }
    state
        .db
        .call(move |c| {
            Ok(c.execute(
                "DELETE FROM accounts WHERE aci=?1",
                params![auth.aci.to_string()],
            )?)
        })
        .await?;
    tracing::info!(aci = %short(&auth.aci), "account deleted by owner");
    Ok(StatusCode::NO_CONTENT)
}

/// GET /v1/devices
pub async fn list_devices(
    State(state): State<SharedState>,
    auth: AuthenticatedDevice,
) -> ApiResult<Json<DeviceInfoList>> {
    let rows = state
        .db
        .call(move |c| {
            let mut st = c.prepare("SELECT device_id, last_seen, created_at FROM devices WHERE aci=?1 ORDER BY device_id")?;
            let v = st
                .query_map([auth.aci.to_string()], |r| Ok(DeviceInfo { id: r.get(0)?, last_seen: r.get(1)?, created: r.get(2)? }))?
                .collect::<Result<Vec<_>, _>>()?;
            Ok(v)
        })
        .await?;
    Ok(Json(DeviceInfoList { devices: rows }))
}

/// GET /v1/keepalive
pub async fn keepalive(_auth: AuthenticatedDevice) -> StatusCode {
    StatusCode::OK
}
