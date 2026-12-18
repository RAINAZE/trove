//! Query syntax parser (`split_query`, `parse_date_value`), inverted index candidate
//! selection, single-pass multi-field sorting, and `query_ex` / `query_v2_ranked`.

pub(crate) mod explanation;
mod compiler;
use compiler::compile_token_filter;
mod ranking;
pub use ranking::score_bm25f_candidates;
use ranking::{record_field_tfs, BM25F_NUM_FIELDS};
mod ordering;
pub use ordering::{cmp_items, cmp_items_lib, parse_random_seed, parse_sort, splitmix64, SortField};
mod execution;
pub use execution::{query_count_only, query_ex, query_v2, query_v2_filtered, query_v2_indices, query_v2_ranked};
mod board_colors;
mod filing;
mod organize;
mod people;

use chrono::{Datelike, Duration, Local, NaiveDate};
use rand::seq::SliceRandom;
use rand::SeedableRng;
use regex::Regex;
use std::borrow::Cow;
use std::collections::{HashMap, HashSet};
use std::sync::LazyLock;
use trove_conditions::{
    aspect_ratio_matches_compiled, compile_aspect_ratio, compile_conditions,
    expand_tag_ontology_term, link_kind_bit, normalize_c2pa_source, normalize_key_to_camelot,
    pbr_slot_name_to_mask, resolution_tier_name_to_rank, resolution_tier_rank, with_alnum_lower,
    AspectTarget, CompiledConditions, EvalContext, EvalItem,
};
use trove_types::{
    color_bucket_of_rgb, day_start_ms as types_day_start_ms, hex_to_rgb, oklab_dist_sq,
    rgb_to_oklab, trait_bit_from_name, trait_bits, type_set, AssetDomain, AssetRepresentation,
    AssetSubtype, CompoundKind, DAY_MS,
};

use crate::library::{Library, RecordOrder};
use crate::record::{contains_ignore_case, ItemRecord};

static FILTER_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)^(-)?(tag|ext|type|domain|rep|representation|subtype|trait|has|compound|members|font|license|cjk|fontstyle|lang|bpm|key|lufs|ucs|tris|triangles|pbr|arch|pages|site|fps|codec|ratio|res|bitrate|hasaudio|silent|mute|log|markers|bookmarks|unwatched|watched|playcount|lastviewed|aesthetic|sharp|sharpness|blur|is|vlm|caption|style|lighting|mood|link|revs|revisions|c2pa|comments|name|url|annotation|folder|person|peoplecount|shot|prompt|model|generator|lora|seed|sampler|steps|cfg|triage|camera|lens|taken|iso|aperture|shutter|focal|focalLength|duration|color|tone|tonekey|contrast|hue|chroma|temp|split|black|star|w|h|px|size|btime|mtime|createTime|timestamp)\s*(>=|<=|!=|>|<|=|:)\s*(.+)$")
        .unwrap()
});

static REL_DATE_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)^(?:(?:last|past)[_-]?)?(\d{1,4})\s*([dwmy])$").unwrap()
});

static ZH_REL_DATE_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^(?:最近|近|过去)\s*(\d{1,4})\s*(天|日|周|个月|月|年)$").unwrap()
});

static ABS_DATE_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^(\d{4})(?:-(\d{1,2})(?:-(\d{1,2}))?)?$").unwrap()
});

/// Split a search query into tokens, honoring quoted phrases and separating standalone
/// parentheses `(` / `)` (and `-(`) outside quotes for boolean expression parsing.
pub fn split_query(q: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut buf = String::new();
    let mut quoted = false;
    let chars: Vec<char> = q.chars().collect();
    let mut i = 0usize;
    while i < chars.len() {
        let ch = chars[i];
        if ch == '"' {
            // A doubled quote inside a phrase represents a literal quote in a name.
            if quoted && chars.get(i + 1) == Some(&'"') {
                buf.push('"');
                i += 2;
            } else {
                quoted = !quoted;
                i += 1;
            }
        } else if !quoted && ch.is_whitespace() {
            if !buf.is_empty() {
                out.push(std::mem::take(&mut buf));
            }
            i += 1;
        } else if !quoted && ch == '(' {
            if buf == "-" {
                buf.clear();
                out.push("-(".to_string());
            } else {
                if !buf.is_empty() {
                    out.push(std::mem::take(&mut buf));
                }
                out.push("(".to_string());
            }
            i += 1;
        } else if !quoted && ch == ')' {
            if !buf.is_empty() {
                out.push(std::mem::take(&mut buf));
            }
            out.push(")".to_string());
            i += 1;
        } else {
            buf.push(ch);
            i += 1;
        }
    }
    if !buf.is_empty() {
        out.push(buf);
    }
    out
}

#[inline]
fn day_start_ms(d: NaiveDate) -> i64 {
    types_day_start_ms(d).unwrap_or(0)
}

fn shift_months(d: NaiveDate, n: i32) -> NaiveDate {
    let total_m = (d.year() * 12 + (d.month() as i32 - 1)) + n;
    let y = total_m.div_euclid(12);
    let m0 = total_m.rem_euclid(12) as u32 + 1;
    let next_first = if m0 == 12 {
        NaiveDate::from_ymd_opt(y + 1, 1, 1)
    } else {
        NaiveDate::from_ymd_opt(y, m0 + 1, 1)
    }
    .unwrap();
    let last_day = (next_first - Duration::days(1)).day();
    NaiveDate::from_ymd_opt(y, m0, d.day().min(last_day)).unwrap()
}

fn shift_years(d: NaiveDate, n: i32) -> NaiveDate {
    let y = d.year() + n;
    NaiveDate::from_ymd_opt(y, d.month(), d.day())
        .unwrap_or_else(|| NaiveDate::from_ymd_opt(y, 2, 28).unwrap())
}

pub fn parse_date_value(raw: &str) -> Option<(i64, i64)> {
    let s = raw.trim();
    if s.is_empty() {
        return None;
    }
    let d0 = Local::now().date_naive();
    if let Some(c) = REL_DATE_RE.captures(s) {
        let n: i64 = c[1].parse().ok()?;
        if n <= 0 {
            return None;
        }
        let start = match c[2].to_ascii_lowercase().as_str() {
            "d" => d0 - Duration::days(n - 1),
            "w" => d0 - Duration::days(n * 7 - 1),
            "m" => shift_months(d0, -(n as i32)) + Duration::days(1),
            _ => shift_years(d0, -(n as i32)) + Duration::days(1),
        };
        return Some((day_start_ms(start), day_start_ms(d0 + Duration::days(1)) - 1));
    }
    if let Some(c) = ZH_REL_DATE_RE.captures(s) {
        let n: i64 = c[1].parse().ok()?;
        if n <= 0 {
            return None;
        }
        let start = match &c[2] {
            "天" | "日" => d0 - Duration::days(n - 1),
            "周" => d0 - Duration::days(n * 7 - 1),
            "月" | "个月" => shift_months(d0, -(n as i32)) + Duration::days(1),
            _ => shift_years(d0, -(n as i32)) + Duration::days(1),
        };
        return Some((day_start_ms(start), day_start_ms(d0 + Duration::days(1)) - 1));
    }
    let s_low = s.to_ascii_lowercase();
    match s_low.as_str() {
        "今天" | "今日" | "today" => {
            return Some((day_start_ms(d0), day_start_ms(d0 + Duration::days(1)) - 1));
        }
        "昨天" | "昨日" | "yesterday" => {
            let yday = d0 - Duration::days(1);
            return Some((day_start_ms(yday), day_start_ms(d0) - 1));
        }
        "本周" | "这周" | "thisweek" | "this_week" | "this-week" => {
            let start = d0 - Duration::days(d0.weekday().num_days_from_monday() as i64);
            return Some((day_start_ms(start), day_start_ms(d0 + Duration::days(1)) - 1));
        }
        "本月" | "这个月" | "thismonth" | "this_month" | "this-month" => {
            let start = NaiveDate::from_ymd_opt(d0.year(), d0.month(), 1)?;
            return Some((day_start_ms(start), day_start_ms(d0 + Duration::days(1)) - 1));
        }
        "今年" | "本年" | "thisyear" | "this_year" | "this-year" => {
            let start = NaiveDate::from_ymd_opt(d0.year(), 1, 1)?;
            return Some((day_start_ms(start), day_start_ms(d0 + Duration::days(1)) - 1));
        }
        "最近一周" | "近一周" | "过去一周" => {
            let start = d0 - Duration::days(6);
            return Some((day_start_ms(start), day_start_ms(d0 + Duration::days(1)) - 1));
        }
        "最近一月" | "近一月" | "最近一个月" | "近一个月" | "过去一个月" => {
            let start = d0 - Duration::days(29);
            return Some((day_start_ms(start), day_start_ms(d0 + Duration::days(1)) - 1));
        }
        _ => {}
    }
    let c = ABS_DATE_RE.captures(s)?;
    let y: i32 = c[1].parse().ok()?;
    if !(1970..=9999).contains(&y) {
        return None;
    }
    let mo: Option<u32> = c.get(2).and_then(|m| m.as_str().parse().ok());
    let dy: Option<u32> = c.get(3).and_then(|m| m.as_str().parse().ok());
    let (first, last) = match (mo, dy) {
        (Some(m), Some(d)) => {
            let dt = NaiveDate::from_ymd_opt(y, m, d)?;
            (dt, dt)
        }
        (Some(m), None) => {
            let f = NaiveDate::from_ymd_opt(y, m, 1)?;
            let l = shift_months(f, 1) - Duration::days(1);
            (f, l)
        }
        _ => (NaiveDate::from_ymd_opt(y, 1, 1)?, NaiveDate::from_ymd_opt(y, 12, 31)?),
    };
    Some((day_start_ms(first), day_start_ms(last + Duration::days(1)) - 1))
}

