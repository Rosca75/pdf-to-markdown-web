//! `POST /api/convert`: one multipart PDF in, an NDJSON event stream out.
//!
//! The upload is held in memory only for the duration of the request; the
//! Markdown goes back in the terminal `done` event and is then forgotten.

use std::convert::Infallible;
use std::panic::{self, AssertUnwindSafe};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use axum::body::{Body, Bytes};
use axum::extract::{FromRequest, Multipart, Request, State};
use axum::http::{header, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use futures_util::StreamExt;
use pdf2md_engine::{CancelToken, Progress};
use serde::Serialize;
use sha2::{Digest, Sha256};
use tokio::sync::{mpsc, watch};
use tokio_stream::wrappers::ReceiverStream;

use crate::auth::user_key;
use crate::converter::{Converted, Failure};
use crate::errors::ApiError;
use crate::limits::{MemoryReservation, Ticket};
use crate::AppState;

pub use crate::config::MULTIPART_OVERHEAD;
/// Keep-alive line while waiting or converting quietly.
pub const PING_INTERVAL: Duration = Duration::from_secs(10);
/// Minimum spacing between progress events for one file (about 20 per second).
pub const PROGRESS_INTERVAL: Duration = Duration::from_millis(50);
/// Longest accepted password, in bytes.
pub const MAX_PASSWORD_BYTES: usize = 1024;

/// One line of the NDJSON stream.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum Event {
    Accepted {
        bytes: u64,
    },
    Progress {
        done: usize,
        total: usize,
    },
    Ping,
    Done {
        ok: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        pages: Option<usize>,
        #[serde(skip_serializing_if = "Option::is_none")]
        warnings: Option<Vec<String>>,
        #[serde(skip_serializing_if = "Option::is_none")]
        markdown: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        error: Option<Failure>,
    },
}

impl Event {
    fn ok(c: Converted) -> Self {
        Self::Done {
            ok: true,
            pages: Some(c.pages),
            warnings: Some(c.warnings),
            markdown: Some(c.markdown),
            error: None,
        }
    }

    fn failed(f: Failure) -> Self {
        Self::Done {
            ok: false,
            pages: None,
            warnings: None,
            markdown: None,
            error: Some(f),
        }
    }
}

/// The `done` error for a run stopped by `PDF2MD_CONVERT_TIMEOUT_SECS`.
pub fn timeout_failure(timeout_secs: u64) -> Failure {
    Failure {
        code: "timeout".to_string(),
        message: format!(
            "Converting this PDF took longer than {} minutes and was stopped.",
            timeout_secs.div_ceil(60)
        ),
        hint: "Split the PDF into smaller parts and add them again.".to_string(),
    }
}

/// First 12 hex characters of SHA-256: identifies a user in logs without naming them.
pub fn hash_key(key: &str) -> String {
    Sha256::digest(key.as_bytes())
        .iter()
        .take(6)
        .map(|b| format!("{b:02x}"))
        .collect()
}

fn is_multipart(req: &Request) -> bool {
    req.headers()
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .map(|v| {
            v.split(';')
                .next()
                .unwrap_or("")
                .trim()
                .eq_ignore_ascii_case("multipart/form-data")
        })
        .unwrap_or(false)
}

fn content_length(req: &Request) -> Option<u64> {
    req.headers()
        .get(header::CONTENT_LENGTH)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.trim().parse().ok())
}

pub async fn convert(State(state): State<AppState>, req: Request) -> Response {
    match accept(state, req).await {
        Ok(res) => res,
        Err(e) => e.into_response(),
    }
}

struct Upload {
    bytes: Vec<u8>,
    password: Option<String>,
}

async fn accept(state: AppState, req: Request) -> Result<Response, ApiError> {
    let cap = state.config.max_upload_bytes;
    let too_large = || ApiError::too_large(state.config.max_upload_mb());

    if !is_multipart(&req) {
        return Err(ApiError::unsupported_media_type());
    }
    if content_length(&req).is_some_and(|n| n > cap + MULTIPART_OVERHEAD) {
        return Err(too_large());
    }

    let key = user_key(&req);
    let ticket = state.admission.admit(&key)?;
    // Reserve the upload's memory before reading it, so queued uploads can
    // never hold more than PDF2MD_MAX_BUFFERED_BYTES in total. Browsers always
    // send Content-Length for a FormData upload; without one, assume the cap.
    let reserve = content_length(&req)
        .unwrap_or(cap + MULTIPART_OVERHEAD)
        .min(cap + MULTIPART_OVERHEAD);
    let memory = state.admission.reserve_memory(reserve)?;
    let request_id = req
        .headers()
        .get("x-request-id")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .to_string();
    let started = Instant::now();

    let upload = read_upload(&state, req, cap).await.map_err(|e| {
        if e.code == "too_large" {
            too_large()
        } else {
            e
        }
    })?;

    let (tx, rx) = mpsc::channel::<Bytes>(16);
    let job = Job {
        state: state.clone(),
        upload,
        tx,
        _memory: memory,
    };
    let user = hash_key(&key);
    tokio::spawn(async move {
        let bytes = job.upload.bytes.len();
        let (outcome, pages) = job.run(ticket).await;
        tracing::info!(
            request_id = %request_id,
            user = %user,
            bytes = bytes as u64,
            pages = pages.unwrap_or(0) as u64,
            duration_ms = started.elapsed().as_millis() as u64,
            outcome = %outcome,
            "conversion"
        );
    });

    let body = Body::from_stream(ReceiverStream::new(rx).map(Ok::<_, Infallible>));
    let mut res = (StatusCode::OK, body).into_response();
    let h = res.headers_mut();
    h.insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/x-ndjson; charset=utf-8"),
    );
    h.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    h.insert("x-accel-buffering", HeaderValue::from_static("no"));
    Ok(res)
}

