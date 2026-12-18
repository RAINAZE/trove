//! Thin C-ABI layout & view-meta wrappers for `trove-ffi` (Internal C-ABI v1).
//!
//! All 500k hot-path layout computation (masonry / grid / justified / list / lenses)
//! lives in `trove_core::layout` (compiled at `opt-level = "s"`) while `trove-ffi`
//! stays compact. Legacy V3 functions (`trove_layout_compute_v3`,
//! `trove_layout_compute_rungs_v3`, `trove_layout_free`) and the `LAST_V4_SECTIONS`
//! `thread_local!` cache are retired in C-ABI v1 in favor of the re-entrant,
//! TLS-free `trove_layout_compute_v4_ex` returning rects, section headers JSON,
//! and a 256-bucket vertical terrain summary directly to the caller.

use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::os::raw::c_char;

pub use trove_core::layout::{
    TroveCardRect, TroveCardRectV4, TroveLayoutParamsV3, TroveLayoutSummaryV4,
};
use trove_core::layout::{compute_layout_v4_with_sections, ComputedSectionHeaderV4};
use trove_types::{trait_bits, MEDIA_KIND_AUDIO, MEDIA_KIND_MODEL3D, MEDIA_KIND_VIDEO};

use crate::{cstr_opt, ffi_guard, into_c_string, TroveLib, TroveQuery};

pub const TROVE_TERRAIN_BUCKETS_MAX: usize = 256;

/// Single vertical slice of the 256-bucket wall terrain summary (`sizeof == 8`).
#[repr(C)]
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct TroveTerrainBucketV4 {
    pub count: u32,
    pub avg_r: u8,
    pub avg_g: u8,
    pub avg_b: u8,
    /// Bit 0: has_video, Bit 1: has_hdr, Bit 2: has_star4+, Bit 3: has_audio, Bit 4: has_3d.
    pub flags: u8,
}

/// Extended output struct for `trove_layout_compute_v4_ex` (zero `thread_local!` state).
#[repr(C)]
pub struct TroveLayoutExOutV4 {
    pub summary: TroveLayoutSummaryV4,
    /// Caller frees via `trove_string_free`; `NULL` when layout has no grouped sections.
    pub sections_json_utf8: *mut c_char,
    pub section_count: u32,
    /// Input: caller's `terrain_buckets` capacity (`0..=256`).
    /// Output: actual number of terrain buckets written (`0..=256`).
    pub terrain_bucket_count: u32,
    /// Optional caller-owned array of `terrain_bucket_count` buckets (`NULL` to skip terrain).
    pub terrain_buckets: *mut TroveTerrainBucketV4,
}

fn parse_stacks_json(sj_opt: Option<&str>) -> (HashMap<String, u16>, HashSet<String>) {
    let mut stack_counts: HashMap<String, u16> = HashMap::new();
    let mut hidden_ids: HashSet<String> = HashSet::new();
    if let Some(sj) = sj_opt {
        if let Ok(v) = serde_json::from_str::<Value>(sj) {
            if let Some(obj) = v.get("counts").and_then(|x| x.as_object()) {
                for (k, c) in obj {
                    if let Some(n) = c.as_u64() {
                        stack_counts.insert(k.clone(), n.min(u16::MAX as u64) as u16);
                    }
                }
            }
            if let Some(arr) = v.get("hidden").and_then(|x| x.as_array()) {
                for x in arr {
                    if let Some(id) = x.as_str() {
                        hidden_ids.insert(id.to_string());
                    }
                }
            }
        }
    }
    (stack_counts, hidden_ids)
}

fn parse_triage_json(tj_opt: Option<&str>) -> HashMap<String, u8> {
    if let Some(tj) = tj_opt {
        if let Ok(m) = serde_json::from_str::<HashMap<String, u8>>(tj) {
            return m;
        }
    }
    HashMap::new()
}

fn serialize_sections_json(sections: &[ComputedSectionHeaderV4]) -> *mut c_char {
    if sections.is_empty() {
        return std::ptr::null_mut();
    }
    let arr: Vec<Value> = sections
        .iter()
        .map(|s| {
            json!({
                "key": s.key,
                "label": s.label,
                "y64": s.y64,
                "h": s.h,
                "itemCount": s.item_count,
                "firstRectIdx": s.first_rect_idx,
                "collapsed": s.collapsed,
            })
        })
        .collect();
    into_c_string(Value::Array(arr).to_string())
}

