//! PDF2MD web server: serves the UI and converts uploaded PDFs to Markdown,
//! streaming progress as NDJSON. Stores nothing.

pub mod auth;
pub mod config;
pub mod convert;
pub mod converter;
pub mod errors;
pub mod health;
pub mod limits;
pub mod me;
pub mod security;
pub mod static_files;

use std::sync::Arc;
use std::time::Duration;

use axum::extract::{DefaultBodyLimit, Request};
use axum::middleware;
use axum::response::Response;
use axum::routing::{get, post};
use axum::Router;
use tower::ServiceBuilder;
use tower_http::request_id::{MakeRequestUuid, PropagateRequestIdLayer, SetRequestIdLayer};
use tower_http::trace::TraceLayer;
use tracing::Span;

pub use config::Config;
use converter::{Converter, EngineConverter};
use limits::Admission;

/// Release version reported by `/healthz` and `/api/me`: the version
/// `scripts/package.sh` was given, else the crate version (see `build.rs`).
pub const VERSION: &str = env!("PDF2MD_BUILD_VERSION");
/// Commit the binary was built from (see `build.rs`).
pub const COMMIT: &str = env!("PDF2MD_GIT_SHA");

/// Body limit for every route except `/api/convert`.
pub const SMALL_BODY_LIMIT: usize = 64 * 1024;

#[derive(Clone)]
pub struct AppState {
    pub config: Arc<Config>,
    pub admission: Arc<Admission>,
    pub converter: Arc<dyn Converter>,
}

impl AppState {
    /// State backed by the real engine.
    pub fn new(config: Config) -> Self {
        let converter = EngineConverter {
            threads: config.engine_threads,
        };
        Self::with_converter(config, Arc::new(converter))
    }

    /// State with an injected converter (tests).
    pub fn with_converter(config: Config, converter: Arc<dyn Converter>) -> Self {
        let admission = Admission::with_memory(
            config.max_concurrent,
            config.max_queued,
            config.max_per_user,
            config.max_buffered_bytes,
        );
        Self {
            config: Arc::new(config),
            admission: Arc::new(admission),
            converter,
        }
    }
}

/// Crates whose log records may quote document content; always silenced.
pub const SILENCED_LOG_TARGETS: [&str; 2] = ["pdf_oxide", "office_oxide"];

/// The tracing filter: `base` (`RUST_LOG`), with the PDF parser crates
/// forced off whatever `base` says, so logs never carry document content.
pub fn log_filter(base: &str) -> tracing_subscriber::EnvFilter {
    let mut directives = if base.trim().is_empty() {
        "info".to_string()
    } else {
        base.trim().to_string()
    };
    for target in SILENCED_LOG_TARGETS {
        directives.push_str(&format!(",{target}=off"));
    }
    tracing_subscriber::EnvFilter::try_new(&directives).unwrap_or_else(|_| {
        tracing_subscriber::EnvFilter::new(format!(
            "info,{}=off,{}=off",
            SILENCED_LOG_TARGETS[0], SILENCED_LOG_TARGETS[1]
        ))
    })
}

/// The complete application router.
pub fn app(state: AppState) -> Router {
    let convert_limit = usize::try_from(
        state
            .config
            .max_upload_bytes
            .saturating_add(convert::MULTIPART_OVERHEAD),
    )
    .unwrap_or(usize::MAX);
    let routes = Router::new()
        .route("/healthz", get(health::healthz))
        .route("/api/me", get(me::me))
        .route(
            "/api/convert",
            post(convert::convert).layer(DefaultBodyLimit::max(convert_limit)),
        )
        .fallback(static_files::serve_static)
        .layer(DefaultBodyLimit::max(SMALL_BODY_LIMIT));

    routes
        .layer(middleware::from_fn_with_state(
            state.clone(),
            auth::require_auth,
        ))
        .layer(middleware::from_fn(security::add_security_headers))
        .layer(
            ServiceBuilder::new()
                .layer(SetRequestIdLayer::x_request_id(MakeRequestUuid))
                .layer(
                    TraceLayer::new_for_http()
                        .make_span_with(make_span)
                        .on_request(())
                        .on_response(on_response),
                )
                .layer(PropagateRequestIdLayer::x_request_id()),
        )
        .with_state(state)
}

/// Request span: method, path (never the query string) and request id.
fn make_span(req: &Request) -> Span {
    let request_id = req
        .headers()
        .get("x-request-id")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    tracing::info_span!(
        "request",
        method = %req.method(),
        path = %req.uri().path(),
        request_id = %request_id,
    )
}

fn on_response(res: &Response, latency: Duration, _span: &Span) {
    tracing::info!(
        status = res.status().as_u16(),
        latency_ms = latency.as_millis() as u64,
        "response"
    );
}
