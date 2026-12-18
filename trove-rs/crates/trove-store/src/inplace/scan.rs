//! Read-only filesystem traversal, ignore rules, cloud placeholders and header probes.

use super::*;

const DEFAULT_IGNORED_NAMES: &[&str] = &[
    ".git",
    "node_modules",
    "target",
    ".ds_store",
    ".svn",
    ".hg",
    "__pycache__",
    ".trash",
    ".trashes",
    ".spotlight-v100",
    ".fseventsd",
    ".temporaryitems",
    ".documentrevisions-v100",
    "thumbs.db",
    "desktop.ini",
];

const TEMP_DOWNLOAD_SUFFIXES: &[&str] = &[
    ".crdownload",
    ".part",
    ".partial",
    ".download",
    ".tmp",
    ".temp",
    ".uploading",
    ".swp",
    ".swx",
    ".opdownload",
];

/// macOS directory package bundles treated as a single leaf asset (NEVER recursed into).
const ASSET_PACKAGE_EXTS: &[&str] = &[
    "sketch",
    "pages",
    "key",
    "numbers",
    "rtfd",
    "graffle",
    "omniplan",
    "band",
    "logicx",
    "fcpbundle",
    "pxd",
    "pxm",
    "motion",
    "fcpx",
];

/// macOS non-asset directory bundles skipped completely (neither indexed nor recursed into).
const SKIPPED_BUNDLE_EXTS: &[&str] = &[
    "app",
    "bundle",
    "framework",
    "plugin",
    "kext",
    "pkg",
    "mpkg",
    "xcodeproj",
    "xcworkspace",
    "playground",
    "photoslibrary",
    "tvlibrary",
    "musiclibrary",
    "trovelib",
    "library",
    "lrcat-data",
    "lrdata",
    "theater",
    "imovielibrary",
];

/// Re-export unified creative / 3D / photography extensions from `trove_types`.
#[allow(dead_code)]
const EXTRA_CREATIVE_EXTS: &[&str] = trove_types::EXTRA_CREATIVE_EXTS;

/// Returns `true` if `name` is excluded by default In-Place ignore rules (dot-files/dirs,
/// `.git`, `node_modules`, `target`, `.DS_Store`, OS junk, temp download files).
pub fn is_default_ignored_name(name: &str) -> bool {
    if name.is_empty() || name.starts_with('.') || name.ends_with('~') {
        return true;
    }
    let low = name.to_ascii_lowercase();
    if DEFAULT_IGNORED_NAMES.contains(&low.as_str()) {
        return true;
    }
    for suf in TEMP_DOWNLOAD_SUFFIXES {
        if low.ends_with(suf) {
            return true;
        }
    }
    false
}

/// Returns `true` if a directory path is a macOS asset package bundle (indexed as a single asset,
/// NEVER recursed into).
pub fn is_asset_package_dir(path: &Path) -> bool {
    path.extension()
        .and_then(|s| s.to_str())
        .map(trove_types::norm_ext)
        .is_some_and(|e| ASSET_PACKAGE_EXTS.contains(&e.as_str()))
}

/// Returns `true` if a directory path is a macOS non-asset bundle (skipped without recursion).
pub fn is_skipped_bundle_dir(path: &Path) -> bool {
    path.extension()
        .and_then(|s| s.to_str())
        .map(trove_types::norm_ext)
        .is_some_and(|e| SKIPPED_BUNDLE_EXTS.contains(&e.as_str()))
}

/// Returns `true` if a directory path is any recognized macOS bundle (asset or non-asset).
pub fn is_package_bundle_dir(path: &Path) -> bool {
    is_asset_package_dir(path) || is_skipped_bundle_dir(path)
}

/// Returns `true` if the normalized lowercase extension is indexable in In-Place mode.
pub fn is_supported_inplace_ext(ext_lower: &str) -> bool {
    if ext_lower.is_empty() {
        return false;
    }
    trove_types::is_supported_creative_ext(ext_lower)
        || ASSET_PACKAGE_EXTS.contains(&ext_lower)
        || matches!(
            ext_lower,
            "dpx" | "bin" | "mtlx" | "sbsar" | "3dl" | "clr" | "swatches" | "brush" | "brushset" | "ass" | "srt" | "vtt" | "safetensors" | "cube" | "abr" | "aco" | "ase" | "cbz" | "epub"
        )
}

