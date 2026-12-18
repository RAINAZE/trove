use super::*;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SortField {
    Btime,
    Mtime,
    Name,
    Ext,
    Size,
    Px,
    Star,
    Duration,
    Color,
    Random,
    Relevance,
    Members,
    Domain,
    Bpm,
    Lufs,
    MeshTriangles,
    PageCount,
    PlayCount,
    LastViewed,
    Bm25,
}

/// Deterministic zero-allocation 64-bit mixing function used by `random_seed_<u64>` sorting.
#[inline]
pub fn splitmix64(mut x: u64) -> u64 {
    x = x.wrapping_add(0x9E37_79B9_7F4A_7C15);
    x = (x ^ (x >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
    x = (x ^ (x >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
    x ^ (x >> 31)
}

/// Extract an explicit `<u64>` shuffle seed from `random_seed_<u64>` sort strings.
#[inline]
pub fn parse_random_seed(sort: &str) -> Option<u64> {
    sort.strip_prefix("random_seed_")?.parse::<u64>().ok()
}

pub fn parse_sort(sort: &str) -> (SortField, bool) {
    let (f, dir) = match sort.split_once('_') {
        Some((a, b)) => (a, b),
        None => (sort, "desc"),
    };
    let field = match f {
        "btime" => SortField::Btime,
        "mtime" => SortField::Mtime,
        "name" => SortField::Name,
        "ext" => SortField::Ext,
        "size" => SortField::Size,
        "px" => SortField::Px,
        "star" => SortField::Star,
        "duration" => SortField::Duration,
        "color" => SortField::Color,
        "random" => SortField::Random,
        "relevance" => SortField::Relevance,
        "members" => SortField::Members,
        "domain" => SortField::Domain,
        "bpm" => SortField::Bpm,
        "lufs" => SortField::Lufs,
        "tris" | "triangles" => SortField::MeshTriangles,
        "pages" => SortField::PageCount,
        "playcount" => SortField::PlayCount,
        "lastviewed" => SortField::LastViewed,
        "bm25" => SortField::Bm25,
        _ => return (SortField::Btime, false),
    };
    let asc = dir == "asc";
    (field, asc)
}

#[inline]
pub fn cmp_items(a: &ItemRecord, b: &ItemRecord, field: SortField, asc: bool) -> std::cmp::Ordering {
    use std::cmp::Ordering;
    match field {
        SortField::Bpm => {
            let ba = a.domain_meta.as_deref().and_then(|d| d.audio_bpm);
            let bb = b.domain_meta.as_deref().and_then(|d| d.audio_bpm);
            return match (ba, bb) {
                (Some(x), Some(y)) => {
                    let ord = x.total_cmp(&y);
                    let dir = if asc { ord } else { ord.reverse() };
                    dir.then_with(|| a.name_lower().cmp(b.name_lower()))
                }
                (Some(_), None) => Ordering::Less,
                (None, Some(_)) => Ordering::Greater,
                (None, None) => a.name_lower().cmp(b.name_lower()),
            };
        }
        SortField::Lufs => {
            let la = a.domain_meta.as_deref().and_then(|d| d.audio_lufs);
            let lb = b.domain_meta.as_deref().and_then(|d| d.audio_lufs);
            return match (la, lb) {
                (Some(x), Some(y)) => {
                    let ord = x.total_cmp(&y);
                    let dir = if asc { ord } else { ord.reverse() };
                    dir.then_with(|| a.name_lower().cmp(b.name_lower()))
                }
                (Some(_), None) => Ordering::Less,
                (None, Some(_)) => Ordering::Greater,
                (None, None) => a.name_lower().cmp(b.name_lower()),
            };
        }
        SortField::MeshTriangles => {
            let ta = a.domain_meta.as_deref().and_then(|d| d.mesh_triangles);
            let tb = b.domain_meta.as_deref().and_then(|d| d.mesh_triangles);
            return match (ta, tb) {
                (Some(x), Some(y)) => {
                    let ord = x.cmp(&y);
                    let dir = if asc { ord } else { ord.reverse() };
                    dir.then_with(|| a.name_lower().cmp(b.name_lower()))
                }
                (Some(_), None) => Ordering::Less,
                (None, Some(_)) => Ordering::Greater,
                (None, None) => a.name_lower().cmp(b.name_lower()),
            };
        }
        SortField::PageCount => {
            let pa = a.domain_meta.as_deref().and_then(|d| d.page_count);
            let pb = b.domain_meta.as_deref().and_then(|d| d.page_count);
            return match (pa, pb) {
                (Some(x), Some(y)) => {
                    let ord = x.cmp(&y);
                    let dir = if asc { ord } else { ord.reverse() };
                    dir.then_with(|| a.name_lower().cmp(b.name_lower()))
                }
                (Some(_), None) => Ordering::Less,
                (None, Some(_)) => Ordering::Greater,
                (None, None) => a.name_lower().cmp(b.name_lower()),
            };
        }
        _ => {}
    }
    let raw = match field {
        SortField::Btime => a.btime.unwrap_or(0).cmp(&b.btime.unwrap_or(0)),
        SortField::Mtime => a.mtime_opt().unwrap_or(0).cmp(&b.mtime_opt().unwrap_or(0)),
        SortField::Name => a.name_lower().cmp(b.name_lower()),
        SortField::Ext => a.ext_lower.cmp(&b.ext_lower).then_with(|| a.name_lower().cmp(b.name_lower())),
        SortField::Size => a.size.unwrap_or(0).cmp(&b.size.unwrap_or(0)),
        SortField::Px => a.px.total_cmp(&b.px),
        SortField::Star => a.star.unwrap_or(0).cmp(&b.star.unwrap_or(0)),
        SortField::Duration => a.duration.unwrap_or(0.0).total_cmp(&b.duration.unwrap_or(0.0)),
        SortField::Members => a.compound_count.cmp(&b.compound_count).then_with(|| a.name_lower().cmp(b.name_lower())),
        SortField::Domain => (a.effective_domain() as u8).cmp(&(b.effective_domain() as u8)).then_with(|| a.name_lower().cmp(b.name_lower())),
        SortField::Color
        | SortField::Random
        | SortField::Relevance
        | SortField::Bpm
        | SortField::Lufs
        | SortField::MeshTriangles
        | SortField::PageCount
        | SortField::PlayCount
        | SortField::LastViewed
        | SortField::Bm25 => Ordering::Equal,
    };
    if asc { raw } else { raw.reverse() }
}

/// Library-aware comparator supporting `SortField::Color` (OKLCH sort keys) and
/// watch-footprint sorts (`SortField::PlayCount`, `SortField::LastViewed`).
#[inline]
pub fn cmp_items_lib(
    lib: &Library,
    a: &ItemRecord,
    b: &ItemRecord,
    field: SortField,
    asc: bool,
) -> std::cmp::Ordering {
    use std::cmp::Ordering;
    if field == SortField::Color {
        let ka = lib.color_keys.get(a.order_pos).copied().unwrap_or(u32::MAX);
        let kb = lib.color_keys.get(b.order_pos).copied().unwrap_or(u32::MAX);
        match (ka == u32::MAX, kb == u32::MAX) {
            (true, true) => return a.order_pos.cmp(&b.order_pos),
            (true, false) => return Ordering::Greater,
            (false, true) => return Ordering::Less,
            (false, false) => {
                let ord = if asc { ka.cmp(&kb) } else { kb.cmp(&ka) };
                return ord.then_with(|| a.order_pos.cmp(&b.order_pos));
            }
        }
    }
    if field == SortField::PlayCount {
        if lib.watch_stats_by_id.is_empty() {
            return a.order_pos.cmp(&b.order_pos);
        }
        let pa = lib.watch_stats_by_id.get_uid(a.item_uid).map_or(0, |s| s.pc);
        let pb = lib.watch_stats_by_id.get_uid(b.item_uid).map_or(0, |s| s.pc);
        let ord = if asc { pa.cmp(&pb) } else { pb.cmp(&pa) };
        return ord.then_with(|| a.order_pos.cmp(&b.order_pos));
    }
    if field == SortField::LastViewed {
        if lib.watch_stats_by_id.is_empty() {
            return a.order_pos.cmp(&b.order_pos);
        }
        let la = lib.watch_stats_by_id.get_uid(a.item_uid).map(|s| s.lv).filter(|&v| v > 0);
        let lb = lib.watch_stats_by_id.get_uid(b.item_uid).map(|s| s.lv).filter(|&v| v > 0);
        return match (la, lb) {
            (Some(x), Some(y)) => {
                let ord = if asc { x.cmp(&y) } else { y.cmp(&x) };
                ord.then_with(|| a.order_pos.cmp(&b.order_pos))
            }
            (Some(_), None) => Ordering::Less,
            (None, Some(_)) => Ordering::Greater,
            (None, None) => a.order_pos.cmp(&b.order_pos),
        };
    }
    cmp_items(a, b, field, asc)
}
