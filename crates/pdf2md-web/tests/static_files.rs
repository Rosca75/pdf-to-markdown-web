mod common;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use common::*;
use pdf2md_web::security::HEADERS;
use pdf2md_web::{app, AppState, Config};

fn router() -> axum::Router {
    app(AppState::new(Config::for_tests(static_dir())))
}

fn assert_security_headers(res: &axum::http::Response<Body>) {
    for (name, value) in HEADERS {
        assert_eq!(
            res.headers().get(name).map(|v| v.to_str().unwrap()),
            Some(value),
            "{name} on {}",
            res.status()
        );
    }
    assert!(res.headers().contains_key("x-request-id"));
}

#[tokio::test]
async fn root_serves_index_without_caching() {
    let app = router();
    for path in ["/", "/index.html"] {
        let res = send(&app, get(path)).await;
        assert_eq!(res.status(), StatusCode::OK, "{path}");
        assert_eq!(res.headers()["cache-control"], "no-cache");
        assert_security_headers(&res);
        let body = String::from_utf8(body_bytes(res).await).unwrap();
        assert!(body.contains("<div id=\"app\">"));
    }
}

#[tokio::test]
async fn assets_are_immutable() {
    let res = send(&router(), get("/assets/x.js")).await;
    assert_eq!(res.status(), StatusCode::OK);
    assert_eq!(
        res.headers()["cache-control"],
        "public, max-age=31536000, immutable"
    );
    assert_security_headers(&res);
}

#[tokio::test]
async fn unknown_paths_are_404() {
    let app = router();
    let res = send(&app, get("/nope.txt")).await;
    assert_eq!(res.status(), StatusCode::NOT_FOUND);
    assert_security_headers(&res);
    assert!(res.headers()["content-type"]
        .to_str()
        .unwrap()
        .starts_with("text/plain"));

    let res = send(&app, get("/api/nope")).await;
    assert_eq!(res.status(), StatusCode::NOT_FOUND);
    assert_security_headers(&res);
    assert_eq!(body_json(res).await["error"]["code"], "not_found");
}

#[tokio::test]
async fn health_and_api_carry_security_headers() {
    let app = router();
    let res = send(&app, get("/healthz")).await;
    assert_eq!(res.status(), StatusCode::OK);
    assert_eq!(res.headers()["cache-control"], "no-store");
    assert_security_headers(&res);
    let v = body_json(res).await;
    assert_eq!(v["version"], env!("CARGO_PKG_VERSION"));
    assert!(v["commit"].is_string());

    let res = send(&app, get("/api/me")).await;
    assert_security_headers(&res);
}

#[tokio::test]
async fn request_id_is_propagated() {
    let req = Request::get("/healthz")
        .header("x-request-id", "abc-123")
        .body(Body::empty())
        .unwrap();
    let res = send(&router(), req).await;
    assert_eq!(res.headers()["x-request-id"], "abc-123");
}