#[derive(Clone, Copy)]
enum GlobTok {
    /// `**` (crosses `/`)
    Any,
    /// `**/` (matches zero directories or any prefix ending in `/`)
    AnyDirPrefix,
    /// `*` (stops at `/`)
    SegWild,
    /// `?` (matches single non-`/` char)
    OneNonSlash,
    /// Exact ASCII-lowercased char literal
    Lit(char),
}

fn compile_glob_tokens(pat_low: &str) -> Vec<GlobTok> {
    let chars: Vec<char> = pat_low.chars().collect();
    let mut out = Vec::with_capacity(chars.len());
    let mut i = 0;
    while i < chars.len() {
        match chars[i] {
            '*' => {
                if i + 1 < chars.len() && chars[i + 1] == '*' {
                    i += 2;
                    while i < chars.len() && chars[i] == '*' {
                        i += 1;
                    }
                    if i < chars.len() && chars[i] == '/' {
                        i += 1;
                        if !matches!(out.last(), Some(GlobTok::AnyDirPrefix | GlobTok::Any)) {
                            out.push(GlobTok::AnyDirPrefix);
                        }
                    } else if !matches!(out.last(), Some(GlobTok::Any)) {
                        out.push(GlobTok::Any);
                    }
                } else {
                    if !matches!(out.last(), Some(GlobTok::SegWild | GlobTok::Any)) {
                        out.push(GlobTok::SegWild);
                    }
                    i += 1;
                }
            }
            '?' => {
                out.push(GlobTok::OneNonSlash);
                i += 1;
            }
            c => {
                out.push(GlobTok::Lit(c));
                i += 1;
            }
        }
    }
    out
}

/// Zero-HashMap 2-row DP glob matcher. Uses stack storage (0 heap allocations) for ASCII paths < 256 bytes.
fn glob_match_tokens_rows<'a, C: Copy>(
    tokens: &[GlobTok],
    text: &[C],
    mut next: &'a mut [bool],
    mut cur: &'a mut [bool],
    is_slash: impl Fn(C) -> bool,
    eq_low_char: impl Fn(C, char) -> bool,
) -> bool {
    let n = text.len();
    next[..n].fill(false);
    next[n] = true;
    for &tok in tokens.iter().rev() {
        match tok {
            GlobTok::Any => {
                cur[n] = next[n];
                for ti in (0..n).rev() {
                    cur[ti] = next[ti] || cur[ti + 1];
                }
            }
            GlobTok::AnyDirPrefix => {
                cur[n] = next[n];
                let mut any_after_slash = false;
                for ti in (0..n).rev() {
                    if is_slash(text[ti]) && next[ti + 1] {
                        any_after_slash = true;
                    }
                    cur[ti] = next[ti] || any_after_slash;
                }
            }
            GlobTok::SegWild => {
                cur[n] = next[n];
                for ti in (0..n).rev() {
                    cur[ti] = next[ti] || (!is_slash(text[ti]) && cur[ti + 1]);
                }
            }
            GlobTok::OneNonSlash => {
                cur[n] = false;
                for ti in 0..n {
                    cur[ti] = !is_slash(text[ti]) && next[ti + 1];
                }
            }
            GlobTok::Lit(c) => {
                cur[n] = false;
                for ti in 0..n {
                    cur[ti] = eq_low_char(text[ti], c) && next[ti + 1];
                }
            }
        }
        std::mem::swap(&mut cur, &mut next);
    }
    next[0]
}

fn glob_match_tokens(tokens: &[GlobTok], text: &str) -> bool {
    if text.is_ascii() {
        let bytes = text.as_bytes();
        let n = bytes.len();
        if n < 256 {
            let mut row_a = [false; 256];
            let mut row_b = [false; 256];
            return glob_match_tokens_rows(
                tokens,
                bytes,
                &mut row_a[..=n],
                &mut row_b[..=n],
                |b| b == b'/',
                |b, c| (b.to_ascii_lowercase() as char) == c,
            );
        }
        let mut row_a = vec![false; n + 1];
        let mut row_b = vec![false; n + 1];
        return glob_match_tokens_rows(
            tokens,
            bytes,
            &mut row_a,
            &mut row_b,
            |b| b == b'/',
            |b, c| (b.to_ascii_lowercase() as char) == c,
        );
    }
    let chars: Vec<char> = text.chars().collect();
    let n = chars.len();
    let mut row_a = vec![false; n + 1];
    let mut row_b = vec![false; n + 1];
    glob_match_tokens_rows(
        tokens,
        &chars,
        &mut row_a,
        &mut row_b,
        |ch| ch == '/',
        |ch, c| ch.to_ascii_lowercase() == c,
    )
}

