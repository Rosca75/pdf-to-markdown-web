//! Server configuration, read once at startup from environment variables.
//!
//! [`Config::from_lookup`] is pure so every rule is unit-tested with a map;
//! [`Config::from_env`] wraps it around `std::env::var`.

use std::fmt;
use std::net::{IpAddr, Ipv4Addr};
use std::path::PathBuf;

use crate::auth::AuthMode;

/// Default per-file upload cap: 250 MiB.
pub const DEFAULT_MAX_UPLOAD_BYTES: u64 = 262_144_000;

/// Default cap on upload bytes held in memory server-wide: 1 GiB.
pub const DEFAULT_MAX_BUFFERED_BYTES: u64 = 1_073_741_824;

/// Allowance for multipart framing on top of the file itself.
pub const MULTIPART_OVERHEAD: u64 = 1024 * 1024;

/// Where the server learns whether App Service authentication is enabled.
///
/// The platform sets `WEBSITE_AUTH_ENABLED`; it is read at request time so
/// enabling Easy Auth needs no code path restart. Tests pin the answer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PlatformAuth {
    /// Read `WEBSITE_AUTH_ENABLED` from the process environment on every request.
    FromEnv,
    /// A fixed answer (tests).
    Fixed(bool),
}

impl PlatformAuth {
    /// True when the platform reports Easy Auth as enabled.
    pub fn enabled(&self) -> bool {
        match self {
            Self::FromEnv => website_auth_enabled(std::env::var("WEBSITE_AUTH_ENABLED").ok()),
            Self::Fixed(v) => *v,
        }
    }
}

/// `WEBSITE_AUTH_ENABLED` counts as on only when it equals `true`, ignoring case.
pub fn website_auth_enabled(value: Option<String>) -> bool {
    value.is_some_and(|v| v.trim().eq_ignore_ascii_case("true"))
}

#[derive(Debug, Clone)]
pub struct Config {
    pub port: u16,
    pub bind: IpAddr,
    pub static_dir: PathBuf,
    pub auth_mode: AuthMode,
    pub platform_auth: PlatformAuth,
    pub max_upload_bytes: u64,
    /// Upload bytes held in memory across all requests (queued or converting).
    pub max_buffered_bytes: u64,
    pub max_concurrent: usize,
    pub max_queued: usize,
    pub max_per_user: usize,
    pub convert_timeout_secs: u64,
    pub engine_threads: Option<usize>,
    pub log_filter: String,
}

/// A configuration value that cannot be used; the message names the variable.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConfigError(pub String);

impl fmt::Display for ConfigError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for ConfigError {}

impl Config {
    /// Defaults suitable for tests: `none` auth, a given static dir.
    pub fn for_tests(static_dir: impl Into<PathBuf>) -> Self {
        Self {
            port: 0,
            bind: IpAddr::V4(Ipv4Addr::LOCALHOST),
            static_dir: static_dir.into(),
            auth_mode: AuthMode::None,
            platform_auth: PlatformAuth::Fixed(false),
            max_upload_bytes: DEFAULT_MAX_UPLOAD_BYTES,
            max_buffered_bytes: DEFAULT_MAX_BUFFERED_BYTES,
            max_concurrent: 2,
            max_queued: 32,
            max_per_user: 4,
            convert_timeout_secs: 300,
            engine_threads: None,
            log_filter: "info".into(),
        }
    }

    /// Build the configuration from the process environment.
    pub fn from_env() -> Result<Self, ConfigError> {
        Self::from_lookup(|k| std::env::var(k).ok())
    }

