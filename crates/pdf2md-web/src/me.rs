//! `GET /api/me`: who is signed in, the auth mode and the client-facing limits.

use axum::extract::State;
use axum::http::{header, HeaderValue};
use axum::response::{IntoResponse, Response};
use axum::{Extension, Json};
use serde_json::json;

use crate::auth::{AuthMode, Principal};
use crate::AppState;

/// Uploads a browser tab runs at once: never more than the per-user limit.
pub const MAX_PARALLEL_UPLOADS: usize = 2;

pub async fn me(
    State(state): State<AppState>,
    principal: Option<Extension<Principal>>,
) -> Response {
    let c = &state.config;
    let user = principal.map(|Extension(p)| json!({ "name": p.name, "upn": p.upn }));
    let sign_out = match c.auth_mode {
        AuthMode::EasyAuth => Some("/.auth/logout"),
        AuthMode::None => None,
    };
    let mut res = Json(json!({
        "version": crate::VERSION,
        "commit": crate::COMMIT,
        "authMode": c.auth_mode.as_str(),
        "user": user,
        "limits": {
            "maxUploadBytes": c.max_upload_bytes,
            "maxParallelUploads": MAX_PARALLEL_UPLOADS.min(c.max_per_user),
            "convertTimeoutSecs": c.convert_timeout_secs,
        },
        "signOutUrl": sign_out,
    }))
    .into_response();
    res.headers_mut()
        .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    res
}