fn ends_with_ignore_ascii_case(haystack: &str, suffix_low: &str) -> bool {
    let hb = haystack.as_bytes();
    let sb = suffix_low.as_bytes();
    hb.len() >= sb.len() && hb[hb.len() - sb.len()..].eq_ignore_ascii_case(sb)
}

struct CompiledGlobEntry {
    has_slash: bool,
    dir_base_low: Option<String>,
    slash_dir_base_low: Option<String>,
    dir_base_tokens: Option<Vec<GlobTok>>,
    pat_tokens: Vec<GlobTok>,
    any_prefix_tokens: Option<Vec<GlobTok>>,
}

/// Pre-normalized, pre-tokenized ignore glob set compiled once per root reconcile.
pub(super) struct CompiledIgnoreGlobs {
    entries: Vec<CompiledGlobEntry>,
}

impl CompiledIgnoreGlobs {
    pub(super) fn compile(globs: &[String]) -> Self {
        let mut entries = Vec::with_capacity(globs.len());
        for raw in globs {
            let pat = raw.trim().replace('\\', "/");
            let pat_low = pat.trim_matches('/').to_ascii_lowercase();
            if pat_low.is_empty() {
                continue;
            }
            let has_slash = pat_low.contains('/');
            let (dir_base_low, slash_dir_base_low, dir_base_tokens, any_prefix_tokens) =
                if has_slash {
                    let (db, sdb, dbt) = match pat_low.strip_suffix("/**") {
                        Some(base) if !base.is_empty() => (
                            Some(base.to_string()),
                            Some(format!("/{base}")),
                            Some(compile_glob_tokens(base)),
                        ),
                        _ => (None, None, None),
                    };
                    let mut ap = Vec::new();
                    ap.push(GlobTok::AnyDirPrefix);
                    ap.extend(compile_glob_tokens(&pat_low));
                    (db, sdb, dbt, Some(ap))
                } else {
                    (None, None, None, None)
                };
            entries.push(CompiledGlobEntry {
                has_slash,
                dir_base_low,
                slash_dir_base_low,
                dir_base_tokens,
                pat_tokens: compile_glob_tokens(&pat_low),
                any_prefix_tokens,
            });
        }
        Self { entries }
    }

    pub(super) fn matches(&self, rel_path: &str, name: &str) -> bool {
        if self.entries.is_empty() {
            return false;
        }
        for e in &self.entries {
            if e.has_slash {
                if let (Some(ref db), Some(ref sdb), Some(ref dbt)) =
                    (&e.dir_base_low, &e.slash_dir_base_low, &e.dir_base_tokens)
                {
                    if rel_path.eq_ignore_ascii_case(db)
                        || ends_with_ignore_ascii_case(rel_path, sdb)
                        || glob_match_tokens(dbt, rel_path)
                    {
                        return true;
                    }
                }
                if glob_match_tokens(&e.pat_tokens, rel_path)
                    || e.any_prefix_tokens
                        .as_deref()
                        .is_some_and(|toks| glob_match_tokens(toks, rel_path))
                {
                    return true;
                }
            } else if glob_match_tokens(&e.pat_tokens, name)
                || glob_match_tokens(&e.pat_tokens, rel_path)
            {
                return true;
            }
        }
        false
    }
}

/// Returns `true` if `rel_path` or its basename `name` matches any user-configured `ignore_globs`.
pub fn matches_ignore_globs(rel_path: &str, name: &str, globs: &[String]) -> bool {
    if globs.is_empty() {
        return false;
    }
    CompiledIgnoreGlobs::compile(globs).matches(rel_path, name)
}

/// Returns `true` if any component of `rel_path` is ignored by default rules or `ignore_globs`.
pub(super) fn is_rel_path_ignored(rel_path: &str, compiled_globs: &CompiledIgnoreGlobs) -> bool {
    if rel_path.is_empty() {
        return true;
    }
    let mut prefix = String::with_capacity(rel_path.len());
    for part in rel_path.split('/') {
        if part.is_empty() || part == "." || part == ".." {
            return true;
        }
        if is_default_ignored_name(part) {
            return true;
        }
        if !prefix.is_empty() {
            prefix.push('/');
        }
        prefix.push_str(part);
        if compiled_globs.matches(&prefix, part) {
            return true;
        }
    }
    false
}

