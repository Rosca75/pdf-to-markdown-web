//! HTTP API errors with stable codes and user-facing wording.

use axum::http::{header, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use serde_json::json;

/// An error answered before (or instead of) the NDJSON stream.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ApiError {
    pub status: StatusCode,
    pub code: &'static str,
    pub message: String,
    pub hint: String,
    pub retry_after: Option<u64>,
}

impl ApiError {
    fn new(status: StatusCode, code: &'static str, message: &str, hint: &str) -> Self {
        Self {
            status,
            code,
            message: message.to_string(),
            hint: hint.to_string(),
            retry_after: None,
        }
    }

    pub fn bad_request() -> Self {
        Self::new(
            StatusCode::BAD_REQUEST,
            "bad_request",
            "The upload did not contain exactly one PDF file.",
            "Add the file again.",
        )
    }

    pub fn unauthenticated() -> Self {
        Self::new(
            StatusCode::UNAUTHORIZED,
            "unauthenticated",
            "You are not signed in.",
            "Reload the page to sign in.",
        )
    }

    /// `max_mb` is the cap in whole MiB (`max_upload_bytes / 1_048_576`).
    pub fn too_large(max_mb: u64) -> Self {
        Self::new(
            StatusCode::PAYLOAD_TOO_LARGE,
            "too_large",
            &format!("This PDF is larger than the {max_mb} MB upload limit."),
            "Split or compress the PDF, then add it again.",
        )
    }

    pub fn unsupported_media_type() -> Self {
        Self::new(
            StatusCode::UNSUPPORTED_MEDIA_TYPE,
            "unsupported_media_type",
            "The upload format was not recognised.",
            "Reload the page and add the file again.",
        )
    }

    pub fn too_many_requests() -> Self {
        Self {
            retry_after: Some(5),
            ..Self::new(
                StatusCode::TOO_MANY_REQUESTS,
                "too_many_requests",
                "You already have several files converting.",
                "Wait for one to finish; the file will start automatically.",
            )
        }
    }

    pub fn server_busy() -> Self {
        Self {
            retry_after: Some(5),
            ..Self::new(
                StatusCode::SERVICE_UNAVAILABLE,
                "server_busy",
                "The server is busy converting other files.",
                "The file will start automatically when a slot frees up.",
            )
        }
    }

    pub fn auth_not_configured() -> Self {
        Self::new(
            StatusCode::SERVICE_UNAVAILABLE,
            "auth_not_configured",
            "Sign-in is not configured on this server yet.",
            "Contact the owner of PDF2MD.",
        )
    }

    pub fn not_found() -> Self {
        Self::new(
            StatusCode::NOT_FOUND,
            "not_found",
            "Not found.",
            "Check the address.",
        )
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        let body = json!({
            "error": { "code": self.code, "message": self.message, "hint": self.hint }
        });
        let mut res = (self.status, axum::Json(body)).into_response();
        let headers = res.headers_mut();
        headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
        if let Some(secs) = self.retry_after {
            headers.insert(header::RETRY_AFTER, HeaderValue::from(secs));
        }
        res
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn too_large_names_the_limit() {
        let e = ApiError::too_large(250);
        assert_eq!(
            e.message,
            "This PDF is larger than the 250 MB upload limit."
        );
        assert_eq!(e.status, StatusCode::PAYLOAD_TOO_LARGE);
    }

    #[test]
    fn retry_after_is_set_for_busy_answers() {
        assert_eq!(ApiError::too_many_requests().retry_after, Some(5));
        assert_eq!(ApiError::server_busy().retry_after, Some(5));
        let res = ApiError::server_busy().into_response();
        assert_eq!(res.headers()[header::RETRY_AFTER], "5");
        assert_eq!(res.status(), StatusCode::SERVICE_UNAVAILABLE);
    }
}