fn parse_num_filter(raw: &str) -> Option<f64> {
    let s = raw.trim().to_ascii_lowercase();
    let s = s.strip_prefix("f/").unwrap_or(&s);
    if let Some((num_s, den_s)) = s.split_once('/') {
        if let (Ok(n), Ok(d)) = (num_s.trim().parse::<f64>(), den_s.trim().parse::<f64>()) {
            if d.abs() > f64::EPSILON {
                return Some(n / d);
            }
        }
    }
    let units = [
        ("kb", 1024.0),
        ("mb", 1024.0 * 1024.0),
        ("gb", 1024.0 * 1024.0 * 1024.0),
        ("k", 1024.0),
        ("m", 1024.0 * 1024.0),
        ("g", 1024.0 * 1024.0 * 1024.0),
    ];
    for (u, mul) in units {
        if let Some(prefix) = s.strip_suffix(u) {
            if !prefix.is_empty() {
                if let Ok(v) = prefix.parse::<f64>() {
                    return Some(v * mul);
                }
            }
        }
    }
    s.parse::<f64>().ok()
}

fn parse_duration_filter(raw: &str) -> Option<f64> {
    let s = raw.trim().to_ascii_lowercase();
    if let Some(p) = s.strip_suffix("ms") {
        if let Ok(v) = p.parse::<f64>() {
            return Some(v / 1000.0);
        }
    }
    if let Some(p) = s.strip_suffix('s') {
        if let Ok(v) = p.parse::<f64>() {
            return Some(v);
        }
    }
    if let Some(p) = s.strip_suffix('m') {
        if let Ok(v) = p.parse::<f64>() {
            return Some(v * 60.0);
        }
    }
    if let Some(p) = s.strip_suffix('h') {
        if let Ok(v) = p.parse::<f64>() {
            return Some(v * 3600.0);
        }
    }
    s.parse::<f64>().ok()
}

fn parse_num_range(raw: &str, is_duration: bool) -> Option<(f64, f64)> {
    let s = raw.trim();
    let parse_one = |part: &str| -> Option<f64> {
        if is_duration {
            parse_duration_filter(part)
        } else {
            parse_num_filter(part)
        }
    };
    if let Some((a, b)) = s.split_once("..") {
        let lo = parse_one(a)?;
        let hi = parse_one(b)?;
        if lo.is_finite() && hi.is_finite() {
            return Some((lo.min(hi), lo.max(hi)));
        }
        return None;
    }
    if !s.starts_with('-') {
        if let Some((a, b)) = s.split_once('-') {
            if !a.trim().is_empty() && !b.trim().is_empty() && !b.trim().starts_with('-') {
                if let (Some(lo), Some(hi)) = (parse_one(a), parse_one(b)) {
                    if lo.is_finite() && hi.is_finite() {
                        return Some((lo.min(hi), lo.max(hi)));
                    }
                }
            }
        }
    }
    None
}

fn parse_triage_val(raw: &str) -> Option<u8> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "pick" | "picked" | "p" | "1" | "flag" | "flagged" | "精选" => Some(1),
        "reject" | "rejected" | "x" | "2" | "淘汰" => Some(2),
        "none" | "unflagged" | "unset" | "0" | "未标记" => Some(0),
        _ => None,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum CmpOp {
    Eq,
    Ne,
    Gt,
    Ge,
    Lt,
    Le,
}

impl CmpOp {
    #[inline]
    fn parse(op: &str) -> Self {
        match op {
            ">" => Self::Gt,
            ">=" => Self::Ge,
            "<" => Self::Lt,
            "<=" => Self::Le,
            "!=" => Self::Ne,
            _ => Self::Eq,
        }
    }

    #[inline]
    fn cmp_f64(self, v: f64, target: f64) -> bool {
        match self {
            Self::Gt => v > target,
            Self::Ge => v >= target,
            Self::Lt => v < target,
            Self::Le => v <= target,
            Self::Ne => (v - target).abs() > 1e-6,
            Self::Eq => (v - target).abs() <= 1e-6,
        }
    }

    #[inline]
    fn cmp_u8(self, a: u8, b: u8) -> bool {
        match self {
            Self::Gt => a > b,
            Self::Ge => a >= b,
            Self::Lt => a < b,
            Self::Le => a <= b,
            Self::Ne => a != b,
            Self::Eq => a == b,
        }
    }
}

#[inline]
fn parse_bool_flag(raw: &str) -> Option<bool> {
    let s = raw.trim();
    if s.eq_ignore_ascii_case("1")
        || s.eq_ignore_ascii_case("true")
        || s.eq_ignore_ascii_case("yes")
        || s.eq_ignore_ascii_case("on")
    {
        Some(true)
    } else if s.eq_ignore_ascii_case("0")
        || s.eq_ignore_ascii_case("false")
        || s.eq_ignore_ascii_case("no")
        || s.eq_ignore_ascii_case("off")
    {
        Some(false)
    } else {
        None
    }
}

#[derive(Debug, Clone)]
enum TagMatcher {
    One(String),
    Small(Vec<String>),
    Large(HashSet<String>),
}

impl TagMatcher {
    fn from_expanded(expanded: Vec<String>) -> Self {
        match expanded.len() {
            1 => Self::One(expanded.into_iter().next().unwrap()),
            0..=2 => Self::Small(expanded),
            _ => Self::Large(expanded.into_iter().collect()),
        }
    }

    #[inline]
    fn matches(&self, tags: &[String]) -> bool {
        match self {
            Self::One(want) => tags.iter().any(|t| eq_lower(t, want)),
            Self::Small(wants) => tags.iter().any(|t| wants.iter().any(|w| eq_lower(t, w))),
            Self::Large(set) => tags.iter().any(|t| {
                if t.is_ascii() && t.bytes().all(|b| !b.is_ascii_uppercase()) {
                    set.contains(t.as_str())
                } else {
                    set.contains(t.to_lowercase().as_str())
                }
            }),
        }
    }
}

#[derive(Debug, Clone)]
enum ColorTarget {
    HexLab([f32; 3]),
    Bucket(String),
}

#[derive(Debug, Clone, Copy)]
enum DateField {
    Btime,
    Mtime,
    TakenAt,
    Shot,
}