    /// Build the configuration from any key lookup (pure).
    pub fn from_lookup(lookup: impl Fn(&str) -> Option<String>) -> Result<Self, ConfigError> {
        let get = |k: &str| {
            lookup(k)
                .map(|v| v.trim().to_string())
                .filter(|v| !v.is_empty())
        };

        let port = match get("PORT") {
            Some(v) => parse_num::<u16>("PORT", &v)?,
            None => match get("WEBSITES_PORT") {
                Some(v) => parse_num::<u16>("WEBSITES_PORT", &v)?,
                None => 8000,
            },
        };
        let bind = match get("PDF2MD_BIND") {
            Some(v) => v.parse::<IpAddr>().map_err(|_| {
                ConfigError(format!("PDF2MD_BIND must be an IP address, got {v:?}"))
            })?,
            None => IpAddr::V4(Ipv4Addr::UNSPECIFIED),
        };
        let static_dir = match get("PDF2MD_STATIC_DIR") {
            Some(v) => PathBuf::from(v),
            None => default_static_dir(),
        };
        let auth_mode = match get("PDF2MD_AUTH_MODE").as_deref() {
            None => AuthMode::EasyAuth,
            Some(v) if v.eq_ignore_ascii_case("easyauth") => AuthMode::EasyAuth,
            Some(v) if v.eq_ignore_ascii_case("none") => AuthMode::None,
            Some(v) => {
                return Err(ConfigError(format!(
                    "PDF2MD_AUTH_MODE must be \"easyauth\" or \"none\", got {v:?}"
                )))
            }
        };
        let max_upload_bytes = match get("PDF2MD_MAX_UPLOAD_BYTES") {
            Some(v) => at_least(
                "PDF2MD_MAX_UPLOAD_BYTES",
                parse_num::<u64>("PDF2MD_MAX_UPLOAD_BYTES", &v)?,
                1,
            )?,
            None => DEFAULT_MAX_UPLOAD_BYTES,
        };
        let max_buffered_bytes = match get("PDF2MD_MAX_BUFFERED_BYTES") {
            Some(v) => parse_num::<u64>("PDF2MD_MAX_BUFFERED_BYTES", &v)?,
            None => DEFAULT_MAX_BUFFERED_BYTES.max(max_upload_bytes + MULTIPART_OVERHEAD),
        };
        if max_buffered_bytes < max_upload_bytes + MULTIPART_OVERHEAD {
            return Err(ConfigError(format!(
                "PDF2MD_MAX_BUFFERED_BYTES must be at least PDF2MD_MAX_UPLOAD_BYTES + 1 MiB ({}), got {max_buffered_bytes}",
                max_upload_bytes + MULTIPART_OVERHEAD
            )));
        }
        let max_concurrent = match get("PDF2MD_MAX_CONCURRENT") {
            Some(v) => at_least(
                "PDF2MD_MAX_CONCURRENT",
                parse_num::<usize>("PDF2MD_MAX_CONCURRENT", &v)?,
                1,
            )?,
            None => 2,
        };
        let max_queued = match get("PDF2MD_MAX_QUEUED") {
            Some(v) => parse_num::<usize>("PDF2MD_MAX_QUEUED", &v)?,
            None => 32,
        };
        let max_per_user = match get("PDF2MD_MAX_PER_USER") {
            Some(v) => at_least(
                "PDF2MD_MAX_PER_USER",
                parse_num::<usize>("PDF2MD_MAX_PER_USER", &v)?,
                1,
            )?,
            None => 4,
        };
        let convert_timeout_secs = match get("PDF2MD_CONVERT_TIMEOUT_SECS") {
            Some(v) => at_least(
                "PDF2MD_CONVERT_TIMEOUT_SECS",
                parse_num::<u64>("PDF2MD_CONVERT_TIMEOUT_SECS", &v)?,
                10,
            )?,
            None => 300,
        };
        let engine_threads = match get("PDF2MD_ENGINE_THREADS") {
            Some(v) => Some(at_least(
                "PDF2MD_ENGINE_THREADS",
                parse_num::<usize>("PDF2MD_ENGINE_THREADS", &v)?,
                1,
            )?),
            None => None,
        };
        let log_filter = get("RUST_LOG").unwrap_or_else(|| "info".to_string());

        Ok(Self {
            port,
            bind,
            static_dir,
            auth_mode,
            platform_auth: PlatformAuth::FromEnv,
            max_upload_bytes,
            max_buffered_bytes,
            max_concurrent,
            max_queued,
            max_per_user,
            convert_timeout_secs,
            engine_threads,
            log_filter,
        })
    }

    /// The upload cap in whole MiB, as shown to users ("250 MB").
    pub fn max_upload_mb(&self) -> u64 {
        self.max_upload_bytes / 1_048_576
    }

    /// Fails when the static directory holds no `index.html`.
    pub fn check_static_dir(&self) -> Result<(), ConfigError> {
        let index = self.static_dir.join("index.html");
        if index.is_file() {
            Ok(())
        } else {
            Err(ConfigError(format!(
                "PDF2MD_STATIC_DIR: {} does not contain index.html (build the UI with `npm run build`)",
                self.static_dir.display()
            )))
        }
    }
}

fn default_static_dir() -> PathBuf {
    std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(|d| d.join("static")))
        .unwrap_or_else(|| PathBuf::from("static"))
}

fn parse_num<T: std::str::FromStr>(key: &str, v: &str) -> Result<T, ConfigError> {
    v.parse::<T>().map_err(|_| {
        ConfigError(format!(
            "{key} must be a non-negative whole number, got {v:?}"
        ))
    })
}

