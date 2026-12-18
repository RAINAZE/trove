//! Narrow candidate rows for exact substring searches over stored text.
//! The caller still enforces visibility, Unicode matching, ranking and pagination.

use crate::{fts::fts_eligible, Store, StoreResult};

#[derive(Clone, Copy)]
pub enum TextSource<'a> {
    Content(Option<&'a str>),
    Payload(Option<&'a str>),
    Ocr,
}

pub struct TextCandidate {
    pub asset_id: String,
    pub kind: String,
    pub chunk: i64,
    pub start: Option<f64>,
    pub end: Option<f64>,
    pub lang: Option<String>,
    pub text: String,
}

impl Store {
    /// Terms must be lowercased. FTS is a narrowing hint, never the final predicate.
    pub fn text_candidates(
        &self,
        source: TextSource<'_>,
        terms: &[String],
    ) -> StoreResult<Vec<TextCandidate>> {
        let (select, column, fts_column) = match source {
            TextSource::Content(_) => (
                "SELECT asset_id, source_kind, chunk_index, ts_start_sec, ts_end_sec, lang, text
                 FROM asset_text_content", "text", "body_text",
            ),
            TextSource::Payload(_) => (
                "SELECT asset_id, payload_kind, 0, NULL, NULL, NULL, body_text FROM asset_payloads",
                "body_text", "body_text",
            ),
            TextSource::Ocr => (
                "SELECT asset_id, 'ocr', 0, NULL, NULL, NULL, text FROM asset_ocr",
                "text", "ocr_text",
            ),
        };
        let mut sql = format!("{select} WHERE {column} != ''");
        let mut params = Vec::new();
        match source {
            TextSource::Content(Some("document")) => {
                sql.push_str(" AND lower(source_kind) IN ('document','doc_page','body','web_text')");
            }
            TextSource::Content(Some(kind)) => {
                sql.push_str(" AND lower(source_kind) = ?");
                params.push(kind);
            }
            TextSource::Payload(Some(kind)) => {
                sql.push_str(" AND lower(payload_kind) = ?");
                params.push(kind);
            }
            _ => {}
        }
        for term in terms {
            if term.is_ascii() {
                sql.push_str(&format!(" AND instr(lower({column}), ?) > 0"));
                params.push(term);
            } else if term.chars().all(|c| !c.is_alphabetic()) {
                sql.push_str(&format!(" AND instr({column}, ?) > 0"));
                params.push(term);
            }
        }
        let read = |query: &str, args: &[&str]| -> StoreResult<Vec<TextCandidate>> {
            let mut stmt = self.conn.prepare_cached(query)?;
            let rows = stmt.query_map(rusqlite::params_from_iter(args), |r| {
                Ok(TextCandidate {
                    asset_id: r.get(0)?,
                    kind: r.get(1)?,
                    chunk: r.get(2)?,
                    start: r.get(3)?,
                    end: r.get(4)?,
                    lang: r.get(5)?,
                    text: r.get(6)?,
                })
            })?;
            Ok(rows.collect::<Result<_, _>>()?)
        };
        if self.has_fts_index() {
            let expr = terms.iter()
                .filter(|term| fts_eligible(term))
                .map(|term| format!(r#"{fts_column} : "{}""#, term.replace('"', "\"\"")))
                .collect::<Vec<_>>()
                .join(" AND ");
            if !expr.is_empty() {
                let narrowed = format!(
                    "{sql} AND asset_id IN (SELECT asset_id FROM fts_assets WHERE fts_assets MATCH ?)"
                );
                let mut narrowed_params = params.clone();
                narrowed_params.push(&expr);
                let result = read(&narrowed, &narrowed_params);
                // Older catalogs can lack the requested FTS column. Read the underlying rows.
                if let Ok(rows) = result {
                    return Ok(rows);
                }
            }
        }
        read(&sql, &params)
    }
}