#[derive(Debug, Clone, Copy)]
enum StrField {
    Name,
    Url,
    Annotation,
    Prompt,
    Model,
    Generator,
    Lora,
    Seed,
    Sampler,
    Camera,
    Lens,
    FontFamily,
    FontLicense,
    FontStyle,
    AigcArch,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum U8Field {
    Triage,
    Domain,
    Representation,
    Subtype,
    CompoundKind,
}

#[derive(Debug, Clone)]
enum TokenFilter {
    Tag { expanded: Vec<String>, matcher: TagMatcher, neg: bool },
    StrContains { field: StrField, val: String, neg: bool },
    U8Eq { field: U8Field, val: u8, neg: bool },
    Person { val: String, neg: bool },
    Color { target: ColorTarget, neg: bool },
    TypeGroup { group: String, neg: bool },
    Ext { val: String, neg: bool },
    Folder { raw: String, raw_low: String, scope: Option<HashSet<String>>, neg: bool },
    Date { field: DateField, op: CmpOp, lo: f64, hi: f64, neg: bool },
    Num { field: NumField, op: CmpOp, target: f64, neg: bool },
    NumRange { field: NumField, lo: f64, hi: f64, neg: bool },
    // === v0.9.0 DSL v3 Orthogonal Taxonomy, Compound & Domain Metadata filters ===
    Trait { bit: u64, neg: bool },
    FontCjk { mask: u8, neg: bool },
    CodeLang { val: String, neg: bool },
    AudioKey { val: String, camelot: Option<&'static str>, neg: bool },
    AudioUcs { val: String, neg: bool },
    PbrSlot { mask: u16, any: bool, neg: bool },
    Site { host: String, dot_host: String, neg: bool },
    // === v0.9.1 Video Management Mode DSL filters ===
    VideoCodec { val: String, neg: bool },
    AspectRatio { target: Option<AspectTarget>, neg: bool },
    ResolutionTier { rank: u8, op: CmpOp, neg: bool },
    HasAudio { want: bool, neg: bool },
    LogProfile { val: String, norm_val: String, any: bool, neg: bool },
    // === v0.8.5 Collector Watch Footprint DSL filters ===
    Watched { want: bool, neg: bool },
    PlayCount { op: CmpOp, target: f64, neg: bool },
    PlayCountRange { lo: f64, hi: f64, neg: bool },
    LastViewedDays { op: CmpOp, target_days: f64, neg: bool },
    LastViewedDaysRange { lo: f64, hi: f64, neg: bool },
    // === v0.9.5 Vision Quality, VLM, Lineage, Revisions, C2PA & Comments DSL v3 filters ===
    QualNum { field: QualNumField, op: CmpOp, target: f64, neg: bool },
    QualNumRange { field: QualNumField, lo: f64, hi: f64, neg: bool },
    QualFlag { flag: QualFlagKind, neg: bool },
    VlmText { field: VlmTextField, val: String, neg: bool },
    LinkKind { mask: u8, any: bool, none: bool, neg: bool },
    RevCount { op: CmpOp, target: f64, neg: bool },
    RevCountRange { lo: f64, hi: f64, neg: bool },
    C2pa { mode: C2paFilterMode, neg: bool },
    HasSparse { kind: SparsePresenceKind, neg: bool },
    Comments { val: String, neg: bool },
    ToneOptics { filter: ToneOpticsToken, neg: bool },
}

#[derive(Debug, Clone)]
enum ToneOpticsToken {
    ToneClass(String),
    KeyRange(f64, f64),
    ContrastRange(f64, f64),
    HueRange(f64, f64),
    ChromaRange(f64, f64),
    TempRange(f64, f64),
    SplitTone(String),
    BlackLifted(bool),
}

#[derive(Debug, Clone, Copy)]
enum QualNumField {
    Aesthetic,
    Sharp,
    Blur,
}

#[derive(Debug, Clone, Copy)]
enum QualFlagKind {
    Blur,
    EyesClosed,
    Utility,
    Missing,
}

#[derive(Debug, Clone, Copy)]
enum VlmTextField {
    Any,
    Caption,
    Style,
    Lighting,
    Mood,
}

#[derive(Debug, Clone)]
enum C2paFilterMode {
    Any,
    Source(&'static str),
    Issuer(String),
}

#[derive(Debug, Clone, Copy)]
enum SparsePresenceKind {
    Links,
    Revisions,
    Vlm,
    Quality,
    C2pa,
}

#[derive(Clone, Copy)]
struct QueryEvalCtx<'a> {
    lib: &'a Library,
    folder_names: &'a HashMap<String, String>,
    use_ocr: bool,
    now_ms: i64,
    cold_text_hits: Option<&'a HashMap<String, HashSet<String>>>,
}

#[derive(Debug, Clone, Copy)]
enum NumField {
    Star,
    Width,
    Height,
    Px,
    Size,
    Steps,
    Cfg,
    Iso,
    Aperture,
    Shutter,
    FocalLength,
    Duration,
    Members,
    PeopleCount,
    Bpm,
    Lufs,
    MeshTriangles,
    PageCount,
    VideoFps,
    VideoBitrateKbps,
    VideoBookmarks,
}

#[inline]
fn extract_url_host_raw(raw_url: &str) -> Option<&str> {
    let s = raw_url.trim();
    if s.is_empty() {
        return None;
    }
    let after_scheme = s.find("://").map_or(s, |idx| &s[idx + 3..]);
    let authority = after_scheme.split(['/', '?', '#']).next()?;
    let host_port = authority.rsplit('@').next().unwrap_or(authority);
    let host = if host_port.starts_with('[') {
        host_port.split(']').next().unwrap_or(host_port).trim_start_matches('[')
    } else {
        host_port.split(':').next().unwrap_or(host_port)
    };
    let h = host.trim().trim_end_matches('.');
    (!h.is_empty()).then_some(h)
}

#[inline]
fn ends_with_ignore_ascii_case(haystack: &str, suffix_lower: &str) -> bool {
    let hb = haystack.as_bytes();
    let sb = suffix_lower.as_bytes();
    hb.len() >= sb.len() && hb[hb.len() - sb.len()..].eq_ignore_ascii_case(sb)
}

#[inline]
fn eq_lower(raw: &str, lower_target: &str) -> bool {
    if raw.is_ascii() && lower_target.is_ascii() {
        raw.eq_ignore_ascii_case(lower_target)
    } else {
        raw.to_lowercase() == lower_target
    }
}

#[inline]
fn num_field_value(m: &ItemRecord, field: NumField) -> Option<f64> {
    match field {
        NumField::Star => Some(m.star.unwrap_or(0) as f64),
        NumField::Width => Some(m.width.unwrap_or(0.0)),
        NumField::Height => Some(m.height.unwrap_or(0.0)),
        NumField::Px => Some(m.px),
        NumField::Size => Some(m.size.unwrap_or(0) as f64),
        NumField::Steps => m.ai_meta.as_deref().and_then(|a| a.steps).map(|v| v as f64),
        NumField::Cfg => m.ai_meta.as_deref().and_then(|a| a.cfg_scale),
        NumField::Iso => m.exif.as_deref().and_then(|e| e.iso),
        NumField::Aperture => m.exif.as_deref().and_then(|e| e.aperture),
        NumField::Shutter => m.exif.as_deref().and_then(|e| e.shutter_sec),
        NumField::FocalLength => m.exif.as_deref().and_then(|e| e.focal_length),
        NumField::Duration => m.duration.map(f64::from),
        NumField::Members => Some(m.compound_count as f64),
        NumField::PeopleCount => Some(m.people.len() as f64),
        NumField::Bpm => m.domain_meta.as_deref().and_then(|d| d.audio_bpm).map(f64::from),
        NumField::Lufs => m.domain_meta.as_deref().and_then(|d| d.audio_lufs).map(f64::from),
        NumField::MeshTriangles => m.domain_meta.as_deref().and_then(|d| d.mesh_triangles).map(f64::from),
        NumField::PageCount => m.domain_meta.as_deref().and_then(|d| d.page_count).map(f64::from),
        NumField::VideoFps => m.domain_meta.as_deref().and_then(|d| d.video_fps()),
        NumField::VideoBitrateKbps => m
            .domain_meta
            .as_deref()
            .and_then(|d| d.video_bitrate_kbps)
            .map(f64::from),
        NumField::VideoBookmarks => Some(
            m.domain_meta
                .as_deref()
                .map_or(0, |d| d.video_bookmark_count) as f64,
        ),
    }
}

impl TokenFilter {
    fn matches(&self, m: &ItemRecord, ctx: &QueryEvalCtx<'_>) -> bool {
        let folder_names = ctx.folder_names;
        let watch_stats = if ctx.lib.watch_stats_by_id.is_empty() {
            None
        } else {
            Some(&ctx.lib.watch_stats_by_id)
        };
        let now_ms = ctx.now_ms;
        let (hit, neg) = match self {
            TokenFilter::Tag { matcher, neg, .. } => (matcher.matches(&m.tags), *neg),
            TokenFilter::StrContains { field, val, neg } => {
                let hit = match field {
                    StrField::Name => m.name_lower().contains(val.as_str()),
                    StrField::Url => contains_ignore_case(m.url.as_str(), val),
                    StrField::Annotation => contains_ignore_case(m.annotation.as_str(), val),
                    StrField::Prompt => m.ai_meta.as_deref().is_some_and(|a| contains_ignore_case(&a.prompt, val)),
                    StrField::Model => m.ai_meta.as_deref().and_then(|a| a.model_name.as_deref()).is_some_and(|s| contains_ignore_case(s, val)),
                    StrField::Generator => m.ai_meta.as_deref().and_then(|a| a.generator.as_deref()).is_some_and(|s| contains_ignore_case(s, val)),
                    StrField::Lora => m.ai_meta.as_deref().is_some_and(|a| a.loras.iter().any(|l| contains_ignore_case(l, val))),
                    StrField::Seed => m.ai_meta.as_deref().and_then(|a| a.seed.as_deref()).is_some_and(|s| contains_ignore_case(s, val)),
                    StrField::Sampler => m.ai_meta.as_deref().and_then(|a| a.sampler.as_deref()).is_some_and(|s| contains_ignore_case(s, val)),
                    StrField::Camera => m.exif.as_deref().and_then(|e| e.camera.as_deref()).is_some_and(|s| contains_ignore_case(s, val)),
                    StrField::Lens => m.exif.as_deref().and_then(|e| e.lens.as_deref()).is_some_and(|s| contains_ignore_case(s, val)),
                    StrField::FontFamily => m.domain_meta.as_deref().and_then(|d| d.font_family.as_deref()).is_some_and(|s| contains_ignore_case(s, val)),
                    StrField::FontLicense => m.domain_meta.as_deref().and_then(|d| d.font_license.as_deref()).is_some_and(|s| contains_ignore_case(s, val)),
                    StrField::FontStyle => m.domain_meta.as_deref().and_then(|d| d.font_style_cls.as_deref()).is_some_and(|s| contains_ignore_case(s, val)),
                    StrField::AigcArch => m.domain_meta.as_deref().and_then(|d| d.aigc_arch.as_deref()).is_some_and(|s| contains_ignore_case(s, val)),
                };
                (hit, *neg)
            }
            TokenFilter::U8Eq { field, val, neg } => {
                let actual = match field {
                    U8Field::Triage => m.triage,
                    U8Field::Domain => m.effective_domain() as u8,
                    U8Field::Representation => m.effective_representation() as u8,
                    U8Field::Subtype => m.effective_subtype() as u8,
                    U8Field::CompoundKind => m.effective_compound_kind() as u8,
                };
                (actual == *val, *neg)
            }
            TokenFilter::Person { val, neg } => (m.people.iter().any(|p| eq_lower(p, val)), *neg),
            TokenFilter::Color { target, neg } => {
                let hit = match target {
                    ColorTarget::HexLab(t_lab) => {
                        let thresh = 0.028f32;
                        if !m.palettes.is_empty() {
                            m.palettes.iter().take(4).any(|&(rgb, _)| {
                                oklab_dist_sq(rgb_to_oklab(rgb), *t_lab) <= thresh
                            })
                        } else if let Some(rgb) = m.first_palette_color {
                            oklab_dist_sq(rgb_to_oklab(rgb), *t_lab) <= thresh
                        } else {
                            false
                        }
                    }
                    ColorTarget::Bucket(bname) => {
                        let rgb = m.first_palette_color.or_else(|| m.palettes.first().map(|p| p.0));
                        rgb.is_some() && color_bucket_of_rgb(rgb) == bname.as_str()
                    }
                };
                (hit, *neg)
            }
            TokenFilter::TypeGroup { group, neg } => {
                let hit = type_set(group.as_str()).is_some_and(|set| set.contains(m.ext_lower.as_str()));
                (hit, *neg)
            }
            TokenFilter::Ext { val, neg } => (m.ext_lower.as_str() == val.as_str(), *neg),
            TokenFilter::Folder { raw, raw_low, scope, neg } => {
                let hit = if let Some(sc) = scope {
                    m.folders.iter().any(|fid| sc.contains(fid))
                } else {
                    m.folders.iter().any(|fid| {
                        fid == raw || folder_names.get(fid).is_some_and(|n| eq_lower(n, raw_low))
                    })
                };
                (hit, *neg)
            }
            TokenFilter::Date { field, op, lo, hi, neg } => {
                let v_opt = match field {
                    DateField::Btime => m.btime,
                    DateField::Mtime => m.mtime_opt(),
                    DateField::Shot => people::shot_time(m),
                    DateField::TakenAt => m.exif.as_deref().and_then(|e| e.taken_at_ms),
                };
                let v = v_opt.unwrap_or(0) as f64;
                let ok = if v <= 0.0 {
                    false
                } else {
                    match op {
                        CmpOp::Gt => v > *hi,
                        CmpOp::Ge => v >= *lo,
                        CmpOp::Lt => v < *lo,
                        CmpOp::Le => v <= *hi,
                        CmpOp::Eq | CmpOp::Ne => v >= *lo && v <= *hi,
                    }
                };
                (ok, *neg)
            }
            TokenFilter::Num { field, op, target, neg } => {
                let ok = num_field_value(m, *field).is_some_and(|v| {
                    if matches!(field, NumField::VideoFps) && matches!(op, CmpOp::Eq | CmpOp::Ne) {
                        let near = (v - *target).abs() <= 0.15;
                        if *op == CmpOp::Ne { !near } else { near }
                    } else {
                        op.cmp_f64(v, *target)
                    }
                });
                (ok, *neg)
            }
            TokenFilter::NumRange { field, lo, hi, neg } => {
                (num_field_value(m, *field).is_some_and(|v| v >= *lo && v <= *hi), *neg)
            }
            TokenFilter::Trait { bit, neg } => ((m.effective_traits() & *bit) != 0, *neg),
            TokenFilter::FontCjk { mask, neg } => {
                let cjk = m.domain_meta.as_deref().map_or(0, |d| d.font_cjk_mask);
                let hit = if *mask == 0xFF { cjk != 0 } else { (cjk & *mask) != 0 };
                (hit, *neg)
            }
            TokenFilter::CodeLang { val, neg } => {
                let hit = m
                    .domain_meta
                    .as_deref()
                    .and_then(|d| d.code_lang.as_deref())
                    .is_some_and(|s| eq_lower(s, val))
                    || m.ext_lower.as_str() == val.as_str();
                (hit, *neg)
            }
            TokenFilter::AudioKey { val, camelot, neg } => {
                let hit = m
                    .domain_meta
                    .as_deref()
                    .and_then(|d| d.audio_key.as_deref())
                    .is_some_and(|s| {
                        if let Some(target_cam) = camelot {
                            s.eq_ignore_ascii_case(target_cam)
                                || normalize_key_to_camelot(s) == Some(*target_cam)
                        } else {
                            contains_ignore_case(s, val)
                        }
                    });
                (hit, *neg)
            }
            TokenFilter::AudioUcs { val, neg } => {
                let hit = m
                    .domain_meta
                    .as_deref()
                    .and_then(|d| d.audio_ucs_cat.as_deref())
                    .is_some_and(|s| {
                        contains_ignore_case(s, val)
                            || crate::meta_probe::ucs_v82_category_label(s)
                                .is_some_and(|cat| contains_ignore_case(cat, val))
                    });
                (hit, *neg)
            }
            TokenFilter::PbrSlot { mask, any, neg } => {
                let pm = m.domain_meta.as_deref().map_or(0, |d| d.pbr_slots_mask);
                let hit = if *any { pm != 0 } else { *mask != 0 && (pm & *mask) == *mask };
                (hit, *neg)
            }
            TokenFilter::Site { host, dot_host, neg } => {
                let hit = extract_url_host_raw(m.url.as_str()).is_some_and(|h| {
                    h.eq_ignore_ascii_case(host) || ends_with_ignore_ascii_case(h, dot_host)
                });
                (hit, *neg)
            }
            TokenFilter::VideoCodec { val, neg } => {
                let hit = m
                    .domain_meta
                    .as_deref()
                    .and_then(|d| d.video_codec.as_deref())
                    .is_some_and(|s| {
                        contains_ignore_case(s, val)
                            || (matches!(val.as_str(), "h265" | "h.265")
                                && contains_ignore_case(s, "hevc"))
                            || (val == "hevc" && contains_ignore_case(s, "265"))
                            || (matches!(val.as_str(), "avc" | "h.264")
                                && contains_ignore_case(s, "h264"))
                            || (val == "h264" && contains_ignore_case(s, "avc"))
                    });
                (hit, *neg)
            }
            TokenFilter::AspectRatio { target, neg } => {
                let hit = target.is_some_and(|t| {
                    aspect_ratio_matches_compiled(
                        m.width.unwrap_or(0.0),
                        m.height.unwrap_or(0.0),
                        t,
                    )
                });
                (hit, *neg)
            }
            TokenFilter::ResolutionTier { rank, op, neg } => {
                let hit = resolution_tier_rank(m.width.unwrap_or(0.0), m.height.unwrap_or(0.0))
                    .is_some_and(|(actual, _)| op.cmp_u8(actual, *rank));
                (hit, *neg)
            }
            TokenFilter::HasAudio { want, neg } => {
                let probed = m.domain_meta.as_deref().and_then(|d| d.video_has_audio());
                let hit = if *want {
                    probed.unwrap_or_else(|| (m.effective_traits() & trait_bits::HAS_AUDIO) != 0)
                } else {
                    match probed {
                        Some(has) => !has,
                        None => {
                            m.effective_domain() == AssetDomain::MotionVideo
                                && (m.effective_traits() & trait_bits::HAS_AUDIO) == 0
                        }
                    }
                };
                (hit, *neg)
            }
            TokenFilter::LogProfile { val, norm_val, any, neg } => {
                let lp = m.domain_meta.as_deref().and_then(|d| d.video_log_profile.as_deref());
                let hit = if *any {
                    lp.is_some() || (m.effective_traits() & trait_bits::LOG_COLOR_SPACE) != 0
                } else {
                    lp.is_some_and(|s| {
                        contains_ignore_case(s, val)
                            || (!norm_val.is_empty()
                                && with_alnum_lower(s, |ns| ns.contains(norm_val.as_str())))
                    })
                };
                (hit, *neg)
            }
            TokenFilter::Watched { want, neg } => {
                let pc = watch_stats.and_then(|ws| ws.get_uid(m.item_uid)).map_or(0, |s| s.pc);
                ((pc > 0) == *want, *neg)
            }
            TokenFilter::PlayCount { op, target, neg } => {
                let pc = watch_stats.and_then(|ws| ws.get_uid(m.item_uid)).map_or(0, |s| s.pc) as f64;
                (op.cmp_f64(pc, *target), *neg)
            }
            TokenFilter::PlayCountRange { lo, hi, neg } => {
                let pc = watch_stats.and_then(|ws| ws.get_uid(m.item_uid)).map_or(0, |s| s.pc) as f64;
                (pc >= *lo && pc <= *hi, *neg)
            }
            TokenFilter::LastViewedDays { op, target_days, neg } => {
                let lv = watch_stats
                    .and_then(|ws| ws.get_uid(m.item_uid))
                    .map(|s| s.lv)
                    .filter(|&v| v > 0);
                let ok = lv.is_some_and(|ts| {
                    let days = ((now_ms as f64 - ts as f64) / (DAY_MS as f64)).max(0.0);
                    if *op == CmpOp::Eq {
                        if target_days.fract() == 0.0 {
                            (days.floor() - *target_days).abs() <= 1e-6
                        } else {
                            (days - *target_days).abs() <= 1e-6
                        }
                    } else {
                        op.cmp_f64(days, *target_days)
                    }
                });
                (ok, *neg)
            }
            TokenFilter::LastViewedDaysRange { lo, hi, neg } => {
                let lv = watch_stats
                    .and_then(|ws| ws.get_uid(m.item_uid))
                    .map(|s| s.lv)
                    .filter(|&v| v > 0);
                let ok = lv.is_some_and(|ts| {
                    let days = ((now_ms as f64 - ts as f64) / (DAY_MS as f64)).max(0.0);
                    days >= *lo && days <= *hi
                });
                (ok, *neg)
            }
            TokenFilter::QualNum { field, op, target, neg } => {
                let val_opt = if ctx.lib.quality_by_idx.is_empty() {
                    None
                } else {
                    ctx.lib.quality_by_idx.get_idx(m.order_pos).and_then(|q| match field {
                        QualNumField::Aesthetic => q.aesthetic_score.map(f64::from),
                        QualNumField::Sharp => q.sharp_score.map(f64::from),
                        QualNumField::Blur => q.blur_score.map(f64::from),
                    })
                };
                let ok = val_opt.is_some_and(|v| {
                    if *op == CmpOp::Eq {
                        (v - *target).abs() <= 1e-4
                    } else if *op == CmpOp::Ne {
                        (v - *target).abs() > 1e-4
                    } else {
                        op.cmp_f64(v, *target)
                    }
                });
                (ok, *neg)
            }
            TokenFilter::QualNumRange { field, lo, hi, neg } => {
                let val_opt = if ctx.lib.quality_by_idx.is_empty() {
                    None
                } else {
                    ctx.lib.quality_by_idx.get_idx(m.order_pos).and_then(|q| match field {
                        QualNumField::Aesthetic => q.aesthetic_score.map(f64::from),
                        QualNumField::Sharp => q.sharp_score.map(f64::from),
                        QualNumField::Blur => q.blur_score.map(f64::from),
                    })
                };
                (val_opt.is_some_and(|v| v >= *lo && v <= *hi), *neg)
            }
            TokenFilter::QualFlag { flag, neg } => {
                let ok = match flag {
                    QualFlagKind::Missing => m.is_missing(),
                    QualFlagKind::Blur => {
                        !ctx.lib.quality_by_idx.is_empty()
                            && ctx.lib.quality_by_idx.get_idx(m.order_pos).is_some_and(|q| {
                                q.blur_score.is_some_and(|b| b >= 0.5)
                                    || q.sharp_score.is_some_and(|s| s < 0.23)
                            })
                    }
                    QualFlagKind::EyesClosed => {
                        !ctx.lib.quality_by_idx.is_empty()
                            && ctx
                                .lib
                                .quality_by_idx
                                .get_idx(m.order_pos)
                                .is_some_and(|q| q.eyes_closed)
                    }
                    QualFlagKind::Utility => {
                        !ctx.lib.quality_by_idx.is_empty()
                            && ctx
                                .lib
                                .quality_by_idx
                                .get_idx(m.order_pos)
                                .is_some_and(|q| q.is_utility)
                    }
                };
                (ok, *neg)
            }
            TokenFilter::VlmText { field, val, neg } => {
                let ok = match field {
                    VlmTextField::Any => {
                        let hit_enr = !ctx.lib.ai_enrichment_by_idx.is_empty()
                            && ctx.lib.ai_enrichment_by_idx.get_idx(m.order_pos).is_some_and(|ae| {
                                contains_ignore_case(&ae.caption, val)
                                    || contains_ignore_case(&ae.style, val)
                                    || contains_ignore_case(&ae.lighting, val)
                                    || contains_ignore_case(&ae.mood, val)
                            });
                        hit_enr
                            || (!ctx.lib.shadow_tags_by_idx.is_empty()
                                && ctx.lib.shadow_tags_by_idx.get_idx(m.order_pos).is_some_and(|st| {
                                    st.iter().any(|t| contains_ignore_case(t, val))
                                }))
                    }
                    VlmTextField::Caption => {
                        !ctx.lib.ai_enrichment_by_idx.is_empty()
                            && ctx
                                .lib
                                .ai_enrichment_by_idx
                                .get_idx(m.order_pos)
                                .is_some_and(|ae| contains_ignore_case(&ae.caption, val))
                    }
                    VlmTextField::Style => {
                        !ctx.lib.ai_enrichment_by_idx.is_empty()
                            && ctx
                                .lib
                                .ai_enrichment_by_idx
                                .get_idx(m.order_pos)
                                .is_some_and(|ae| contains_ignore_case(&ae.style, val))
                    }
                    VlmTextField::Lighting => {
                        !ctx.lib.ai_enrichment_by_idx.is_empty()
                            && ctx
                                .lib
                                .ai_enrichment_by_idx
                                .get_idx(m.order_pos)
                                .is_some_and(|ae| contains_ignore_case(&ae.lighting, val))
                    }
                    VlmTextField::Mood => {
                        !ctx.lib.ai_enrichment_by_idx.is_empty()
                            && ctx
                                .lib
                                .ai_enrichment_by_idx
                                .get_idx(m.order_pos)
                                .is_some_and(|ae| contains_ignore_case(&ae.mood, val))
                    }
                };
                (ok, *neg)
            }
            TokenFilter::LinkKind { mask, any, none, neg } => {
                let s_opt = if ctx.lib.rev_links_by_idx.is_empty() {
                    None
                } else {
                    ctx.lib.rev_links_by_idx.get_idx(m.order_pos)
                };
                let ok = if *any {
                    s_opt.is_some_and(|s| s.link_count > 0)
                } else if *none {
                    s_opt.is_none_or(|s| s.link_count == 0)
                } else {
                    s_opt.is_some_and(|s| *mask != 0 && (s.link_kinds_mask & *mask) == *mask)
                };
                (ok, *neg)
            }
            TokenFilter::RevCount { op, target, neg } => {
                let cnt = if ctx.lib.rev_links_by_idx.is_empty() {
                    0.0
                } else {
                    ctx.lib
                        .rev_links_by_idx
                        .get_idx(m.order_pos)
                        .map_or(0, |s| s.rev_count) as f64
                };
                (op.cmp_f64(cnt, *target), *neg)
            }
            TokenFilter::RevCountRange { lo, hi, neg } => {
                let cnt = if ctx.lib.rev_links_by_idx.is_empty() {
                    0.0
                } else {
                    ctx.lib
                        .rev_links_by_idx
                        .get_idx(m.order_pos)
                        .map_or(0, |s| s.rev_count) as f64
                };
                (cnt >= *lo && cnt <= *hi, *neg)
            }
            TokenFilter::C2pa { mode, neg } => {
                let summary = if ctx.lib.c2pa_by_idx.is_empty() {
                    None
                } else {
                    ctx.lib.c2pa_by_idx.get_idx(m.order_pos)
                };
                let has_trait = (m.effective_traits() & trait_bits::HAS_C2PA) != 0;
                let ok = match mode {
                    C2paFilterMode::Any => summary.is_some() || has_trait,
                    C2paFilterMode::Source(want) => {
                        let actual = summary
                            .map(|c| c.digital_source_type.as_str())
                            .unwrap_or(if has_trait { "unknown" } else { "none" });
                        actual.eq_ignore_ascii_case(want)
                    }
                    C2paFilterMode::Issuer(sub) => summary
                        .and_then(|c| c.issuer.as_deref())
                        .is_some_and(|iss| contains_ignore_case(iss, sub)),
                };
                (ok, *neg)
            }
            TokenFilter::HasSparse { kind, neg } => {
                let ok = match kind {
                    SparsePresenceKind::Links => {
                        !ctx.lib.rev_links_by_idx.is_empty()
                            && ctx
                                .lib
                                .rev_links_by_idx
                                .get_idx(m.order_pos)
                                .is_some_and(|s| s.link_count > 0)
                    }
                    SparsePresenceKind::Revisions => {
                        !ctx.lib.rev_links_by_idx.is_empty()
                            && ctx
                                .lib
                                .rev_links_by_idx
                                .get_idx(m.order_pos)
                                .is_some_and(|s| s.rev_count > 0)
                    }
                    SparsePresenceKind::Vlm => {
                        !ctx.lib.ai_enrichment_by_idx.is_empty()
                            && ctx.lib.ai_enrichment_by_idx.contains_idx(m.order_pos)
                    }
                    SparsePresenceKind::Quality => {
                        !ctx.lib.quality_by_idx.is_empty()
                            && ctx.lib.quality_by_idx.contains_idx(m.order_pos)
                    }
                    SparsePresenceKind::C2pa => {
                        (!ctx.lib.c2pa_by_idx.is_empty()
                            && ctx.lib.c2pa_by_idx.contains_idx(m.order_pos))
                            || (m.effective_traits() & trait_bits::HAS_C2PA) != 0
                    }
                };
                (ok, *neg)
            }
            TokenFilter::Comments { val, neg } => {
                let ok = contains_ignore_case(m.annotation.as_str(), val)
                    || (!ctx.lib.video_bookmark_text_by_idx.is_empty()
                        && ctx
                            .lib
                            .video_bookmark_text_by_idx
                            .get_idx(m.order_pos)
                            .is_some_and(|b| contains_ignore_case(b, val)));
                (ok, *neg)
            }
            TokenFilter::ToneOptics { filter, neg } => {
                let ok = ctx
                    .lib
                    .get_tone_sig_by_idx(m.order_pos)
                    .is_some_and(|sig| match filter {
                        ToneOpticsToken::ToneClass(want) => {
                            if want == "full-bimodal" || want == "bimodal" || want == "full" {
                                sig.is_bimodal()
                            } else {
                                sig.tone_class_key().eq_ignore_ascii_case(want)
                            }
                        }
                        ToneOpticsToken::KeyRange(lo, hi) => {
                            let k = sig.key_pct();
                            k >= *lo && k <= *hi
                        }
                        ToneOpticsToken::ContrastRange(lo, hi) => {
                            let c = sig.contrast_pct();
                            c >= *lo && c <= *hi
                        }
                        ToneOpticsToken::HueRange(lo, hi) => {
                            sig.hue_deg().is_some_and(|h| {
                                let a = lo.rem_euclid(360.0);
                                let b = hi.rem_euclid(360.0);
                                if (hi - lo).abs() >= 359.5 {
                                    true
                                } else if a <= b {
                                    h >= a && h <= b
                                } else {
                                    h >= a || h <= b
                                }
                            })
                        }
                        ToneOpticsToken::ChromaRange(lo, hi) => {
                            let c = sig.chroma_pct();
                            c >= *lo && c <= *hi
                        }
                        ToneOpticsToken::TempRange(lo, hi) => {
                            let t = sig.warmth_score();
                            t >= *lo && t <= *hi
                        }
                        ToneOpticsToken::SplitTone(want) => {
                            let actual = sig.split_tone_class();
                            actual.eq_ignore_ascii_case(want)
                                || (want == "cool-shadow" && actual == "teal-orange")
                                || (want == "warm-highlight" && actual == "teal-orange")
                        }
                        ToneOpticsToken::BlackLifted(want) => sig.is_black_lifted() == *want,
                    });
                (ok, *neg)
            }
        };
        if neg { !hit } else { hit }
    }
}

#[derive(Debug, Clone)]
enum QueryExpr {
    And(Vec<QueryExpr>),
    Or(Vec<QueryExpr>),
    Not(Box<QueryExpr>),
    Filter(TokenFilter),
    Term(String),
}

impl QueryExpr {
    fn collect_all_terms<'a>(&'a self, out: &mut Vec<&'a str>) {
        match self {
            QueryExpr::And(xs) | QueryExpr::Or(xs) => {
                for x in xs {
                    x.collect_all_terms(out);
                }
            }
            QueryExpr::Not(e) => e.collect_all_terms(out),
            QueryExpr::Term(t) => out.push(t.as_str()),
            QueryExpr::Filter(_) => {}
        }
    }

