//! Transactional Compound Asset reconciler (`trove-store`) shared by In-Place reconcile,
//! Managed import/watch, and explicit `compound.reconcile` actions.
//!
//! Operates strictly inside an existing SQLite `Transaction` so file upserts and compound
//! bundling commit atomically with zero directory pollution in In-Place mode.

use rusqlite::{params, OptionalExtension, Transaction};
use serde_json::{Map, Value};
use sha1::{Digest, Sha1};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::path::Path;
use trove_types::{trait_bits, AssetDomain, AssetRepresentation, AssetSubtype, CompoundKind};

use crate::compound::{
    detect_bundles_in_dir, primary_promotion_score, split_rel_dir_and_stem, BundlePolicy,
    CandidateAsset, CompoundHint, PlannedBundle,
};
use crate::read::AssetDomainMetaRow;
use crate::revisions::REVISION_MEMBER_ROLE;
use crate::{hex_lower, now_ms, sanitize_filename_segment, Store, StoreResult};

/// JSON key inside `assets.extra_json` persisting logical source context for managed `.trovelib`
/// post-hoc compound reconciliation across sharded `media/<shard2>/` paths.
pub const EXTRA_KEY_SOURCE_CONTEXT: &str = "sourceContext";

/// JSON key inside `assets.extra_json` persisting the unprefixed original filename stem
/// (without `<assetId>__` prefix) for managed `.trovelib` compound reconciliation & lossless export.
pub const EXTRA_KEY_SOURCE_STEM: &str = "sourceStem";

/// True when `dir` is a standard 2-hex-digit managed media shard (`00`..`ff`).
#[inline]
pub fn is_managed_shard_dir(dir: &str) -> bool {
    dir.len() == 2 && dir.bytes().all(|b| b.is_ascii_hexdigit())
}

/// Strip the `<asset_id>__` prefix from a managed filename stem when present.
pub fn strip_managed_id_prefix<'a>(stem: &'a str, asset_id: &str) -> &'a str {
    if !asset_id.is_empty() {
        if let Some(rest) = stem.strip_prefix(asset_id) {
            if let Some(after) = rest.strip_prefix("__") {
                if !after.is_empty() {
                    return after;
                }
            }
        }
    }
    stem
}

/// Compute a deterministic, privacy-safe managed logical source context key from an import source
/// directory path. Retains the sanitized leaf directory name so render/seq/timelapse folder hints
/// survive managed import without persisting full absolute user filesystem paths.
pub fn managed_source_context_for_dir(dir: &Path) -> String {
    let canon = std::fs::canonicalize(dir).unwrap_or_else(|_| dir.to_path_buf());
    let norm = canon.to_string_lossy();
    let digest = Sha1::digest(norm.as_bytes());
    let hash12 = hex_lower(&digest[..6]);
    let leaf = canon
        .file_name()
        .and_then(|s| s.to_str())
        .map(|s| sanitize_filename_segment(s, "", 48))
        .unwrap_or_default();
    if leaf.is_empty() {
        format!("src:{hash12}")
    } else {
        format!("src:{hash12}/{leaf}")
    }
}

/// Merge `sourceContext` and/or `sourceStem` into an optional `assets.extra_json` JSON object
/// without clobbering any existing keys.
pub fn merge_source_context_into_extra_json(
    existing: Option<&str>,
    source_context: Option<&str>,
    source_stem: Option<&str>,
) -> Option<String> {
    let ctx = source_context.map(str::trim).filter(|s| !s.is_empty());
    let stem = source_stem.map(str::trim).filter(|s| !s.is_empty());
    if ctx.is_none() && stem.is_none() {
        return existing.map(str::to_string);
    }
    let mut map: Map<String, Value> = existing
        .and_then(|s| serde_json::from_str::<Value>(s).ok())
        .and_then(|v| match v {
            Value::Object(m) => Some(m),
            _ => None,
        })
        .unwrap_or_default();
    if let Some(c) = ctx {
        map.entry(EXTRA_KEY_SOURCE_CONTEXT.to_string())
            .or_insert_with(|| Value::String(c.to_string()));
    }
    if let Some(st) = stem {
        map.entry(EXTRA_KEY_SOURCE_STEM.to_string())
            .or_insert_with(|| Value::String(st.to_string()));
    }
    serde_json::to_string(&Value::Object(map)).ok()
}

/// Parse persisted `(sourceContext, sourceStem)` hints from `assets.extra_json` (supports camelCase + snake_case).
pub fn parse_source_context_from_extra(extra_json: Option<&str>) -> (Option<String>, Option<String>) {
    let Some(raw) = extra_json else {
        return (None, None);
    };
    let Ok(Value::Object(obj)) = serde_json::from_str::<Value>(raw) else {
        return (None, None);
    };
    let ctx = obj
        .get(EXTRA_KEY_SOURCE_CONTEXT)
        .or_else(|| obj.get("source_context"))
        .or_else(|| obj.get("sourceDir"))
        .or_else(|| obj.get("source_dir"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let stem = obj
        .get(EXTRA_KEY_SOURCE_STEM)
        .or_else(|| obj.get("source_stem"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    (ctx, stem)
}

/// Resolve logical `(dir_rel, source_stem)` for a managed (`root_id == "managed"`) asset so
/// post-hoc `compound.reconcile` groups RAW+JPG / PBR / sequences / font families cleanly across
/// 256-bucket `media/<shard2>/<assetId>__<stem>.<ext>` paths while remaining 100% compatible
/// with non-sharded managed test paths.
pub fn resolve_managed_logical_dir_and_stem(
    asset_id: &str,
    rel_path: &str,
    extra_json: Option<&str>,
    folder_key: Option<&str>,
) -> (String, String) {
    let (phys_dir, phys_stem) = split_rel_dir_and_stem(rel_path);
    let (extra_ctx, extra_stem) = parse_source_context_from_extra(extra_json);
    let logical_dir = if let Some(ctx) = extra_ctx {
        ctx
    } else if !is_managed_shard_dir(&phys_dir) {
        phys_dir
    } else if let Some(fk) = folder_key.map(str::trim).filter(|s| !s.is_empty()) {
        format!("folder:{fk}")
    } else {
        "managed:root".to_string()
    };
    let logical_stem = if let Some(st) = extra_stem {
        st
    } else {
        strip_managed_id_prefix(&phys_stem, asset_id).to_string()
    };
    (logical_dir, logical_stem)
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CompoundReconcileReport {
    pub bundles_formed: usize,
    pub members_absorbed: usize,
    pub primaries_promoted: usize,
    pub touched_asset_ids: Vec<String>,
}

/// Optional audio waveform peak payload persisted into `audio_waveforms`.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct AudioWaveformPayload {
    pub peaks: Vec<u8>,
    pub sample_rate: Option<i64>,
    pub bitrate_kbps: Option<i64>,
    pub bpm: Option<f64>,
}

/// Optional structured text/subtitle segment persisted into `asset_text_content`.
#[derive(Debug, Clone, Default, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TextSegmentPayload {
    pub source_kind: String,
    pub chunk_index: i64,
    pub text: String,
    pub ts_start_sec: Option<f64>,
    pub ts_end_sec: Option<f64>,
    pub lang: Option<String>,
}

/// Transactional Schema v3 probe enrichment payload persisted after Managed/In-Place import.
#[derive(Debug, Clone, Default)]
pub struct V3ProbeEnrichment {
    pub asset_id: String,
    pub domain: u8,
    pub subtype: u8,
    pub card_grammar: u8,
    pub traits: u64,
    pub frame_count: u32,
    pub width: Option<f64>,
    pub height: Option<f64>,
    pub duration_sec: Option<f64>,
    pub raw_preview_offset: Option<i64>,
    pub raw_preview_len: Option<i64>,
    pub color_profile: Option<String>,
    pub domain_meta: Option<AssetDomainMetaRow>,
    pub audio_waveform: Option<AudioWaveformPayload>,
    pub extracted_text: Option<String>,
    pub text_source_kind: Option<String>,
    pub text_segments: Vec<TextSegmentPayload>,
}

/// Upsert sparse domain-specific metadata into `asset_domain_meta`, preserving any existing
/// `aggregation_key` unless explicitly overridden.
pub fn upsert_domain_meta_in_tx(
    tx: &Transaction<'_>,
    asset_id: &str,
    dm: &AssetDomainMetaRow,
    now: i64,
) -> StoreResult<()> {
    let mut stmt = tx.prepare_cached(
        "INSERT INTO asset_domain_meta (
            asset_id, font_family, font_subfamily, font_style_cls, font_license,
            font_cjk_mask, font_axes_json, audio_bpm, audio_key, audio_lufs,
            audio_ucs_cat, mesh_triangles, mesh_materials, pbr_slots_mask, aigc_arch,
            page_count, code_lang, aggregation_key, embedded_preview_json, meta_json,
            updated_at_ms
         ) VALUES (
            ?1, ?2, ?3, ?4, ?5,
            ?6, ?7, ?8, ?9, ?10,
            ?11, ?12, ?13, ?14, ?15,
            ?16, ?17, ?18, ?19, ?20,
            ?21
         )
         ON CONFLICT(asset_id) DO UPDATE SET
            font_family = COALESCE(excluded.font_family, asset_domain_meta.font_family),
            font_subfamily = COALESCE(excluded.font_subfamily, asset_domain_meta.font_subfamily),
            font_style_cls = COALESCE(excluded.font_style_cls, asset_domain_meta.font_style_cls),
            font_license = COALESCE(excluded.font_license, asset_domain_meta.font_license),
            font_cjk_mask = CASE WHEN excluded.font_cjk_mask != 0 THEN excluded.font_cjk_mask ELSE asset_domain_meta.font_cjk_mask END,
            font_axes_json = COALESCE(excluded.font_axes_json, asset_domain_meta.font_axes_json),
            audio_bpm = COALESCE(excluded.audio_bpm, asset_domain_meta.audio_bpm),
            audio_key = COALESCE(excluded.audio_key, asset_domain_meta.audio_key),
            audio_lufs = COALESCE(excluded.audio_lufs, asset_domain_meta.audio_lufs),
            audio_ucs_cat = COALESCE(excluded.audio_ucs_cat, asset_domain_meta.audio_ucs_cat),
            mesh_triangles = COALESCE(excluded.mesh_triangles, asset_domain_meta.mesh_triangles),
            mesh_materials = COALESCE(excluded.mesh_materials, asset_domain_meta.mesh_materials),
            pbr_slots_mask = CASE WHEN excluded.pbr_slots_mask != 0 THEN excluded.pbr_slots_mask ELSE asset_domain_meta.pbr_slots_mask END,
            aigc_arch = COALESCE(excluded.aigc_arch, asset_domain_meta.aigc_arch),
            page_count = COALESCE(excluded.page_count, asset_domain_meta.page_count),
            code_lang = COALESCE(excluded.code_lang, asset_domain_meta.code_lang),
            aggregation_key = COALESCE(excluded.aggregation_key, asset_domain_meta.aggregation_key),
            embedded_preview_json = COALESCE(excluded.embedded_preview_json, asset_domain_meta.embedded_preview_json),
            meta_json = CASE
                WHEN excluded.meta_json IS NULL THEN asset_domain_meta.meta_json
                WHEN asset_domain_meta.meta_json IS NULL THEN excluded.meta_json
                WHEN json_valid(asset_domain_meta.meta_json) AND json_valid(excluded.meta_json)
                    THEN json_patch(asset_domain_meta.meta_json, excluded.meta_json)
                ELSE excluded.meta_json
            END,
            updated_at_ms = excluded.updated_at_ms",
    )?;
    stmt.execute(params![
        asset_id,
        dm.font_family,
        dm.font_subfamily,
        dm.font_style_cls,
        dm.font_license,
        dm.font_cjk_mask,
        dm.font_axes_json,
        dm.audio_bpm,
        dm.audio_key,
        dm.audio_lufs,
        dm.audio_ucs_cat,
        dm.mesh_triangles,
        dm.mesh_materials,
        dm.pbr_slots_mask,
        dm.aigc_arch,
        dm.page_count,
        dm.code_lang,
        dm.aggregation_key,
        dm.embedded_preview_json,
        dm.meta_json,
        now,
    ])?;
    Ok(())
}

/// Upsert chunk 0 extracted full-text into `asset_text_content`.
pub fn upsert_text_content_in_tx(
    tx: &Transaction<'_>,
    asset_id: &str,
    source_kind: &str,
    text: &str,
    now: i64,
) -> StoreResult<()> {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return Ok(());
    }
    let valid_kind = match source_kind {
        "body" | "code" | "doc_page" | "transcript" | "web_text" | "subtitle" | "archive_names" => {
            source_kind
        }
        _ => "body",
    };
    let mut stmt = tx.prepare_cached(
        "INSERT INTO asset_text_content (
            asset_id, source_kind, chunk_index, ts_start_sec, ts_end_sec, lang, text, updated_at_ms
         ) VALUES (?1, ?2, 0, NULL, NULL, NULL, ?3, ?4)
         ON CONFLICT(asset_id, source_kind, chunk_index) DO UPDATE SET
            text = excluded.text,
            updated_at_ms = excluded.updated_at_ms",
    )?;
    stmt.execute(params![asset_id, valid_kind, trimmed, now])?;
    Ok(())
}