/// Read exactly one `file` field and an optional `password` field.
/// The file name and the password are never logged.
async fn read_upload(state: &AppState, req: Request, cap: u64) -> Result<Upload, ApiError> {
    let mut mp = Multipart::from_request(req, state)
        .await
        .map_err(|_| ApiError::unsupported_media_type())?;
    let mp_err = |e: axum::extract::multipart::MultipartError| {
        if e.status() == StatusCode::PAYLOAD_TOO_LARGE {
            ApiError::too_large(0)
        } else {
            ApiError::bad_request()
        }
    };

    let mut file: Option<Vec<u8>> = None;
    let mut password: Option<Option<String>> = None;
    while let Some(mut field) = mp.next_field().await.map_err(mp_err)? {
        match field.name() {
            Some("file") => {
                if file.is_some() {
                    return Err(ApiError::bad_request());
                }
                let mut buf = Vec::new();
                while let Some(chunk) = field.chunk().await.map_err(mp_err)? {
                    if (buf.len() + chunk.len()) as u64 > cap {
                        return Err(ApiError::too_large(0));
                    }
                    buf.extend_from_slice(&chunk);
                }
                file = Some(buf);
            }
            Some("password") => {
                if password.is_some() {
                    return Err(ApiError::bad_request());
                }
                let mut buf = Vec::new();
                while let Some(chunk) = field.chunk().await.map_err(mp_err)? {
                    if buf.len() + chunk.len() > MAX_PASSWORD_BYTES {
                        return Err(ApiError::bad_request());
                    }
                    buf.extend_from_slice(&chunk);
                }
                let text = String::from_utf8(buf).map_err(|_| ApiError::bad_request())?;
                password = Some((!text.is_empty()).then_some(text));
            }
            _ => return Err(ApiError::bad_request()),
        }
    }
    match file {
        Some(bytes) => Ok(Upload {
            bytes,
            password: password.flatten(),
        }),
        None => Err(ApiError::bad_request()),
    }
}

/// The producer side of one stream. Owns everything; dropping it forgets the upload.
struct Job {
    state: AppState,
    upload: Upload,
    tx: mpsc::Sender<Bytes>,
    /// Upload memory reservation, held until the job (and the upload) is dropped.
    _memory: MemoryReservation,
}

/// The client went away (the response body was dropped).
struct Gone;

impl Job {
    async fn send(&self, ev: &Event) -> Result<(), Gone> {
        let mut line = serde_json::to_vec(ev).expect("events always serialise");
        line.push(b'\n');
        self.tx.send(Bytes::from(line)).await.map_err(|_| Gone)
    }

    /// Run to completion; returns the outcome code and page count for the log.
    async fn run(mut self, mut ticket: Ticket) -> (String, Option<usize>) {
        let size = self.upload.bytes.len() as u64;
        if self.send(&Event::Accepted { bytes: size }).await.is_err() {
            return ("client_gone".into(), None);
        }

        // Wait for a conversion slot, pinging so proxies keep the stream open.
        let admission = self.state.admission.clone();
        let tx = self.tx.clone();
        let permit = {
            let slot = admission.slot(&mut ticket);
            tokio::pin!(slot);
            let mut ping = ping_interval();
            loop {
                tokio::select! {
                    permit = &mut slot => break permit,
                    _ = tx.closed() => return ("client_gone".into(), None),
                    _ = ping.tick() => {
                        if self.send(&Event::Ping).await.is_err() {
                            return ("client_gone".into(), None);
                        }
                    }
                }
            }
        };
        // Left the queue: total unknown until page 1 (same signal as the desktop app).
        if self
            .send(&Event::Progress { done: 0, total: 0 })
            .await
            .is_err()
        {
            return ("client_gone".into(), None);
        }

        let outcome = self.convert().await;
        drop(permit);
        drop(ticket);
        outcome
    }