    fn matches(&self, m: &ItemRecord, ctx: &QueryEvalCtx<'_>) -> bool {
        match self {
            QueryExpr::And(xs) => xs.iter().all(|e| e.matches(m, ctx)),
            QueryExpr::Or(xs) => xs.iter().any(|e| e.matches(m, ctx)),
            QueryExpr::Not(e) => !e.matches(m, ctx),
            QueryExpr::Filter(tf) => tf.matches(m, ctx),
            QueryExpr::Term(t) => {
                if m.matches_free_text_term(t) {
                    return true;
                }
                if ctx.use_ocr && !ctx.lib.ocr_by_idx.is_empty() {
                    if let Some(ocr) = ctx.lib.ocr_by_idx.get_idx(m.order_pos) {
                        if contains_ignore_case(ocr, t) {
                            return true;
                        }
                    }
                }
                if !ctx.lib.payload_text_by_id.is_empty() {
                    if let Some(body) = ctx.lib.payload_text_by_id.get_uid(m.item_uid) {
                        if contains_ignore_case(body, t) {
                            return true;
                        }
                    }
                }
                if !ctx.lib.video_bookmark_text_by_idx.is_empty() {
                    if let Some(notes) = ctx.lib.video_bookmark_text_by_idx.get_idx(m.order_pos) {
                        if contains_ignore_case(notes, t) {
                            return true;
                        }
                    }
                }
                if !ctx.lib.nfo_text_by_idx.is_empty() {
                    if let Some(ntxt) = ctx.lib.nfo_text_by_idx.get_idx(m.order_pos) {
                        if contains_ignore_case(ntxt, t) {
                            return true;
                        }
                    }
                }
                if !ctx.lib.ai_enrichment_by_idx.is_empty() {
                    if let Some(ae) = ctx.lib.ai_enrichment_by_idx.get_idx(m.order_pos) {
                        if contains_ignore_case(&ae.caption, t)
                            || contains_ignore_case(&ae.style, t)
                            || contains_ignore_case(&ae.lighting, t)
                            || contains_ignore_case(&ae.mood, t)
                        {
                            return true;
                        }
                    }
                }
                if !ctx.lib.shadow_tags_by_idx.is_empty() {
                    if let Some(stags) = ctx.lib.shadow_tags_by_idx.get_idx(m.order_pos) {
                        if stags.iter().any(|st| contains_ignore_case(st, t)) {
                            return true;
                        }
                    }
                }
                if let Some(ref dm) = m.domain_meta {
                    if dm.font_family.as_deref().is_some_and(|s| contains_ignore_case(s, t))
                        || dm.font_license.as_deref().is_some_and(|s| contains_ignore_case(s, t))
                        || dm.code_lang.as_deref().is_some_and(|s| contains_ignore_case(s, t))
                        || dm.audio_key.as_deref().is_some_and(|s| contains_ignore_case(s, t))
                        || dm.audio_ucs_cat.as_deref().is_some_and(|s| contains_ignore_case(s, t))
                        || dm.aigc_arch.as_deref().is_some_and(|s| contains_ignore_case(s, t))
                        || dm.video_codec.as_deref().is_some_and(|s| contains_ignore_case(s, t))
                        || dm.video_log_profile.as_deref().is_some_and(|s| contains_ignore_case(s, t))
                    {
                        return true;
                    }
                }
                if let Some(cth) = ctx.cold_text_hits {
                    if let Some(ids) = cth.get(t.as_str()) {
                        if ids.contains(m.id.as_str()) {
                            return true;
                        }
                    }
                }
                false
            }
        }
    }

