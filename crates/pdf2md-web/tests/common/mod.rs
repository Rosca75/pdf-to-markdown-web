//! Shared helpers for the integration tests.
#![allow(dead_code)]

use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};

use axum::body::Body;
use axum::http::{Request, Response};
use axum::Router;
use http_body_util::BodyExt;
use tower::ServiceExt;

/// A fresh static dir with a minimal `index.html` and `assets/x.js`, so the
/// Rust tests never depend on `npm run build`.
pub fn static_dir() -> PathBuf {
    static N: AtomicUsize = AtomicUsize::new(0);
    let dir = std::env::temp_dir().join(format!(
        "pdf2md-web-test-{}-{}",
        std::process::id(),
        N.fetch_add(1, Ordering::Relaxed)
    ));
    std::fs::create_dir_all(dir.join("assets")).unwrap();
    std::fs::write(
        dir.join("index.html"),
        "<!doctype html><html><body><div id=\"app\"></div></body></html>",
    )
    .unwrap();
    std::fs::write(dir.join("assets/x.js"), "console.log('x');").unwrap();
    dir
}

pub fn corpus(name: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../tests/corpus")
        .join(name)
}

pub async fn send(app: &Router, req: Request<Body>) -> Response<Body> {
    app.clone().oneshot(req).await.unwrap()
}

pub fn get(path: &str) -> Request<Body> {
    Request::get(path).body(Body::empty()).unwrap()
}

pub async fn body_bytes(res: Response<Body>) -> Vec<u8> {
    res.into_body().collect().await.unwrap().to_bytes().to_vec()
}

pub async fn body_json(res: Response<Body>) -> serde_json::Value {
    serde_json::from_slice(&body_bytes(res).await).unwrap()
}

pub const BOUNDARY: &str = "----pdf2mdtestboundary7MA4YWxkTrZu0gW";

/// One part of a multipart body.
pub enum Part<'a> {
    File(&'a str, &'a str, &'a [u8]),
    Text(&'a str, &'a str),
}

pub fn multipart(parts: &[Part]) -> Vec<u8> {
    let mut out = Vec::new();
    for p in parts {
        out.extend_from_slice(format!("--{BOUNDARY}\r\n").as_bytes());
        match p {
            Part::File(field, filename, data) => {
                out.extend_from_slice(
                    format!(
                        "Content-Disposition: form-data; name=\"{field}\"; filename=\"{filename}\"\r\nContent-Type: application/pdf\r\n\r\n"
                    )
                    .as_bytes(),
                );
                out.extend_from_slice(data);
            }
            Part::Text(field, value) => {
                out.extend_from_slice(
                    format!("Content-Disposition: form-data; name=\"{field}\"\r\n\r\n{value}")
                        .as_bytes(),
                );
            }
        }
        out.extend_from_slice(b"\r\n");
    }
    out.extend_from_slice(format!("--{BOUNDARY}--\r\n").as_bytes());
    out
}

pub fn convert_request(body: Vec<u8>) -> Request<Body> {
    Request::post("/api/convert")
        .header(
            "content-type",
            format!("multipart/form-data; boundary={BOUNDARY}"),
        )
        .header("content-length", body.len())
        .header("x-requested-with", "XMLHttpRequest")
        .body(Body::from(body))
        .unwrap()
}

/// Parse a whole NDJSON body into events.
pub async fn ndjson(res: Response<Body>) -> Vec<serde_json::Value> {
    let bytes = body_bytes(res).await;
    String::from_utf8(bytes)
        .unwrap()
        .lines()
        .filter(|l| !l.is_empty())
        .map(|l| serde_json::from_str(l).unwrap())
        .collect()
}

/// Reads NDJSON events one at a time from a streaming response body.
pub struct EventReader {
    body: Body,
    buf: Vec<u8>,
}

impl EventReader {
    pub fn new(res: Response<Body>) -> Self {
        Self {
            body: res.into_body(),
            buf: Vec::new(),
        }
    }

