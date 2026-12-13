//! `pdf2md-web`: the PDF2MD web server binary.

use std::net::SocketAddr;
use std::time::Duration;

use pdf2md_web::{app, AppState, Config, COMMIT, VERSION};
use tokio::sync::watch;
use tracing_subscriber::EnvFilter;

// pdf_oxide allocates heavily; mimalloc made conversion 1.6x faster
// single-threaded and lets page extraction scale across threads, where the
// system heap serialised it (see docs/performance.md).
#[global_allocator]
static GLOBAL: mimalloc::MiMalloc = mimalloc::MiMalloc;

/// How long in-flight streams may run after a shutdown signal.
const SHUTDOWN_GRACE: Duration = Duration::from_secs(20);

fn main() {
    let config = match Config::from_env().and_then(|c| c.check_static_dir().map(|()| c)) {
        Ok(c) => c,
        Err(e) => {
            eprintln!("pdf2md-web: invalid configuration: {e}");
            std::process::exit(2);
        }
    };

    tracing_subscriber::fmt()
        .json()
        .with_current_span(true)
        .with_span_list(false)
        .with_env_filter(
            EnvFilter::try_new(&config.log_filter).unwrap_or_else(|_| EnvFilter::new("info")),
        )
        .with_writer(std::io::stdout)
        .init();

    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .expect("tokio runtime");
    if let Err(e) = runtime.block_on(serve(config)) {
        tracing::error!(error = %e, "server failed");
        std::process::exit(1);
    }
}

async fn serve(config: Config) -> std::io::Result<()> {
    let addr = SocketAddr::new(config.bind, config.port);
    tracing::info!(
        version = VERSION,
        commit = COMMIT,
        auth_mode = config.auth_mode.as_str(),
        max_upload_bytes = config.max_upload_bytes,
        max_concurrent = config.max_concurrent,
        max_queued = config.max_queued,
        max_per_user = config.max_per_user,
        convert_timeout_secs = config.convert_timeout_secs,
        static_dir = %config.static_dir.display(),
        addr = %addr,
        "startup"
    );
    let listener = tokio::net::TcpListener::bind(addr).await?;
    let router = app(AppState::new(config));

    let (stop_tx, mut stop_rx) = watch::channel(false);
    let server = axum::serve(
        listener,
        router.into_make_service_with_connect_info::<SocketAddr>(),
    )
    .with_graceful_shutdown(async move {
        shutdown_signal().await;
        tracing::info!("shutdown requested; finishing in-flight requests");
        let _ = stop_tx.send(true);
    });

    tokio::select! {
        r = server => r,
        _ = async {
            let _ = stop_rx.wait_for(|stop| *stop).await;
            tokio::time::sleep(SHUTDOWN_GRACE).await;
        } => {
            tracing::warn!("shutdown grace period elapsed; exiting");
            Ok(())
        }
    }
}

async fn shutdown_signal() {
    let ctrl_c = async {
        let _ = tokio::signal::ctrl_c().await;
    };
    #[cfg(unix)]
    let term = async {
        match tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
            Ok(mut s) => {
                s.recv().await;
            }
            Err(_) => std::future::pending::<()>().await,
        }
    };
    #[cfg(not(unix))]
    let term = std::future::pending::<()>();
    tokio::select! {
        _ = ctrl_c => {},
        _ = term => {},
    }
}
