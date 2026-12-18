//! High-performance pure-Rust V3/V4 layout computation (masonry / grid / justified / list /
//! specialized lenses) and CSR spatial bucketing, compiled in `trove-core` (`opt-level = "s"`).

use rayon::prelude::*;
use std::borrow::Cow;
use std::collections::{HashMap, HashSet};
use std::mem::MaybeUninit;
use trove_types::{
    trait_bits, AssetDomain, AssetRepresentation, CompoundKind,
};

use crate::library::Library;
use crate::record::{ItemRecord, MEDIA_FLAG_HAS_ALPHA, MEDIA_FLAG_RAW};

const LAYOUT_BUCKET_H: f32 = 512.0;
pub const LENS_FLAG_COLLAPSE_COMPOUNDS: u8 = 1 << 0;
pub const LENS_FLAG_EXPAND_FONT_FAMILY: u8 = 1 << 1;

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct TroveCardRect {
    pub item_idx: u32,
    pub x: f32,
    pub y: f32,
    pub w: f32,
    pub h: f32,
    pub aspect: f32,
    pub r: u8,
    pub g: u8,
    pub b: u8,
    pub has_thumb: u8,
    pub star: u8,
    pub is_deleted: u8,
    pub media_kind: u8,
    pub flags: u8,
    pub duration: f32,
    pub width_px: u32,
    pub height_px: u32,
    pub stack_count: u16,
    pub triage_flag: u8,
    pub domain_repr: u8,
    pub thumb_max_dim: u16,
    pub grammar_compound: u8,
    pub traits_lo8: u8,
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct TroveLayoutParamsV3 {
    pub viewport_w: f32,
    pub card_w: f32,
    pub gap_x: f32,
    pub gap_y: f32,
    pub caption_h: f32,
    pub pad_x: f32,
    pub pad_top: f32,
    pub pad_bottom: f32,
    pub section_header_h: f32,
    pub mode: u8,
    pub group_by_code: u8,
    pub _pad: [u8; 2],
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct TroveCardRectV4 {
    pub item_uid: u64,
    pub y: f64,
    pub item_idx: u32,
    pub x: f32,
    pub w: f32,
    pub h: f32,
    pub aspect: f32,
    pub duration: f32,
    pub width_px: u32,
    pub height_px: u32,
    pub media_flags: u32,
    pub ext_code: u16,
    pub stack_count: u16,
    pub thumb_max_dim: u16,
    pub r: u8,
    pub g: u8,
    pub b: u8,
    pub has_thumb: u8,
    pub star: u8,
    pub is_deleted: u8,
    pub media_kind: u8,
    pub flags: u8,
    pub triage_flag: u8,
    pub focal_x: u8,
    pub focal_y: u8,
    pub rotation_q: u8,
    pub domain_repr: u8,
    pub grammar_compound: u8,
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct TroveLayoutSummaryV4 {
    pub total_height: f64,
    pub total_count: usize,
    pub written_count: u32,
    pub cols: u32,
}

pub struct ComputedSectionHeader {
    pub key: String,
    pub label: String,
    pub y: f32,
    pub h: f32,
    pub item_count: u32,
    pub first_rect_idx: u32,
    pub collapsed: u8,
}

#[derive(Debug, Clone)]
pub struct ComputedSectionHeaderV4 {
    pub key: String,
    pub label: String,
    pub y64: f64,
    pub h: f32,
    pub item_count: u32,
    pub first_rect_idx: u32,
    pub collapsed: bool,
}

pub struct ComputedLayoutV3 {
    pub rects: Box<[TroveCardRect]>,
    pub total_height: f32,
    pub cols: u32,
    pub bucket_h: f32,
    pub bucket_offsets: Box<[u32]>,
    pub bucket_indices: Box<[u32]>,
    pub bucket_count: u32,
    pub sections: Vec<ComputedSectionHeader>,
    pub item_to_rect_pos: Box<[u32]>,
}

#[inline]
fn sanitize_f32(v: f32, default: f32, min: f32, max: f32) -> f32 {
    if v.is_finite() { v.clamp(min, max) } else { default }
}

#[inline(always)]
fn card_flags(missing: bool, media_kind: u8, has_alpha: bool, traits: u64) -> u8 {
    u8::from(missing)
        | (u8::from(media_kind == 0 && traits & trait_bits::ANIMATED != 0) << 1)
        | (u8::from(has_alpha || traits & trait_bits::HAS_ALPHA != 0) << 2)
}

#[inline(never)]
pub fn build_spatial_buckets(
    rects: &[TroveCardRect],
    total_height: f32,
    caption_h: f32,
    mode: u8,
    cols: u32,
) -> (Box<[u32]>, Box<[u32]>, u32, f32) {
    if rects.is_empty() {
        return (
            vec![0u32].into_boxed_slice(),
            Vec::new().into_boxed_slice(),
            0,
            LAYOUT_BUCKET_H,
        );
    }
    let extra_h = if mode == 3 { 0.0 } else { caption_h.max(0.0) };
    let mut max_y = total_height.max(0.0);
    for r in rects {
        let end = r.y + r.h + extra_h;
        if end > max_y {
            max_y = end;
        }
    }
    let max_y = if max_y.is_finite() { max_y.min(1e9) } else { 0.0 };
    let avg_rows = (rects.len() as f32 / (cols.max(1) as f32)).max(1.0);
    let avg_row_h = (max_y / avg_rows).max(16.0);
    let mut bucket_h = (avg_row_h * 3.0).clamp(96.0, 512.0);
    if max_y / bucket_h > 65530.0 {
        bucket_h = (max_y / 65530.0).ceil().max(1.0);
    }
    let inv_bucket_h = 1.0 / bucket_h;
    let bucket_count = (((max_y * inv_bucket_h) as usize) + 1).clamp(1, 65536);
    let last_b = bucket_count - 1;
    let mut counts = vec![0u32; bucket_count];
    for r in rects {
        let y0 = r.y.max(0.0);
        let y1 = (r.y + r.h + extra_h).max(y0);
        let b0 = ((y0 * inv_bucket_h) as usize).min(last_b);
        let b1 = ((y1 * inv_bucket_h) as usize).min(last_b);
        for c in &mut counts[b0..=b1] {
            *c += 1;
        }
    }

    let mut offsets = vec![0u32; bucket_count + 1];
    let mut running = 0u32;
    for b in 0..bucket_count {
        offsets[b] = running;
        running = running.saturating_add(counts[b]);
    }
    offsets[bucket_count] = running;

    let mut cursor = offsets[..bucket_count].to_vec();
    let mut indices = vec![0u32; running as usize];
    for (rect_idx, r) in rects.iter().enumerate() {
        let ri = rect_idx as u32;
        let y0 = r.y.max(0.0);
        let y1 = (r.y + r.h + extra_h).max(y0);
        let b0 = ((y0 * inv_bucket_h) as usize).min(last_b);
        let b1 = ((y1 * inv_bucket_h) as usize).min(last_b);
        for b in b0..=b1 {
            let pos = cursor[b] as usize;
            if pos < indices.len() {
                indices[pos] = ri;
                cursor[b] += 1;
            }
        }
    }

    (
        offsets.into_boxed_slice(),
        indices.into_boxed_slice(),
        bucket_count as u32,
        bucket_h,
    )
}

#[inline(always)]
fn rec_px(v: Option<f64>) -> u32 {
    match v {
        Some(x) if x > 0.0 => x.min(u32::MAX as f64) as u32,
        _ => 0,
    }
}

#[inline(always)]
#[allow(clippy::too_many_arguments)]
fn make_card_rect(
    rec: &ItemRecord,
    idx: usize,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    aspect: f32,
    stack_count: u16,
    triage_flag: u8,
) -> TroveCardRect {
    let [r, gr, b] = rec.first_palette_color.unwrap_or([48, 52, 60]);
    let has_orig = rec.original.is_some();
    let format = rec.ext_lower.card_format();
    let (domain_repr, grammar_compound, eff_traits, missing) = rec.card_traits(format);
    let media_kind = format.media_kind;
    let flags = card_flags(missing, media_kind, format.has_alpha, eff_traits);
    TroveCardRect {
        item_idx: idx as u32,
        x,
        y,
        w,
        h,
        aspect,
        r,
        g: gr,
        b,
        has_thumb: u8::from(has_orig || rec.thumb.is_some()),
        star: rec.star.unwrap_or(0).clamp(0, 5) as u8,
        is_deleted: u8::from(rec.is_deleted),
        media_kind,
        flags,
        duration: rec.duration.unwrap_or(0.0).max(0.0),
        width_px: rec_px(rec.width),
        height_px: rec_px(rec.height),
        stack_count,
        triage_flag,
        domain_repr,
        thumb_max_dim: rec.thumb_max_dim,
        grammar_compound,
        traits_lo8: (eff_traits & 0xFF) as u8,
    }
}

#[inline(always)]
#[allow(clippy::too_many_arguments)]
fn make_card_rect_v4(
    rec: &ItemRecord,
    idx: usize,
    x: f32,
    y: f64,
    w: f32,
    h: f32,
    aspect: f32,
    stack_count: u16,
    triage_flag: u8,
) -> TroveCardRectV4 {
    let [r, gr, b] = rec.first_palette_color.unwrap_or([48, 52, 60]);
    let has_orig = rec.original.is_some();
    let format = rec.ext_lower.card_format();
    let (domain_repr, grammar_compound, eff_traits, missing) = rec.card_traits(format);
    let media_kind = format.media_kind;
    let flags = card_flags(missing, media_kind, format.has_alpha, eff_traits);
    let ext_code = format.code;
    let mut mflags = (eff_traits & 0xFFFF_FFFF) as u32;
    if (flags & (1 << 2)) != 0 {
        mflags |= MEDIA_FLAG_HAS_ALPHA;
    }
    // Frozen KNOWN_EXT_TABLE slots 19..=32 are exact 1:1 RAW extensions.
    if (19..=32).contains(&ext_code) {
        mflags |= MEDIA_FLAG_RAW;
    }
    TroveCardRectV4 {
        item_uid: rec.item_uid,
        y,
        item_idx: idx as u32,
        x,
        w,
        h,
        aspect,
        duration: rec.duration.unwrap_or(0.0).max(0.0),
        width_px: rec_px(rec.width),
        height_px: rec_px(rec.height),
        media_flags: mflags,
        ext_code,
        stack_count,
        thumb_max_dim: rec.thumb_max_dim,
        r,
        g: gr,
        b,
        has_thumb: u8::from(has_orig || rec.thumb.is_some()),
        star: rec.star.unwrap_or(0).clamp(0, 5) as u8,
        is_deleted: u8::from(rec.is_deleted),
        media_kind,
        flags,
        triage_flag,
        focal_x: rec.focal_x,
        focal_y: rec.focal_y,
        rotation_q: rec.rotation_q,
        domain_repr,
        grammar_compound,
    }
}

// ============================================================================
// Zero-Cost Monomorphized V3 (f32) / V4 (f64) Layout Engine
// ============================================================================

trait LayoutCoord: Copy {
    const ZERO: Self;
    fn from_f32(v: f32) -> Self;
    fn from_u32(v: u32) -> Self;
    fn add(self, o: Self) -> Self;
    fn sub(self, o: Self) -> Self;
    fn mul(self, o: Self) -> Self;
    fn div(self, o: Self) -> Self;
    fn max_val(self, o: Self) -> Self;
    fn lt(self, o: Self) -> bool;
    /// Non-negative score key preserving IEEE-754 order (for O(log C) min-heap).
    fn score_bits(self) -> u64;
    fn from_score_bits(bits: u64) -> Self;
}

impl LayoutCoord for f32 {
    const ZERO: Self = 0.0;
    #[inline(always)] fn from_f32(v: f32) -> Self { v }
    #[inline(always)] fn from_u32(v: u32) -> Self { v as f32 }
    #[inline(always)] fn add(self, o: Self) -> Self { self + o }
    #[inline(always)] fn sub(self, o: Self) -> Self { self - o }
    #[inline(always)] fn mul(self, o: Self) -> Self { self * o }
    #[inline(always)] fn div(self, o: Self) -> Self { self / o }
    #[inline(always)] fn max_val(self, o: Self) -> Self { self.max(o) }
    #[inline(always)] fn lt(self, o: Self) -> bool { self < o }
    #[inline(always)] fn score_bits(self) -> u64 { self.max(0.0).to_bits() as u64 }
    #[inline(always)] fn from_score_bits(bits: u64) -> Self { f32::from_bits(bits as u32) }
}

impl LayoutCoord for f64 {
    const ZERO: Self = 0.0;
    #[inline(always)] fn from_f32(v: f32) -> Self { f64::from(v) }
    #[inline(always)] fn from_u32(v: u32) -> Self { f64::from(v) }
    #[inline(always)] fn add(self, o: Self) -> Self { self + o }
    #[inline(always)] fn sub(self, o: Self) -> Self { self - o }
    #[inline(always)] fn mul(self, o: Self) -> Self { self * o }
    #[inline(always)] fn div(self, o: Self) -> Self { self / o }
    #[inline(always)] fn max_val(self, o: Self) -> Self { self.max(o) }
    #[inline(always)] fn lt(self, o: Self) -> bool { self < o }
    #[inline(always)] fn score_bits(self) -> u64 { self.max(0.0).to_bits() }
    #[inline(always)] fn from_score_bits(bits: u64) -> Self { f64::from_bits(bits) }
}

trait LayoutSink {
    type Y: LayoutCoord;
    fn reserve(&mut self, n: usize);
    #[allow(clippy::too_many_arguments)]
    fn push(
        &mut self,
        rec: &ItemRecord,
        idx: usize,
        x: f32,
        y: Self::Y,
        w: f32,
        h: f32,
        aspect: f32,
        sc: u16,
        tf: u8,
    );
}

struct V3Sink<'a>(&'a mut Vec<TroveCardRect>);

impl LayoutSink for V3Sink<'_> {
    type Y = f32;
    #[inline(always)]
    fn reserve(&mut self, n: usize) {
        self.0.reserve(n);
    }
    #[inline(always)]
    fn push(
        &mut self,
        rec: &ItemRecord,
        idx: usize,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        aspect: f32,
        sc: u16,
        tf: u8,
    ) {
        self.0.push(make_card_rect(rec, idx, x, y, w, h, aspect, sc, tf));
    }
}

/// Fast-path V4 sink when the caller's buffer fits the entire slice (eliminates Option branches).
struct V4SliceSink<'a> {
    slice: &'a mut [MaybeUninit<TroveCardRectV4>],
    pos: usize,
}