fn at_least<T: PartialOrd + fmt::Display>(key: &str, v: T, min: T) -> Result<T, ConfigError> {
    if v >= min {
        Ok(v)
    } else {
        Err(ConfigError(format!(
            "{key} must be at least {min}, got {v}"
        )))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    fn cfg(pairs: &[(&str, &str)]) -> Result<Config, ConfigError> {
        let map: HashMap<String, String> = pairs
            .iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect();
        Config::from_lookup(|k| map.get(k).cloned())
    }

    #[test]
    fn defaults() {
        let c = cfg(&[]).unwrap();
        assert_eq!(c.port, 8000);
        assert_eq!(c.bind, IpAddr::V4(Ipv4Addr::UNSPECIFIED));
        assert!(c.static_dir.ends_with("static"));
        assert_eq!(c.auth_mode, AuthMode::EasyAuth);
        assert_eq!(c.platform_auth, PlatformAuth::FromEnv);
        assert_eq!(c.max_upload_bytes, 262_144_000);
        assert_eq!(c.max_upload_mb(), 250);
        assert_eq!(c.max_buffered_bytes, 1_073_741_824);
        assert_eq!(c.max_concurrent, 2);
        assert_eq!(c.max_queued, 32);
        assert_eq!(c.max_per_user, 4);
        assert_eq!(c.convert_timeout_secs, 300);
        assert_eq!(c.engine_threads, None);
        assert_eq!(c.log_filter, "info");
    }

    #[test]
    fn every_variable_parsed() {
        let c = cfg(&[
            ("PORT", "9000"),
            ("PDF2MD_BIND", "127.0.0.1"),
            ("PDF2MD_STATIC_DIR", "/srv/ui"),
            ("PDF2MD_AUTH_MODE", "none"),
            ("PDF2MD_MAX_UPLOAD_BYTES", "1000"),
            ("PDF2MD_MAX_BUFFERED_BYTES", "5000000"),
            ("PDF2MD_MAX_CONCURRENT", "3"),
            ("PDF2MD_MAX_QUEUED", "0"),
            ("PDF2MD_MAX_PER_USER", "7"),
            ("PDF2MD_CONVERT_TIMEOUT_SECS", "60"),
            ("PDF2MD_ENGINE_THREADS", "2"),
            ("RUST_LOG", "debug"),
        ])
        .unwrap();
        assert_eq!(c.port, 9000);
        assert_eq!(c.bind, IpAddr::V4(Ipv4Addr::LOCALHOST));
        assert_eq!(c.static_dir, PathBuf::from("/srv/ui"));
        assert_eq!(c.auth_mode, AuthMode::None);
        assert_eq!(c.max_upload_bytes, 1000);
        assert_eq!(c.max_buffered_bytes, 5_000_000);
        assert_eq!(c.max_concurrent, 3);
        assert_eq!(c.max_queued, 0);
        assert_eq!(c.max_per_user, 7);
        assert_eq!(c.convert_timeout_secs, 60);
        assert_eq!(c.engine_threads, Some(2));
        assert_eq!(c.log_filter, "debug");
        assert_eq!(
            cfg(&[("PDF2MD_AUTH_MODE", "EasyAuth")]).unwrap().auth_mode,
            AuthMode::EasyAuth
        );
    }

    #[test]
    fn port_takes_precedence_over_websites_port() {
        assert_eq!(
            cfg(&[("PORT", "8080"), ("WEBSITES_PORT", "9090")])
                .unwrap()
                .port,
            8080
        );
        assert_eq!(cfg(&[("WEBSITES_PORT", "9090")]).unwrap().port, 9090);
    }

    #[test]
    fn invalid_values_name_the_variable() {
        let cases: &[(&str, &str)] = &[
            ("PORT", "eighty"),
            ("PORT", "70000"),
            ("WEBSITES_PORT", "-1"),
            ("PDF2MD_BIND", "localhost:80"),
            ("PDF2MD_AUTH_MODE", "aad"),
            ("PDF2MD_MAX_UPLOAD_BYTES", "0"),
            ("PDF2MD_MAX_UPLOAD_BYTES", "250MB"),
            ("PDF2MD_MAX_CONCURRENT", "0"),
            ("PDF2MD_MAX_QUEUED", "-3"),
            ("PDF2MD_MAX_PER_USER", "0"),
            ("PDF2MD_CONVERT_TIMEOUT_SECS", "9"),
            ("PDF2MD_ENGINE_THREADS", "0"),
            ("PDF2MD_ENGINE_THREADS", "many"),
            ("PDF2MD_MAX_BUFFERED_BYTES", "1000"),
            ("PDF2MD_MAX_BUFFERED_BYTES", "lots"),
        ];
        for (k, v) in cases {
            let err = cfg(&[(k, v)]).expect_err(&format!("{k}={v} should fail"));
            assert!(err.0.contains(k), "{err} should name {k}");
        }
    }

    #[test]
    fn buffered_default_grows_with_the_upload_cap() {
        let c = cfg(&[("PDF2MD_MAX_UPLOAD_BYTES", "2147483648")]).unwrap();
        assert_eq!(c.max_buffered_bytes, 2_147_483_648 + MULTIPART_OVERHEAD);
    }

    #[test]
    fn website_auth_enabled_is_case_insensitive() {
        assert!(website_auth_enabled(Some("True".into())));
        assert!(website_auth_enabled(Some("true".into())));
        assert!(website_auth_enabled(Some("TRUE".into())));
        assert!(!website_auth_enabled(Some("False".into())));
        assert!(!website_auth_enabled(Some("1".into())));
        assert!(!website_auth_enabled(None));
    }

    #[test]
    fn missing_index_html_is_reported() {
        let c = Config::for_tests("/definitely/not/here");
        let err = c.check_static_dir().unwrap_err();
        assert!(err.0.contains("PDF2MD_STATIC_DIR"));
    }
}
