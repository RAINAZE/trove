use super::*;

// ============================================================================
// Pure-Rust BM25F Lexical Scoring (`sort == "bm25_desc"` / `"bm25_asc"`)
// ============================================================================

pub(super) const BM25F_NUM_FIELDS: usize = 7;
// Field weights: [0]=title/name, [1]=filename, [2]=tags(+shadow), [3]=folders,
//                [4]=annotation, [5]=ocr, [6]=body(payload/prompt/vlm/nfo/bookmarks)
const BM25F_WEIGHTS: [f64; BM25F_NUM_FIELDS] = [10.0, 6.0, 8.0, 4.0, 5.0, 3.0, 2.0];
const BM25F_B: [f64; BM25F_NUM_FIELDS] = [0.75, 0.75, 0.50, 0.50, 0.75, 0.75, 0.75];
const BM25F_K1: f64 = 1.2;

#[inline]
fn is_cjk_unit(ch: char) -> bool {
    matches!(
        ch as u32,
        0x3040..=0x30FF // Hiragana / Katakana
            | 0x3400..=0x4DBF // CJK Unified Ideographs Ext A
            | 0x4E00..=0x9FFF // CJK Unified Ideographs
            | 0xAC00..=0xD7AF // Hangul Syllables
            | 0xF900..=0xFAFF // CJK Compatibility Ideographs
            | 0x20000..=0x2A6DF // CJK Unified Ideographs Ext B
    )
}

/// Zero-allocation token length counter supporting both Latin/alphanumeric words and CJK scripts.
#[inline]
fn bm25_field_len(text: &str) -> f64 {
    if text.is_empty() {
        return 0.0;
    }
    let mut count = 0u32;
    let mut in_word = false;
    for ch in text.chars() {
        if is_cjk_unit(ch) {
            count = count.saturating_add(1);
            in_word = false;
        } else if ch.is_alphanumeric() {
            if !in_word {
                count = count.saturating_add(1);
                in_word = true;
            }
        } else {
            in_word = false;
        }
    }
    count as f64
}

#[inline]
fn is_ascii_word_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric()
}

/// Count case-insensitive non-overlapping occurrences of `term_lower` in `haystack`.
/// Whole-word / CJK matches contribute `1.0`; mid-word ASCII substring hits contribute `0.60`.
fn bm25_term_tf(haystack: &str, term_lower: &str) -> f64 {
    if haystack.is_empty() || term_lower.is_empty() {
        return 0.0;
    }
    let term_bytes = term_lower.as_bytes();
    let hay_bytes = haystack.as_bytes();

    if haystack.is_ascii() && term_lower.is_ascii() {
        let tlen = term_bytes.len();
        if tlen > hay_bytes.len() {
            return 0.0;
        }
        let mut tf = 0.0f64;
        let mut i = 0usize;
        let last = hay_bytes.len() - tlen;
        while i <= last {
            if hay_bytes[i..i + tlen]
                .iter()
                .zip(term_bytes.iter())
                .all(|(&h, &n)| h.to_ascii_lowercase() == n)
            {
                let left_ok = i == 0 || !is_ascii_word_byte(hay_bytes[i - 1]);
                let right_ok =
                    i + tlen == hay_bytes.len() || !is_ascii_word_byte(hay_bytes[i + tlen]);
                tf += if left_ok && right_ok { 1.0 } else { 0.60 };
                i += tlen;
            } else {
                i += 1;
            }
        }
        return tf;
    }

    // Unicode / CJK fallback
    let hay_low = haystack.to_lowercase();
    let mut tf = 0.0f64;
    let mut pos = 0usize;
    let term_has_cjk = term_lower.chars().any(is_cjk_unit);
    while let Some(rel) = hay_low[pos..].find(term_lower) {
        let start = pos + rel;
        let end = start + term_lower.len();
        if term_has_cjk {
            tf += 1.0;
        } else {
            let left_ok = hay_low[..start]
                .chars()
                .next_back()
                .is_none_or(|c| !c.is_alphanumeric());
            let right_ok = hay_low[end..]
                .chars()
                .next()
                .is_none_or(|c| !c.is_alphanumeric());
            tf += if left_ok && right_ok { 1.0 } else { 0.60 };
        }
        pos = end;
    }
    tf
}

#[inline]
fn record_filename_str(rec: &ItemRecord) -> Option<&str> {
    rec.original
        .as_deref()
        .and_then(|p| p.file_name())
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
}