impl LayoutSink for V4SliceSink<'_> {
    type Y = f64;
    #[inline(always)]
    fn reserve(&mut self, _n: usize) {}
    #[inline(always)]
    fn push(
        &mut self,
        rec: &ItemRecord,
        idx: usize,
        x: f32,
        y: f64,
        w: f32,
        h: f32,
        aspect: f32,
        sc: u16,
        tf: u8,
    ) {
        if let Some(slot) = self.slice.get_mut(self.pos) {
            slot.write(make_card_rect_v4(rec, idx, x, y, w, h, aspect, sc, tf));
        }
        self.pos += 1;
    }
}

/// General V4 sink supporting count-only (`None`) or truncated output slices.
struct V4OptSink<'a> {
    out: Option<&'a mut [MaybeUninit<TroveCardRectV4>]>,
    cursor: &'a mut usize,
}

impl LayoutSink for V4OptSink<'_> {
    type Y = f64;
    #[inline(always)]
    fn reserve(&mut self, _n: usize) {}
    #[inline(always)]
    fn push(
        &mut self,
        rec: &ItemRecord,
        idx: usize,
        x: f32,
        y: f64,
        w: f32,
        h: f32,
        aspect: f32,
        sc: u16,
        tf: u8,
    ) {
        if let Some(ref mut buf) = self.out {
            if *self.cursor < buf.len() {
                buf[*self.cursor].write(make_card_rect_v4(rec, idx, x, y, w, h, aspect, sc, tf));
            }
        }
        *self.cursor += 1;
    }
}