fn compute_terrain_buckets(
    rects: &[TroveCardRectV4],
    total_height: f64,
    out_buckets: &mut [TroveTerrainBucketV4],
) -> usize {
    let n = out_buckets.len().min(TROVE_TERRAIN_BUCKETS_MAX);
    if n == 0 {
        return 0;
    }
    for b in out_buckets.iter_mut().take(n) {
        *b = TroveTerrainBucketV4::default();
    }
    if rects.is_empty() || !total_height.is_finite() || total_height <= 0.0 {
        return n;
    }
    let mut sum_r = [0u64; TROVE_TERRAIN_BUCKETS_MAX];
    let mut sum_g = [0u64; TROVE_TERRAIN_BUCKETS_MAX];
    let mut sum_b = [0u64; TROVE_TERRAIN_BUCKETS_MAX];
    let scale = (n as f64) / total_height;
    let last = n - 1;
    for r in rects {
        let mid_y = (r.y + 0.5 * (r.h as f64)).max(0.0);
        let bi = ((mid_y * scale) as usize).min(last);
        let b = &mut out_buckets[bi];
        b.count = b.count.saturating_add(1);
        sum_r[bi] += r.r as u64;
        sum_g[bi] += r.g as u64;
        sum_b[bi] += r.b as u64;
        b.flags |= match r.media_kind {
            MEDIA_KIND_VIDEO => 1 << 0,
            MEDIA_KIND_AUDIO => 1 << 3,
            MEDIA_KIND_MODEL3D => 1 << 4,
            _ => 0,
        };
        if r.media_flags & (trait_bits::HDR as u32) != 0 {
            b.flags |= 1 << 1; // HDR
        }
        if r.star >= 4 {
            b.flags |= 1 << 2; // star >= 4
        }
    }
    for bi in 0..n {
        let c = out_buckets[bi].count as u64;
        if c > 0 {
            out_buckets[bi].avg_r = (sum_r[bi] / c).min(255) as u8;
            out_buckets[bi].avg_g = (sum_g[bi] / c).min(255) as u8;
            out_buckets[bi].avg_b = (sum_b[bi] / c).min(255) as u8;
        }
    }
    n
}

#[no_mangle]
pub extern "C" fn trove_lib_set_view_meta_json(
    lib: *mut TroveLib,
    collapsed_groups_json_utf8: *const c_char,
    stacks_json_utf8: *const c_char,
    triage_json_utf8: *const c_char,
) -> u64 {
    ffi_guard(0, || {
        if lib.is_null() {
            return 0;
        }
        let handle = unsafe { &*lib };
        let collapsed_groups: HashSet<String> = cstr_opt(collapsed_groups_json_utf8)
            .and_then(|s| serde_json::from_str::<Vec<String>>(s).ok())
            .map(|v| v.into_iter().collect())
            .unwrap_or_default();
        let (stack_counts, hidden_ids) = parse_stacks_json(cstr_opt(stacks_json_utf8));
        let triage_map = parse_triage_json(cstr_opt(triage_json_utf8));
        let mut vm = handle.write_view_meta();
        vm.collapsed_groups = collapsed_groups;
        vm.stack_counts = stack_counts;
        vm.hidden_ids = hidden_ids;
        vm.triage_map = triage_map;
        vm.meta_rev = vm.meta_rev.wrapping_add(1);
        vm.meta_rev
    })
}

/// Compute high-precision 64-bit `f64` Y-coordinate layout directly into a caller-owned
/// `TroveCardRectV4` buffer (supports 500k+ items with zero `f32` precision drift).
/// Pass `out_rects == NULL` or `rects_cap == 0` to query `total_count` and `total_height` only.
#[no_mangle]
pub extern "C" fn trove_layout_compute_v4(
    lib: *const TroveLib,
    q: *const TroveQuery,
    params: *const TroveLayoutParamsV3,
    out_rects: *mut TroveCardRectV4,
    rects_cap: usize,
    out_summary: *mut TroveLayoutSummaryV4,
) -> usize {
    ffi_guard(0, || {
        if lib.is_null() || q.is_null() || params.is_null() {
            return 0;
        }
        let handle = unsafe { &*lib };
        let qry = unsafe { &*q };
        let p = unsafe { &*params };
        let l = handle.read_lib();
        let vm = handle.read_view_meta();
        let out_slice = if !out_rects.is_null() && rects_cap > 0 {
            Some(unsafe { std::slice::from_raw_parts_mut(out_rects.cast(), rects_cap) })
        } else {
            None
        };
        let (summary, _sections) = compute_layout_v4_with_sections(
            &l,
            &qry.indices,
            qry.max_idx,
            &vm.collapsed_groups,
            &vm.hidden_ids,
            &vm.stack_counts,
            &vm.triage_map,
            p,
            out_slice,
        );
        if !out_summary.is_null() {
            unsafe {
                *out_summary = summary;
            }
        }
        summary.total_count
    })
}

