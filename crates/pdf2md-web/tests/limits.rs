mod common;

use axum::http::StatusCode;
use common::*;
use pdf2md_web::Config;

#[tokio::test]
async fn per_user_limit_answers_429_with_retry_after() {
    let mut c = Config::for_tests(static_dir());
    c.max_per_user = 1;
    let (app, state) = fake_app(c, wait_for_cancel);
    let first = send(&app, pdf_request("203.0.113.1")).await;
    assert_eq!(first.status(), StatusCode::OK);

    let res = send(&app, pdf_request("203.0.113.1")).await;
    assert_eq!(res.status(), StatusCode::TOO_MANY_REQUESTS);
    assert_eq!(res.headers()["retry-after"], "5");
    assert_eq!(body_json(res).await["error"]["code"], "too_many_requests");

    // Another user is not affected.
    let other = send(&app, pdf_request("203.0.113.2")).await;
    assert_eq!(other.status(), StatusCode::OK);

    drop(first);
    drop(other);
    wait_for_idle(&state).await;
}

#[tokio::test]
async fn full_queue_answers_503_server_busy() {
    let mut c = Config::for_tests(static_dir());
    c.max_concurrent = 1;
    c.max_queued = 1;
    let (app, state) = fake_app(c, wait_for_cancel);

    // The first request takes the only slot...
    let mut running = EventReader::new(send(&app, pdf_request("203.0.113.1")).await);
    assert_eq!(running.next().await.unwrap()["type"], "accepted");
    assert_eq!(running.next().await.unwrap()["type"], "progress");
    // ...the second waits in the queue...
    let waiting = send(&app, pdf_request("203.0.113.2")).await;
    assert_eq!(waiting.status(), StatusCode::OK);
    // ...and the third finds the queue full.
    let res = send(&app, pdf_request("203.0.113.3")).await;
    assert_eq!(res.status(), StatusCode::SERVICE_UNAVAILABLE);
    assert_eq!(res.headers()["retry-after"], "5");
    assert_eq!(body_json(res).await["error"]["code"], "server_busy");

    drop(running);
    drop(waiting);
    wait_for_idle(&state).await;
}

#[tokio::test]
async fn counters_return_to_zero_after_completion() {
    let (app, state) = fake_app(Config::for_tests(static_dir()), |_, _, _, _| {
        Ok(converted("# Hi\n", 1))
    });
    let events = ndjson(send(&app, pdf_request("203.0.113.1")).await).await;
    assert_eq!(events.last().unwrap()["ok"], true);
    wait_for_idle(&state).await;
}

#[tokio::test]
async fn counters_return_to_zero_after_client_disconnect() {
    let (app, state) = fake_app(Config::for_tests(static_dir()), wait_for_cancel);
    let mut r = EventReader::new(send(&app, pdf_request("203.0.113.1")).await);
    assert_eq!(r.next().await.unwrap()["type"], "accepted");
    assert_eq!(r.next().await.unwrap()["type"], "progress");
    assert_eq!(state.admission.counts(), (0, 1, 1));
    drop(r);
    wait_for_idle(&state).await;
}

#[tokio::test]
async fn counters_return_to_zero_after_errors() {
    let (app, state) = fake_app(Config::for_tests(static_dir()), |_, _, _, _| {
        Err(pdf2md_engine::ConvertError::NotAPdf.into())
    });
    let events = ndjson(send(&app, pdf_request("203.0.113.1")).await).await;
    assert_eq!(events.last().unwrap()["error"]["code"], "not_a_pdf");
    wait_for_idle(&state).await;

    // A rejected upload (no file field) releases its ticket too.
    let res = send(
        &app,
        convert_request(multipart(&[Part::Text("password", "x")])),
    )
    .await;
    assert_eq!(res.status(), StatusCode::BAD_REQUEST);
    wait_for_idle(&state).await;
}

#[tokio::test]
async fn upload_memory_budget_answers_503_before_reading() {
    // Room for exactly one upload of up to 1000 bytes (plus multipart overhead).
    let mut c = Config::for_tests(static_dir());
    c.max_upload_bytes = 1000;
    c.max_buffered_bytes = 1000 + pdf2md_web::config::MULTIPART_OVERHEAD;
    let (app, state) = fake_app(c, wait_for_cancel);

    let mut first = EventReader::new(send(&app, pdf_request("203.0.113.1")).await);
    assert_eq!(first.next().await.unwrap()["type"], "accepted");
    assert!(state.admission.free_memory() < state.admission.memory_budget());

    // A request that declares more than the remaining budget is refused.
    let mut big = convert_request(multipart(&[Part::File("file", "a.pdf", &[b'x'; 900])]));
    big.headers_mut()
        .insert("x-client-ip", "203.0.113.2".parse().unwrap());
    big.headers_mut().insert(
        "content-length",
        (1000 + 1024 * 1024).to_string().parse().unwrap(),
    );
    let res = send(&app, big).await;
    assert_eq!(res.status(), StatusCode::SERVICE_UNAVAILABLE);
    assert_eq!(res.headers()["retry-after"], "5");
    assert_eq!(body_json(res).await["error"]["code"], "server_busy");

    drop(first);
    wait_for_idle(&state).await;
}