    /// The next event, or `None` at end of stream.
    pub async fn next(&mut self) -> Option<serde_json::Value> {
        loop {
            if let Some(i) = self.buf.iter().position(|b| *b == b'\n') {
                let line: Vec<u8> = self.buf.drain(..=i).collect();
                return Some(serde_json::from_slice(&line[..line.len() - 1]).unwrap());
            }
            match self.body.frame().await {
                Some(Ok(frame)) => {
                    if let Ok(data) = frame.into_data() {
                        self.buf.extend_from_slice(&data);
                    }
                }
                Some(Err(e)) => panic!("body error: {e}"),
                None => return None,
            }
        }
    }

    pub async fn rest(&mut self) -> Vec<serde_json::Value> {
        let mut out = Vec::new();
        while let Some(e) = self.next().await {
            out.push(e);
        }
        out
    }
}

type FakeFn = dyn Fn(
        Vec<u8>,
        Option<String>,
        &(dyn Fn(pdf2md_engine::Progress) + Sync),
        &pdf2md_engine::CancelToken,
    ) -> Result<pdf2md_web::converter::Converted, pdf2md_web::converter::Failure>
    + Send
    + Sync;

/// A converter whose behaviour is a closure.
pub struct FakeConverter(pub Box<FakeFn>);

impl pdf2md_web::converter::Converter for FakeConverter {
    fn convert(
        &self,
        bytes: Vec<u8>,
        password: Option<String>,
        progress: &(dyn Fn(pdf2md_engine::Progress) + Sync),
        cancel: &pdf2md_engine::CancelToken,
    ) -> Result<pdf2md_web::converter::Converted, pdf2md_web::converter::Failure> {
        (self.0)(bytes, password, progress, cancel)
    }
}

pub fn converted(md: &str, pages: usize) -> pdf2md_web::converter::Converted {
    pdf2md_web::converter::Converted {
        markdown: md.to_string(),
        pages,
        warnings: vec![],
    }
}

/// A fake that waits until cancelled (or `max` elapses), then reports `Cancelled`.
pub fn wait_for_cancel(
    _bytes: Vec<u8>,
    _password: Option<String>,
    _progress: &(dyn Fn(pdf2md_engine::Progress) + Sync),
    cancel: &pdf2md_engine::CancelToken,
) -> Result<pdf2md_web::converter::Converted, pdf2md_web::converter::Failure> {
    let start = std::time::Instant::now();
    while !cancel.is_cancelled() && start.elapsed() < std::time::Duration::from_secs(30) {
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
    Err(pdf2md_engine::ConvertError::Cancelled.into())
}

pub fn fake_app(
    config: pdf2md_web::Config,
    f: impl Fn(
            Vec<u8>,
            Option<String>,
            &(dyn Fn(pdf2md_engine::Progress) + Sync),
            &pdf2md_engine::CancelToken,
        ) -> Result<pdf2md_web::converter::Converted, pdf2md_web::converter::Failure>
        + Send
        + Sync
        + 'static,
) -> (Router, pdf2md_web::AppState) {
    let state = pdf2md_web::AppState::with_converter(
        config,
        std::sync::Arc::new(FakeConverter(Box::new(f))),
    );
    (pdf2md_web::app(state.clone()), state)
}

pub fn pdf_request(ip: &str) -> Request<Body> {
    let mut req = convert_request(multipart(&[Part::File("file", "a.pdf", b"%PDF-1.4 fake")]));
    req.headers_mut().insert("x-client-ip", ip.parse().unwrap());
    req
}

/// Poll until the admission counters return to zero (the producer finishes
/// shortly after the stream ends).
pub async fn wait_for_idle(state: &pdf2md_web::AppState) {
    for _ in 0..200 {
        if state.admission.counts() == (0, 0, 0)
            && state.admission.free_slots() == state.config.max_concurrent
            && state.admission.free_memory() == state.admission.memory_budget()
        {
            return;
        }
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    panic!(
        "admission did not return to idle: {:?}, free slots {}, free memory {}",
        state.admission.counts(),
        state.admission.free_slots(),
        state.admission.free_memory()
    );
}
