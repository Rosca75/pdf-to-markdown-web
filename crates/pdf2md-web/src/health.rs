//! `GET /healthz`: liveness and version, outside authentication.

use axum::http::{header, HeaderValue};
use axum::response::{IntoResponse, Response};
use axum::Json;
use serde_json::json;

pub async fn healthz() -> Response {
    let mut res = Json(json!({
        "status": "ok",
        "version": crate::VERSION,
        "commit": crate::COMMIT,
    }))
    .into_response();
    res.headers_mut()
        .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    res
}
