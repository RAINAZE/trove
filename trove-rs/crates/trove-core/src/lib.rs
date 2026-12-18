//! High-performance core library engine: `.library` loading, `.rcache` index
//! caching, query DSL + inverted index execution, 10-way grouping, duplicate scanning,
//! container header probing, and platform helpers.

pub mod asset;
pub mod cache;
pub mod color_ot;
pub use trove_store::compound;
pub mod dup;
pub mod group;
pub(crate) mod imageio;
pub mod layout;
pub mod library;
pub mod meta_probe;
pub mod meta_probe_p34;
pub mod net_guard;
pub mod nfo_probe;
pub mod overlays;
pub mod phash;
pub mod platform;
pub mod query;
pub mod record;
#[cfg(test)]
pub(crate) mod test_support;
pub mod tone_optics;
pub mod vec_cluster;
pub mod vec_dpp;
pub mod vec_fusion;
pub mod vec_index;
pub mod vec_rabitq;
pub mod video;
pub mod zip_probe;

pub use trove_conditions;

pub use library::{
    detect_library_mode, is_valid_library_dir, CompactUidMap, FlatFolder, IdxSideTable, Library,
    LibraryDeltaBatch, LibraryMode, SummaryStats,
};
pub use overlays::LibraryOverlays;
pub use query::{
    cmp_items_lib, query_count_only, query_ex, query_v2, query_v2_filtered, query_v2_ranked, rand_window_order,
    score_bm25f_candidates, QueryParams,
};
pub use record::{
    contains_ignore_case, item_uid_for_id, load_item_raw, load_item_record,
    palette_ratio_from_u16, palette_ratio_to_u16, resolve_child, valid_id, AiMetaSummary,
    CompactStar, DomainMetaSummary, ExifSummary, ItemRecord, MEDIA_FLAG_ANIMATED,
    MEDIA_FLAG_HAS_AI, MEDIA_FLAG_HAS_ALPHA, MEDIA_FLAG_HAS_GPS, MEDIA_FLAG_HDR, MEDIA_FLAG_RAW,
    MEDIA_FLAG_WIDE_GAMUT, PRIVACY_NO_AI_INDEX, PRIVACY_NO_CLOUD_AI, PRIVACY_NO_MCP,
};

/// Extract deduplicated `{{var}}` / `{{var:default}}` template variable names from prompt text.
/// Enforces length 1..=64, `[alnum_.-]` characters, rejects all-digit names, and caps at 32 vars.
pub fn extract_prompt_vars(text: &str) -> Vec<String> {
    let mut vars = Vec::new();
    let mut seen = std::collections::HashSet::new();
    let mut rest = text;
    while let Some(start) = rest.find("{{") {
        let after = &rest[start + 2..];
        let Some(end) = after.find("}}") else {
            break;
        };
        let inner = after[..end].trim();
        let name = inner.split_once(':').map_or(inner, |(k, _)| k.trim());
        let char_count = name.chars().count();
        if !name.is_empty()
            && char_count <= 64
            && name
                .chars()
                .all(|c| c.is_alphanumeric() || matches!(c, '_' | '-' | '.'))
            && !name.chars().all(|c| c.is_ascii_digit())
            && seen.insert(name)
        {
            vars.push(name.to_string());
            if vars.len() >= 32 {
                break;
            }
        }
        rest = &after[end + 2..];
    }
    vars
}

#[cfg(test)]
mod lib_tests {
    use super::extract_prompt_vars;

    #[test]
    fn extract_prompt_vars_handles_defaults_dedup_and_guards() {
        let vars = extract_prompt_vars(
            "Draw {{subject:cat}} in {{style}} with {{subject}} and {{123}} and {{bad space}} and {{lens_mm.1-a}}",
        );
        assert_eq!(vars, vec!["subject", "style", "lens_mm.1-a"]);
    }
}