/// Upsert structured multi-chunk / timed subtitle text segments into `asset_text_content`.
pub fn upsert_text_segments_in_tx(
    tx: &Transaction<'_>,
    asset_id: &str,
    segments: &[TextSegmentPayload],
    now: i64,
) -> StoreResult<()> {
    if segments.is_empty() {
        return Ok(());
    }
    let mut stmt = tx.prepare_cached(
        "INSERT INTO asset_text_content (
            asset_id, source_kind, chunk_index, ts_start_sec, ts_end_sec, lang, text, updated_at_ms
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
         ON CONFLICT(asset_id, source_kind, chunk_index) DO UPDATE SET
            ts_start_sec = excluded.ts_start_sec,
            ts_end_sec = excluded.ts_end_sec,
            lang = COALESCE(excluded.lang, asset_text_content.lang),
            text = excluded.text,
            updated_at_ms = excluded.updated_at_ms",
    )?;
    let mut max_idx_by_kind: HashMap<&str, i64> = HashMap::new();
    for seg in segments {
        let trimmed = seg.text.trim();
        if trimmed.is_empty() {
            continue;
        }
        let valid_kind = match seg.source_kind.as_str() {
            "body" | "code" | "doc_page" | "transcript" | "web_text" | "subtitle" | "archive_names" => {
                seg.source_kind.as_str()
            }
            _ => "body",
        };
        stmt.execute(params![
            asset_id,
            valid_kind,
            seg.chunk_index,
            seg.ts_start_sec,
            seg.ts_end_sec,
            seg.lang.as_deref(),
            trimmed,
            now,
        ])?;
        max_idx_by_kind
            .entry(valid_kind)
            .and_modify(|m| *m = (*m).max(seg.chunk_index))
            .or_insert(seg.chunk_index);
    }
    if !max_idx_by_kind.is_empty() {
        let mut del_stale = tx.prepare_cached(
            "DELETE FROM asset_text_content WHERE asset_id = ?1 AND source_kind = ?2 AND chunk_index > ?3",
        )?;
        for (kind, max_idx) in max_idx_by_kind {
            del_stale.execute(params![asset_id, kind, max_idx])?;
        }
    }
    Ok(())
}

/// Upsert pre-computed audio waveform peaks into `audio_waveforms` (Schema v2/v3).
pub fn upsert_audio_waveform_in_tx(
    tx: &Transaction<'_>,
    asset_id: &str,
    wf: &AudioWaveformPayload,
    now: i64,
) -> StoreResult<()> {
    if wf.peaks.is_empty() {
        return Ok(());
    }
    let mut stmt = tx.prepare_cached(
        "INSERT INTO audio_waveforms (
            asset_id, peaks, sample_rate, bitrate_kbps, bpm, updated_at_ms
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6)
         ON CONFLICT(asset_id) DO UPDATE SET
            peaks = excluded.peaks,
            sample_rate = COALESCE(excluded.sample_rate, audio_waveforms.sample_rate),
            bitrate_kbps = COALESCE(excluded.bitrate_kbps, audio_waveforms.bitrate_kbps),
            bpm = COALESCE(excluded.bpm, audio_waveforms.bpm),
            updated_at_ms = excluded.updated_at_ms",
    )?;
    stmt.execute(params![
        asset_id,
        &wf.peaks,
        wf.sample_rate,
        wf.bitrate_kbps,
        wf.bpm,
        now,
    ])?;
    Ok(())
}

/// Persist one `V3ProbeEnrichment` into `assets`, `asset_domain_meta`, `audio_waveforms`, and `asset_text_content`.
pub fn write_v3_enrichment_in_tx(
    tx: &Transaction<'_>,
    enr: &V3ProbeEnrichment,
    now: i64,
) -> StoreResult<()> {
    let mflags = (enr.traits & 0xFFFF_FFFF) as i64;
    let mut stmt = tx.prepare_cached(
        "UPDATE assets SET
            domain = CASE WHEN ?1 != 0 THEN ?1 ELSE domain END,
            subtype = CASE WHEN ?2 != 0 THEN ?2 ELSE subtype END,
            card_grammar = CASE WHEN ?1 != 0 THEN ?3 ELSE card_grammar END,
            traits = CASE WHEN ?1 != 0 THEN (traits & 4611686019501129728) | ?4 ELSE traits | ?4 END,
            media_flags = CASE WHEN ?1 != 0 THEN (media_flags & 3221225472) | ?5 ELSE media_flags | ?5 END,
            frame_count = CASE WHEN ?6 > 1 THEN ?6 ELSE frame_count END,
            width = CASE WHEN (width IS NULL OR width <= 0) AND ?7 IS NOT NULL THEN ?7 ELSE width END,
            height = CASE WHEN (height IS NULL OR height <= 0) AND ?8 IS NOT NULL THEN ?8 ELSE height END,
            duration_sec = CASE WHEN (duration_sec IS NULL OR duration_sec <= 0) AND ?9 IS NOT NULL THEN ?9 ELSE duration_sec END,
            raw_preview_offset = COALESCE(?10, raw_preview_offset),
            raw_preview_len = COALESCE(?11, raw_preview_len),
            color_profile = COALESCE(?12, color_profile)
         WHERE id = ?13",
    )?;
    // Note on bitmasks preserved during content-sniffed override:
    // 4611686019501129728 = IS_COMPOUND(1<<30) | IS_VIRTUAL(1<<31) | COMPOUND_LOCKED(1<<62)
    // 3221225472          = IS_COMPOUND(1<<30) | IS_VIRTUAL(1<<31)
    stmt.execute(params![
        enr.domain as i64,
        enr.subtype as i64,
        enr.card_grammar as i64,
        enr.traits as i64,
        mflags,
        enr.frame_count.max(1) as i64,
        enr.width,
        enr.height,
        enr.duration_sec,
        enr.raw_preview_offset,
        enr.raw_preview_len,
        enr.color_profile,
        &enr.asset_id,
    ])?;

    if let Some(ref dm) = enr.domain_meta {
        upsert_domain_meta_in_tx(tx, &enr.asset_id, dm, now)?;
    }
    if let Some(ref wf) = enr.audio_waveform {
        upsert_audio_waveform_in_tx(tx, &enr.asset_id, wf, now)?;
    }
    if !enr.text_segments.is_empty() {
        upsert_text_segments_in_tx(tx, &enr.asset_id, &enr.text_segments, now)?;
    } else if let Some(ref txt) = enr.extracted_text {
        let kind = enr.text_source_kind.as_deref().unwrap_or("body");
        upsert_text_content_in_tx(tx, &enr.asset_id, kind, txt, now)?;
    }
    Ok(())
}