fn record_field_lengths(
    lib: &Library,
    rec: &ItemRecord,
    folder_names: &HashMap<String, String>,
    use_ocr: bool,
) -> [f64; BM25F_NUM_FIELDS] {
    let mut lens = [0.0f64; BM25F_NUM_FIELDS];
    lens[0] = bm25_field_len(&rec.name);
    if let Some(fname) = record_filename_str(rec) {
        lens[1] = bm25_field_len(fname);
    } else {
        lens[1] = lens[0] + if rec.ext_lower.is_empty() { 0.0 } else { 1.0 };
    }
    for t in &rec.tags {
        lens[2] += bm25_field_len(t);
    }
    if let Some(stags) = lib.get_shadow_tags_by_idx(rec.order_pos) {
        for st in stags {
            lens[2] += bm25_field_len(st);
        }
    }
    for fid in &rec.folders {
        if let Some(fnm) = folder_names.get(fid) {
            lens[3] += bm25_field_len(fnm);
        }
    }
    if !rec.annotation.is_empty() {
        lens[4] = bm25_field_len(rec.annotation.as_str());
    }
    if use_ocr {
        if let Some(ocr) = lib.get_ocr_by_idx(rec.order_pos) {
            lens[5] = bm25_field_len(ocr);
        }
    }
    let mut body_len = 0.0;
    if let Some(body) = lib.payload_text_by_id.get_uid(rec.item_uid) {
        body_len += bm25_field_len(body);
    }
    if let Some(ref ai) = rec.ai_meta {
        body_len += bm25_field_len(&ai.prompt);
    }
    if let Some(ae) = lib.ai_enrichment_by_idx.get_idx(rec.order_pos) {
        body_len += bm25_field_len(&ae.caption)
            + bm25_field_len(&ae.style)
            + bm25_field_len(&ae.lighting)
            + bm25_field_len(&ae.mood);
    }
    if let Some(ntxt) = lib.nfo_text_by_idx.get_idx(rec.order_pos) {
        body_len += bm25_field_len(ntxt);
    }
    if let Some(btxt) = lib.video_bookmark_text_by_idx.get_idx(rec.order_pos) {
        body_len += bm25_field_len(btxt);
    }
    lens[6] = body_len;
    lens
}

pub(super) fn record_field_tfs(
    lib: &Library,
    rec: &ItemRecord,
    term_lower: &str,
    folder_names: &HashMap<String, String>,
    use_ocr: bool,
) -> [f64; BM25F_NUM_FIELDS] {
    let mut tfs = [0.0f64; BM25F_NUM_FIELDS];
    tfs[0] = bm25_term_tf(&rec.name, term_lower);
    if let Some(fname) = record_filename_str(rec) {
        tfs[1] = bm25_term_tf(fname, term_lower);
    } else {
        tfs[1] = tfs[0]
            + if !rec.ext_lower.is_empty() && rec.ext_lower.as_str() == term_lower {
                1.0
            } else {
                0.0
            };
    }
    for t in &rec.tags {
        tfs[2] += bm25_term_tf(t, term_lower);
    }
    if let Some(stags) = lib.get_shadow_tags_by_idx(rec.order_pos) {
        for st in stags {
            tfs[2] += 0.8 * bm25_term_tf(st, term_lower);
        }
    }
    for fid in &rec.folders {
        if let Some(fnm) = folder_names.get(fid) {
            tfs[3] += bm25_term_tf(fnm, term_lower);
        }
    }
    if !rec.annotation.is_empty() {
        tfs[4] = bm25_term_tf(rec.annotation.as_str(), term_lower);
    }
    if use_ocr {
        if let Some(ocr) = lib.get_ocr_by_idx(rec.order_pos) {
            tfs[5] = bm25_term_tf(ocr, term_lower);
        }
    }
    let mut body_tf = 0.0;
    if let Some(body) = lib.payload_text_by_id.get_uid(rec.item_uid) {
        body_tf += bm25_term_tf(body, term_lower);
    }
    if let Some(ref ai) = rec.ai_meta {
        body_tf += bm25_term_tf(&ai.prompt, term_lower);
    }
    if let Some(ae) = lib.ai_enrichment_by_idx.get_idx(rec.order_pos) {
        body_tf += bm25_term_tf(&ae.caption, term_lower)
            + bm25_term_tf(&ae.style, term_lower)
            + bm25_term_tf(&ae.lighting, term_lower)
            + bm25_term_tf(&ae.mood, term_lower);
    }
    if let Some(ntxt) = lib.nfo_text_by_idx.get_idx(rec.order_pos) {
        body_tf += bm25_term_tf(ntxt, term_lower);
    }
    if let Some(btxt) = lib.video_bookmark_text_by_idx.get_idx(rec.order_pos) {
        body_tf += bm25_term_tf(btxt, term_lower);
    }
    tfs[6] = body_tf;
    tfs
}