#[inline(always)]
fn sift_down_heap(heap: &mut [(u64, usize)], new_key: (u64, usize)) {
    let len = heap.len();
    let mut p = 0usize;
    loop {
        let left = (p << 1) + 1;
        if left >= len {
            break;
        }
        let right = left + 1;
        let mut smallest = left;
        let mut sm_val = heap[left];
        if right < len && heap[right] < sm_val {
            smallest = right;
            sm_val = heap[right];
        }
        if sm_val < new_key {
            heap[p] = sm_val;
            p = smallest;
        } else {
            break;
        }
    }
    heap[p] = new_key;
}

#[inline(always)]
fn item_aspect(rec: &ItemRecord, def_w: f32, def_h: f32, min_a: f32, max_a: f32) -> f32 {
    let rw = rec.width.unwrap_or(def_w as f64) as f32;
    let rh = rec.height.unwrap_or(def_h as f64) as f32;
    if rw.is_finite() && rh.is_finite() && rw > 0.0 && rh > 0.0 {
        let ratio = rw / rh;
        if ratio.is_finite() {
            return ratio.clamp(min_a, max_a);
        }
    }
    1.0
}

#[inline(always)]
fn lookup_view_meta(
    rec: &ItemRecord,
    idx: usize,
    stack_counts: &HashMap<String, u16>,
    collapsed_counts: Option<&HashMap<usize, u16>>,
    triage_map: &HashMap<String, u8>,
) -> (u16, u8) {
    let mut sc = if stack_counts.is_empty() {
        0
    } else {
        stack_counts.get(&rec.id).copied().unwrap_or(0)
    };
    if let Some(cc) = collapsed_counts {
        if let Some(&cnt) = cc.get(&idx) {
            sc = sc.max(cnt);
        }
    }
    let tf = if triage_map.is_empty() {
        rec.triage
    } else {
        triage_map.get(&rec.id).copied().unwrap_or(rec.triage)
    };
    (sc, tf)
}