fn hydrate_hint_from_domain_meta_json(meta_json: Option<&str>, hint: &mut CompoundHint) {
    let Some(raw) = meta_json else {
        return;
    };
    let Ok(Value::Object(obj)) = serde_json::from_str::<Value>(raw) else {
        return;
    };
    if hint.font_weight.is_none() {
        if let Some(w) = obj.get("weightClass").and_then(Value::as_u64) {
            if w > 0 && w <= 1000 {
                hint.font_weight = Some(w as u16);
            }
        }
    }
    if hint.font_italic.is_none() {
        if let Some(it) = obj.get("isItalic").and_then(Value::as_bool) {
            hint.font_italic = Some(it);
        }
    }
    if hint.live_photo_content_id.is_none() {
        if let Some(cid) = obj
            .get("livePhotoContentId")
            .or_else(|| obj.get("contentIdentifier"))
            .and_then(Value::as_str)
        {
            let trimmed = cid.trim();
            if !trimmed.is_empty() {
                hint.live_photo_content_id = Some(trimmed.to_string());
            }
        }
    }
    if hint.referenced_rel_paths.is_empty() {
        if let Some(arr) = obj.get("referencedRelPaths").and_then(Value::as_array) {
            for v in arr.iter().take(128) {
                if let Some(s) = v.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                    hint.referenced_rel_paths.push(s.to_string());
                }
            }
        }
        if hint.referenced_rel_paths.is_empty()
            && obj.get("format").and_then(Value::as_str) == Some("sprite_atlas")
        {
            if let Some(img) = obj.get("image").and_then(Value::as_str) {
                if !img.trim().is_empty() {
                    hint.referenced_rel_paths.push(img.trim().to_string());
                }
            }
        }
    }
}

