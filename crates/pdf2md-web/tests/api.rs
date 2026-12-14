//! The real engine behind the HTTP API, on corpus files.
mod common;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use common::*;
use pdf2md_web::{app, AppState, Config};

fn router() -> axum::Router {
    app(AppState::new(Config::for_tests(static_dir())))
}

async fn convert(app: &axum::Router, file: &str, password: Option<&str>) -> serde_json::Value {
    let data = std::fs::read(corpus(file)).unwrap();
    let mut parts = vec![Part::File("file", file, &data)];
    if let Some(p) = password {
        parts.push(Part::Text("password", p));
    }
    let res = send(app, convert_request(multipart(&parts))).await;
    assert_eq!(res.status(), StatusCode::OK);
    assert_eq!(
        res.headers()["content-type"],
        "application/x-ndjson; charset=utf-8"
    );
    assert_eq!(res.headers()["cache-control"], "no-store");
    assert_eq!(res.headers()["x-accel-buffering"], "no");
    let events = ndjson(res).await;
    assert_eq!(events[0]["type"], "accepted");
    assert_eq!(events[0]["bytes"], data.len());
    events.last().unwrap().clone()
}

#[tokio::test(flavor = "multi_thread")]
async fn converts_a_real_pdf() {
    let done = convert(&router(), "basic_structure.pdf", None).await;
    assert_eq!(done["type"], "done");
    assert_eq!(done["ok"], true, "{done}");
    assert!(done["markdown"]
        .as_str()
        .unwrap()
        .contains("# Annual Report"));
    assert!(done["pages"].as_u64().unwrap() >= 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn encrypted_pdf_needs_the_right_password() {
    let app = router();
    let done = convert(&app, "encrypted_user_password.pdf", None).await;
    assert_eq!(done["error"]["code"], "password_required");
    let done = convert(&app, "encrypted_user_password.pdf", Some("wrong")).await;
    assert_eq!(done["error"]["code"], "wrong_password");
    let done = convert(&app, "encrypted_user_password.pdf", Some("secret")).await;
    assert_eq!(done["ok"], true, "{done}");
    assert!(done["markdown"]
        .as_str()
        .unwrap()
        .contains("Protected Document"));
}

#[tokio::test(flavor = "multi_thread")]
async fn not_a_pdf_is_reported() {
    let done = convert(&router(), "not_a_pdf.pdf", None).await;
    assert_eq!(done["ok"], false);
    assert_eq!(done["error"]["code"], "not_a_pdf");
}

#[tokio::test]
async fn body_over_the_cap_is_413() {
    let mut c = Config::for_tests(static_dir());
    c.max_upload_bytes = 1000;
    let app = app(AppState::new(c));
    let body = multipart(&[Part::File("file", "a.pdf", &[b'x'; 1001])]);
    let res = send(&app, convert_request(body)).await;
    assert_eq!(res.status(), StatusCode::PAYLOAD_TOO_LARGE);
    let v = body_json(res).await;
    assert_eq!(v["error"]["code"], "too_large");
    assert_eq!(
        v["error"]["message"],
        "This PDF is larger than the 0 MB upload limit."
    );

    // A declared length far beyond the cap is refused before reading.
    let req = Request::post("/api/convert")
        .header(
            "content-type",
            format!("multipart/form-data; boundary={BOUNDARY}"),
        )
        .header("content-length", 10_000_000)
        .body(Body::empty())
        .unwrap();
    let res = send(&app, req).await;
    assert_eq!(res.status(), StatusCode::PAYLOAD_TOO_LARGE);
}

#[tokio::test]
async fn missing_or_duplicate_file_is_400() {
    let app = router();
    let res = send(
        &app,
        convert_request(multipart(&[Part::Text("password", "x")])),
    )
    .await;
    assert_eq!(res.status(), StatusCode::BAD_REQUEST);
    assert_eq!(body_json(res).await["error"]["code"], "bad_request");

    let two = multipart(&[
        Part::File("file", "a.pdf", b"%PDF"),
        Part::File("file", "b.pdf", b"%PDF"),
    ]);
    let res = send(&app, convert_request(two)).await;
    assert_eq!(res.status(), StatusCode::BAD_REQUEST);

    let unknown = multipart(&[
        Part::File("file", "a.pdf", b"%PDF"),
        Part::Text("other", "x"),
    ]);
    assert_eq!(
        send(&app, convert_request(unknown)).await.status(),
        StatusCode::BAD_REQUEST
    );
}

#[tokio::test]
async fn non_multipart_is_415() {
    let req = Request::post("/api/convert")
        .header("content-type", "application/pdf")
        .body(Body::from("%PDF-1.4"))
        .unwrap();
    let res = send(&router(), req).await;
    assert_eq!(res.status(), StatusCode::UNSUPPORTED_MEDIA_TYPE);
    assert_eq!(
        body_json(res).await["error"]["code"],
        "unsupported_media_type"
    );
}