/// Compute field-weighted, length-normalized BM25F lexical relevance scores for candidate records
/// across title/name, filename, tags, folders, annotation, OCR, and body/AI/NFO/bookmark text.
pub fn score_bm25f_candidates(
    lib: &Library,
    rows: &[&ItemRecord],
    terms: &[&str],
    full_query: Option<&str>,
    folder_names: &HashMap<String, String>,
    use_ocr: bool,
) -> Vec<f64> {
    let n_rows = rows.len();
    if n_rows == 0 {
        return Vec::new();
    }
    let lowered_terms: Vec<String> = terms
        .iter()
        .map(|t| t.trim().to_lowercase())
        .filter(|t| !t.is_empty())
        .collect();
    if lowered_terms.is_empty() {
        return vec![0.0; n_rows];
    }

    // Pass 1: per-doc field lengths + corpus average lengths + per-term document frequency.
    let mut doc_lens: Vec<[f64; BM25F_NUM_FIELDS]> = Vec::with_capacity(n_rows);
    let mut sum_lens = [0.0f64; BM25F_NUM_FIELDS];
    let mut nonempty_counts = [0usize; BM25F_NUM_FIELDS];
    let mut df = vec![0usize; lowered_terms.len()];
    let mut doc_tfs: Vec<Vec<[f64; BM25F_NUM_FIELDS]>> = Vec::with_capacity(n_rows);

    for rec in rows {
        let lens = record_field_lengths(lib, rec, folder_names, use_ocr);
        for f in 0..BM25F_NUM_FIELDS {
            if lens[f] > 0.0 {
                sum_lens[f] += lens[f];
                nonempty_counts[f] += 1;
            }
        }
        doc_lens.push(lens);

        let mut per_term = Vec::with_capacity(lowered_terms.len());
        for (ti, term) in lowered_terms.iter().enumerate() {
            let tfs = record_field_tfs(lib, rec, term, folder_names, use_ocr);
            if tfs.iter().any(|&v| v > 0.0) {
                df[ti] += 1;
            }
            per_term.push(tfs);
        }
        doc_tfs.push(per_term);
    }

    let mut avgdl = [1.0f64; BM25F_NUM_FIELDS];
    for f in 0..BM25F_NUM_FIELDS {
        if nonempty_counts[f] > 0 {
            avgdl[f] = (sum_lens[f] / (nonempty_counts[f] as f64)).max(1.0);
        }
    }

    let corpus_n = (lib.alive_count.max(n_rows) as f64).max(1.0);
    let idfs: Vec<f64> = df
        .iter()
        .map(|&d| {
            let df_f = d as f64;
            (((corpus_n - df_f + 0.5) / (df_f + 0.5)) + 1.0).ln().max(0.05)
        })
        .collect();
    let sum_idf: f64 = idfs.iter().sum::<f64>().max(0.1);

    let full_q_low = full_query
        .map(|s| s.trim().to_lowercase())
        .filter(|s| !s.is_empty());

    // Pass 2: BM25F weighted TF saturation + exact/phrase title fidelity bonus.
    let mut scores = Vec::with_capacity(n_rows);
    for i in 0..n_rows {
        let rec = rows[i];
        let lens = &doc_lens[i];
        let mut score = 0.0f64;
        for (ti, idf) in idfs.iter().enumerate() {
            let tfs = &doc_tfs[i][ti];
            let mut weighted_tf = 0.0f64;
            for f in 0..BM25F_NUM_FIELDS {
                if tfs[f] > 0.0 {
                    let dl = lens[f].max(1.0);
                    let denom = (1.0 - BM25F_B[f]) + BM25F_B[f] * (dl / avgdl[f]);
                    weighted_tf += BM25F_WEIGHTS[f] * (tfs[f] / denom.max(0.1));
                }
            }
            if weighted_tf > 0.0 {
                score += idf * ((weighted_tf * (BM25F_K1 + 1.0)) / (weighted_tf + BM25F_K1));
            }
        }
        if let Some(ref fq) = full_q_low {
            let name_low = rec.name_lower().trim();
            if name_low == fq.as_str() {
                score += 4.0 * sum_idf;
            } else if lowered_terms.len() > 1 && name_low.contains(fq.as_str()) {
                score += 1.5 * sum_idf;
            }
        }
        scores.push(score);
    }
    scores
}