pub(super) fn rel_parent_dir(rel_path: &str) -> Option<&str> {
    let idx = rel_path.rfind('/')?;
    if idx == 0 {
        None
    } else {
        Some(&rel_path[..idx])
    }
}

pub(super) fn rel_file_stem_and_ext(rel_path: &str) -> (String, String) {
    let fname = rel_path.rsplit('/').next().unwrap_or(rel_path);
    let p = Path::new(fname);
    let ext = p
        .extension()
        .and_then(|s| s.to_str())
        .map(trove_types::norm_ext)
        .unwrap_or_default();
    let stem = p
        .file_stem()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(fname)
        .to_string();
    (stem, ext)
}

/// Fast built-in header-only image dimension probe (fallback when `reconcile_paths` is invoked
/// without an external `trove-core` probe closure). Never opens cloud-evicted files.
pub fn basic_file_probe(path: &Path, ext_lower: &str, is_package: bool) -> InPlaceFileProbe {
    let mime = guess_mime_from_ext(ext_lower);
    if is_package || crate::is_cloud_evicted_path(path) {
        return InPlaceFileProbe {
            mime,
            ..Default::default()
        };
    }
    let dims = probe_image_dims_header(path);
    InPlaceFileProbe {
        width: dims.map(|(w, _)| w as f64),
        height: dims.map(|(_, h)| h as f64),
        mime,
        ..Default::default()
    }
}

