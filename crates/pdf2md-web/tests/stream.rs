mod common;

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use common::*;
use pdf2md_engine::Progress;
use pdf2md_web::Config;

#[tokio::test]
async fn events_arrive_in_order() {
    let (app, state) = fake_app(Config::for_tests(static_dir()), |bytes, _, progress, _| {
        for done in 1..=3 {
            progress(Progress { done, total: 3 });
            std::thread::sleep(Duration::from_millis(60));
        }
        Ok(converted(&format!("{} bytes\n", bytes.len()), 3))
    });
    let events = ndjson(send(&app, pdf_request("203.0.113.1")).await).await;
    let types: Vec<&str> = events.iter().map(|e| e["type"].as_str().unwrap()).collect();
    assert_eq!(types.first(), Some(&"accepted"));
    assert_eq!(events[0]["bytes"], 13);
    assert_eq!(
        events[1],
        serde_json::json!({"type":"progress","done":0,"total":0})
    );
    assert_eq!(types.last(), Some(&"done"));
    assert!(types[2..types.len() - 1].iter().all(|t| *t == "progress"));
    // The final progress (done == total) is always forwarded before done.
    let last_progress = &events[events.len() - 2];
    assert_eq!(last_progress["done"], 3);
    assert_eq!(last_progress["total"], 3);
    let done = events.last().unwrap();
    assert_eq!(done["ok"], true);
    assert_eq!(done["pages"], 3);
    assert_eq!(done["markdown"], "13 bytes\n");
    assert_eq!(done["warnings"], serde_json::json!([]));
    wait_for_idle(&state).await;
}

#[tokio::test]
async fn password_reaches_the_converter() {
    let (app, _state) = fake_app(Config::for_tests(static_dir()), |_, password, _, _| {
        Ok(converted(&format!("{password:?}"), 1))
    });
    let req = convert_request(multipart(&[
        Part::Text("password", "s3cret"),
        Part::File("file", "a.pdf", b"%PDF"),
    ]));
    let events = ndjson(send(&app, req).await).await;
    assert_eq!(events.last().unwrap()["markdown"], "Some(\"s3cret\")");

    // An empty password counts as absent.
    let req = convert_request(multipart(&[
        Part::File("file", "a.pdf", b"%PDF"),
        Part::Text("password", ""),
    ]));
    let events = ndjson(send(&app, req).await).await;
    assert_eq!(events.last().unwrap()["markdown"], "None");
}

#[tokio::test(start_paused = true)]
async fn pings_while_waiting_for_a_slot() {
    let mut c = Config::for_tests(static_dir());
    c.max_concurrent = 1;
    let (app, state) = fake_app(c, |_, _, _, _| Ok(converted("ok\n", 1)));

    // Hold the only slot directly.
    let mut holder = state.admission.admit("holder").unwrap();
    let permit = state.admission.slot(&mut holder).await;

    let mut r = EventReader::new(send(&app, pdf_request("203.0.113.1")).await);
    assert_eq!(r.next().await.unwrap()["type"], "accepted");
    let before = tokio::time::Instant::now();
    assert_eq!(r.next().await.unwrap()["type"], "ping");
    assert_eq!(r.next().await.unwrap()["type"], "ping");
    assert!(before.elapsed() >= Duration::from_secs(20));

    drop(permit);
    drop(holder);
    let rest = r.rest().await;
    assert_eq!(
        rest[0],
        serde_json::json!({"type":"progress","done":0,"total":0})
    );
    assert_eq!(rest.last().unwrap()["ok"], true);
}

#[tokio::test]
async fn timeout_stops_the_run() {
    let mut c = Config::for_tests(static_dir());
    c.convert_timeout_secs = 1;
    let (app, state) = fake_app(c, wait_for_cancel);
    let started = Instant::now();
    let events = ndjson(send(&app, pdf_request("203.0.113.1")).await).await;
    assert!(started.elapsed() < Duration::from_secs(10));
    let done = events.last().unwrap();
    assert_eq!(done["type"], "done");
    assert_eq!(done["ok"], false);
    assert_eq!(done["error"]["code"], "timeout");
    assert_eq!(
        done["error"]["message"],
        "Converting this PDF took longer than 1 minutes and was stopped."
    );
    assert_eq!(
        done["error"]["hint"],
        "Split the PDF into smaller parts and add them again."
    );
    assert_eq!(events.iter().filter(|e| e["type"] == "done").count(), 1);
    wait_for_idle(&state).await;
}

#[tokio::test]
async fn dropping_the_body_cancels_the_converter() {
    let saw_cancel = Arc::new(AtomicBool::new(false));
    let flag = saw_cancel.clone();
    let (app, state) = fake_app(Config::for_tests(static_dir()), move |a, b, c, cancel| {
        let r = wait_for_cancel(a, b, c, cancel);
        flag.store(cancel.is_cancelled(), Ordering::SeqCst);
        r
    });
    let mut r = EventReader::new(send(&app, pdf_request("203.0.113.1")).await);
    assert_eq!(r.next().await.unwrap()["type"], "accepted");
    assert_eq!(r.next().await.unwrap()["type"], "progress");
    let dropped = Instant::now();
    drop(r);
    while !saw_cancel.load(Ordering::SeqCst) {
        assert!(
            dropped.elapsed() < Duration::from_secs(1),
            "cancel not observed within 1 s"
        );
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    wait_for_idle(&state).await;
}

#[tokio::test]
async fn panicking_converter_reports_internal() {
    let (app, state) = fake_app(Config::for_tests(static_dir()), |_, _, _, _| {
        panic!("fake converter exploded")
    });
    let events = ndjson(send(&app, pdf_request("203.0.113.1")).await).await;
    let done = events.last().unwrap();
    assert_eq!(done["ok"], false);
    assert_eq!(done["error"]["code"], "internal");
    assert!(done["error"]["message"]
        .as_str()
        .unwrap()
        .contains("fake converter exploded"));
    wait_for_idle(&state).await;
}