/// Apply pre-planned compound bundles atomically inside an existing SQLite transaction.
/// Reads authoritative `rel_path` and stat metadata from `assets` so both In-Place paths and
/// Managed sharded `media/<shard2>/...` paths are preserved accurately in `asset_members`.
pub fn apply_planned_bundles_in_tx(
    tx: &Transaction<'_>,
    root_id: &str,
    planned: &[PlannedBundle],
) -> StoreResult<CompoundReconcileReport> {
    let mut report = CompoundReconcileReport::default();
    if planned.is_empty() {
        return Ok(report);
    }
    let now = now_ms();

    for bundle in planned {
        let primary_id = &bundle.primary_asset_id;
        let mut member_rows_info: Vec<(
            String,
            String,
            String,
            i64,
            Option<f64>,
            Option<f64>,
            Option<i64>,
            Option<i64>,
            i64,
            Option<Vec<u8>>,
            Option<Vec<u8>>,
        )> = Vec::with_capacity(bundle.members.len());
        for m in &bundle.members {
            let row_opt = tx
                .query_row(
                    "SELECT rel_path, ext, size_bytes, width, height, fs_dev, fs_ino, file_mtime_ns, content_prefix_sha1, content_sha256
                     FROM assets WHERE id = ?1 AND is_deleted = 0 AND representation = 0 AND bundle_policy = 0",
                    params![&m.source_asset_id],
                    |r| {
                        Ok((
                            m.source_asset_id.clone(),
                            r.get::<_, String>(0)?,
                            r.get::<_, String>(1)?,
                            r.get::<_, i64>(2)?,
                            r.get::<_, Option<f64>>(3)?,
                            r.get::<_, Option<f64>>(4)?,
                            r.get::<_, Option<i64>>(5)?,
                            r.get::<_, Option<i64>>(6)?,
                            r.get::<_, i64>(7)?,
                            r.get::<_, Option<Vec<u8>>>(8)?,
                            r.get::<_, Option<Vec<u8>>>(9)?,
                        ))
                    },
                )
                .optional()?;
            if let Some(info) = row_opt {
                member_rows_info.push(info);
            }
        }
        if member_rows_info.len() < 2
            || !member_rows_info.iter().any(|x| x.0 == *primary_id)
        {
            continue;
        }
        let member_count = member_rows_info.len() as i64;

        // Upgrade primary asset row to Compound representation
        let extra_bits = (trait_bits::IS_COMPOUND | bundle.extra_traits) as i64;
        let cur_traits: i64 = tx
            .query_row(
                "SELECT traits FROM assets WHERE id = ?1",
                params![primary_id],
                |r| r.get(0),
            )
            .unwrap_or(0);
        let next_traits = ((cur_traits as u64) | (extra_bits as u64)) as i64;
        let next_media_flags = ((next_traits as u64) & 0xFFFF_FFFF) as i64;
        let seq_frame_count: Option<i64> = if bundle.compound_kind == CompoundKind::ImageSequence {
            Some(member_count)
        } else {
            None
        };
        let (override_domain, override_subtype): (Option<i64>, Option<i64>) = match bundle.compound_kind {
            CompoundKind::ImageSequence => (
                Some(AssetDomain::MotionVideo as i64),
                Some(AssetSubtype::ImageSequence as i64),
            ),
            CompoundKind::LivePhoto => (
                Some(AssetDomain::MotionVideo as i64),
                Some(AssetSubtype::LivePhoto as i64),
            ),
            CompoundKind::AudioStems => (
                Some(AssetDomain::AudioSound as i64),
                Some(AssetSubtype::AudioStem as i64),
            ),
            CompoundKind::PbrMaterialSet => (
                Some(AssetDomain::Spatial3d as i64),
                Some(AssetSubtype::PbrMaterial as i64),
            ),
            CompoundKind::Model3DBundle => (
                Some(AssetDomain::Spatial3d as i64),
                Some(AssetSubtype::MeshModel as i64),
            ),
            _ => (None, None),
        };
        tx.execute(
            "UPDATE assets SET
                representation = ?1,
                compound_kind = ?2,
                compound_count = ?3,
                traits = ?4,
                media_flags = ?5,
                frame_count = COALESCE(?6, frame_count),
                domain = COALESCE(?7, domain),
                subtype = COALESCE(?8, subtype),
                mtime_ms = ?9
             WHERE id = ?10",
            params![
                AssetRepresentation::Compound as i64,
                bundle.compound_kind as i64,
                member_count,
                next_traits,
                next_media_flags,
                seq_frame_count,
                override_domain,
                override_subtype,
                now,
                primary_id,
            ],
        )?;

        // Store aggregation_key (+ pbr_slots_mask for P4) in asset_domain_meta
        tx.execute(
            "INSERT INTO asset_domain_meta (asset_id, aggregation_key, pbr_slots_mask, updated_at_ms)
             VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT(asset_id) DO UPDATE SET
                aggregation_key = excluded.aggregation_key,
                pbr_slots_mask = CASE WHEN excluded.pbr_slots_mask != 0 THEN excluded.pbr_slots_mask ELSE asset_domain_meta.pbr_slots_mask END,
                updated_at_ms = excluded.updated_at_ms",
            params![primary_id, &bundle.group_key, bundle.pbr_slots_mask as i64, now],
        )?;

        // Insert all members into asset_members
        for (idx, m) in bundle.members.iter().enumerate() {
            let Some((
                _,
                db_rel_path,
                ext,
                size_bytes,
                width,
                height,
                fs_dev,
                fs_ino,
                mtime_ns,
                psha1,
                sha256,
            )) = member_rows_info.iter().find(|x| x.0 == m.source_asset_id)
            else {
                continue;
            };
            let mem_id = format!("mem_{}_{}_{}", primary_id, idx, m.source_asset_id);
            tx.execute(
                "INSERT INTO asset_members (
                    id, parent_asset_id, root_id, rel_path, role, is_primary, sort_order,
                    frame_index, weight_value, sub_label, ext, size_bytes, width, height,
                    fs_dev, fs_ino, file_mtime_ns, content_prefix_sha1, content_sha256,
                    is_missing, meta_json
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, 0, NULL)
                 ON CONFLICT(root_id, rel_path) DO UPDATE SET
                    parent_asset_id = excluded.parent_asset_id,
                    role = excluded.role,
                    is_primary = excluded.is_primary,
                    sort_order = excluded.sort_order,
                    frame_index = excluded.frame_index,
                    weight_value = excluded.weight_value,
                    sub_label = excluded.sub_label,
                    is_missing = 0",
                params![
                    mem_id,
                    primary_id,
                    root_id,
                    db_rel_path,
                    &m.role,
                    i64::from(m.is_primary),
                    m.sort_order as i64,
                    m.frame_index,
                    m.weight_value,
                    &m.sub_label,
                    ext,
                    size_bytes,
                    width,
                    height,
                    fs_dev,
                    fs_ino,
                    mtime_ns,
                    psha1,
                    sha256,
                ],
            )?;

            // Absorb secondary asset rows into primary (preserve tags/folders/star/annotation/url/
            // exif/ai_meta/ocr/people/links/moodboard_nodes/stack_members before CASCADE delete!)
            if m.source_asset_id != *primary_id {
                let sec_id = &m.source_asset_id;
                tx.execute(
                    "INSERT OR IGNORE INTO asset_tags (asset_id, tag_id, is_shadow)
                     SELECT ?1, tag_id, is_shadow FROM asset_tags WHERE asset_id = ?2",
                    params![primary_id, sec_id],
                )?;
                tx.execute(
                    "INSERT OR IGNORE INTO asset_folders (asset_id, folder_id)
                     SELECT ?1, folder_id FROM asset_folders WHERE asset_id = ?2",
                    params![primary_id, sec_id],
                )?;
                tx.execute(
                    "INSERT OR IGNORE INTO asset_people (asset_id, person_id)
                     SELECT ?1, person_id FROM asset_people WHERE asset_id = ?2",
                    params![primary_id, sec_id],
                )?;
                tx.execute(
                    "UPDATE assets SET
                        star = MAX(star, COALESCE((SELECT star FROM assets WHERE id = ?2), 0)),
                        annotation = CASE
                            WHEN annotation = '' THEN COALESCE((SELECT annotation FROM assets WHERE id = ?2), '')
                            ELSE annotation
                        END,
                        url = CASE
                            WHEN url = '' THEN COALESCE((SELECT url FROM assets WHERE id = ?2), '')
                            ELSE url
                        END
                     WHERE id = ?1",
                    params![primary_id, sec_id],
                )?;
                // Preserve EXIF (insert if primary has none; fill missing GPS/camera/lens/taken_at if primary has partial EXIF)
                tx.execute(
                    "INSERT OR IGNORE INTO asset_exif (
                        asset_id, camera, lens, iso, aperture, focal_length, shutter_sec,
                        taken_at_ms, orientation, color_space, gps_lat, gps_lon, raw_exif_json
                     )
                     SELECT ?1, camera, lens, iso, aperture, focal_length, shutter_sec,
                            taken_at_ms, orientation, color_space, gps_lat, gps_lon, raw_exif_json
                     FROM asset_exif WHERE asset_id = ?2",
                    params![primary_id, sec_id],
                )?;
                tx.execute(
                    "UPDATE asset_exif SET
                        camera = COALESCE(camera, (SELECT camera FROM asset_exif WHERE asset_id = ?2)),
                        lens = COALESCE(lens, (SELECT lens FROM asset_exif WHERE asset_id = ?2)),
                        taken_at_ms = COALESCE(taken_at_ms, (SELECT taken_at_ms FROM asset_exif WHERE asset_id = ?2)),
                        gps_lat = COALESCE(gps_lat, (SELECT gps_lat FROM asset_exif WHERE asset_id = ?2)),
                        gps_lon = COALESCE(gps_lon, (SELECT gps_lon FROM asset_exif WHERE asset_id = ?2))
                     WHERE asset_id = ?1
                       AND EXISTS (SELECT 1 FROM asset_exif WHERE asset_id = ?2)",
                    params![primary_id, sec_id],
                )?;
                // Preserve AI meta & OCR when primary lacks them
                tx.execute(
                    "INSERT OR IGNORE INTO asset_ai_meta (
                        asset_id, generator, prompt, negative_prompt, model_name, model_hash,
                        sampler, scheduler, seed, steps, cfg_scale, loras_json, workflow_json, raw_params_text
                     )
                     SELECT ?1, generator, prompt, negative_prompt, model_name, model_hash,
                            sampler, scheduler, seed, steps, cfg_scale, loras_json, workflow_json, raw_params_text
                     FROM asset_ai_meta WHERE asset_id = ?2",
                    params![primary_id, sec_id],
                )?;
                tx.execute(
                    "INSERT OR IGNORE INTO asset_ocr (asset_id, text, empty_stamp, lang, updated_at_ms)
                     SELECT ?1, text, empty_stamp, lang, updated_at_ms
                     FROM asset_ocr WHERE asset_id = ?2 AND text != ''",
                    params![primary_id, sec_id],
                )?;
                // Repoint bidirectional asset_links (avoid self-links and PK conflicts)
                tx.execute(
                    "INSERT OR IGNORE INTO asset_links (src_asset_id, dst_asset_id, link_kind, meta_json, created_at_ms)
                     SELECT ?1, dst_asset_id, link_kind, meta_json, created_at_ms
                     FROM asset_links WHERE src_asset_id = ?2 AND dst_asset_id != ?1",
                    params![primary_id, sec_id],
                )?;
                tx.execute(
                    "INSERT OR IGNORE INTO asset_links (src_asset_id, dst_asset_id, link_kind, meta_json, created_at_ms)
                     SELECT src_asset_id, ?1, link_kind, meta_json, created_at_ms
                     FROM asset_links WHERE dst_asset_id = ?2 AND src_asset_id != ?1",
                    params![primary_id, sec_id],
                )?;
                // Preserve v2/v3 child tables (`asset_quality`, `asset_ai_enrichment`, `audio_waveforms`,
                // `video_keyframes`, `asset_text_content`) so secondary asset enrichment (e.g. Live Photo
                // `.mov` keyframes/transcripts or companion JPG quality/VLM tags) is not lost to CASCADE.
                tx.execute(
                    "INSERT OR IGNORE INTO asset_quality (
                        asset_id, aesthetic_score, is_utility, blur_score, eyes_closed, sharp_score, updated_at_ms
                     )
                     SELECT ?1, aesthetic_score, is_utility, blur_score, eyes_closed, sharp_score, updated_at_ms
                     FROM asset_quality WHERE asset_id = ?2",
                    params![primary_id, sec_id],
                )?;
                tx.execute(
                    "UPDATE asset_quality SET
                        aesthetic_score = COALESCE(aesthetic_score, (SELECT aesthetic_score FROM asset_quality WHERE asset_id = ?2)),
                        blur_score = COALESCE(blur_score, (SELECT blur_score FROM asset_quality WHERE asset_id = ?2)),
                        sharp_score = COALESCE(sharp_score, (SELECT sharp_score FROM asset_quality WHERE asset_id = ?2))
                     WHERE asset_id = ?1
                       AND EXISTS (SELECT 1 FROM asset_quality WHERE asset_id = ?2)",
                    params![primary_id, sec_id],
                )?;
                tx.execute(
                    "INSERT OR IGNORE INTO asset_ai_enrichment (
                        asset_id, caption, style, lighting, mood, shadow_tags_json, model_id, updated_at_ms
                     )
                     SELECT ?1, caption, style, lighting, mood, shadow_tags_json, model_id, updated_at_ms
                     FROM asset_ai_enrichment WHERE asset_id = ?2",
                    params![primary_id, sec_id],
                )?;
                tx.execute(
                    "UPDATE asset_ai_enrichment SET
                        caption = CASE WHEN caption = '' THEN COALESCE((SELECT caption FROM asset_ai_enrichment WHERE asset_id = ?2), '') ELSE caption END,
                        style = CASE WHEN style = '' THEN COALESCE((SELECT style FROM asset_ai_enrichment WHERE asset_id = ?2), '') ELSE style END,
                        lighting = CASE WHEN lighting = '' THEN COALESCE((SELECT lighting FROM asset_ai_enrichment WHERE asset_id = ?2), '') ELSE lighting END,
                        mood = CASE WHEN mood = '' THEN COALESCE((SELECT mood FROM asset_ai_enrichment WHERE asset_id = ?2), '') ELSE mood END,
                        shadow_tags_json = COALESCE(shadow_tags_json, (SELECT shadow_tags_json FROM asset_ai_enrichment WHERE asset_id = ?2)),
                        model_id = COALESCE(model_id, (SELECT model_id FROM asset_ai_enrichment WHERE asset_id = ?2))
                     WHERE asset_id = ?1
                       AND EXISTS (SELECT 1 FROM asset_ai_enrichment WHERE asset_id = ?2)",
                    params![primary_id, sec_id],
                )?;
                tx.execute(
                    "INSERT OR IGNORE INTO audio_waveforms (
                        asset_id, peaks, sample_rate, bitrate_kbps, bpm, updated_at_ms
                     )
                     SELECT ?1, peaks, sample_rate, bitrate_kbps, bpm, updated_at_ms
                     FROM audio_waveforms WHERE asset_id = ?2",
                    params![primary_id, sec_id],
                )?;
                tx.execute(
                    "INSERT OR IGNORE INTO video_keyframes (
                        asset_id, frame_idx, ts_sec, thumb_rel_path, extra_json
                     )
                     SELECT ?1, frame_idx, ts_sec, thumb_rel_path, extra_json
                     FROM video_keyframes WHERE asset_id = ?2",
                    params![primary_id, sec_id],
                )?;
                tx.execute(
                    "INSERT OR IGNORE INTO asset_text_content (
                        asset_id, source_kind, chunk_index, ts_start_sec, ts_end_sec, lang, text, updated_at_ms
                     )
                     SELECT ?1, source_kind, chunk_index, ts_start_sec, ts_end_sec, lang, text, updated_at_ms
                     FROM asset_text_content WHERE asset_id = ?2 AND text != ''",
                    params![primary_id, sec_id],
                )?;
                // Repoint moodboard nodes & stack lead/memberships so boards/stacks never orphan or CASCADE-delete
                tx.execute(
                    "UPDATE moodboard_nodes SET asset_id = ?1 WHERE asset_id = ?2",
                    params![primary_id, sec_id],
                )?;
                // CRITICAL: Migrate `stacks.lead_asset_id` BEFORE `DELETE FROM assets WHERE id = sec_id`,
                // because `stacks.lead_asset_id` has `REFERENCES assets(id) ON DELETE CASCADE`!
                let primary_stack_id: Option<String> = tx
                    .query_row(
                        "SELECT stack_id FROM stack_members WHERE asset_id = ?1",
                        params![primary_id],
                        |r| r.get(0),
                    )
                    .optional()?;
                let lead_stacks: Vec<String> = {
                    let mut stmt =
                        tx.prepare_cached("SELECT id FROM stacks WHERE lead_asset_id = ?1")?;
                    let rows = stmt.query_map(params![sec_id], |r| r.get::<_, String>(0))?;
                    rows.collect::<Result<Vec<_>, _>>()?
                };
                for sid in lead_stacks {
                    let new_lead = if primary_stack_id.as_deref().is_none()
                        || primary_stack_id.as_deref() == Some(sid.as_str())
                    {
                        primary_id.clone()
                    } else {
                        tx.query_row(
                            "SELECT asset_id FROM stack_members
                             WHERE stack_id = ?1 AND asset_id != ?2
                             ORDER BY position ASC LIMIT 1",
                            params![&sid, sec_id],
                            |r| r.get::<_, String>(0),
                        )
                        .optional()?
                        .unwrap_or_else(|| primary_id.clone())
                    };
                    tx.execute(
                        "UPDATE stacks SET lead_asset_id = ?1 WHERE id = ?2",
                        params![&new_lead, &sid],
                    )?;
                }
                tx.execute(
                    "INSERT OR IGNORE INTO stack_members (stack_id, asset_id, position)
                     SELECT stack_id, ?1, position FROM stack_members WHERE asset_id = ?2",
                    params![primary_id, sec_id],
                )?;
                tx.execute(
                    "UPDATE asset_members SET parent_asset_id = ?1 WHERE parent_asset_id = ?2 AND role = ?3",
                    params![primary_id, sec_id, REVISION_MEMBER_ROLE],
                )?;
                tx.execute(
                    "DELETE FROM assets WHERE id = ?1",
                    params![sec_id],
                )?;
                crate::tx::assets::cleanup_workflow_kv_for_deleted_assets_in_tx(
                    tx,
                    std::slice::from_ref(sec_id),
                )?;
                report.members_absorbed += 1;
                report.touched_asset_ids.push(sec_id.clone());
            }
        }

        report.bundles_formed += 1;
        report.touched_asset_ids.push(primary_id.clone());
    }

    Ok(report)
}

