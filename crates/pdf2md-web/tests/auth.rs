mod common;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use base64::Engine as _;
use common::*;
use pdf2md_web::auth::AuthMode;
use pdf2md_web::config::PlatformAuth;
use pdf2md_web::{app, AppState, Config};

fn router(mode: AuthMode, platform: bool) -> axum::Router {
    let mut c = Config::for_tests(static_dir());
    c.auth_mode = mode;
    c.platform_auth = PlatformAuth::Fixed(platform);
    app(AppState::new(c))
}

fn principal_b64() -> String {
    base64::engine::general_purpose::STANDARD.encode(
        r#"{"auth_typ":"aad","claims":[{"typ":"name","val":"Test User"}],"name_typ":"name","role_typ":"roles"}"#,
    )
}

fn me_with_principal() -> Request<Body> {
    Request::get("/api/me")
        .header(
            "x-ms-client-principal-id",
            "11111111-1111-1111-1111-111111111111",
        )
        .header("x-ms-client-principal-name", "test.user@example.com")
        .header("x-ms-client-principal", principal_b64())
        .body(Body::empty())
        .unwrap()
}

#[tokio::test]
async fn easyauth_without_platform_auth_fails_closed() {
    let app = router(AuthMode::EasyAuth, false);
    let res = send(&app, me_with_principal()).await;
    assert_eq!(res.status(), StatusCode::SERVICE_UNAVAILABLE);
    assert_eq!(body_json(res).await["error"]["code"], "auth_not_configured");
    // The UI itself is not served either.
    assert_eq!(
        send(&app, get("/")).await.status(),
        StatusCode::SERVICE_UNAVAILABLE
    );
    // Health stays reachable for the platform's health check.
    let res = send(&app, get("/healthz")).await;
    assert_eq!(res.status(), StatusCode::OK);
    assert_eq!(body_json(res).await["status"], "ok");
}

#[tokio::test]
async fn easyauth_without_principal_is_401() {
    let app = router(AuthMode::EasyAuth, true);
    let res = send(&app, get("/api/me")).await;
    assert_eq!(res.status(), StatusCode::UNAUTHORIZED);
    assert_eq!(body_json(res).await["error"]["code"], "unauthenticated");
    assert_eq!(
        send(&app, get("/")).await.status(),
        StatusCode::UNAUTHORIZED
    );
}

#[tokio::test]
async fn easyauth_with_principal_echoes_the_user() {
    let app = router(AuthMode::EasyAuth, true);
    let res = send(&app, me_with_principal()).await;
    assert_eq!(res.status(), StatusCode::OK);
    assert_eq!(res.headers()["cache-control"], "no-store");
    let v = body_json(res).await;
    assert_eq!(v["authMode"], "easyauth");
    assert_eq!(v["user"]["name"], "Test User");
    assert_eq!(v["user"]["upn"], "test.user@example.com");
    assert_eq!(v["signOutUrl"], "/.auth/logout");
    assert_eq!(v["limits"]["maxUploadBytes"], 262_144_000);
    assert_eq!(v["limits"]["maxParallelUploads"], 2);
    assert_eq!(v["limits"]["convertTimeoutSecs"], 300);
    assert_eq!(v["version"], env!("CARGO_PKG_VERSION"));
}

#[tokio::test]
async fn none_mode_ignores_spoofed_principal_headers() {
    let app = router(AuthMode::None, true);
    let res = send(&app, me_with_principal()).await;
    assert_eq!(res.status(), StatusCode::OK);
    let v = body_json(res).await;
    assert_eq!(v["authMode"], "none");
    assert!(v["user"].is_null());
    assert!(v["signOutUrl"].is_null());
}

#[tokio::test]
async fn max_parallel_uploads_never_exceeds_per_user_limit() {
    let mut c = Config::for_tests(static_dir());
    c.max_per_user = 1;
    let app = app(AppState::new(c));
    let v = body_json(send(&app, get("/api/me")).await).await;
    assert_eq!(v["limits"]["maxParallelUploads"], 1);
}
