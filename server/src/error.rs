//! API 오류. 상태 코드와 본문 형식은 원본 서버의 응답에 맞춘다.

use axum::{
    Json,
    http::{HeaderValue, StatusCode},
    response::{IntoResponse, Response},
};
use serde_json::{Value, json};

#[derive(Debug)]
pub struct ApiError {
    pub status: StatusCode,
    pub body: Option<Value>,
    pub retry_after_secs: Option<u64>,
}

impl ApiError {
    pub fn new(status: StatusCode) -> Self {
        Self {
            status,
            body: None,
            retry_after_secs: None,
        }
    }
    pub fn with_body(status: StatusCode, body: Value) -> Self {
        Self {
            status,
            body: Some(body),
            retry_after_secs: None,
        }
    }
    pub fn bad_request(msg: &str) -> Self {
        Self::with_body(
            StatusCode::BAD_REQUEST,
            json!({ "code": 400, "message": msg }),
        )
    }
    pub fn unprocessable(msg: &str) -> Self {
        Self::with_body(
            StatusCode::UNPROCESSABLE_ENTITY,
            json!({ "code": 422, "message": msg }),
        )
    }
    pub fn unauthorized() -> Self {
        Self::new(StatusCode::UNAUTHORIZED)
    }
    pub fn forbidden() -> Self {
        Self::new(StatusCode::FORBIDDEN)
    }
    pub fn not_found() -> Self {
        Self::new(StatusCode::NOT_FOUND)
    }
    pub fn rate_limited(retry_after_secs: u64) -> Self {
        Self {
            status: StatusCode::TOO_MANY_REQUESTS,
            body: None,
            retry_after_secs: Some(retry_after_secs),
        }
    }
    pub fn internal() -> Self {
        Self::new(StatusCode::INTERNAL_SERVER_ERROR)
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        let mut res = match self.body {
            Some(b) => (self.status, Json(b)).into_response(),
            None => self.status.into_response(),
        };
        if let Some(s) = self.retry_after_secs
            && let Ok(v) = HeaderValue::from_str(&s.to_string())
        {
            res.headers_mut().insert("Retry-After", v);
        }
        res
    }
}

impl From<rusqlite::Error> for ApiError {
    fn from(e: rusqlite::Error) -> Self {
        tracing::error!(error = %e, "database error");
        Self::internal()
    }
}

pub type ApiResult<T> = Result<T, ApiError>;
