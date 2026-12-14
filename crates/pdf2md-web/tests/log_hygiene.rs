//! Logs never contain file names, passwords or document content (docs/security.md).
mod common;

use std::io::Write;
use std::sync::{Arc, Mutex};

use common::*;
use pdf2md_web::{app, AppState, Config};

#[derive(Clone, Default)]
struct Captured(Arc<Mutex<Vec<u8>>>);

impl Write for Captured {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0.lock().unwrap().extend_from_slice(buf);
        Ok(buf.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn logs_hold_no_names_passwords_or_content() {
    let captured = Captured::default();
    let writer = captured.clone();
    tracing_subscriber::fmt()
        .json()
        .with_current_span(true)
        .with_env_filter(pdf2md_web::log_filter("trace"))
        .with_writer(move || writer.clone())
        .init();

    let app = app(AppState::new(Config::for_tests(static_dir())));
    let name = "Confidential-Merger-Plan-7731.pdf";
    let password = "Zebra-Horse-Battery-9431";

    let data = std::fs::read(corpus("encrypted_user_password.pdf")).unwrap();
    let body = multipart(&[
        Part::File("file", name, &data),
        Part::Text("password", password),
    ]);
    let events = ndjson(send(&app, convert_request(body)).await).await;
    assert_eq!(events.last().unwrap()["error"]["code"], "wrong_password");

    let data = std::fs::read(corpus("basic_structure.pdf")).unwrap();
    let body = multipart(&[Part::File("file", name, &data)]);
    let events = ndjson(send(&app, convert_request(body)).await).await;
    assert_eq!(events.last().unwrap()["ok"], true);

    // Let the producers write their summary lines.
    tokio::time::sleep(std::time::Duration::from_millis(200)).await;
    let logs = String::from_utf8(captured.0.lock().unwrap().clone()).unwrap();
    assert!(
        logs.contains("\"conversion\""),
        "summary lines are logged: {logs}"
    );
    assert!(logs.contains("wrong_password"));
    for forbidden in [
        name,
        "Confidential-Merger",
        password,
        "Zebra-Horse",
        "Annual Report",
        "Market overview",
    ] {
        assert!(
            !logs.contains(forbidden),
            "logs leaked {forbidden:?}: {logs}"
        );
    }
}