    async fn convert(&mut self) -> (String, Option<usize>) {
        let cancel = CancelToken::new();
        let (ptx, mut prx) = watch::channel(Progress { done: 0, total: 0 });
        let converter = self.state.converter.clone();
        let bytes = std::mem::take(&mut self.upload.bytes);
        let password = self.upload.password.take();
        let token = cancel.clone();
        let mut job = tokio::task::spawn_blocking(move || {
            let last_sent = Mutex::new(None::<Instant>);
            let progress = |p: Progress| {
                if token.is_cancelled() {
                    return;
                }
                let mut last = last_sent.lock().unwrap_or_else(|e| e.into_inner());
                let due =
                    p.done >= p.total || last.is_none_or(|t| t.elapsed() >= PROGRESS_INTERVAL);
                if due {
                    *last = Some(Instant::now());
                    drop(last);
                    ptx.send_replace(p);
                }
            };
            panic::catch_unwind(AssertUnwindSafe(|| {
                converter.convert(bytes, password, &progress, &token)
            }))
            .unwrap_or_else(|payload| Err(Failure::from_panic(payload.as_ref())))
        });

        let timeout_secs = self.state.config.convert_timeout_secs;
        let deadline = tokio::time::sleep(Duration::from_secs(timeout_secs));
        tokio::pin!(deadline);
        let mut ping = ping_interval();
        let mut timed_out = false;
        let mut watching = true;
        let tx = self.tx.clone();

        let result = loop {
            tokio::select! {
                biased;
                r = &mut job => break r,
                changed = prx.changed(), if watching => {
                    if changed.is_err() {
                        watching = false;
                        continue;
                    }
                    let p = *prx.borrow_and_update();
                    if timed_out {
                        continue;
                    }
                    if self.send(&Event::Progress { done: p.done, total: p.total }).await.is_err() {
                        cancel.cancel();
                        let _ = job.await;
                        return ("client_gone".into(), None);
                    }
                    ping.reset();
                }
                _ = &mut deadline, if !timed_out => {
                    cancel.cancel();
                    timed_out = true;
                    // Tell the client now; keep the slot until the engine stops.
                    let _ = self.send(&Event::failed(timeout_failure(timeout_secs))).await;
                }
                _ = tx.closed() => {
                    cancel.cancel();
                    let _ = job.await;
                    return ("client_gone".into(), None);
                }
                _ = ping.tick() => {
                    if !timed_out && self.send(&Event::Ping).await.is_err() {
                        cancel.cancel();
                        let _ = job.await;
                        return ("client_gone".into(), None);
                    }
                }
            }
        };

        if timed_out {
            return ("timeout".into(), None);
        }
        let result = result.unwrap_or_else(|e| {
            Err(match e.try_into_panic() {
                Ok(payload) => Failure::from_panic(payload.as_ref()),
                Err(_) => Failure::from_panic(&"conversion task stopped"),
            })
        });

        // Flush the final progress (always `done == total`) before `done`.
        if prx.has_changed().unwrap_or(false) {
            let p = *prx.borrow_and_update();
            let _ = self
                .send(&Event::Progress {
                    done: p.done,
                    total: p.total,
                })
                .await;
        }

        match result {
            Ok(c) => {
                let pages = c.pages;
                let _ = self.send(&Event::ok(c)).await;
                ("ok".into(), Some(pages))
            }
            // Not caused by the timeout: nobody is listening any more.
            Err(f) if f.is_cancelled() => ("client_gone".into(), None),
            Err(f) => {
                let code = f.code.clone();
                let _ = self.send(&Event::failed(f)).await;
                (code, None)
            }
        }
    }
}

fn ping_interval() -> tokio::time::Interval {
    let mut i =
        tokio::time::interval_at(tokio::time::Instant::now() + PING_INTERVAL, PING_INTERVAL);
    i.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    i
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn events_serialise_as_the_client_expects() {
        let v = serde_json::to_value(Event::Accepted { bytes: 3 }).unwrap();
        assert_eq!(v, serde_json::json!({"type":"accepted","bytes":3}));
        let v = serde_json::to_value(Event::Ping).unwrap();
        assert_eq!(v, serde_json::json!({"type":"ping"}));
        let v = serde_json::to_value(Event::ok(Converted {
            markdown: "# A\n".into(),
            pages: 1,
            warnings: vec![],
        }))
        .unwrap();
        assert_eq!(
            v,
            serde_json::json!({"type":"done","ok":true,"pages":1,"warnings":[],"markdown":"# A\n"})
        );
        let v = serde_json::to_value(Event::failed(timeout_failure(300))).unwrap();
        assert_eq!(v["error"]["code"], "timeout");
        assert!(v.get("markdown").is_none());
    }

    #[test]
    fn timeout_minutes_round_up() {
        assert!(timeout_failure(300).message.contains("5 minutes"));
        assert!(timeout_failure(301).message.contains("6 minutes"));
        assert!(timeout_failure(10).message.contains("1 minutes"));
    }

    #[test]
    fn user_keys_are_hashed_to_12_hex_chars() {
        let h = hash_key("oid:11111111-1111-1111-1111-111111111111");
        assert_eq!(h.len(), 12);
        assert!(h.chars().all(|c| c.is_ascii_hexdigit()));
        assert_ne!(h, hash_key("ip:203.0.113.7"));
    }
}