/// Re-entrant, TLS-free V4 layout computation returning `TroveCardRectV4` rects, grouped section
/// headers JSON (`out_ex->sections_json_utf8`, freed via `trove_string_free`), and up to 256
/// vertical terrain summary buckets (`out_ex->terrain_buckets`) in a single call.
#[no_mangle]
pub extern "C" fn trove_layout_compute_v4_ex(
    lib: *const TroveLib,
    q: *const TroveQuery,
    params: *const TroveLayoutParamsV3,
    out_rects: *mut TroveCardRectV4,
    rects_cap: usize,
    out_ex: *mut TroveLayoutExOutV4,
) -> usize {
    ffi_guard(0, || {
        if lib.is_null() || q.is_null() || params.is_null() {
            return 0;
        }
        let handle = unsafe { &*lib };
        let qry = unsafe { &*q };
        let p = unsafe { &*params };
        let l = handle.read_lib();
        let vm = handle.read_view_meta();
        let (summary, sections) = {
            let out_slice = if !out_rects.is_null() && rects_cap > 0 {
                Some(unsafe { std::slice::from_raw_parts_mut(out_rects.cast(), rects_cap) })
            } else {
                None
            };
            compute_layout_v4_with_sections(
                &l,
                &qry.indices,
                qry.max_idx,
                &vm.collapsed_groups,
                &vm.hidden_ids,
                &vm.stack_counts,
                &vm.triage_map,
                p,
                out_slice,
            )
        };
        if !out_ex.is_null() {
            let ex = unsafe { &mut *out_ex };
            ex.summary = summary;
            ex.section_count = sections.len().min(u32::MAX as usize) as u32;
            ex.sections_json_utf8 = serialize_sections_json(&sections);

            let req_buckets = (ex.terrain_bucket_count as usize).min(TROVE_TERRAIN_BUCKETS_MAX);
            if !ex.terrain_buckets.is_null() && req_buckets > 0 {
                let buckets_slice =
                    unsafe { std::slice::from_raw_parts_mut(ex.terrain_buckets, req_buckets) };
                let written_rects: &[TroveCardRectV4] = if !out_rects.is_null() && rects_cap > 0 {
                    let w = (summary.written_count as usize).min(rects_cap);
                    // Both sinks initialized this prefix before returning the summary.
                    unsafe { std::slice::from_raw_parts(out_rects, w) }
                } else {
                    &[]
                };
                let filled =
                    compute_terrain_buckets(written_rects, summary.total_height, buckets_slice);
                ex.terrain_bucket_count = filled as u32;
            } else {
                ex.terrain_bucket_count = 0;
            }
        }
        summary.total_count
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use trove_types::media_kind_code_lower;

    fn card(ext: &str) -> TroveCardRectV4 {
        TroveCardRectV4 {
            item_uid: 0,
            y: 0.0,
            item_idx: 0,
            x: 0.0,
            w: 10.0,
            h: 10.0,
            aspect: 1.0,
            duration: 0.0,
            width_px: 0,
            height_px: 0,
            media_flags: 0,
            ext_code: 0,
            stack_count: 0,
            thumb_max_dim: 0,
            r: 0,
            g: 0,
            b: 0,
            has_thumb: 0,
            star: 3,
            is_deleted: 0,
            media_kind: media_kind_code_lower(ext),
            flags: 0,
            triage_flag: 0,
            focal_x: 128,
            focal_y: 128,
            rotation_q: 0,
            domain_repr: 0,
            grammar_compound: 0,
        }
    }

    #[test]
    fn terrain_flags_follow_media_kinds() {
        let mut buckets = [TroveTerrainBucketV4::default()];
        for (ext, expected) in [
            ("mp4", 1 << 0),
            ("mp3", 1 << 3),
            ("glb", 1 << 4),
            ("pdf", 0),
            ("ttf", 0),
            ("jpg", 0),
            ("psd", 0),
            ("cr3", 0),
            ("zip", 0),
        ] {
            compute_terrain_buckets(&[card(ext)], 10.0, &mut buckets);
            assert_eq!(buckets[0].flags, expected, "{ext}");
        }
    }

    #[test]
    fn terrain_combines_flags_only_within_each_bucket() {
        let mut hdr = card("heic");
        hdr.media_flags = trait_bits::HDR as u32;
        let mut favorite = card("jpg");
        favorite.star = 4;
        let mut buckets = [TroveTerrainBucketV4::default(); 3];
        let rects = [
            card("mov"),
            card("wav"),
            card("usdz"),
            hdr,
            favorite,
            TroveCardRectV4 { y: 10.0, ..hdr },
            TroveCardRectV4 { y: 20.0, ..favorite },
        ];
        compute_terrain_buckets(&rects, 30.0, &mut buckets);
        assert_eq!(buckets[0].count, 5);
        assert_eq!(buckets[0].flags, 0b11111);
        assert_eq!(buckets[1].flags, 1 << 1);
        assert_eq!(buckets[2].flags, 1 << 2);
    }
}