    /// Collect positive terms guaranteed required at top level (conjuncts only, never inside OR/NOT)
    /// so SQLite FTS5 can safely pre-filter candidates without losing OR recall.
    fn collect_required_terms<'a>(&'a self, out: &mut Vec<&'a str>) {
        match self {
            QueryExpr::And(xs) => {
                for x in xs {
                    x.collect_required_terms(out);
                }
            }
            QueryExpr::Term(t) => out.push(t.as_str()),
            QueryExpr::Or(_) | QueryExpr::Not(_) | QueryExpr::Filter(_) => {}
        }
    }

    /// Collect all positive (non-negated) free-text terms across `AND` and `OR` branches
    /// for BM25F lexical relevance scoring.
    fn collect_positive_terms<'a>(&'a self, out: &mut Vec<&'a str>) {
        match self {
            QueryExpr::And(xs) | QueryExpr::Or(xs) => {
                for x in xs {
                    x.collect_positive_terms(out);
                }
            }
            QueryExpr::Term(t) => {
                if !t.is_empty() && !out.contains(&t.as_str()) {
                    out.push(t.as_str());
                }
            }
            QueryExpr::Not(_) | QueryExpr::Filter(_) => {}
        }
    }

    /// Collect top-level positive `tag:` / `ext:` filters guaranteed required at root AND.
    fn collect_required_filters<'a>(&'a self, out: &mut Vec<&'a TokenFilter>) {
        match self {
            QueryExpr::And(xs) => {
                for x in xs {
                    x.collect_required_filters(out);
                }
            }
            QueryExpr::Filter(tf) => out.push(tf),
            QueryExpr::Or(_) | QueryExpr::Not(_) | QueryExpr::Term(_) => {}
        }
    }
}