#[inline(always)]
#[allow(clippy::too_many_arguments)]
fn layout_section_generic<S: LayoutSink>(
    l: &Library,
    indices: &[usize],
    vw: f32,
    cw: f32,
    gx: f32,
    gy: f32,
    cap_h: f32,
    px: f32,
    start_y: S::Y,
    params: &TroveLayoutParamsV3,
    stack_counts: &HashMap<String, u16>,
    collapsed_counts: Option<&HashMap<usize, u16>>,
    triage_map: &HashMap<String, u8>,
    sink: &mut S,
) -> (S::Y, u32) {
    let mode = params.mode;
    let avail = (vw - px * 2.0).max(64.0);
    // A panel slide can fit the current columns into a changing viewport. Keep the
    // nominal card width for masonry scores so mixed aspect ratios stay in their lanes.
    let columns = |nominal_w: f32| {
        let fitting = |width: f32| ((avail + gx) / (width + gx)).floor().max(1.0) as u32;
        match (mode, params._pad[1]) {
            (0 | 1, n) if n > 0 => u32::from(n).min(fitting(16.0)),
            _ => fitting(nominal_w),
        }
    };
    if indices.is_empty() {
        let nominal_w = match mode {
            5 => (cw * 1.45).max(260.0),
            7 => (cw * 2.4).clamp(380.0, 760.0),
            _ => cw,
        };
        let cols = columns(nominal_w);
        return (start_y, cols);
    }

    let records = l.records.as_slice();
    let has_view_meta =
        !stack_counts.is_empty() || !triage_map.is_empty() || collapsed_counts.is_some();
    sink.reserve(indices.len());

    match mode {
        1 => {
            let cols = columns(cw);
            let col_w = ((avail - gx * (cols as f32 - 1.0)) / cols as f32).max(16.0);
            let cell_h = col_w;
            let step_x = col_w + gx;
            let stride_y = S::Y::from_f32(cell_h).add(S::Y::from_f32(cap_h)).add(S::Y::from_f32(gy));
            for (i, &idx) in indices.iter().enumerate() {
                let c = (i as u32) % cols;
                let row = (i as u32) / cols;
                let x = px + c as f32 * step_x;
                let y = start_y.add(S::Y::from_u32(row).mul(stride_y));
                let rec = &records[idx];
                let asp = item_aspect(rec, 1.0, 1.0, 0.35, 3.0);
                let (sc, tf) = if has_view_meta {
                    lookup_view_meta(rec, idx, stack_counts, collapsed_counts, triage_map)
                } else {
                    (0, rec.triage)
                };
                sink.push(rec, idx, x, y, col_w, cell_h, asp, sc, tf);
            }
            let rows = ((indices.len() as u32) + cols - 1) / cols;
            let end_y = start_y
                .add(S::Y::from_u32(rows).mul(stride_y))
                .sub(S::Y::from_f32(gy))
                .max_val(start_y);
            (end_y, cols)
        }
        2 => {
            let avail_j = (vw - px * 2.0).max(120.0);
            let target_h = cw.clamp(20.0, (avail_j * 0.72).max(420.0));
            let mut y = start_y;
            let mut row_items: Vec<(&ItemRecord, usize, f32)> = Vec::with_capacity(16);
            let mut sum_asp = 0.0f32;
            for &idx in indices {
                let rec = &records[idx];
                let asp = item_aspect(rec, 4.0, 3.0, 0.4, 2.8);
                row_items.push((rec, idx, asp));
                sum_asp += asp;
                let gaps = gx * (row_items.len().saturating_sub(1) as f32);
                if sum_asp * target_h + gaps >= avail_j {
                    let row_h = ((avail_j - gaps) / sum_asp).clamp(target_h * 0.5, target_h * 1.65);
                    let mut x = px;
                    for (r_rec, r_idx, r_asp) in row_items.drain(..) {
                        let w = r_asp * row_h;
                        let (sc, tf) = if has_view_meta {
                            lookup_view_meta(r_rec, r_idx, stack_counts, collapsed_counts, triage_map)
                        } else {
                            (0, r_rec.triage)
                        };
                        sink.push(r_rec, r_idx, x, y, w, row_h, r_asp, sc, tf);
                        x += w + gx;
                    }
                    y = y.add(S::Y::from_f32(row_h).add(S::Y::from_f32(cap_h)).add(S::Y::from_f32(gy)));
                    sum_asp = 0.0;
                }
            }
            if !row_items.is_empty() {
                let mut x = px;
                for (r_rec, r_idx, r_asp) in row_items {
                    let w = r_asp * target_h;
                    let (sc, tf) = if has_view_meta {
                        lookup_view_meta(r_rec, r_idx, stack_counts, collapsed_counts, triage_map)
                    } else {
                        (0, r_rec.triage)
                    };
                    sink.push(r_rec, r_idx, x, y, w, target_h, r_asp, sc, tf);
                    x += w + gx;
                }
                y = y.add(S::Y::from_f32(target_h).add(S::Y::from_f32(cap_h)).add(S::Y::from_f32(gy)));
            }
            let cols = ((avail_j + gx) / (cw + gx)).floor().max(1.0) as u32;
            (y.sub(S::Y::from_f32(gy)).max_val(start_y), cols)
        }
        3 => {
            let avail_l = (vw - px * 2.0).max(120.0);
            let row_h = 52.0f32;
            let lg = gy.clamp(4.0, 12.0);
            let step_y = S::Y::from_f32(row_h).add(S::Y::from_f32(lg));
            let mut y = start_y;
            for &idx in indices {
                let rec = &records[idx];
                let (sc, tf) = if has_view_meta {
                    lookup_view_meta(rec, idx, stack_counts, collapsed_counts, triage_map)
                } else {
                    (0, rec.triage)
                };
                sink.push(rec, idx, px, y, avail_l, row_h, 1.0, sc, tf);
                y = y.add(step_y);
            }
            (y.sub(S::Y::from_f32(lg)).max_val(start_y), 1)
        }
        4 | 5 | 6 | 7 => {
            let nominal_w = match mode {
                5 => (cw * 1.45).max(260.0),
                7 => (cw * 2.4).clamp(380.0, 760.0),
                _ => cw,
            };
            let cols = ((avail + gx) / (nominal_w + gx)).floor().max(1.0) as u32;
            let col_w = ((avail - gx * (cols as f32 - 1.0)) / cols as f32).max(16.0);
            let cell_h = match mode {
                5 => (col_w * 0.42).clamp(88.0, 220.0),
                6 => (col_w * 0.85).max(64.0),
                7 => (col_w * 0.24).clamp(86.0, 172.0),
                _ => (col_w * 0.78).max(76.0),
            };
            let cell_asp = if mode == 7 {
                (col_w / cell_h.max(1.0)).clamp(1.0, 6.0)
            } else {
                (col_w / cell_h.max(1.0)).clamp(0.4, 4.0)
            };
            let step_x = col_w + gx;
            let stride_y = S::Y::from_f32(cell_h).add(S::Y::from_f32(cap_h)).add(S::Y::from_f32(gy));
            for (i, &idx) in indices.iter().enumerate() {
                let c = (i as u32) % cols;
                let row = (i as u32) / cols;
                let x = px + c as f32 * step_x;
                let y = start_y.add(S::Y::from_u32(row).mul(stride_y));
                let rec = &records[idx];
                let (sc, tf) = if has_view_meta {
                    lookup_view_meta(rec, idx, stack_counts, collapsed_counts, triage_map)
                } else {
                    (0, rec.triage)
                };
                sink.push(rec, idx, x, y, col_w, cell_h, cell_asp, sc, tf);
            }
            let rows = ((indices.len() as u32) + cols - 1) / cols;
            let end_y = start_y
                .add(S::Y::from_u32(rows).mul(stride_y))
                .sub(S::Y::from_f32(gy))
                .max_val(start_y);
            (end_y, cols)
        }
        _ => {
            let cols = columns(cw);
            let col_w = ((avail - gx * (cols as f32 - 1.0)) / cols as f32).max(16.0);
            let min_h = (col_w * 0.45).max(14.0);
            let max_h = col_w * 2.8;
            let step_x = col_w + gx;
            let extra_y = S::Y::from_f32(cap_h).add(S::Y::from_f32(gy));
            // Scale-invariant column selection normalized by nominal `cw` so continuous viewport
            // width changes within the same `cols` NEVER trigger mid-resize Masonry column flips.
            let norm_extra = extra_y.div(S::Y::from_f32(cw.max(16.0)));
            let c_len = cols as usize;
            if c_len <= 16 {
                let mut col_h = [start_y; 16];
                let mut col_score = [S::Y::ZERO; 16];
                let ch_slice = &mut col_h[..c_len];
                let cs_slice = &mut col_score[..c_len];
                for &idx in indices {
                    let mut best_c = 0usize;
                    let mut best_s = cs_slice[0];
                    for (ci, &sc) in cs_slice.iter().enumerate().skip(1) {
                        if sc.lt(best_s) {
                            best_s = sc;
                            best_c = ci;
                        }
                    }
                    let best_y = ch_slice[best_c];
                    let rec = &records[idx];
                    let asp = item_aspect(rec, 4.0, 3.0, 0.35, 3.0);
                    let h = (col_w / asp).clamp(min_h, max_h);
                    let norm_h = S::Y::from_f32((1.0 / asp).clamp(0.45, 2.8));
                    let x = px + best_c as f32 * step_x;
                    let (sc, tf) = if has_view_meta {
                        lookup_view_meta(rec, idx, stack_counts, collapsed_counts, triage_map)
                    } else {
                        (0, rec.triage)
                    };
                    sink.push(rec, idx, x, best_y, col_w, h, asp, sc, tf);
                    ch_slice[best_c] = best_y.add(S::Y::from_f32(h)).add(extra_y);
                    cs_slice[best_c] = best_s.add(norm_h).add(norm_extra);
                }
                let mut end_y = start_y;
                for &hy in ch_slice.iter() {
                    end_y = end_y.max_val(hy);
                }
                (end_y.sub(S::Y::from_f32(gy)).max_val(start_y), cols)
            } else {
                // High-density macro masonry (> 16 cols): O(log C) min-heap for both V3 (f32) and V4 (f64).
                let mut heap: Vec<(u64, usize)> = (0..c_len).map(|ci| (0u64, ci)).collect();
                let mut col_h: Vec<S::Y> = vec![start_y; c_len];
                let mut max_col_y = start_y;
                for &idx in indices {
                    let (best_bits, best_c) = heap[0];
                    let best_s = S::Y::from_score_bits(best_bits);
                    let best_y = col_h[best_c];
                    let rec = &records[idx];
                    let asp = item_aspect(rec, 4.0, 3.0, 0.35, 3.0);
                    let h = (col_w / asp).clamp(min_h, max_h);
                    let norm_h = S::Y::from_f32((1.0 / asp).clamp(0.45, 2.8));
                    let x = px + best_c as f32 * step_x;
                    let (sc, tf) = if has_view_meta {
                        lookup_view_meta(rec, idx, stack_counts, collapsed_counts, triage_map)
                    } else {
                        (0, rec.triage)
                    };
                    sink.push(rec, idx, x, best_y, col_w, h, asp, sc, tf);
                    let next_y = best_y.add(S::Y::from_f32(h)).add(extra_y);
                    col_h[best_c] = next_y;
                    max_col_y = max_col_y.max_val(next_y);
                    let next_s = best_s.add(norm_h).add(norm_extra);
                    sift_down_heap(&mut heap, (next_s.score_bits(), best_c));
                }
                (max_col_y.sub(S::Y::from_f32(gy)).max_val(start_y), cols)
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn finalize_computed_layout(
    rects: Vec<TroveCardRect>,
    total_height: f32,
    cols: u32,
    cap_h: f32,
    mode: u8,
    sections: Vec<ComputedSectionHeader>,
    item_count: usize,
) -> ComputedLayoutV3 {
    let (bucket_offsets, bucket_indices, bucket_count, bucket_h) =
        build_spatial_buckets(&rects, total_height, cap_h, mode, cols);

    let mut item_to_rect = vec![u32::MAX; item_count];
    for (pos, r) in rects.iter().enumerate() {
        let idx = r.item_idx as usize;
        if idx < item_count {
            item_to_rect[idx] = pos as u32;
        }
    }

    ComputedLayoutV3 {
        rects: rects.into_boxed_slice(),
        total_height,
        cols,
        bucket_h,
        bucket_offsets,
        bucket_indices,
        bucket_count,
        sections,
        item_to_rect_pos: item_to_rect.into_boxed_slice(),
    }
}

pub fn group_by_code_str(code: u8) -> &'static str {
    match code {
        1 => "folder",
        2 => "tag",
        3 => "person",
        4 => "rating",
        5 => "color",
        6 => "format",
        7 => "shape",
        8 => "date",
        9 => "size",
        10 => "resolution",
        11 => "domain",
        12 => "representation",
        13 => "subtype",
        _ => "",
    }
}

enum PreparedGrouping<'a> {
    Flat(Cow<'a, [usize]>),
    /// `(key, label, is_collapsed, total_item_count, visible_indices)`
    Grouped(Vec<(String, String, bool, u32, Vec<usize>)>),
}

struct PreparedLayoutInput<'a> {
    grouping: PreparedGrouping<'a>,
    collapsed_counts: Option<HashMap<usize, u16>>,
}

fn lens_collapse_key(rec: &ItemRecord, expand_font_family: bool) -> Option<String> {
    let dm = rec.domain_meta.as_deref()?;
    let is_font = rec.effective_domain() == AssetDomain::Typography
        || rec.effective_compound_kind() == CompoundKind::FontFamily;
    if is_font && expand_font_family {
        return None;
    }
    if let Some(ref agg) = dm.aggregation_key {
        let trimmed = agg.trim();
        if !trimmed.is_empty() {
            return Some(trimmed.to_string());
        }
    }
    if is_font {
        if let Some(ref fam) = dm.font_family {
            let trimmed = fam.trim();
            if !trimmed.is_empty() {
                return Some(format!("fontfam:{}", trimmed.to_ascii_lowercase()));
            }
        }
    }
    None
}

fn prepare_grouping<'a>(
    l: &Library,
    qry_indices: &'a [usize],
    max_idx: usize,
    group_key: &str,
    collapsed_set: &HashSet<String>,
    hidden_ids: &HashSet<String>,
    lens_flags: u8,
) -> PreparedLayoutInput<'a> {
    let rec_len = l.records.len();
    let collapse_compounds = (lens_flags & LENS_FLAG_COLLAPSE_COMPOUNDS) != 0;
    let expand_font_family = (lens_flags & LENS_FLAG_EXPAND_FONT_FAMILY) != 0;

    let mut collapsed_counts: Option<HashMap<usize, u16>> = None;
    let active_cow: Cow<'a, [usize]> = if !collapse_compounds
        && hidden_ids.is_empty()
        && (qry_indices.is_empty() || max_idx < rec_len)
    {
        Cow::Borrowed(qry_indices)
    } else if !collapse_compounds {
        Cow::Owned(
            qry_indices
                .iter()
                .copied()
                .filter(|&idx| idx < rec_len && !hidden_ids.contains(&l.records[idx].id))
                .collect(),
        )
    } else {
        let mut filtered: Vec<usize> = Vec::with_capacity(qry_indices.len());
        let mut group_slots: HashMap<String, (usize, usize, u16)> = HashMap::new();
        for &idx in qry_indices {
            if idx >= rec_len {
                continue;
            }
            let rec = &l.records[idx];
            if !hidden_ids.is_empty() && hidden_ids.contains(&rec.id) {
                continue;
            }
            if let Some(ckey) = lens_collapse_key(rec, expand_font_family) {
                if let Some(entry) = group_slots.get_mut(&ckey) {
                    entry.2 = entry.2.saturating_add(1);
                    let cur_rep = &l.records[entry.1];
                    if cur_rep.effective_representation() != AssetRepresentation::Compound
                        && rec.effective_representation() == AssetRepresentation::Compound
                    {
                        filtered[entry.0] = idx;
                        entry.1 = idx;
                    }
                    continue;
                }
                let slot = filtered.len();
                filtered.push(idx);
                group_slots.insert(ckey, (slot, idx, 1));
            } else {
                filtered.push(idx);
            }
        }
        let mut counts_map: HashMap<usize, u16> = HashMap::new();
        for (_, (_, rep_idx, cnt)) in group_slots {
            if cnt > 1 {
                counts_map.insert(rep_idx, cnt);
            }
        }
        if !counts_map.is_empty() {
            collapsed_counts = Some(counts_map);
        }
        Cow::Owned(filtered)
    };

    if group_key.is_empty() || group_key == "none" {
        return PreparedLayoutInput {
            grouping: PreparedGrouping::Flat(active_cow),
            collapsed_counts,
        };
    }

    let active_indices = active_cow.as_ref();
    let rows: Vec<&ItemRecord> = active_indices.iter().map(|&idx| &l.records[idx]).collect();
    let groups = crate::group::group_row_positions(&rows, group_key, &l.folder_names)
        .unwrap_or_else(|_| vec![("all".into(), "全部".into(), (0..rows.len()).collect())]);

    let prepared = groups
        .into_iter()
        .map(|(gkey, glabel, row_pos)| {
            let is_collapsed = collapsed_set.contains(&gkey);
            let total_count = row_pos.len().min(u32::MAX as usize) as u32;
            let sec_indices = if is_collapsed {
                Vec::new()
            } else {
                row_pos.into_iter().map(|rp| active_indices[rp]).collect()
            };
            (gkey, glabel, is_collapsed, total_count, sec_indices)
        })
        .collect();
    PreparedLayoutInput {
        grouping: PreparedGrouping::Grouped(prepared),
        collapsed_counts,
    }
}

