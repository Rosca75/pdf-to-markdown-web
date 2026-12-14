# Engine follow-ups

Changes the vendored engine (`crates/pdf2md-engine`) might need, recorded here
instead of being made in place (see [ENGINE_SOURCE.md](../ENGINE_SOURCE.md)).
Each would be made upstream in `Rosca75/pdf-to-markdown` and then re-copied.

| # | Observation | Current workaround in `crates/pdf2md-web` |
|---|---|---|
| 1 | `pdf_oxide` (a dependency of the engine) emits `log` records at debug and trace level that quote document content and PDF internals. This is not an engine change request, only a note for anyone raising log verbosity. | `log_filter` forces `pdf_oxide=off,office_oxide=off` whatever `RUST_LOG` says; `tests/log_hygiene.rs` checks it. |

No engine code change was needed for the web build.