const MAX_QUERY_DEPTH: usize = 64;

struct QueryParser<'a> {
    tokens: Vec<String>,
    pos: usize,
    depth: usize,
    lib: &'a Library,
    mcp_context: bool,
}

impl<'a> QueryParser<'a> {
    fn parse(qs: &str, lib: &'a Library, mcp_context: bool) -> Option<QueryExpr> {
        let tokens = split_query(qs);
        if tokens.is_empty() {
            return None;
        }
        let mut p = Self {
            tokens,
            pos: 0,
            depth: 0,
            lib,
            mcp_context,
        };
        let expr = p.parse_or();
        // If stray closing parens remained, consume any remaining atoms into root AND
        let mut extras = Vec::new();
        while p.pos < p.tokens.len() {
            if p.tokens[p.pos] == ")" {
                p.pos += 1;
                continue;
            }
            if let Some(e) = p.parse_or() {
                extras.push(e);
            } else {
                p.pos += 1;
            }
        }
        if extras.is_empty() {
            expr
        } else {
            let mut all = Vec::with_capacity(1 + extras.len());
            if let Some(first) = expr {
                all.push(first);
            }
            all.extend(extras);
            Some(if all.len() == 1 {
                all.pop().unwrap()
            } else {
                QueryExpr::And(all)
            })
        }
    }