/// Load sorted folder membership keys (`asset_id -> "F1,F2"`) for managed atomic candidates.
fn load_managed_folder_keys(
    conn: &rusqlite::Connection,
) -> StoreResult<HashMap<String, String>> {
    let mut by_asset: HashMap<String, Vec<String>> = HashMap::new();
    let mut stmt = conn.prepare_cached(
        "SELECT af.asset_id, af.folder_id
         FROM asset_folders af
         JOIN assets a ON a.id = af.asset_id
         WHERE a.root_id = 'managed' AND a.is_deleted = 0 AND a.is_missing = 0
           AND a.representation = 0 AND a.bundle_policy = 0
         ORDER BY af.asset_id ASC, af.folder_id ASC",
    )?;
    let mut rows = stmt.query([])?;
    while let Some(r) = rows.next()? {
        by_asset
            .entry(r.get::<_, String>(0)?)
            .or_default()
            .push(r.get::<_, String>(1)?);
    }
    Ok(by_asset
        .into_iter()
        .map(|(aid, fids)| (aid, fids.join(",")))
        .collect())
}

/// Shared read-only candidate loader used by both `reconcile_dirs_in_tx` and `preview_compound_reconcile_v2`.
///
/// For `root_id == "managed"`, resolves logical `(sourceContext / folder / non-shard dir)` +
/// de-prefixed `source_stem` so post-hoc `compound.reconcile` works seamlessly across sharded
/// `media/<shard2>/<assetId>__<stem>.<ext>` files (batch imports, tree imports, Eagle migrations).
/// For In-Place roots, preserves the O(log N + K_dir) indexed `rel_path` range scan invariant.
fn collect_candidates_by_dir(
    conn: &rusqlite::Connection,
    root_id: &str,
    touched_parent_dirs: &BTreeSet<String>,
    hints_by_asset_id: &HashMap<String, CompoundHint>,
) -> StoreResult<BTreeMap<String, Vec<CandidateAsset>>> {
    let is_managed = root_id == "managed";
    let wildcard = touched_parent_dirs.contains("*");
    let managed_folder_keys = if is_managed {
        load_managed_folder_keys(conn)?
    } else {
        HashMap::new()
    };

    let mut by_dir: BTreeMap<String, Vec<CandidateAsset>> = BTreeMap::new();
    let push_row = |r: &rusqlite::Row<'_>,
                    expected_dir: Option<&str>,
                    by_dir: &mut BTreeMap<String, Vec<CandidateAsset>>|
     -> rusqlite::Result<()> {
        let id: String = r.get(0)?;
        let rel_path: String = r.get(1)?;
        let extra_json: Option<String> = r.get(14)?;
        let (dir_rel, file_stem) = if is_managed {
            resolve_managed_logical_dir_and_stem(
                &id,
                &rel_path,
                extra_json.as_deref(),
                managed_folder_keys.get(&id).map(String::as_str),
            )
        } else {
            split_rel_dir_and_stem(&rel_path)
        };
        if let Some(want) = expected_dir {
            if dir_rel != want {
                return Ok(());
            }
        } else if !wildcard && !touched_parent_dirs.contains(&dir_rel) {
            return Ok(());
        }
        let ext: String = r.get(2)?;
        let size_bytes: i64 = r.get(3)?;
        let width: Option<f64> = r.get(4)?;
        let height: Option<f64> = r.get(5)?;
        let duration_sec: Option<f64> = r.get(6)?;
        let policy = BundlePolicy::from_u8(r.get::<_, i64>(7)?.clamp(0, 2) as u8);
        let db_font_family: Option<String> = r.get(8)?;
        let dm_meta: Option<String> = r.get(9)?;
        let mtime_ms_col: i64 = r.get(10)?;
        let file_mtime_ns_col: i64 = r.get(11)?;
        let exif_camera: Option<String> = r.get(12)?;
        let exif_taken_at_ms: Option<i64> = r.get(13)?;
        let mut hint = hints_by_asset_id.get(&id).cloned().unwrap_or_default();
        if hint.font_family.is_none() {
            hint.font_family = db_font_family;
        }
        if exif_camera.as_deref().is_some_and(|c| !c.trim().is_empty()) {
            hint.has_camera_make = true;
        }
        if hint.taken_at_ms.is_none() {
            hint.taken_at_ms = exif_taken_at_ms;
        }
        hydrate_hint_from_domain_meta_json(dm_meta.as_deref(), &mut hint);
        if hint.duration_sec.is_none() {
            hint.duration_sec = duration_sec;
        }
        let mtime_ms = if file_mtime_ns_col > 0 {
            Some(file_mtime_ns_col / 1_000_000)
        } else if mtime_ms_col > 0 {
            Some(mtime_ms_col)
        } else {
            None
        };
        by_dir.entry(dir_rel.clone()).or_default().push(CandidateAsset {
            id,
            root_id: root_id.to_string(),
            rel_path,
            dir_rel,
            file_stem,
            ext_lower: trove_types::norm_ext(&ext),
            size_bytes,
            width,
            height,
            duration_sec,
            mtime_ms,
            bundle_policy: policy,
            hint,
        });
        Ok(())
    };

    if !is_managed && !wildcard && touched_parent_dirs.len() <= 32 && !touched_parent_dirs.contains("") {
        let mut stmt_range = conn.prepare_cached(
            "SELECT a.id, a.rel_path, a.ext, a.size_bytes, a.width, a.height, a.duration_sec,
                    a.bundle_policy, dm.font_family, dm.meta_json, a.mtime_ms, a.file_mtime_ns,
                    ex.camera, ex.taken_at_ms, a.extra_json
             FROM assets a
             LEFT JOIN asset_domain_meta dm ON dm.asset_id = a.id
             LEFT JOIN asset_exif ex ON ex.asset_id = a.id
             WHERE a.root_id = ?1 AND a.rel_path >= ?2 AND a.rel_path < ?3
               AND a.is_deleted = 0 AND a.is_missing = 0
               AND a.representation = 0 AND a.bundle_policy = 0",
        )?;
        for dir_rel in touched_parent_dirs {
            let lo = format!("{dir_rel}/");
            let hi = format!("{dir_rel}0"); // ASCII '/' (47) + 1 = '0' (48)
            let mut rows = stmt_range.query(params![root_id, &lo, &hi])?;
            while let Some(r) = rows.next()? {
                push_row(r, Some(dir_rel.as_str()), &mut by_dir)?;
            }
        }
    } else {
        let mut stmt_cands = conn.prepare_cached(
            "SELECT a.id, a.rel_path, a.ext, a.size_bytes, a.width, a.height, a.duration_sec,
                    a.bundle_policy, dm.font_family, dm.meta_json, a.mtime_ms, a.file_mtime_ns,
                    ex.camera, ex.taken_at_ms, a.extra_json
             FROM assets a
             LEFT JOIN asset_domain_meta dm ON dm.asset_id = a.id
             LEFT JOIN asset_exif ex ON ex.asset_id = a.id
             WHERE a.root_id = ?1 AND a.is_deleted = 0 AND a.is_missing = 0
               AND a.representation = 0 AND a.bundle_policy = 0",
        )?;
        let mut rows = stmt_cands.query(params![root_id])?;
        while let Some(r) = rows.next()? {
            push_row(r, None, &mut by_dir)?;
        }
    }

    Ok(by_dir)
}

