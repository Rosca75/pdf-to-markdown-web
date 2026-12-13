//! PDF2MD web server: serves the UI and converts uploaded PDFs to Markdown,
//! streaming progress as NDJSON. Stores nothing.

pub mod auth;
pub mod config;
pub mod errors;
pub mod health;
pub mod me;
pub mod security;
pub mod static_files;

use std::sync::Arc;
use std::time::Duration;

use axum::extract::{DefaultBodyLimit, Request};
use axum::middleware;
use axum::response::Response;
use axum::routing::get;
use axum::Router;
use tower::ServiceBuilder;
use tower_http::request_id::{MakeRequestUuid, PropagateRequestIdLayer, SetRequestIdLayer};
use tower_http::trace::TraceLayer;
use tracing::Span;

pub use config::Config;

/// Package version, also reported by `/healthz` and `/api/me`.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");
/// Commit the binary was built from (see `build.rs`).
pub const COMMIT: &str = env!("PDF2MD_GIT_SHA");

/// Body limit for every route except `/api/convert`.
pub const SMALL_BODY_LIMIT: usize = 64 * 1024;

#[derive(Clone)]
pub struct AppState {
    pub config: Arc<Config>,
}

impl AppState {
    pub fn new(config: Config) -> Self {
        Self {
            config: Arc::new(config),
        }
    }
}

/// The complete application router.
pub fn app(state: AppState) -> Router {
    let routes = Router::new()
        .route("/healthz", get(health::healthz))
        .route("/api/me", get(me::me))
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