    fn parse_or(&mut self) -> Option<QueryExpr> {
        let first = self.parse_and()?;
        let mut branches = vec![first];
        while self.pos < self.tokens.len() {
            let tok = self.tokens[self.pos].as_str();
            if tok == "OR" || tok == "||" {
                self.pos += 1;
                if let Some(rhs) = self.parse_and() {
                    branches.push(rhs);
                }
            } else {
                break;
            }
        }
        Some(if branches.len() == 1 {
            branches.pop().unwrap()
        } else {
            QueryExpr::Or(branches)
        })
    }

    fn parse_and(&mut self) -> Option<QueryExpr> {
        let mut factors = Vec::new();
        while self.pos < self.tokens.len() {
            let tok = self.tokens[self.pos].as_str();
            if tok == ")" || tok == "OR" || tok == "||" {
                break;
            }
            if tok == "AND" || tok == "&&" {
                self.pos += 1;
                continue;
            }
            if let Some(atom) = self.parse_atom() {
                factors.push(atom);
            }
        }
        if factors.is_empty() {
            None
        } else if factors.len() == 1 {
            factors.pop()
        } else {
            Some(QueryExpr::And(factors))
        }
    }

    fn parse_atom(&mut self) -> Option<QueryExpr> {
        if self.pos >= self.tokens.len() {
            return None;
        }
        let tok = self.tokens[self.pos].clone();
        self.pos += 1;
        if tok == "(" {
            if self.depth >= MAX_QUERY_DEPTH {
                return None;
            }
            self.depth += 1;
            let inner = self.parse_or();
            self.depth -= 1;
            if self.pos < self.tokens.len() && self.tokens[self.pos] == ")" {
                self.pos += 1;
            }
            return inner;
        }
        if tok == "-(" {
            if self.depth >= MAX_QUERY_DEPTH {
                return None;
            }
            self.depth += 1;
            let inner = self.parse_or();
            self.depth -= 1;
            if self.pos < self.tokens.len() && self.tokens[self.pos] == ")" {
                self.pos += 1;
            }
            return inner.map(|e| QueryExpr::Not(Box::new(e)));
        }
        if tok == "NOT" && self.pos < self.tokens.len() {
            let mut neg = true;
            while self.pos < self.tokens.len() && self.tokens[self.pos] == "NOT" {
                self.pos += 1;
                neg = !neg;
            }
            if self.pos >= self.tokens.len() || self.depth >= MAX_QUERY_DEPTH {
                return None;
            }
            self.depth += 1;
            let inner = self.parse_atom();
            self.depth -= 1;
            return inner.map(|e| if neg { QueryExpr::Not(Box::new(e)) } else { e });
        }
        if let Some(cap) = FILTER_RE.captures(&tok) {
            let lead_neg = cap.get(1).is_some();
            let field = cap[2].to_ascii_lowercase();
            let op = &cap[3];
            let raw = &cap[4];
            if let Some(tf) = compile_token_filter(lead_neg, &field, op, raw, self.lib, self.mcp_context) {
                return Some(QueryExpr::Filter(tf));
            }
            // Malformed filter value (e.g. non-numeric star:abc) -> ignore cleanly (matches prior behavior)
            return None;
        }
        Some(QueryExpr::Term(tok.to_lowercase()))
    }
}

#[derive(Debug, Clone, Default)]
pub struct QueryParams<'a> {
    pub folder: Option<&'a str>,
    pub tag: Option<&'a str>,
    pub ext: Option<&'a str>,
    pub q: Option<&'a str>,
    pub sort: &'a str,
    pub offset: usize,
    pub limit: Option<usize>,
    pub include_deleted: bool,
    pub deleted_only: bool,
    pub untagged: bool,
    pub unfiled: bool,
    pub ids: Option<&'a [String]>,
    pub missing: bool,
    pub conditions: Option<&'a serde_json::Value>,
    pub need_bytes: bool,
    /// When `true`, strictly masks all `PRIVACY_NO_MCP` assets and `mcp_visible = 0` folders.
    pub mcp_context: bool,
    /// When `true`, skips sorting and row materialization — returns `(vec![], total, total_bytes)`.
    pub count_only: bool,
}

/// Zero-allocation stack wrapper pairing an `ItemRecord` with `Library`'s sparse RAM maps
/// so `trove-conditions` can evaluate watch stats, comments/bookmarks, vision quality, VLM
/// enrichment, lineage/revisions, and C2PA provenance without bloating `ItemRecord` (424 B).
struct ItemWithSparse<'a> {
    rec: &'a ItemRecord,
    lib: &'a Library,
}