/// Plan P1–P7 compound bundles for `(root_id, touched_parent_dirs)` without mutating SQLite.
fn plan_bundles_in_dirs(
    conn: &rusqlite::Connection,
    root_id: &str,
    touched_parent_dirs: &BTreeSet<String>,
    hints_by_asset_id: &HashMap<String, CompoundHint>,
) -> StoreResult<Vec<PlannedBundle>> {
    if touched_parent_dirs.is_empty() {
        return Ok(Vec::new());
    }
    let by_dir = collect_candidates_by_dir(conn, root_id, touched_parent_dirs, hints_by_asset_id)?;
    let mut stmt_sup = conn.prepare_cached(
        "SELECT group_key FROM bundle_suppressions WHERE root_id = ?1 AND dir_rel = ?2",
    )?;
    let mut stmt_by_rel = conn.prepare_cached(
        "SELECT a.id, a.rel_path, a.ext, a.size_bytes, a.width, a.height, a.duration_sec,
                a.bundle_policy, dm.font_family, dm.meta_json, a.mtime_ms, a.file_mtime_ns,
                ex.camera, ex.taken_at_ms
         FROM assets a
         LEFT JOIN asset_domain_meta dm ON dm.asset_id = a.id
         LEFT JOIN asset_exif ex ON ex.asset_id = a.id
         WHERE a.root_id = ?1 AND a.rel_path = ?2
           AND a.is_deleted = 0 AND a.is_missing = 0
           AND a.representation = 0 AND a.bundle_policy = 0",
    )?;

    let mut all_planned = Vec::new();
    for (dir_rel, base_cands) in &by_dir {
        if base_cands.is_empty() {
            continue;
        }
        // For 3D scenes (`.gltf`/`.obj`/`.mtl`/`.mtlx`) referencing textures in child subdirs
        // (e.g. `textures/albedo.png`), fetch those exact referenced files by indexed `rel_path`.
        let mut dir_cands = base_cands.clone();
        if !dir_rel.starts_with("ctx:") && !dir_rel.starts_with("folder:") {
            let mut seen_ids: HashSet<String> = dir_cands.iter().map(|c| c.id.clone()).collect();
            let mut extra_rels: Vec<String> = Vec::new();
            for c in base_cands {
                for r in &c.hint.referenced_rel_paths {
                    let clean = r.trim().trim_start_matches("./");
                    if clean.contains('/') && !clean.contains("..") {
                        let full = if dir_rel.is_empty() {
                            clean.to_string()
                        } else {
                            format!("{dir_rel}/{clean}")
                        };
                        if !extra_rels.contains(&full) && extra_rels.len() < 128 {
                            extra_rels.push(full);
                        }
                    }
                }
            }
            for full_rel in &extra_rels {
                let mut erows = stmt_by_rel.query(params![root_id, full_rel])?;
                while let Some(r) = erows.next()? {
                    let id: String = r.get(0)?;
                    if !seen_ids.insert(id.clone()) {
                        continue;
                    }
                    let rel_path: String = r.get(1)?;
                    let (sub_dir, file_stem) = split_rel_dir_and_stem(&rel_path);
                    let ext: String = r.get(2)?;
                    let size_bytes: i64 = r.get(3)?;
                    let width: Option<f64> = r.get(4)?;
                    let height: Option<f64> = r.get(5)?;
                    let duration_sec: Option<f64> = r.get(6)?;
                    let policy = BundlePolicy::from_u8(r.get::<_, i64>(7)?.clamp(0, 2) as u8);
                    let db_font_family: Option<String> = r.get(8)?;
                    let dm_meta: Option<String> = r.get(9)?;
                    let mtime_ms_col: i64 = r.get(10)?;
                    let file_mtime_ns_col: i64 = r.get(11)?;
                    let exif_camera: Option<String> = r.get(12)?;
                    let exif_taken_at_ms: Option<i64> = r.get(13)?;
                    let mut hint = hints_by_asset_id.get(&id).cloned().unwrap_or_default();
                    if hint.font_family.is_none() {
                        hint.font_family = db_font_family;
                    }
                    if exif_camera.as_deref().is_some_and(|s| !s.trim().is_empty()) {
                        hint.has_camera_make = true;
                    }
                    if hint.taken_at_ms.is_none() {
                        hint.taken_at_ms = exif_taken_at_ms;
                    }
                    hydrate_hint_from_domain_meta_json(dm_meta.as_deref(), &mut hint);
                    if hint.duration_sec.is_none() {
                        hint.duration_sec = duration_sec;
                    }
                    let mtime_ms = if file_mtime_ns_col > 0 {
                        Some(file_mtime_ns_col / 1_000_000)
                    } else if mtime_ms_col > 0 {
                        Some(mtime_ms_col)
                    } else {
                        None
                    };
                    dir_cands.push(CandidateAsset {
                        id,
                        root_id: root_id.to_string(),
                        rel_path,
                        dir_rel: sub_dir,
                        file_stem,
                        ext_lower: trove_types::norm_ext(&ext),
                        size_bytes,
                        width,
                        height,
                        duration_sec,
                        mtime_ms,
                        bundle_policy: policy,
                        hint,
                    });
                }
            }
        }
        if dir_cands.len() < 2 {
            continue;
        }
        let mut suppressed: HashSet<String> = HashSet::new();
        {
            let mut srows = stmt_sup.query(params![root_id, dir_rel])?;
            while let Some(sr) = srows.next()? {
                suppressed.insert(sr.get::<_, String>(0)?);
            }
        }
        all_planned.extend(detect_bundles_in_dir(&dir_cands, &suppressed));
    }
    Ok(all_planned)
}

/// Reconcile automatic P1–P7 compound bundles strictly inside `touched_parent_dirs` for `root_id`.
///
/// Respects:
/// - `bundle_policy = 1 (Locked)` and `bundle_policy = 2 (SplitExempt)` assets are untouched;
/// - `bundle_suppressions(root_id, dir_rel, group_key)` skips previously dissolved bundles;
/// - Secondary assets absorbed into a bundle migrate their tags/folders/star onto the primary
///   asset before being removed from `assets` (maintaining 1 wall row per compound bundle);
/// - For managed `.trovelib` libraries (`root_id == "managed"`), groups by persisted logical
///   `sourceContext` / folder context and strips `<assetId>__` prefixes to recover `source_stem`.
pub fn reconcile_dirs_in_tx(
    tx: &Transaction<'_>,
    root_id: &str,
    touched_parent_dirs: &BTreeSet<String>,
    hints_by_asset_id: &HashMap<String, CompoundHint>,
) -> StoreResult<CompoundReconcileReport> {
    if touched_parent_dirs.is_empty() {
        return Ok(CompoundReconcileReport::default());
    }
    let planned = plan_bundles_in_dirs(tx, root_id, touched_parent_dirs, hints_by_asset_id)?;
    apply_planned_bundles_in_tx(tx, root_id, &planned)
}

/// Mark a single `asset_members` row missing by `(root_id, rel_path)` and return its `parent_asset_id`.
pub fn mark_member_missing_in_tx(
    tx: &Transaction<'_>,
    root_id: &str,
    rel_path: &str,
) -> StoreResult<Option<String>> {
    let parent_opt: Option<String> = tx
        .query_row(
            "SELECT parent_asset_id FROM asset_members WHERE root_id = ?1 AND rel_path = ?2",
            params![root_id, rel_path],
            |r| r.get(0),
        )
        .optional()?;
    if parent_opt.is_some() {
        tx.execute(
            "UPDATE asset_members SET is_missing = 1 WHERE root_id = ?1 AND rel_path = ?2",
            params![root_id, rel_path],
        )?;
    }
    Ok(parent_opt)
}

/// Compound-derived trait bits that MUST be stripped when demoting a compound bundle back to `Atomic`.
const COMPOUND_DERIVED_TRAITS_MASK: u64 = trait_bits::IS_COMPOUND
    | trait_bits::RAW_JPG_PAIR
    | trait_bits::LIVE_PHOTO
    | trait_bits::IMAGE_SEQUENCE
    | trait_bits::AUDIO_STEMS
    | trait_bits::FONT_FAMILY
    | trait_bits::PBR_MATERIAL
    | trait_bits::SPRITE_SHEET;