fn probe_image_dims_header(path: &Path) -> Option<(u32, u32)> {
    if crate::is_cloud_evicted_path(path) {
        return None;
    }
    let mut f = File::open(path).ok()?;
    let mut buf = [0u8; 64];
    let n = f.read(&mut buf).ok()?;
    if n < 10 {
        return None;
    }
    // PNG: 8-byte sig + 4-byte len + "IHDR" + 4-byte w + 4-byte h
    if n >= 24 && &buf[0..8] == b"\x89PNG\r\n\x1a\n" && &buf[12..16] == b"IHDR" {
        let w = u32::from_be_bytes([buf[16], buf[17], buf[18], buf[19]]);
        let h = u32::from_be_bytes([buf[20], buf[21], buf[22], buf[23]]);
        if w > 0 && h > 0 {
            return Some((w, h));
        }
    }
    // GIF
    if n >= 10 && (&buf[0..6] == b"GIF87a" || &buf[0..6] == b"GIF89a") {
        let w = u16::from_le_bytes([buf[6], buf[7]]) as u32;
        let h = u16::from_le_bytes([buf[8], buf[9]]) as u32;
        if w > 0 && h > 0 {
            return Some((w, h));
        }
    }
    // BMP
    if n >= 26 && &buf[0..2] == b"BM" {
        let w = i32::from_le_bytes([buf[18], buf[19], buf[20], buf[21]]).unsigned_abs();
        let h = i32::from_le_bytes([buf[22], buf[23], buf[24], buf[25]]).unsigned_abs();
        if w > 0 && h > 0 {
            return Some((w, h));
        }
    }
    // QOI ("qoif" + u32 BE width + u32 BE height)
    if n >= 12 && &buf[0..4] == b"qoif" {
        let w = u32::from_be_bytes([buf[4], buf[5], buf[6], buf[7]]);
        let h = u32::from_be_bytes([buf[8], buf[9], buf[10], buf[11]]);
        if w > 0 && h > 0 {
            return Some((w, h));
        }
    }
    // WebP (VP8L needs >= 25 bytes; VP8X / VP8 need >= 30 bytes)
    if n >= 25 && &buf[0..4] == b"RIFF" && &buf[8..12] == b"WEBP" {
        if &buf[12..16] == b"VP8X" && n >= 30 {
            let mut w = 1 + (buf[24] as u32 | ((buf[25] as u32) << 8) | ((buf[26] as u32) << 16));
            let mut h = 1 + (buf[27] as u32 | ((buf[28] as u32) << 8) | ((buf[29] as u32) << 16));
            // Respect EXIF Orientation 5..=8 on VP8X files with EXIF flag (bit 3 = 0x08).
            if (buf[20] & 0x08) != 0 {
                if let Ok(md) = f.metadata() {
                    let total = md.len();
                    let mut pos = 12u64;
                    let mut hdr = [0u8; 8];
                    for _ in 0..64 {
                        if pos + 8 > total {
                            break;
                        }
                        if f.seek(SeekFrom::Start(pos)).is_err() || f.read_exact(&mut hdr).is_err() {
                            break;
                        }
                        let sz = u32::from_le_bytes([hdr[4], hdr[5], hdr[6], hdr[7]]) as u64;
                        if &hdr[0..4] == b"EXIF" && (8..=262_144).contains(&sz) && pos + 8 + sz <= total {
                            let mut exif_buf = vec![0u8; sz as usize];
                            if f.read_exact(&mut exif_buf).is_ok() {
                                let tiff = exif_buf.strip_prefix(b"Exif\0\0").unwrap_or(&exif_buf);
                                if tiff.len() >= 14 {
                                    let le = &tiff[0..2] == b"II";
                                    let be = &tiff[0..2] == b"MM";
                                    if le || be {
                                        let r16 = |o: usize| -> u16 {
                                            if le {
                                                u16::from_le_bytes([tiff[o], tiff[o + 1]])
                                            } else {
                                                u16::from_be_bytes([tiff[o], tiff[o + 1]])
                                            }
                                        };
                                        let r32 = |o: usize| -> u32 {
                                            if le {
                                                u32::from_le_bytes([tiff[o], tiff[o + 1], tiff[o + 2], tiff[o + 3]])
                                            } else {
                                                u32::from_be_bytes([tiff[o], tiff[o + 1], tiff[o + 2], tiff[o + 3]])
                                            }
                                        };
                                        let ifd0 = r32(4) as usize;
                                        if ifd0 + 2 <= tiff.len() {
                                            let count = r16(ifd0).min(128) as usize;
                                            for i in 0..count {
                                                let e = ifd0 + 2 + i * 12;
                                                if e + 12 > tiff.len() {
                                                    break;
                                                }
                                                if r16(e) == 0x0112 {
                                                    let orient = r16(e + 8);
                                                    if (5..=8).contains(&orient) {
                                                        std::mem::swap(&mut w, &mut h);
                                                    }
                                                    break;
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            break;
                        }
                        let step = 8u64.saturating_add(sz).saturating_add(sz & 1);
                        if step < 8 {
                            break;
                        }
                        pos = pos.saturating_add(step);
                    }
                }
            }
            if w > 0 && h > 0 {
                return Some((w, h));
            }
        } else if &buf[12..16] == b"VP8 " && n >= 30 && &buf[23..26] == b"\x9d\x01\x2a" {
            let w = (u16::from_le_bytes([buf[26], buf[27]]) & 0x3FFF) as u32;
            let h = (u16::from_le_bytes([buf[28], buf[29]]) & 0x3FFF) as u32;
            if w > 0 && h > 0 {
                return Some((w, h));
            }
        } else if &buf[12..16] == b"VP8L" && n >= 25 && buf[20] == 0x2F {
            let bits = u32::from_le_bytes([buf[21], buf[22], buf[23], buf[24]]);
            let w = (bits & 0x3FFF) + 1;
            let h = ((bits >> 14) & 0x3FFF) + 1;
            if w > 0 && h > 0 {
                return Some((w, h));
            }
        }
    }
    // JPEG: scan SOF markers within first 64 KiB
    if buf[0] == 0xFF && buf[1] == 0xD8 {
        let mut data = Vec::with_capacity(4096);
        data.extend_from_slice(&buf[..n]);
        let mut extra = vec![0u8; 65_536 - n];
        if let Ok(m) = f.read(&mut extra) {
            data.extend_from_slice(&extra[..m]);
        }
        let mut pos = 2usize;
        while pos + 4 <= data.len() {
            if data[pos] != 0xFF {
                pos += 1;
                continue;
            }
            while pos < data.len() && data[pos] == 0xFF {
                pos += 1;
            }
            if pos >= data.len() {
                break;
            }
            let marker = data[pos];
            pos += 1;
            if marker == 0xD9 || marker == 0xDA {
                break;
            }
            if (0xD0..=0xD7).contains(&marker) || marker == 0x01 {
                continue;
            }
            if pos + 2 > data.len() {
                break;
            }
            let seg_len = u16::from_be_bytes([data[pos], data[pos + 1]]) as usize;
            if seg_len < 2 || pos + seg_len > data.len() {
                break;
            }
            let is_sof = matches!(
                marker,
                0xC0..=0xC3 | 0xC5..=0xC7 | 0xC9..=0xCB | 0xCD..=0xCF
            );
            if is_sof && seg_len >= 7 {
                let h = u16::from_be_bytes([data[pos + 3], data[pos + 4]]) as u32;
                let w = u16::from_be_bytes([data[pos + 5], data[pos + 6]]) as u32;
                if w > 0 && h > 0 {
                    return Some((w, h));
                }
            }
            pos += seg_len;
        }
    }
    None
}

pub(super) fn md_timestamps_ms_ns(md: &fs::Metadata) -> (i64, i64, i64) {
    let mtime_ns: i64 = md
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos().min(i64::MAX as u128) as i64)
        .unwrap_or(0);
    let mtime_ms = if mtime_ns > 0 {
        mtime_ns / 1_000_000
    } else {
        now_ms()
    };
    let btime_ms = md
        .created()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_millis().min(i64::MAX as u128) as i64)
        .unwrap_or(mtime_ms);
    (btime_ms, mtime_ms, mtime_ns)
}

pub(super) fn stat_disk_entry(abs_path: &Path, rel_path: String, is_package: bool) -> Option<DiskEntry> {
    let is_cloud_evicted = crate::is_file_dataless(abs_path);
    let md = fs::metadata(abs_path).ok()?;
    let (btime_ms, mut mtime_ms, mut file_mtime_ns) = md_timestamps_ms_ns(&md);
    #[cfg(unix)]
    let (fs_dev, fs_ino) = {
        use std::os::unix::fs::MetadataExt;
        (Some(md.dev() as i64), Some(md.ino() as i64))
    };
    #[cfg(not(unix))]
    let (fs_dev, fs_ino) = (None, None);

    let size_bytes: i64 = if is_package && !is_cloud_evicted {
        let (sz, max_ns) = package_size_and_mtime_ns(abs_path, file_mtime_ns);
        file_mtime_ns = max_ns;
        if max_ns > 0 {
            mtime_ms = max_ns / 1_000_000;
        }
        sz.min(i64::MAX as u64) as i64
    } else {
        md.len().min(i64::MAX as u64) as i64
    };

    let (stem, ext) = rel_file_stem_and_ext(&rel_path);
    Some(DiskEntry {
        rel_path,
        abs_path: abs_path.to_path_buf(),
        stem,
        ext,
        is_package,
        is_cloud_evicted,
        is_placeholder: false,
        fs_dev,
        fs_ino,
        size_bytes,
        btime_ms,
        mtime_ms,
        file_mtime_ns,
    })
}

pub(super) fn stat_icloud_placeholder_entry(
    placeholder_abs: &Path,
    logical_abs: PathBuf,
    logical_rel: String,
) -> Option<DiskEntry> {
    let md = fs::symlink_metadata(placeholder_abs).ok()?;
    let (btime_ms, mtime_ms, file_mtime_ns) = md_timestamps_ms_ns(&md);
    #[cfg(unix)]
    let (fs_dev, fs_ino) = {
        use std::os::unix::fs::MetadataExt;
        (Some(md.dev() as i64), Some(md.ino() as i64))
    };
    #[cfg(not(unix))]
    let (fs_dev, fs_ino) = (None, None);
    let size_bytes = md.len().min(i64::MAX as u64) as i64;
    let (stem, ext) = rel_file_stem_and_ext(&logical_rel);
    Some(DiskEntry {
        rel_path: logical_rel,
        abs_path: logical_abs,
        stem,
        ext,
        is_package: false,
        is_cloud_evicted: true,
        is_placeholder: true,
        fs_dev,
        fs_ino,
        size_bytes,
        btime_ms,
        mtime_ms,
        file_mtime_ns,
    })
}

pub(super) fn insert_disk_entry(disk_entries: &mut HashMap<String, DiskEntry>, de: DiskEntry) {
    if de.is_placeholder && disk_entries.contains_key(&de.rel_path) {
        return;
    }
    disk_entries.insert(de.rel_path.clone(), de);
}

pub(super) fn normalize_icloud_placeholder_rel(rel: &str) -> String {
    if let Some((dir, fname)) = rel.rsplit_once('/') {
        if let Some(real) = crate::parse_icloud_placeholder_name(fname) {
            return format!("{dir}/{real}");
        }
    } else if let Some(real) = crate::parse_icloud_placeholder_name(rel) {
        return real.to_string();
    }
    rel.to_string()
}

fn package_size_and_mtime_ns(pkg_root: &Path, base_mtime_ns: i64) -> (u64, i64) {
    let mut total = 0u64;
    let mut max_ns = base_mtime_ns;
    let mut stack = vec![pkg_root.to_path_buf()];
    let mut visited = 0usize;
    while let Some(dir) = stack.pop() {
        let Ok(rd) = fs::read_dir(&dir) else {
            continue;
        };
        for entry in rd.flatten() {
            visited += 1;
            if visited > 4096 {
                return (total, max_ns);
            }
            let Ok(ft) = entry.file_type() else { continue };
            let p = entry.path();
            if ft.is_dir() && !ft.is_symlink() {
                stack.push(p);
            } else if ft.is_file() {
                if let Ok(md) = entry.metadata() {
                    total = total.saturating_add(md.len());
                    let (_, _, ns) = md_timestamps_ms_ns(&md);
                    if ns > max_ns {
                        max_ns = ns;
                    }
                }
            }
        }
    }
    (total, max_ns)
}

/// Convert a user- or FSEvents-supplied path (absolute or relative) to a clean relative path inside `root_abs`.
pub(super) fn to_clean_rel_path(raw: &str, root_abs: &Path, root_norm_str: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let p = Path::new(trimmed);
    let rel_path_buf = if p.is_absolute() {
        let norm_p = normalize_path_best_effort(p);
        if let Ok(stripped) = norm_p.strip_prefix(root_abs) {
            stripped.to_path_buf()
        } else {
            let ns = norm_p.to_string_lossy().replace('\\', "/");
            let ns_trim = ns.trim_end_matches('/');
            if ns_trim == root_norm_str {
                PathBuf::new()
            } else if let Some(rest) = ns_trim
                .strip_prefix(root_norm_str)
                .and_then(|r| r.strip_prefix('/'))
            {
                PathBuf::from(rest)
            } else {
                return None;
            }
        }
    } else {
        p.to_path_buf()
    };

    let mut parts: Vec<String> = Vec::new();
    for comp in rel_path_buf.components() {
        match comp {
            Component::CurDir => {}
            Component::Normal(seg) => {
                let s = seg.to_string_lossy();
                if !s.is_empty() {
                    parts.push(s.into_owned());
                }
            }
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => return None,
        }
    }
    Some(parts.join("/"))
}

pub(super) fn walk_inplace_tree(
    root_abs: &Path,
    start_rel: &str,
    ignore_globs: &CompiledIgnoreGlobs,
    fs_dirs: &mut BTreeSet<String>,
    disk_entries: &mut HashMap<String, DiskEntry>,
    skipped_ignored: &mut usize,
    mut xmp_mtimes_walk: Option<&mut HashMap<String, i64>>,
    mut walked_xmp_dirs: Option<&mut HashSet<String>>,
) {
    let start_abs = if start_rel.is_empty() {
        root_abs.to_path_buf()
    } else {
        root_abs.join(start_rel)
    };
    let mut stack: Vec<(PathBuf, String)> = vec![(start_abs, start_rel.to_string())];

    while let Some((dir_abs, dir_rel)) = stack.pop() {
        let Ok(rd) = fs::read_dir(&dir_abs) else {
            continue;
        };
        if let Some(dirs) = walked_xmp_dirs.as_deref_mut() {
            dirs.insert(dir_rel.clone());
        }
        for entry in rd.flatten() {
            let fname_os = entry.file_name();
            let Some(fname) = fname_os.to_str() else {
                continue;
            };
            // Recognize legacy macOS iCloud Drive `.<name>.icloud` placeholders as present-but-evicted!
            if let Some(real_name) = crate::parse_icloud_placeholder_name(fname) {
                let real_rel = if dir_rel.is_empty() {
                    real_name.to_string()
                } else {
                    format!("{dir_rel}/{real_name}")
                };
                if is_default_ignored_name(real_name)
                    || ignore_globs.matches(&real_rel, real_name)
                {
                    *skipped_ignored += 1;
                    continue;
                }
                let (_, ext) = rel_file_stem_and_ext(&real_rel);
                if !is_supported_inplace_ext(&ext) {
                    continue;
                }
                if let Some(de) = stat_icloud_placeholder_entry(
                    &entry.path(),
                    root_abs.join(&real_rel),
                    real_rel,
                ) {
                    insert_disk_entry(disk_entries, de);
                }
                continue;
            }
            let rel = if dir_rel.is_empty() {
                fname.to_string()
            } else {
                format!("{dir_rel}/{fname}")
            };
            if is_default_ignored_name(fname) || ignore_globs.matches(&rel, fname) {
                *skipped_ignored += 1;
                continue;
            }
            let Ok(ft) = entry.file_type() else {
                continue;
            };
            let p = entry.path();
            if ft.is_dir() && !ft.is_symlink() {
                if is_skipped_bundle_dir(&p) {
                    *skipped_ignored += 1;
                    continue;
                }
                if is_asset_package_dir(&p) {
                    if let Some(de) = stat_disk_entry(&p, rel.clone(), true) {
                        insert_disk_entry(disk_entries, de);
                    }
                    continue;
                }
                fs_dirs.insert(rel.clone());
                stack.push((p, rel));
            } else if ft.is_file() || (ft.is_symlink() && p.is_file()) {
                let (_, ext) = rel_file_stem_and_ext(&rel);
                if !is_supported_inplace_ext(&ext) {
                    if ext == "xmp" {
                        if let Some(xmp_map) = xmp_mtimes_walk.as_deref_mut() {
                            if let Ok(md) = entry.metadata().or_else(|_| fs::metadata(&p)) {
                                xmp_map.insert(rel, md_timestamps_ms_ns(&md).1);
                            }
                        }
                    }
                    continue;
                }
                if let Some(de) = stat_disk_entry(&p, rel.clone(), false) {
                    insert_disk_entry(disk_entries, de);
                }
            }
        }
    }
}

pub(super) fn dir_prefix_bounds(dir_rel: &str) -> (String, String) {
    // ASCII '/' == 47, '0' == 48 => exact range scan on UNIQUE(root_id, rel_path)
    (format!("{dir_rel}/"), format!("{dir_rel}0"))
}

/// Given an `.xmp` sidecar relative path (`sub/photo.xmp` or `sub/photo.jpg.xmp`),
/// discover any sibling supported asset files in the same directory so incremental
/// reconcile picks up external `.xmp` edits.
pub(super) fn collect_xmp_sibling_assets(
    root_abs: &Path,
    xmp_rel: &str,
    ignore_globs: &CompiledIgnoreGlobs,
    disk_entries: &mut HashMap<String, DiskEntry>,
    rels_to_load: &mut Vec<String>,
    explicit_xmp_rels: &mut HashSet<String>,
) {
    let parent_rel = rel_parent_dir(xmp_rel).unwrap_or("");
    let xmp_fname = xmp_rel.rsplit('/').next().unwrap_or(xmp_rel);
    let Some(xmp_stem) = Path::new(xmp_fname).file_stem().and_then(|s| s.to_str()) else {
        return;
    };
    if xmp_stem.is_empty() {
        return;
    }
    let parent_abs = if parent_rel.is_empty() {
        root_abs.to_path_buf()
    } else {
        root_abs.join(parent_rel)
    };
    let Ok(rd) = fs::read_dir(&parent_abs) else {
        return;
    };
    for entry in rd.flatten() {
        let Some(fname) = entry.file_name().to_str().map(str::to_string) else {
            continue;
        };
        if fname.eq_ignore_ascii_case(xmp_fname) {
            continue;
        }
        let child_rel = if parent_rel.is_empty() {
            fname.clone()
        } else {
            format!("{parent_rel}/{fname}")
        };
        if is_default_ignored_name(&fname) || ignore_globs.matches(&child_rel, &fname) {
            continue;
        }
        let (c_stem, c_ext) = rel_file_stem_and_ext(&child_rel);
        if !is_supported_inplace_ext(&c_ext) {
            continue;
        }
        // Match both `<file>.xmp` (fname == xmp_stem) and `<stem>.xmp` (c_stem == xmp_stem)
        if !fname.eq_ignore_ascii_case(xmp_stem) && !c_stem.eq_ignore_ascii_case(xmp_stem) {
            continue;
        }
        let cp = entry.path();
        let Ok(ft) = entry.file_type() else { continue };
        if ft.is_file() || (ft.is_symlink() && cp.is_file()) {
            if let Some(de) = stat_disk_entry(&cp, child_rel.clone(), false) {
                rels_to_load.push(child_rel.clone());
                explicit_xmp_rels.insert(child_rel.clone());
                disk_entries.insert(child_rel, de);
            }
        }
    }
}