fn sanitize_params(p: &TroveLayoutParamsV3) -> (f32, f32, f32, f32, f32, f32, f32, f32, f32) {
    (
        sanitize_f32(p.viewport_w, 1000.0, 200.0, 1_000_000.0),
        sanitize_f32(p.gap_x, 0.0, 0.0, 10_000.0),
        sanitize_f32(p.gap_y, 0.0, 0.0, 10_000.0),
        sanitize_f32(p.pad_x, 0.0, 0.0, 10_000.0),
        sanitize_f32(p.pad_top, 0.0, 0.0, 10_000.0),
        sanitize_f32(p.pad_bottom, 0.0, 0.0, 10_000.0),
        sanitize_f32(p.caption_h, 0.0, 0.0, 10_000.0),
        sanitize_f32(p.section_header_h, 24.0, 24.0, 10_000.0),
        sanitize_f32(p.card_w, 200.0, 16.0, 100_000.0),
    )
}

fn compute_layout_v3_from_prepared(
    l: &Library,
    prepared: &PreparedLayoutInput<'_>,
    stack_counts: &HashMap<String, u16>,
    triage_map: &HashMap<String, u8>,
    p: &TroveLayoutParamsV3,
) -> ComputedLayoutV3 {
    let (vw, gx, gy, px, pt, pb, cap_h, sh, cw) = sanitize_params(p);
    let mode = p.mode;
    let collapsed_counts = prepared.collapsed_counts.as_ref();

    match &prepared.grouping {
        PreparedGrouping::Flat(active_indices) => {
            let mut rects = Vec::with_capacity(active_indices.len());
            let mut sink = V3Sink(&mut rects);
            let (end_y, cols) = layout_section_generic(
                l,
                active_indices,
                vw,
                cw,
                gx,
                gy,
                cap_h,
                px,
                pt,
                p,
                stack_counts,
                collapsed_counts,
                triage_map,
                &mut sink,
            );
            finalize_computed_layout(rects, end_y + pb, cols, cap_h, mode, Vec::new(), l.records.len())
        }
        PreparedGrouping::Grouped(groups) => {
            let total_cap: usize = groups.iter().map(|g| g.4.len()).sum();
            let mut rects = Vec::with_capacity(total_cap);
            let mut sections = Vec::with_capacity(groups.len());
            let mut cur_y = pt;
            let mut max_cols = 1u32;

            for (s_i, (gkey, glabel, is_collapsed, total_count, sec_indices)) in
                groups.iter().enumerate()
            {
                if s_i > 0 {
                    cur_y += (gy + 12.0).max(16.0);
                }
                let first_rect_idx = rects.len() as u32;
                sections.push(ComputedSectionHeader {
                    key: gkey.clone(),
                    label: glabel.clone(),
                    y: cur_y,
                    h: sh,
                    item_count: *total_count,
                    first_rect_idx,
                    collapsed: u8::from(*is_collapsed),
                });
                cur_y += sh;

                if !*is_collapsed && !sec_indices.is_empty() {
                    cur_y += 6.0;
                    let mut sink = V3Sink(&mut rects);
                    let (end_y, cols) = layout_section_generic(
                        l,
                        sec_indices,
                        vw,
                        cw,
                        gx,
                        gy,
                        cap_h,
                        px,
                        cur_y,
                        p,
                        stack_counts,
                        collapsed_counts,
                        triage_map,
                        &mut sink,
                    );
                    max_cols = max_cols.max(cols);
                    cur_y = end_y;
                }
            }

            finalize_computed_layout(
                rects,
                (cur_y + pb).max(pt + pb),
                max_cols,
                cap_h,
                mode,
                sections,
                l.records.len(),
            )
        }
    }
}

