//! The conversion seam: the engine behind a trait, so tests can inject fakes.
//!
//! Ported from the desktop app's `src-tauri/src/jobs.rs` (`convert_isolated`,
//! `format_warnings`, `panic_text`).

use std::panic::{self, AssertUnwindSafe};

use pdf2md_engine::{CancelToken, Conversion, ConvertError, Options, Progress};
use serde::Serialize;

/// A successful conversion.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Converted {
    pub markdown: String,
    pub pages: usize,
    /// Formatted `Page {n}: {message}` (1-based), as the desktop app shows them.
    pub warnings: Vec<String>,
}

/// Why a conversion failed, in the engine's stable codes and wording.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Failure {
    pub code: String,
    pub message: String,
    pub hint: String,
}

impl From<ConvertError> for Failure {
    fn from(e: ConvertError) -> Self {
        Self {
            code: e.code().to_string(),
            message: e.message(),
            hint: e.hint().to_string(),
        }
    }
}

impl Failure {
    /// What a panic in the converter is reported as.
    pub fn from_panic(payload: &(dyn std::any::Any + Send)) -> Self {
        Self {
            code: "internal".to_string(),
            message: format!(
                "An unexpected error occurred while reading this PDF ({}).",
                panic_text(payload)
            ),
            hint: "Try again. If it keeps failing, re-save the PDF with a PDF viewer and add the new copy.".to_string(),
        }
    }

    pub fn is_cancelled(&self) -> bool {
        self.code == ConvertError::Cancelled.code()
    }
}

/// Converts one in-memory PDF. Called on a blocking thread.
pub trait Converter: Send + Sync + 'static {
    fn convert(
        &self,
        bytes: Vec<u8>,
        password: Option<String>,
        progress: &(dyn Fn(Progress) + Sync),
        cancel: &CancelToken,
    ) -> Result<Converted, Failure>;
}

/// The real engine.
#[derive(Debug, Clone, Default)]
pub struct EngineConverter {
    pub threads: Option<usize>,
}

impl Converter for EngineConverter {
    fn convert(
        &self,
        bytes: Vec<u8>,
        password: Option<String>,
        progress: &(dyn Fn(Progress) + Sync),
        cancel: &CancelToken,
    ) -> Result<Converted, Failure> {
        let opts = Options {
            password,
            threads: self.threads,
        };
        let outcome = panic::catch_unwind(AssertUnwindSafe(|| {
            pdf2md_engine::convert_bytes(bytes, &opts, progress, cancel)
        }));
        match outcome {
            Ok(Ok(conv)) => Ok(Converted {
                warnings: format_warnings(&conv),
                pages: conv.pages,
                markdown: conv.markdown,
            }),
            Ok(Err(e)) => Err(e.into()),
            Err(payload) => Err(Failure::from_panic(payload.as_ref())),
        }
    }
}

pub fn format_warnings(conv: &Conversion) -> Vec<String> {
    conv.warnings
        .iter()
        .map(|w| match w.page {
            Some(p) => format!("Page {}: {}", p + 1, w.message),
            None => w.message.clone(),
        })
        .collect()
}

pub fn panic_text(payload: &(dyn std::any::Any + Send)) -> String {
    if let Some(s) = payload.downcast_ref::<&str>() {
        (*s).to_string()
    } else if let Some(s) = payload.downcast_ref::<String>() {
        s.clone()
    } else {
        "unknown cause".to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use pdf2md_engine::Warning;

    #[test]
    fn panic_text_extracts_message() {
        let p = panic::catch_unwind(|| panic!("boom {}", 1)).unwrap_err();
        assert_eq!(panic_text(p.as_ref()), "boom 1");
        let p = panic::catch_unwind(|| panic!("static text")).unwrap_err();
        assert_eq!(panic_text(p.as_ref()), "static text");
    }

    #[test]
    fn warnings_are_one_based() {
        let conv = Conversion {
            markdown: String::new(),
            pages: 2,
            warnings: vec![
                Warning {
                    page: Some(1),
                    message: "skipped".into(),
                },
                Warning {
                    page: None,
                    message: "global".into(),
                },
            ],
        };
        assert_eq!(format_warnings(&conv), vec!["Page 2: skipped", "global"]);
    }

    #[test]
    fn engine_errors_keep_their_wording() {
        let f = Failure::from(ConvertError::NotAPdf);
        assert_eq!(f.code, "not_a_pdf");
        assert_eq!(f.message, ConvertError::NotAPdf.message());
        assert!(Failure::from(ConvertError::Cancelled).is_cancelled());
    }

    #[test]
    fn garbage_is_an_error_not_a_panic() {
        let r = EngineConverter::default().convert(
            b"this is not a pdf at all".to_vec(),
            None,
            &|_| {},
            &CancelToken::new(),
        );
        assert!(r.is_err());
    }
}