impl EvalItem for ItemWithSparse<'_> {
    fn item_name(&self) -> &str { self.rec.item_name() }
    fn item_name_lower(&self) -> Option<&str> { self.rec.item_name_lower() }
    fn item_url(&self) -> &str { self.rec.item_url() }
    fn item_annotation(&self) -> &str { self.rec.item_annotation() }
    fn item_ext(&self) -> &str { self.rec.item_ext() }
    fn item_ext_lower(&self) -> Option<&str> { self.rec.item_ext_lower() }
    fn item_star(&self) -> Option<i64> { self.rec.item_star() }
    fn item_width(&self) -> f64 { self.rec.item_width() }
    fn item_height(&self) -> f64 { self.rec.item_height() }
    fn item_size(&self) -> f64 { self.rec.item_size() }
    fn item_duration(&self) -> Option<f64> { self.rec.item_duration() }
    fn item_btime(&self) -> Option<f64> { self.rec.item_btime() }
    fn item_mtime(&self) -> Option<f64> { self.rec.item_mtime() }
    fn item_tags(&self) -> &[String] { self.rec.item_tags() }
    fn item_tags_lower(&self) -> Option<&[String]> { self.rec.item_tags_lower() }
    fn item_folders(&self) -> &[String] { self.rec.item_folders() }
    fn item_people(&self) -> &[String] { self.rec.item_people() }
    fn item_palettes(&self) -> &[([u8; 3], f64)] { self.rec.item_palettes() }
    fn item_palettes_compact(&self) -> Option<&[([u8; 3], u16)]> { self.rec.item_palettes_compact() }
    fn item_dominant_rgb(&self) -> Option<[u8; 3]> { self.rec.item_dominant_rgb() }
    fn item_exif_camera(&self) -> Option<&str> { self.rec.item_exif_camera() }
    fn item_exif_lens(&self) -> Option<&str> { self.rec.item_exif_lens() }
    fn item_exif_iso(&self) -> Option<f64> { self.rec.item_exif_iso() }
    fn item_exif_aperture(&self) -> Option<f64> { self.rec.item_exif_aperture() }
    fn item_exif_focal_length(&self) -> Option<f64> { self.rec.item_exif_focal_length() }
    fn item_exif_shutter(&self) -> Option<f64> { self.rec.item_exif_shutter() }
    fn item_exif_taken_at_ms(&self) -> Option<f64> { self.rec.item_exif_taken_at_ms() }
    fn item_exif_has_gps(&self) -> bool { self.rec.item_exif_has_gps() }
    fn item_exif_color_space(&self) -> Option<&str> { self.rec.item_exif_color_space() }
    fn item_ai_prompt(&self) -> Option<&str> { self.rec.item_ai_prompt() }
    fn item_ai_model(&self) -> Option<&str> { self.rec.item_ai_model() }
    fn item_ai_generator(&self) -> Option<&str> { self.rec.item_ai_generator() }
    fn item_ai_sampler(&self) -> Option<&str> { self.rec.item_ai_sampler() }
    fn item_ai_seed(&self) -> Option<&str> { self.rec.item_ai_seed() }
    fn item_ai_steps(&self) -> Option<f64> { self.rec.item_ai_steps() }
    fn item_ai_cfg(&self) -> Option<f64> { self.rec.item_ai_cfg() }
    fn item_ai_loras(&self) -> &[String] { self.rec.item_ai_loras() }
    fn item_triage(&self) -> u8 { self.rec.item_triage() }
    fn item_is_missing(&self) -> bool { self.rec.item_is_missing() }
    fn item_ai_privacy_blocked(&self) -> bool { self.rec.item_ai_privacy_blocked() }
    fn item_domain(&self) -> u8 { self.rec.item_domain() }
    fn item_representation(&self) -> u8 { self.rec.item_representation() }
    fn item_subtype(&self) -> u8 { self.rec.item_subtype() }
    fn item_traits(&self) -> u64 { self.rec.item_traits() }
    fn item_compound_kind(&self) -> u8 { self.rec.item_compound_kind() }
    fn item_member_count(&self) -> u16 { self.rec.item_member_count() }
    fn item_font_family(&self) -> Option<&str> { self.rec.item_font_family() }
    fn item_font_style(&self) -> Option<&str> { self.rec.item_font_style() }
    fn item_font_license(&self) -> Option<&str> { self.rec.item_font_license() }
    fn item_font_cjk_mask(&self) -> u8 { self.rec.item_font_cjk_mask() }
    fn item_font_activated(&self) -> bool { self.rec.item_font_activated() }
    fn item_audio_bpm(&self) -> Option<f64> { self.rec.item_audio_bpm() }
    fn item_audio_key(&self) -> Option<&str> { self.rec.item_audio_key() }
    fn item_audio_lufs(&self) -> Option<f64> { self.rec.item_audio_lufs() }
    fn item_audio_ucs(&self) -> Option<&str> { self.rec.item_audio_ucs() }
    fn item_mesh_triangles(&self) -> Option<f64> { self.rec.item_mesh_triangles() }
    fn item_pbr_slots_mask(&self) -> u16 { self.rec.item_pbr_slots_mask() }
    fn item_aigc_arch(&self) -> Option<&str> { self.rec.item_aigc_arch() }
    fn item_code_lang(&self) -> Option<&str> { self.rec.item_code_lang() }
    fn item_page_count(&self) -> Option<f64> { self.rec.item_page_count() }
    fn item_video_fps(&self) -> Option<f64> { self.rec.item_video_fps() }
    fn item_video_codec(&self) -> Option<&str> { self.rec.item_video_codec() }
    fn item_video_log_profile(&self) -> Option<&str> { self.rec.item_video_log_profile() }
    fn item_video_bitrate_kbps(&self) -> Option<f64> { self.rec.item_video_bitrate_kbps() }
    fn item_video_has_audio(&self) -> Option<bool> { self.rec.item_video_has_audio() }
    fn item_video_bookmark_count(&self) -> u16 { self.rec.item_video_bookmark_count() }
    fn item_play_count(&self) -> u32 {
        if self.lib.watch_stats_by_id.is_empty() {
            0
        } else {
            self.lib.watch_stats_by_id.get_uid(self.rec.item_uid).map_or(0, |s| s.pc)
        }
    }
    fn item_last_viewed_at_ms(&self) -> Option<i64> {
        if self.lib.watch_stats_by_id.is_empty() {
            None
        } else {
            self.lib
                .watch_stats_by_id
                .get_uid(self.rec.item_uid)
                .map(|s| s.lv)
                .filter(|&v| v > 0)
        }
    }
    fn item_video_bookmark_text(&self) -> Option<&str> {
        if self.lib.video_bookmark_text_by_idx.is_empty() {
            None
        } else {
            self.lib
                .video_bookmark_text_by_idx
                .get_idx(self.rec.order_pos)
                .map(String::as_str)
        }
    }
    fn item_qual_aesthetic(&self) -> Option<f64> {
        if self.lib.quality_by_idx.is_empty() {
            None
        } else {
            self.lib
                .quality_by_idx
                .get_idx(self.rec.order_pos)
                .and_then(|q| q.aesthetic_score)
                .map(f64::from)
        }
    }
    fn item_qual_sharp(&self) -> Option<f64> {
        if self.lib.quality_by_idx.is_empty() {
            None
        } else {
            self.lib
                .quality_by_idx
                .get_idx(self.rec.order_pos)
                .and_then(|q| q.sharp_score)
                .map(f64::from)
        }
    }
    fn item_qual_blur(&self) -> Option<f64> {
        if self.lib.quality_by_idx.is_empty() {
            None
        } else {
            self.lib
                .quality_by_idx
                .get_idx(self.rec.order_pos)
                .and_then(|q| q.blur_score)
                .map(f64::from)
        }
    }
    fn item_qual_eyes_closed(&self) -> bool {
        !self.lib.quality_by_idx.is_empty()
            && self
                .lib
                .quality_by_idx
                .get_idx(self.rec.order_pos)
                .is_some_and(|q| q.eyes_closed)
    }
    fn item_qual_is_utility(&self) -> bool {
        !self.lib.quality_by_idx.is_empty()
            && self
                .lib
                .quality_by_idx
                .get_idx(self.rec.order_pos)
                .is_some_and(|q| q.is_utility)
    }
    fn item_vlm_caption(&self) -> Option<&str> {
        if self.lib.ai_enrichment_by_idx.is_empty() {
            None
        } else {
            self.lib
                .ai_enrichment_by_idx
                .get_idx(self.rec.order_pos)
                .map(|e| e.caption.as_str())
                .filter(|s| !s.is_empty())
        }
    }
    fn item_vlm_style(&self) -> Option<&str> {
        if self.lib.ai_enrichment_by_idx.is_empty() {
            None
        } else {
            self.lib
                .ai_enrichment_by_idx
                .get_idx(self.rec.order_pos)
                .map(|e| e.style.as_str())
                .filter(|s| !s.is_empty())
        }
    }
    fn item_vlm_lighting(&self) -> Option<&str> {
        if self.lib.ai_enrichment_by_idx.is_empty() {
            None
        } else {
            self.lib
                .ai_enrichment_by_idx
                .get_idx(self.rec.order_pos)
                .map(|e| e.lighting.as_str())
                .filter(|s| !s.is_empty())
        }
    }
    fn item_vlm_mood(&self) -> Option<&str> {
        if self.lib.ai_enrichment_by_idx.is_empty() {
            None
        } else {
            self.lib
                .ai_enrichment_by_idx
                .get_idx(self.rec.order_pos)
                .map(|e| e.mood.as_str())
                .filter(|s| !s.is_empty())
        }
    }
    fn item_link_kinds_mask(&self) -> u8 {
        if self.lib.rev_links_by_idx.is_empty() {
            0
        } else {
            self.lib
                .rev_links_by_idx
                .get_idx(self.rec.order_pos)
                .map_or(0, |s| s.link_kinds_mask)
        }
    }
    fn item_revision_count(&self) -> u16 {
        if self.lib.rev_links_by_idx.is_empty() {
            0
        } else {
            self.lib
                .rev_links_by_idx
                .get_idx(self.rec.order_pos)
                .map_or(0, |s| s.rev_count)
        }
    }
    fn item_c2pa_source(&self) -> &str {
        if !self.lib.c2pa_by_idx.is_empty() {
            if let Some(c) = self.lib.c2pa_by_idx.get_idx(self.rec.order_pos) {
                return c.digital_source_type.as_str();
            }
        }
        if (self.rec.effective_traits() & trait_bits::HAS_C2PA) != 0 {
            "unknown"
        } else {
            "none"
        }
    }
    fn item_tone_class(&self) -> Option<&str> {
        self.lib
            .get_tone_sig_by_idx(self.rec.order_pos)
            .map(|s| s.tone_class_key())
    }
    fn item_tone_key(&self) -> Option<f64> {
        self.lib
            .get_tone_sig_by_idx(self.rec.order_pos)
            .map(|s| s.key_pct())
    }
    fn item_tone_contrast(&self) -> Option<f64> {
        self.lib
            .get_tone_sig_by_idx(self.rec.order_pos)
            .map(|s| s.contrast_pct())
    }
    fn item_tone_bimodal(&self) -> bool {
        self.lib
            .get_tone_sig_by_idx(self.rec.order_pos)
            .is_some_and(|s| s.is_bimodal())
    }
    fn item_tone_black_lifted(&self) -> bool {
        self.lib
            .get_tone_sig_by_idx(self.rec.order_pos)
            .is_some_and(|s| s.is_black_lifted())
    }
    fn item_color_hue(&self) -> Option<f64> {
        self.lib
            .get_tone_sig_by_idx(self.rec.order_pos)
            .and_then(|s| s.hue_deg())
    }
    fn item_color_chroma(&self) -> Option<f64> {
        self.lib
            .get_tone_sig_by_idx(self.rec.order_pos)
            .map(|s| s.chroma_pct())
    }
    fn item_color_temp(&self) -> Option<f64> {
        self.lib
            .get_tone_sig_by_idx(self.rec.order_pos)
            .map(|s| s.warmth_score())
    }
    fn item_split_tone(&self) -> &str {
        self.lib
            .get_tone_sig_by_idx(self.rec.order_pos)
            .map_or("none", |s| s.split_tone_class())
    }
}

pub fn rand_window_order<'a>(rows: &[&'a ItemRecord], spread: usize, seed: u64) -> Vec<&'a ItemRecord> {
    let n = rows.len();
    if n <= 1 || spread == 0 {
        return rows.to_vec();
    }
    let size = ((n as f64 * (spread as f64) / 100.0).round() as usize).max(1);
    let mut rng = rand::rngs::StdRng::seed_from_u64(seed);
    let mut out = Vec::with_capacity(n);
    for chunk in rows.chunks(size) {
        let mut buf = chunk.to_vec();
        buf.shuffle(&mut rng);
        out.extend(buf);
    }
    out
}

#[cfg(test)]
mod tests;