/// Compute V3 layout in `trove-core` (`opt-level = "s"`).
/// Marked `#[inline(never)]` so Fat LTO never inlines hot layout loops into `opt-level = "z"` FFI glue.
#[inline(never)]
#[allow(clippy::too_many_arguments)]
pub fn compute_layout_v3(
    l: &Library,
    qry_indices: &[usize],
    max_idx: usize,
    collapsed_groups: &HashSet<String>,
    hidden_ids: &HashSet<String>,
    stack_counts: &HashMap<String, u16>,
    triage_map: &HashMap<String, u8>,
    p: &TroveLayoutParamsV3,
) -> ComputedLayoutV3 {
    let group_key = group_by_code_str(p.group_by_code);
    let prepared = prepare_grouping(
        l,
        qry_indices,
        max_idx,
        group_key,
        collapsed_groups,
        hidden_ids,
        p._pad[0],
    );
    compute_layout_v3_from_prepared(l, &prepared, stack_counts, triage_map, p)
}

/// Parallel multi-rung V3 layout computation in `trove-core` (`opt-level = "s"`).
#[inline(never)]
#[allow(clippy::too_many_arguments)]
pub fn compute_layout_v3_rungs(
    l: &Library,
    qry_indices: &[usize],
    max_idx: usize,
    collapsed_groups: &HashSet<String>,
    hidden_ids: &HashSet<String>,
    stack_counts: &HashMap<String, u16>,
    triage_map: &HashMap<String, u8>,
    params_slice: &[TroveLayoutParamsV3],
) -> Vec<ComputedLayoutV3> {
    if params_slice.is_empty() {
        return Vec::new();
    }
    let group_key = group_by_code_str(params_slice[0].group_by_code);
    let base_lens_flags = params_slice[0]._pad[0];
    let prepared = prepare_grouping(
        l,
        qry_indices,
        max_idx,
        group_key,
        collapsed_groups,
        hidden_ids,
        base_lens_flags,
    );

    params_slice
        .par_iter()
        .map(|p| {
            if group_by_code_str(p.group_by_code) == group_key && p._pad[0] == base_lens_flags {
                compute_layout_v3_from_prepared(l, &prepared, stack_counts, triage_map, p)
            } else {
                let alt_prep = prepare_grouping(
                    l,
                    qry_indices,
                    max_idx,
                    group_by_code_str(p.group_by_code),
                    collapsed_groups,
                    hidden_ids,
                    p._pad[0],
                );
                compute_layout_v3_from_prepared(l, &alt_prep, stack_counts, triage_map, p)
            }
        })
        .collect()
}

/// Compute high-precision 64-bit `f64` Y-coordinate layout directly into a caller-owned
/// `TroveCardRectV4` slice, returning both the summary and exact 64-bit grouped section headers
/// (empty for flat layouts). Only the first written_count slots are initialized.
/// Compiled in `trove-core` (`opt-level = "s"`).
/// Marked `#[inline(never)]` so Fat LTO never inlines hot layout loops into `opt-level = "z"` FFI glue.
#[inline(never)]
#[allow(clippy::too_many_arguments)]
pub fn compute_layout_v4_with_sections(
    l: &Library,
    qry_indices: &[usize],
    max_idx: usize,
    collapsed_groups: &HashSet<String>,
    hidden_ids: &HashSet<String>,
    stack_counts: &HashMap<String, u16>,
    triage_map: &HashMap<String, u8>,
    p: &TroveLayoutParamsV3,
    mut out_slice: Option<&mut [MaybeUninit<TroveCardRectV4>]>,
) -> (TroveLayoutSummaryV4, Vec<ComputedSectionHeaderV4>) {
    let group_key = group_by_code_str(p.group_by_code);
    let prepared = prepare_grouping(
        l,
        qry_indices,
        max_idx,
        group_key,
        collapsed_groups,
        hidden_ids,
        p._pad[0],
    );

    let (vw, gx, gy, px, pt_f, pb_f, cap_h, sh_f, cw) = sanitize_params(p);
    let pt = f64::from(pt_f);
    let pb = f64::from(pb_f);
    let sh = f64::from(sh_f);
    let collapsed_counts = prepared.collapsed_counts.as_ref();

    let rects_cap = out_slice.as_ref().map(|s| s.len()).unwrap_or(0);
    let mut cursor = 0usize;
    let mut sections: Vec<ComputedSectionHeaderV4> = Vec::new();

    let (total_height, cols) = match &prepared.grouping {
        PreparedGrouping::Flat(active_indices) => {
            let (end_y, c) = if let Some(buf) = out_slice.as_deref_mut() {
                if active_indices.len() <= buf.len() {
                    let mut sink = V4SliceSink {
                        slice: &mut buf[..active_indices.len()],
                        pos: 0,
                    };
                    let res = layout_section_generic(
                        l, active_indices, vw, cw, gx, gy, cap_h, px, pt, p, stack_counts,
                        collapsed_counts, triage_map, &mut sink,
                    );
                    cursor = sink.pos;
                    res
                } else {
                    let mut sink = V4OptSink { out: Some(buf), cursor: &mut cursor };
                    layout_section_generic(
                        l, active_indices, vw, cw, gx, gy, cap_h, px, pt, p, stack_counts,
                        collapsed_counts, triage_map, &mut sink,
                    )
                }
            } else {
                let mut sink = V4OptSink { out: None, cursor: &mut cursor };
                layout_section_generic(
                    l, active_indices, vw, cw, gx, gy, cap_h, px, pt, p, stack_counts,
                    collapsed_counts, triage_map, &mut sink,
                )
            };
            (end_y + pb, c)
        }
        PreparedGrouping::Grouped(groups) => {
            sections.reserve(groups.len());
            let mut cur_y = pt;
            let mut max_cols = 1u32;
            for (s_i, (gkey, glabel, is_collapsed, total_count, sec_indices)) in
                groups.iter().enumerate()
            {
                if s_i > 0 {
                    cur_y += f64::from((gy + 12.0).max(16.0));
                }
                let first_rect_idx = cursor.min(u32::MAX as usize) as u32;
                sections.push(ComputedSectionHeaderV4 {
                    key: gkey.clone(),
                    label: glabel.clone(),
                    y64: cur_y,
                    h: sh_f,
                    item_count: *total_count,
                    first_rect_idx,
                    collapsed: *is_collapsed,
                });
                cur_y += sh;
                if !*is_collapsed && !sec_indices.is_empty() {
                    cur_y += 6.0;
                    let mut sink = V4OptSink {
                        out: out_slice.as_deref_mut(),
                        cursor: &mut cursor,
                    };
                    let (end_y, c) = layout_section_generic(
                        l, sec_indices, vw, cw, gx, gy, cap_h, px, cur_y, p, stack_counts,
                        collapsed_counts, triage_map, &mut sink,
                    );
                    max_cols = max_cols.max(c);
                    cur_y = end_y;
                }
            }
            ((cur_y + pb).max(pt + pb), max_cols)
        }
    };

    let written = if out_slice.is_some() { cursor.min(rects_cap) } else { 0 };
    (
        TroveLayoutSummaryV4 {
            total_height,
            total_count: cursor,
            written_count: written.min(u32::MAX as usize) as u32,
            cols,
        },
        sections,
    )
}

