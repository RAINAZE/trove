//! On-demand field evidence for the inspected result. No extra work on the ranking path.
use super::{record_field_tfs, QueryEvalCtx, QueryParser, StrField, TokenFilter};
use crate::{ItemRecord, Library};

pub(crate) fn fields(lib: &Library, rec: &ItemRecord, query: &str) -> Vec<&'static str> {
    let Some(expr) = QueryParser::parse(query, lib, false) else {
        return vec![];
    };
    let mut terms = Vec::new();
    expr.collect_positive_terms(&mut terms);
    let mut matched = Vec::new();
    let mut add = |field| {
        if !matched.contains(&field) {
            matched.push(field);
        }
    };
    // A title may serve as the filename fallback in BM25F. Show one label for both.
    const LABELS: [&str; super::BM25F_NUM_FIELDS] = [
        "name",
        "name",
        "tag",
        "folder",
        "annotation",
        "ocr",
        "content",
    ];
    for term in terms {
        let tfs = record_field_tfs(lib, rec, term, &lib.folder_names, true);
        for (label, tf) in LABELS.into_iter().zip(tfs) {
            if tf > 0.0 {
                add(label);
            }
        }
    }
    let ctx = QueryEvalCtx {
        lib,
        folder_names: &lib.folder_names,
        use_ocr: true,
        now_ms: 0,
        cold_text_hits: None,
    };
    let mut filters = Vec::new();
    expr.collect_required_filters(&mut filters);
    for filter in filters {
        let label = match filter {
            TokenFilter::Tag { neg: false, .. } => "tag",
            TokenFilter::StrContains {
                field: StrField::Name,
                neg: false,
                ..
            } => "name",
            TokenFilter::StrContains {
                field: StrField::Annotation,
                neg: false,
                ..
            } => "annotation",
            TokenFilter::Person { neg: false, .. } => "person",
            TokenFilter::Folder { neg: false, .. } => "folder",
            _ => continue,
        };
        if filter.matches(rec, &ctx) {
            add(label);
        }
    }
    matched
}