/// After a secondary member vanishes while the primary survives, update `compound_count` or demote
/// the bundle back to `Atomic` when `<= 1` non-missing member remains.
pub fn refresh_bundle_after_member_loss_in_tx(
    tx: &Transaction<'_>,
    parent_asset_id: &str,
) -> StoreResult<bool> {
    let total_rows: i64 = tx
        .query_row(
            "SELECT COUNT(*) FROM asset_members WHERE parent_asset_id = ?1 AND role != ?2",
            params![parent_asset_id, REVISION_MEMBER_ROLE],
            |r| r.get(0),
        )
        .unwrap_or(0);
    if total_rows == 0 {
        return Ok(false);
    }
    let alive_count: i64 = tx
        .query_row(
            "SELECT COUNT(*) FROM asset_members WHERE parent_asset_id = ?1 AND role != ?2 AND is_missing = 0",
            params![parent_asset_id, REVISION_MEMBER_ROLE],
            |r| r.get(0),
        )
        .unwrap_or(0);
    let now = now_ms();
    if alive_count <= 1 {
        let (cur_traits, cur_ext): (i64, String) = tx
            .query_row(
                "SELECT traits, ext FROM assets WHERE id = ?1",
                params![parent_asset_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap_or((0, String::new()));
        let ext_cls = trove_types::classify_ext_v3(&trove_types::norm_ext(&cur_ext));
        let next_traits =
            (((cur_traits as u64) & !COMPOUND_DERIVED_TRAITS_MASK) | ext_cls.default_traits) as i64;
        tx.execute(
            "UPDATE assets SET
                domain = CASE WHEN ?1 != 0 THEN ?1 ELSE domain END,
                subtype = CASE WHEN ?2 != 0 THEN ?2 ELSE subtype END,
                card_grammar = CASE WHEN ?1 != 0 THEN ?3 ELSE card_grammar END,
                representation = ?4,
                compound_kind = ?5,
                compound_count = 0,
                traits = ?6,
                media_flags = ?7,
                mtime_ms = ?8
             WHERE id = ?9",
            params![
                ext_cls.domain as i64,
                ext_cls.subtype as i64,
                ext_cls.card_grammar as i64,
                AssetRepresentation::Atomic as i64,
                CompoundKind::None as i64,
                next_traits,
                ((next_traits as u64) & 0xFFFF_FFFF) as i64,
                now,
                parent_asset_id,
            ],
        )?;
        tx.execute(
            "DELETE FROM asset_members WHERE parent_asset_id = ?1 AND role != ?2",
            params![parent_asset_id, REVISION_MEMBER_ROLE],
        )?;
        return Ok(true);
    }
    tx.execute(
        "UPDATE assets SET compound_count = ?1, mtime_ms = ?2 WHERE id = ?3",
        params![alive_count, now, parent_asset_id],
    )?;
    Ok(true)
}

impl Store {
    /// Atomically persist Schema v3 probe enrichments (`domain`/`subtype`/`traits`/`asset_domain_meta`/
    /// `asset_text_content`) and optional pre-planned compound bundles (e.g. Managed `.trovelib`
    /// batch import P2/P5/P6 aggregation) in one `IMMEDIATE` transaction.
    pub fn apply_v3_import_enrichments(
        &mut self,
        root_id: &str,
        enrichments: &[V3ProbeEnrichment],
        planned_bundles: &[PlannedBundle],
    ) -> StoreResult<CompoundReconcileReport> {
        self.ensure_not_conflicted()?;
        if enrichments.is_empty() && planned_bundles.is_empty() {
            return Ok(CompoundReconcileReport::default());
        }
        let now = now_ms();
        let tx = self.conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let mut touched_set: BTreeSet<String> = BTreeSet::new();

        for enr in enrichments {
            write_v3_enrichment_in_tx(&tx, enr, now)?;
            touched_set.insert(enr.asset_id.clone());
        }
        let mut report = apply_planned_bundles_in_tx(&tx, root_id, planned_bundles)?;
        for id in &report.touched_asset_ids {
            touched_set.insert(id.clone());
        }

        if !touched_set.is_empty() {
            tx.execute(
                "INSERT INTO library_meta (key, value) VALUES ('updated_at_ms', ?1)
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                params![now.to_string()],
            )?;
            Store::record_last_writer_in_tx(
                &tx,
                self.device_id.as_deref(),
                self.device_host.as_deref(),
                now,
            )?;
            if self.fts_enabled {
                let ids: Vec<String> = touched_set.iter().cloned().collect();
                Self::sync_fts_for_asset_ids_in_tx(&tx, true, &ids)?;
            }
        }

        tx.commit()?;
        self.note_local_write_committed(now);
        report.touched_asset_ids = touched_set.into_iter().collect();
        Ok(report)
    }

    /// Collect eligible `(root_id -> dirs)` targets for `compound.reconcile`, supporting BOTH
    /// In-Place physical directories and Managed `.trovelib` logical `sourceContext`/folder buckets
    /// (recovering post-hoc RAW+JPG / PBR / sequence / font family bundling across 256-bucket shards).
    pub fn collect_reconcile_targets_v2(
        &self,
        root_id_filter: Option<&str>,
        dir_filter: Option<&BTreeSet<String>>,
    ) -> StoreResult<BTreeMap<String, BTreeSet<String>>> {
        let managed_folder_keys = if root_id_filter.is_none() || root_id_filter == Some("managed") {
            load_managed_folder_keys(&self.conn)?
        } else {
            HashMap::new()
        };
        let mut counts: BTreeMap<(String, String), usize> = BTreeMap::new();
        let sql = if root_id_filter.is_some() {
            "SELECT id, root_id, rel_path, extra_json FROM assets \
             WHERE is_deleted = 0 AND is_missing = 0 AND representation = 0 AND bundle_policy = 0 \
               AND root_id = ?1 AND root_id != 'virtual'"
        } else {
            "SELECT id, root_id, rel_path, extra_json FROM assets \
             WHERE is_deleted = 0 AND is_missing = 0 AND representation = 0 AND bundle_policy = 0 \
               AND root_id != 'virtual'"
        };
        let mut stmt = self.conn.prepare_cached(sql)?;
        let mut rows = if let Some(rid) = root_id_filter {
            stmt.query(params![rid])?
        } else {
            stmt.query([])?
        };
        while let Some(r) = rows.next()? {
            let aid: String = r.get(0)?;
            let rid: String = r.get(1)?;
            let rel_path: String = r.get(2)?;
            let extra_json: Option<String> = r.get(3)?;
            let (dir_rel, _) = if rid == "managed" {
                resolve_managed_logical_dir_and_stem(
                    &aid,
                    &rel_path,
                    extra_json.as_deref(),
                    managed_folder_keys.get(&aid).map(String::as_str),
                )
            } else {
                split_rel_dir_and_stem(&rel_path)
            };
            if let Some(df) = dir_filter {
                if !df.contains(&dir_rel) && !df.contains("*") {
                    continue;
                }
            }
            *counts.entry((rid, dir_rel)).or_insert(0) += 1;
        }
        let mut out: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
        for ((rid, dir_rel), cnt) in counts {
            if cnt >= 2 || dir_filter.is_some() {
                out.entry(rid).or_default().insert(dir_rel);
            }
        }
        Ok(out)
    }

    /// Read-only dry-run preview of P1–P7 compound reconciliation matching `reconcile_dirs_in_tx` 1:1,
    /// including Managed `.trovelib` logical source context + de-prefixed `source_stem`.
    pub fn preview_compound_reconcile_v2(
        &self,
        root_id: &str,
        dirs: &BTreeSet<String>,
        hints_by_asset_id: &HashMap<String, CompoundHint>,
    ) -> StoreResult<Vec<PlannedBundle>> {
        plan_bundles_in_dirs(&self.conn, root_id, dirs, hints_by_asset_id)
    }
}

/// When a primary member is deleted or missing on disk, promote the highest-priority remaining
/// non-missing member so `parent_asset_id` keeps its ID, tags, folders, stars, and annotations.
/// Returns `Ok(true)` if a new primary was promoted, `Ok(false)` if no change was needed.
pub fn promote_primary_if_needed_in_tx(
    tx: &Transaction<'_>,
    parent_asset_id: &str,
) -> StoreResult<bool> {
    let members = {
        let mut stmt = tx.prepare_cached(
            "SELECT id, rel_path, role, is_primary, is_missing, ext, size_bytes, width, height, weight_value,
                    fs_dev, fs_ino, file_mtime_ns, content_prefix_sha1, content_sha256
             FROM asset_members
             WHERE parent_asset_id = ?1 AND role != ?2
             ORDER BY sort_order ASC, id ASC",
        )?;
        let rows = stmt.query_map(params![parent_asset_id, REVISION_MEMBER_ROLE], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, i64>(3)? != 0,
                r.get::<_, i64>(4)? != 0,
                r.get::<_, String>(5)?,
                r.get::<_, i64>(6)?,
                r.get::<_, Option<f64>>(7)?,
                r.get::<_, Option<f64>>(8)?,
                r.get::<_, Option<i64>>(9)?,
                r.get::<_, Option<i64>>(10)?,
                r.get::<_, Option<i64>>(11)?,
                r.get::<_, i64>(12)?,
                r.get::<_, Option<Vec<u8>>>(13)?,
                r.get::<_, Option<Vec<u8>>>(14)?,
            ))
        })?;
        rows.collect::<Result<Vec<_>, _>>()?
    };

    if members.is_empty() {
        return Ok(false);
    }
    let active_primary = members.iter().any(|m| m.3 && !m.4);
    if active_primary {
        return Ok(false);
    }
    let best = members
        .iter()
        .filter(|m| !m.4)
        .max_by_key(|m| {
            let ext_l = trove_types::norm_ext(&m.5);
            primary_promotion_score(&m.2, &ext_l, m.9)
        });
    let Some(winner) = best else {
        return Ok(false);
    };

    tx.execute(
        "UPDATE asset_members SET is_primary = CASE WHEN id = ?1 THEN 1 ELSE 0 END WHERE parent_asset_id = ?2",
        params![&winner.0, parent_asset_id],
    )?;
    let alive_count = members.iter().filter(|m| !m.4).count() as i64;
    let now = now_ms();
    if alive_count <= 1 {
        // Demote back to Atomic while retaining asset ID and metadata, restoring clean single-file domain/subtype/traits
        let cur_traits: i64 = tx
            .query_row(
                "SELECT traits FROM assets WHERE id = ?1",
                params![parent_asset_id],
                |r| r.get(0),
            )
            .unwrap_or(0);
        let ext_cls = trove_types::classify_ext_v3(&trove_types::norm_ext(&winner.5));
        let next_traits =
            (((cur_traits as u64) & !COMPOUND_DERIVED_TRAITS_MASK) | ext_cls.default_traits) as i64;
        tx.execute(
            "UPDATE assets SET
                rel_path = ?1, ext = ?2, size_bytes = ?3, width = COALESCE(?4, width), height = COALESCE(?5, height),
                fs_dev = ?6, fs_ino = ?7,
                file_mtime_ns = CASE WHEN ?8 > 0 THEN ?8 ELSE file_mtime_ns END,
                content_prefix_sha1 = ?9, content_sha256 = ?10,
                domain = CASE WHEN ?11 != 0 THEN ?11 ELSE domain END,
                subtype = CASE WHEN ?12 != 0 THEN ?12 ELSE subtype END,
                card_grammar = CASE WHEN ?11 != 0 THEN ?13 ELSE card_grammar END,
                representation = ?14, compound_kind = ?15, compound_count = 0, traits = ?16,
                media_flags = ?17, is_missing = 0, mtime_ms = ?18
             WHERE id = ?19",
            params![
                &winner.1,
                &winner.5,
                winner.6,
                winner.7,
                winner.8,
                winner.10,
                winner.11,
                winner.12,
                &winner.13,
                &winner.14,
                ext_cls.domain as i64,
                ext_cls.subtype as i64,
                ext_cls.card_grammar as i64,
                AssetRepresentation::Atomic as i64,
                CompoundKind::None as i64,
                next_traits,
                ((next_traits as u64) & 0xFFFF_FFFF) as i64,
                now,
                parent_asset_id,
            ],
        )?;
        tx.execute(
            "DELETE FROM asset_members WHERE parent_asset_id = ?1 AND role != ?2",
            params![parent_asset_id, REVISION_MEMBER_ROLE],
        )?;
    } else {
        tx.execute(
            "UPDATE assets SET
                rel_path = ?1, ext = ?2, size_bytes = ?3, width = COALESCE(?4, width), height = COALESCE(?5, height),
                fs_dev = ?6, fs_ino = ?7,
                file_mtime_ns = CASE WHEN ?8 > 0 THEN ?8 ELSE file_mtime_ns END,
                content_prefix_sha1 = ?9, content_sha256 = ?10,
                compound_count = ?11, is_missing = 0, mtime_ms = ?12
             WHERE id = ?13",
            params![
                &winner.1,
                &winner.5,
                winner.6,
                winner.7,
                winner.8,
                winner.10,
                winner.11,
                winner.12,
                &winner.13,
                &winner.14,
                alive_count,
                now,
                parent_asset_id,
            ],
        )?;
    }
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{AssetRow, AssetUpsert, Store};
    use std::fs;
    use std::path::PathBuf;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn tmp_dir(tag: &str) -> PathBuf {
        let ns = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let p = std::env::temp_dir().join(format!("trove_w2_cr_{tag}_{}_{ns}", std::process::id()));
        let _ = fs::remove_dir_all(&p);
        fs::create_dir_all(&p).unwrap();
        p
    }

    fn mk_managed(
        id: &str,
        shard: &str,
        stem: &str,
        ext: &str,
        source_ctx: Option<&str>,
        folder_ids: Vec<&str>,
    ) -> AssetUpsert {
        let extra_json = source_ctx
            .and_then(|ctx| merge_source_context_into_extra_json(None, Some(ctx), Some(stem)));
        let row = AssetRow {
            id: id.to_string(),
            root_id: "managed".to_string(),
            rel_path: format!("{shard}/{id}__{stem}.{ext}"),
            fs_dev: None,
            fs_ino: None,
            content_prefix_sha1: None,
            content_sha256: None,
            name: stem.to_string(),
            ext: ext.to_string(),
            mime: None,
            width: Some(1920.0),
            height: Some(1080.0),
            size_bytes: 4096,
            duration_sec: None,
            btime_ms: 1_700_000_000_000,
            mtime_ms: 1_700_000_000_000,
            file_mtime_ns: 0,
            star: 0,
            triage: 0,
            is_deleted: false,
            deleted_at_ms: None,
            is_missing: false,
            url: String::new(),
            annotation: String::new(),
            dominant_rgb: None,
            palettes_json: None,
            thumb_rel_path: None,
            thumb_max_dim: 0,
            ai_privacy: 0,
            extra_json,
        };
        AssetUpsert {
            asset: row,
            folder_ids: folder_ids.into_iter().map(str::to_string).collect(),
            tags: vec![],
            shadow_tags: vec![],
            exif: None,
            ai_meta: None,
            ocr: None,
            person_ids: vec![],
        }
    }

    #[test]
    fn wave2_managed_posthoc_compound_reconcile_raw_pbr_seq_font_and_revision_preservation() {
        let base = tmp_dir("managed_reconcile");
        let lib_dir = base.join("ManagedReconcile.trovelib");
        let mut st = Store::create_managed(&lib_dir, "ManagedReconcile").unwrap();

        // Folder simulating Eagle migration (no sourceContext in extra_json!)
        st.conn()
            .execute(
                "INSERT INTO folders (id, name, parent_id, sort_order, created_at_ms, updated_at_ms)
                 VALUES ('FPBR', 'BrickMaterial', NULL, 0, 1700000000000, 1700000000000)",
                [],
            )
            .unwrap();

        let raw_ctx = managed_source_context_for_dir(std::path::Path::new("/shoot/tokyo_01"));
        let seq_ctx = managed_source_context_for_dir(std::path::Path::new("/vfx/shot_010"));
        let font_ctx = managed_source_context_for_dir(std::path::Path::new("/fonts/inter"));

        // 1. RAW + JPG pair across DIFFERENT shard directories sharing `sourceContext`
        // 2. PBR Material Set across DIFFERENT shard directories sharing folder `FPBR` (Eagle-migrated!)
        // 3. Image Sequence (4 frames) across DIFFERENT shards sharing `sourceContext`
        // 4. OpenType Font Family (3 weights) across DIFFERENT shards sharing `sourceContext`
        let batch = vec![
            mk_managed("RAW1", "aa", "IMG_0420", "cr3", Some(&raw_ctx), vec![]),
            mk_managed("JPG1", "bb", "IMG_0420", "jpg", Some(&raw_ctx), vec![]),
            mk_managed("PBR1", "c1", "brick_albedo", "png", None, vec!["FPBR"]),
            mk_managed("PBR2", "c2", "brick_normal", "png", None, vec!["FPBR"]),
            mk_managed("PBR3", "c3", "brick_roughness", "png", None, vec!["FPBR"]),
            mk_managed("PBR4", "c4", "brick_ao", "png", None, vec!["FPBR"]),
            mk_managed("SEQ1", "d1", "shot_0001", "exr", Some(&seq_ctx), vec![]),
            mk_managed("SEQ2", "d2", "shot_0002", "exr", Some(&seq_ctx), vec![]),
            mk_managed("SEQ3", "d3", "shot_0003", "exr", Some(&seq_ctx), vec![]),
            mk_managed("SEQ4", "d4", "shot_0004", "exr", Some(&seq_ctx), vec![]),
            mk_managed("FNT1", "e1", "Inter-Regular", "ttf", Some(&font_ctx), vec![]),
            mk_managed("FNT2", "e2", "Inter-Bold", "ttf", Some(&font_ctx), vec![]),
            mk_managed("FNT3", "e3", "Inter-Italic", "ttf", Some(&font_ctx), vec![]),
        ];
        st.upsert_assets_batch(&batch, "seed sharded managed assets")
            .unwrap();

        // Populate font_family metadata for Font Family bundling
        let font_enrich: Vec<V3ProbeEnrichment> = [
            ("FNT1", "Regular"),
            ("FNT2", "Bold"),
            ("FNT3", "Italic"),
        ]
        .iter()
        .map(|(aid, sub)| V3ProbeEnrichment {
            asset_id: (*aid).to_string(),
            domain: AssetDomain::Typography as u8,
            subtype: AssetSubtype::FontFile as u8,
            card_grammar: trove_types::CardGrammar::FontSpecimen as u8,
            traits: trait_bits::FONT_ACTIVATABLE,
            frame_count: 1,
            domain_meta: Some(AssetDomainMetaRow {
                asset_id: (*aid).to_string(),
                font_family: Some("Inter".into()),
                font_subfamily: Some((*sub).to_string()),
                ..Default::default()
            }),
            ..Default::default()
        })
        .collect();
        st.apply_v3_import_enrichments("managed", &font_enrich, &[])
            .unwrap();

        // Attach a `role='revision'` snapshot to secondary JPG1 to verify reconcile preserves revisions
        st.conn()
            .execute(
                "INSERT INTO asset_members (
                    id, parent_asset_id, root_id, rel_path, role, is_primary, sort_order,
                    ext, size_bytes, is_missing
                 ) VALUES (
                    'rev_jpg_1', 'JPG1', 'managed', 'media/bb/JPG1__rev1__IMG_0420.jpg',
                    'revision', 0, 1, 'jpg', 4096, 0
                 )",
                [],
            )
            .unwrap();

        // Collect managed reconcile targets & dry-run preview
        let targets = st.collect_reconcile_targets_v2(None, None).unwrap();
        let managed_dirs = targets
            .get("managed")
            .expect("managed targets must be discovered");
        assert!(managed_dirs.len() >= 4, "got {managed_dirs:?}");

        let preview = st
            .preview_compound_reconcile_v2("managed", managed_dirs, &HashMap::new())
            .unwrap();
        assert_eq!(preview.len(), 4, "preview must predict all 4 managed bundles: {preview:?}");

        // Execute post-hoc reconcile
        let rep = st
            .reconcile_compound_dirs("managed", managed_dirs, &HashMap::new())
            .unwrap();
        assert_eq!(rep.bundles_formed, 4, "reconcile report={rep:?}");

        // Verify RAW1 absorbed JPG1 AND preserved its `role='revision'` member
        let raw_members = st.load_asset_members("RAW1").unwrap();
        assert!(
            raw_members.iter().any(|m| m.id == "rev_jpg_1" && m.role == "revision"),
            "revision member must survive secondary absorption: {raw_members:?}"
        );
        assert!(raw_members.iter().any(|m| m.rel_path == "aa/RAW1__IMG_0420.cr3"));
        assert!(raw_members.iter().any(|m| m.rel_path == "bb/JPG1__IMG_0420.jpg"));

        // Verify PBR, Image Sequence, and Font Family bundles all formed
        let pbr_v3 = st.load_asset_v3_ext("PBR1").unwrap().unwrap();
        assert_eq!(pbr_v3.compound_kind, CompoundKind::PbrMaterialSet as u8);
        assert_eq!(pbr_v3.compound_count, 4);

        let seq_v3 = st.load_asset_v3_ext("SEQ1").unwrap().unwrap();
        assert_eq!(seq_v3.compound_kind, CompoundKind::ImageSequence as u8);
        assert_eq!(seq_v3.compound_count, 4);

        let fnt_v3 = st.load_asset_v3_ext("FNT1").unwrap().unwrap();
        assert_eq!(fnt_v3.compound_kind, CompoundKind::FontFamily as u8);
        assert_eq!(fnt_v3.compound_count, 3);

        let _ = fs::remove_dir_all(&base);
    }
}