/// Compute high-precision 64-bit `f64` Y-coordinate layout directly into a caller-owned
/// `TroveCardRectV4` slice, compiled in `trove-core` (`opt-level = "s"`).
#[inline(never)]
#[allow(clippy::too_many_arguments)]
pub fn compute_layout_v4(
    l: &Library,
    qry_indices: &[usize],
    max_idx: usize,
    collapsed_groups: &HashSet<String>,
    hidden_ids: &HashSet<String>,
    stack_counts: &HashMap<String, u16>,
    triage_map: &HashMap<String, u8>,
    p: &TroveLayoutParamsV3,
    out_slice: Option<&mut [TroveCardRectV4]>,
) -> TroveLayoutSummaryV4 {
    compute_layout_v4_with_sections(
        l,
        qry_indices,
        max_idx,
        collapsed_groups,
        hidden_ids,
        stack_counts,
        triage_map,
        p,
        out_slice.map(|rects| {
            // SAFETY: MaybeUninit has the same layout, and both sinks only write
            // complete Copy values. The untouched tail remains initialized.
            unsafe { std::slice::from_raw_parts_mut(rects.as_mut_ptr().cast(), rects.len()) }
        }),
    )
    .0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn card_rect_abi_sizes_are_frozen() {
        assert_eq!(std::mem::size_of::<TroveCardRect>(), 52);
        assert_eq!(std::mem::size_of::<TroveCardRectV4>(), 72);
    }

    #[test]
    fn panel_resize_keeps_mixed_aspect_cards_in_their_columns() {
        use crate::test_support::{make_asset_row, make_upsert, unique_temp_path};
        use trove_store::Store;

        let path = unique_temp_path("trove_fit_columns", ".trovelib");
        let mut store = Store::create_managed(&path, "Columns").unwrap();
        let rows: Vec<_> = (0..72)
            .map(|i| {
                let mut row = make_asset_row(&format!("IMG{i:05}"), "image", "jpg");
                row.width = Some([480.0, 1920.0, 1080.0, 1500.0, 860.0][i % 5]);
                row.height = Some(1080.0);
                make_upsert(row)
            })
            .collect();
        store.upsert_assets_batch(&rows, "create photos").unwrap();
        drop(store);
        let library = Library::open(&path, None).unwrap();
        let indices: Vec<_> = (0..rows.len()).collect();
        let layout = |mode, viewport_w, columns| {
            compute_layout_v3(
                &library,
                &indices,
                indices.len() - 1,
                &HashSet::new(),
                &HashSet::new(),
                &HashMap::new(),
                &HashMap::new(),
                &TroveLayoutParamsV3 {
                    viewport_w,
                    card_w: 240.0,
                    gap_x: 12.0,
                    gap_y: 12.0,
                    caption_h: 28.0,
                    pad_x: 16.0,
                    pad_top: 16.0,
                    pad_bottom: 16.0,
                    section_header_h: 32.0,
                    mode,
                    group_by_code: 0,
                    _pad: [0, columns],
                },
            )
        };
        for mode in [0, 1] {
            let initial = layout(mode, 1144.0, 0);
            assert_eq!(initial.cols, 4);
            assert_eq!(initial.rects.len(), rows.len());
            let column = |r: &TroveCardRect| ((r.x - 16.0) / (r.w + 12.0)).round() as u32;
            for width in [874.0, 960.0, 1144.0, 1240.0, 1380.0] {
                let resized = layout(mode, width, 4);
                assert_eq!(resized.cols, 4);
                assert_eq!(resized.rects[0].w, (width - 68.0) / 4.0);
                assert!(initial
                    .rects
                    .iter()
                    .map(column)
                    .eq(resized.rects.iter().map(column)));
            }
            assert_eq!(layout(mode, 874.0, 0).cols, 3);
            assert_eq!(layout(mode, 1380.0, 0).cols, 5);
        }
        drop(library);
        std::fs::remove_dir_all(path).unwrap();
    }

    #[test]
    fn item_aspect_rejects_non_finite_dimensions() {
        let mut rec = ItemRecord::placeholder();
        rec.width = Some(f64::NAN);
        rec.height = Some(100.0);
        assert_eq!(item_aspect(&rec, 1.0, 1.0, 0.25, 4.0), 1.0);

        rec.width = Some(f64::INFINITY);
        rec.height = Some(100.0);
        assert_eq!(item_aspect(&rec, 1.0, 1.0, 0.25, 4.0), 1.0);

        rec.width = Some(1e308);
        rec.height = Some(1.0);
        assert_eq!(item_aspect(&rec, 1.0, 1.0, 0.25, 4.0), 1.0);

        rec.width = Some(800.0);
        rec.height = Some(400.0);
        assert_eq!(item_aspect(&rec, 1.0, 1.0, 0.25, 4.0), 2.0);
    }

    #[test]
    fn virtual_inline_assets_never_set_missing_bit_in_v3_v4_layout_brief_or_counts() {
        use crate::query::{query_ex, QueryParams};
        use crate::test_support::{make_asset_row, make_upsert, unique_temp_path};
        use std::fs;
        use trove_store::{Store, VirtualAssetCreate};

        let p = unique_temp_path("trove_core_virtual_missing_guard", ".trovelib");
        let _ = fs::remove_dir_all(&p);

        let mut store = Store::create_managed(&p, "VirtualGuardLib").unwrap();
        let (md_id, _) = store
            .create_virtual_asset(
                VirtualAssetCreate {
                    payload_kind: "markdown_note".into(),
                    name: "Design Note".into(),
                    ext: Some("md".into()),
                    body_text: "# Hello\nInline note".into(),
                    ..Default::default()
                },
                "create md virtual",
            )
            .unwrap();
        let (prompt_id, _) = store
            .create_virtual_asset(
                VirtualAssetCreate {
                    payload_kind: "prompt_template".into(),
                    name: "Studio Prompt".into(),
                    ext: Some("md".into()),
                    body_text: "cinematic studio key light".into(),
                    ..Default::default()
                },
                "create prompt virtual",
            )
            .unwrap();
        let (swatch_id, _) = store
            .create_virtual_asset(
                VirtualAssetCreate {
                    payload_kind: "palette".into(),
                    name: "Sunset Swatch".into(),
                    ext: Some("json".into()),
                    body_json: Some(r##"{"colors":["#FF5533","#224488"]}"##.into()),
                    ..Default::default()
                },
                "create swatch virtual",
            )
            .unwrap();
        let (curve_id, _) = store
            .create_virtual_asset(
                VirtualAssetCreate {
                    payload_kind: "easing_curve".into(),
                    name: "Spring Ease".into(),
                    ext: Some("json".into()),
                    body_json: Some(r#"{"points":[0.2,0.8,0.2,1.0]}"#.into()),
                    ..Default::default()
                },
                "create curve virtual",
            )
            .unwrap();
        drop(store);

        let lib = Library::open(&p, None).unwrap();
        assert_eq!(lib.records.len(), 4);

        // (1) & (3) Every inline virtual asset: is_missing == false, brief_json has missing=false + representation="virtual".
        for vid in [&md_id, &prompt_id, &swatch_id, &curve_id] {
            let idx = lib.id_to_idx[vid];
            let rec = &lib.records[idx];
            assert!(rec.original.is_none(), "virtual asset {vid} has no disk original");
            assert!(rec.is_virtual(), "virtual asset {vid} must be virtual");
            assert!(!rec.is_missing(), "virtual asset {vid} must NOT be missing");
            let bv: serde_json::Value =
                serde_json::from_str(rec.brief_json()).expect("valid brief_json");
            assert_eq!(bv["missing"], serde_json::json!(false));
            assert_eq!(bv["representation"], serde_json::json!("virtual"));
            assert!(bv["domain"].as_str().is_some_and(|s| !s.is_empty()));
            assert_ne!(
                bv["traitsBits"].as_u64().unwrap_or(0) & trait_bits::IS_VIRTUAL,
                0
            );
        }

        // (4) mcp_item_counts + library missing tracking report 0 missing.
        assert_eq!(lib.mcp_item_counts(), (4, 4, 0));
        assert_eq!(lib.missing_alive_count, 0);
        assert!(lib.missing_ids.is_empty());

        // is:missing query matches 0 items.
        let (q_rows, q_total, _) = query_ex(
            &lib,
            &QueryParams {
                q: Some("is:missing"),
                ..Default::default()
            },
        );
        assert_eq!(q_total, 0);
        assert!(q_rows.is_empty());

        // (2) V4 & V3 layouts must clear flags bit 0 (missing_bit) on all virtual assets across modes.
        let all_indices: Vec<usize> = (0..lib.records.len()).collect();
        let empty_set: HashSet<String> = HashSet::new();
        let empty_stacks: HashMap<String, u16> = HashMap::new();
        let empty_triage: HashMap<String, u8> = HashMap::new();
        for mode in [0u8, 1, 2, 3] {
            let params = TroveLayoutParamsV3 {
                viewport_w: 1200.0,
                card_w: 220.0,
                gap_x: 12.0,
                gap_y: 12.0,
                caption_h: 28.0,
                pad_x: 16.0,
                pad_top: 16.0,
                pad_bottom: 16.0,
                section_header_h: 32.0,
                mode,
                group_by_code: 0,
                _pad: [0, 0],
            };
            let mut v4_buf = vec![
                TroveCardRectV4 {
                    item_uid: 0,
                    y: 0.0,
                    item_idx: 0,
                    x: 0.0,
                    w: 0.0,
                    h: 0.0,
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
                    star: 0,
                    is_deleted: 0,
                    media_kind: 0,
                    flags: 0,
                    triage_flag: 0,
                    focal_x: 128,
                    focal_y: 128,
                    rotation_q: 0,
                    domain_repr: 0,
                    grammar_compound: 0,
                };
                lib.records.len()
            ];
            let summary = compute_layout_v4(
                &lib,
                &all_indices,
                all_indices.len() - 1,
                &empty_set,
                &empty_set,
                &empty_stacks,
                &empty_triage,
                &params,
                Some(&mut v4_buf),
            );
            assert_eq!(summary.written_count as usize, 4);
            for rect in &v4_buf {
                assert_eq!(
                    rect.flags & 1,
                    0,
                    "V4 mode={mode} item_idx={} must NOT set missing flag bit",
                    rect.item_idx
                );
            }

            let v3 = compute_layout_v3(
                &lib,
                &all_indices,
                all_indices.len() - 1,
                &empty_set,
                &empty_set,
                &empty_stacks,
                &empty_triage,
                &params,
            );
            assert_eq!(v3.rects.len(), 4);
            for rect in v3.rects.iter() {
                assert_eq!(
                    rect.flags & 1,
                    0,
                    "V3 mode={mode} item_idx={} must NOT set missing flag bit",
                    rect.item_idx
                );
            }
        }

        // Control: insert a genuinely missing file-backed atomic asset and verify it IS flagged.
        drop(lib);
        {
            let mut store = Store::open_managed(&p).unwrap();
            let mut missing_row = make_asset_row("REALMISS1", "lost_photo", "png");
            missing_row.is_missing = true;
            store
                .upsert_assets_batch(&[make_upsert(missing_row)], "insert missing atomic")
                .unwrap();
        }
        let lib2 = Library::open(&p, None).unwrap();
        assert_eq!(lib2.mcp_item_counts(), (5, 5, 1));
        assert_eq!(lib2.missing_alive_count, 1);
        assert!(lib2.missing_ids.contains("REALMISS1"));

        let miss_idx = lib2.id_to_idx["REALMISS1"];
        assert!(lib2.records[miss_idx].is_missing());
        let miss_brief: serde_json::Value =
            serde_json::from_str(lib2.records[miss_idx].brief_json()).unwrap();
        assert_eq!(miss_brief["missing"], serde_json::json!(true));
        assert_eq!(miss_brief["representation"], serde_json::json!("atomic"));

        let all2: Vec<usize> = (0..lib2.records.len()).collect();
        let params = TroveLayoutParamsV3 {
            viewport_w: 1200.0,
            card_w: 220.0,
            gap_x: 12.0,
            gap_y: 12.0,
            caption_h: 28.0,
            pad_x: 16.0,
            pad_top: 16.0,
            pad_bottom: 16.0,
            section_header_h: 32.0,
            mode: 0,
            group_by_code: 0,
            _pad: [0, 0],
        };
        let mut v4_buf2 = vec![
            TroveCardRectV4 {
                item_uid: 0,
                y: 0.0,
                item_idx: 0,
                x: 0.0,
                w: 0.0,
                h: 0.0,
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
                star: 0,
                is_deleted: 0,
                media_kind: 0,
                flags: 0,
                triage_flag: 0,
                focal_x: 128,
                focal_y: 128,
                rotation_q: 0,
                domain_repr: 0,
                grammar_compound: 0,
            };
            lib2.records.len()
        ];
        compute_layout_v4(
            &lib2,
            &all2,
            all2.len() - 1,
            &empty_set,
            &empty_set,
            &empty_stacks,
            &empty_triage,
            &params,
            Some(&mut v4_buf2),
        );
        for rect in &v4_buf2 {
            let expected_missing = u8::from(rect.item_idx as usize == miss_idx);
            assert_eq!(rect.flags & 1, expected_missing);
        }

        let (q_rows2, q_total2, _) = query_ex(
            &lib2,
            &QueryParams {
                q: Some("is:missing"),
                ..Default::default()
            },
        );
        assert_eq!(q_total2, 1);
        assert_eq!(q_rows2.len(), 1);
        assert_eq!(q_rows2[0].id, "REALMISS1");

        let _ = fs::remove_dir_all(&p);
    }
}
