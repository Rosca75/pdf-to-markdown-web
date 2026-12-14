//! Authentication: trusts App Service Easy Auth headers, and only when the
//! platform says Easy Auth is enabled. Fails closed otherwise.

use std::net::SocketAddr;

use axum::extract::{ConnectInfo, Request, State};
use axum::http::HeaderMap;
use axum::middleware::Next;
use axum::response::{IntoResponse, Response};
use base64::Engine as _;
use serde::Deserialize;

use crate::errors::ApiError;
use crate::AppState;

/// `PDF2MD_AUTH_MODE`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AuthMode {
    /// Final state: Easy Auth in front, principal headers required.
    EasyAuth,
    /// Interim (IP restrictions), local development and tests: no user.
    None,
}

impl AuthMode {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::EasyAuth => "easyauth",
            Self::None => "none",
        }
    }
}

/// The signed-in user, as reported by Easy Auth.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Principal {
    pub oid: String,
    pub name: String,
    pub upn: String,
}

#[derive(Deserialize)]
struct ClientPrincipal {
    #[serde(default)]
    claims: Vec<Claim>,
}

#[derive(Deserialize)]
struct Claim {
    typ: String,
    val: String,
}

fn header_str<'a>(headers: &'a HeaderMap, name: &str) -> Option<&'a str> {
    headers
        .get(name)
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

/// The `name` claim of the base64 `X-MS-CLIENT-PRINCIPAL` JSON, if any.
fn name_claim(encoded: &str) -> Option<String> {
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(encoded)
        .ok()?;
    let p: ClientPrincipal = serde_json::from_slice(&bytes).ok()?;
    p.claims
        .into_iter()
        .find(|c| c.typ == "name")
        .map(|c| c.val.trim().to_string())
        .filter(|v| !v.is_empty())
}

/// Read the principal from Easy Auth headers. Pure; never fails on garbage.
pub fn principal_from_headers(headers: &HeaderMap) -> Option<Principal> {
    let oid = header_str(headers, "x-ms-client-principal-id")?.to_string();
    let upn = header_str(headers, "x-ms-client-principal-name")
        .unwrap_or_default()
        .to_string();
    let name = header_str(headers, "x-ms-client-principal")
        .and_then(name_claim)
        .or_else(|| (!upn.is_empty()).then(|| upn.clone()))
        .unwrap_or_else(|| "Signed-in user".to_string());
    Some(Principal { oid, name, upn })
}

/// Middleware: enforces the auth mode on every path except `/healthz`.
pub async fn require_auth(State(state): State<AppState>, mut req: Request, next: Next) -> Response {
    if req.uri().path() == "/healthz" {
        return next.run(req).await;
    }
    match state.config.auth_mode {
        AuthMode::None => next.run(req).await,
        AuthMode::EasyAuth => {
            if !state.config.platform_auth.enabled() {
                return ApiError::auth_not_configured().into_response();
            }
            match principal_from_headers(req.headers()) {
                Some(p) => {
                    req.extensions_mut().insert(p);
                    next.run(req).await
                }
                None => ApiError::unauthenticated().into_response(),
            }
        }
    }
}

/// Key for per-user limits: the Entra object id, or the client IP in `none` mode.
pub fn user_key(req: &Request) -> String {
    if let Some(p) = req.extensions().get::<Principal>() {
        return format!("oid:{}", p.oid);
    }
    let ip = header_str(req.headers(), "x-client-ip")
        .map(str::to_string)
        .or_else(|| {
            req.extensions()
                .get::<ConnectInfo<SocketAddr>>()
                .map(|ci| ci.0.ip().to_string())
        })
        .unwrap_or_else(|| "unknown".to_string());
    format!("ip:{ip}")
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::http::HeaderValue;

    fn headers(pairs: &[(&'static str, &str)]) -> HeaderMap {
        let mut h = HeaderMap::new();
        for (k, v) in pairs {
            h.insert(*k, HeaderValue::from_str(v).unwrap());
        }
        h
    }

    fn b64(s: &str) -> String {
        base64::engine::general_purpose::STANDARD.encode(s)
    }

    #[test]
    fn realistic_principal_is_parsed() {
        let json = r#"{"auth_typ":"aad","claims":[
            {"typ":"aud","val":"00000000-0000-0000-0000-000000000000"},
            {"typ":"http://schemas.microsoft.com/identity/claims/objectidentifier","val":"11111111-1111-1111-1111-111111111111"},
            {"typ":"name","val":"Test User"},
            {"typ":"preferred_username","val":"test.user@example.com"}
        ],"name_typ":"http://schemas.xmlsoap.org/ws/2005/05/identity/claims/emailaddress","role_typ":"http://schemas.microsoft.com/ws/2008/06/identity/claims/role"}"#;
        let h = headers(&[
            (
                "x-ms-client-principal-id",
                "11111111-1111-1111-1111-111111111111",
            ),
            ("x-ms-client-principal-name", "test.user@example.com"),
            ("x-ms-client-principal-idp", "aad"),
            ("x-ms-client-principal", &b64(json)),
        ]);
        let p = principal_from_headers(&h).unwrap();
        assert_eq!(p.oid, "11111111-1111-1111-1111-111111111111");
        assert_eq!(p.name, "Test User");
        assert_eq!(p.upn, "test.user@example.com");
    }

    #[test]
    fn garbled_principal_falls_back_to_upn() {
        for bad in [
            "%%%not base64%%%",
            &b64("not json"),
            &b64(r#"{"claims":[]}"#),
        ] {
            let h = headers(&[
                ("x-ms-client-principal-id", "abc"),
                ("x-ms-client-principal-name", "a@example.com"),
                ("x-ms-client-principal", bad),
            ]);
            let p = principal_from_headers(&h).unwrap();
            assert_eq!(p.name, "a@example.com");
        }
    }

    #[test]
    fn missing_name_and_upn_falls_back_to_generic() {
        let h = headers(&[("x-ms-client-principal-id", "abc")]);
        let p = principal_from_headers(&h).unwrap();
        assert_eq!(p.name, "Signed-in user");
        assert_eq!(p.upn, "");
    }

    #[test]
    fn empty_or_missing_id_is_no_principal() {
        assert!(principal_from_headers(&headers(&[("x-ms-client-principal-id", "  ")])).is_none());
        assert!(
            principal_from_headers(&headers(&[("x-ms-client-principal-name", "a@b")])).is_none()
        );
    }
}
