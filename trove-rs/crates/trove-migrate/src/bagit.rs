//! RFC 8493 BagIt Archival Escape Hatch (`trove export --format bagit` / `export.bagit`).
//!
//! Exports a `.trovelib` or In-Place library into a self-contained, standards-compliant
//! RFC 8493 BagIt v1.0 archival package (OAIS AIP):
//! - `bagit.txt` (`BagIt-Version: 1.0`, `Tag-File-Character-Encoding: UTF-8`)
//! - `bag-info.txt` (`Payload-Oxum`, `Bagging-Date`, `Source-Organization`, `External-Identifier`, `Trove-Merkle-Root`)
//! - `data/media/...` (human-readable folder hierarchy, APFS hardlink/clonefile/copy + streaming SHA-256)
//! - `data/revisions/<asset_id>/...` (complete revision chain)
//! - `data/catalog-export.jsonl` (lossless streaming metadata: assets, folders, tags, moodboards, edges, refs, trails, C2PA, AI/OCR/transcripts, preservation)
//! - `data/premis-events.jsonl` (PREMIS 3.0 fixity & provenance event ledger)
//! - `data/index.html` (zero external CDN / zero external URL single-file offline HTML/CSS/JS gallery)
//! - `manifest-sha256.txt` & `tagmanifest-sha256.txt` (exact per-file SHA-256 verification)
//!
//! Privacy guarantee: Private Vault folders, nested subfolders, and Vault assets are strictly
//! excluded (0 bytes & 0 metadata leaked) by default unless `include_vault == true`.

use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fs::{self, File};
use std::io::{BufRead, BufReader, BufWriter, Read, Write};
use std::path::{Path, PathBuf};
use std::time::Instant;
use trove_core::asset::clean_name;
use trove_core::platform::{path_is_inside, same_path, state_dir_default};
use trove_store::{
    hex_lower, now_ms, sanitize_filename_segment, InPlaceOpenOptions, Store, REVISION_MEMBER_ROLE,
};

use crate::clone_fs::{place_entry, FileCopyMode};
use crate::{staging_path_for, MigrateResult, MigrationError, StagingGuard};

/// Options controlling `export_library_to_bagit`.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BagItExportOptions {
    /// File placement mode for media & revision files (default: APFS hardlink with streaming copy fallback).
    #[serde(default = "default_bagit_file_mode")]
    pub file_mode: FileCopyMode,
    /// When `false` (default), strictly excludes Private Vault folders, descendants, and assets (0 leak).
    #[serde(default)]
    pub include_vault: bool,
    /// Include soft-deleted (`is_deleted = 1`) assets (default: `false`).
    #[serde(default)]
    pub include_deleted: bool,
    /// Export revision history chain into `data/revisions/<asset_id>/...` (default: `true`).
    #[serde(default = "default_true")]
    pub include_revisions: bool,
    /// `Source-Organization` tag in `bag-info.txt`.
    #[serde(default)]
    pub source_organization: Option<String>,
    /// Preview export counts without writing files to disk.
    #[serde(default)]
    pub dry_run: bool,
}

fn default_bagit_file_mode() -> FileCopyMode {
    FileCopyMode::HardLink
}

fn default_true() -> bool {
    true
}

impl Default for BagItExportOptions {
    fn default() -> Self {
        Self {
            file_mode: FileCopyMode::HardLink,
            include_vault: false,
            include_deleted: false,
            include_revisions: true,
            source_organization: None,
            dry_run: false,
        }
    }
}

/// Summary returned by `export_library_to_bagit`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BagItExportReport {
    pub ok: bool,
    pub dry_run: bool,
    pub src_path: String,
    pub dst_path: String,
    pub library_id: String,
    pub library_name: String,
    pub source_kind: String,
    pub vault_excluded: bool,
    pub vault_skipped_assets: usize,
    pub exported_assets: usize,
    pub exported_revisions: usize,
    pub exported_members: usize,
    pub exported_moodboards: usize,
    pub exported_moodboard_edges: usize,
    pub exported_refs: usize,
    pub exported_trails: usize,
    pub missing_files: usize,
    pub payload_octets: u64,
    pub payload_streams: usize,
    pub payload_oxum: String,
    pub merkle_root: String,
    pub bagging_date: String,
    pub elapsed_ms: u64,
}

/// Verification report produced by `verify_bagit_package`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BagItVerifyReport {
    pub ok: bool,
    pub payload_files_checked: usize,
    pub tag_files_checked: usize,
    pub payload_octets: u64,
    pub declared_oxum: String,
    pub actual_oxum: String,
    pub errors: Vec<String>,
}

/// Convert Unix epoch milliseconds to `(YYYY, MM, DD, HH, MM, SS)` in UTC using
/// Howard Hinnant's civil-from-days algorithm (zero external date dependency).
fn utc_components_from_ms(ts_ms: i64) -> (i64, u32, u32, u32, u32, u32) {
    let secs = ts_ms.div_euclid(1000);
    let days = secs.div_euclid(86_400);
    let sec_of_day = secs.rem_euclid(86_400) as u32;
    let hh = sec_of_day / 3600;
    let mm = (sec_of_day % 3600) / 60;
    let ss = sec_of_day % 60;

    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    let year = if m <= 2 { y + 1 } else { y };
    (year, m, d, hh, mm, ss)
}

fn format_utc_date(ts_ms: i64) -> String {
    let (y, m, d, _, _, _) = utc_components_from_ms(ts_ms);
    format!("{y:04}-{m:02}-{d:02}")
}

fn format_utc_iso8601(ts_ms: i64) -> String {
    let (y, m, d, hh, mm, ss) = utc_components_from_ms(ts_ms);
    format!("{y:04}-{m:02}-{d:02}T{hh:02}:{mm:02}:{ss:02}Z")
}

fn format_human_bytes(bytes: u64) -> String {
    const KIB: f64 = 1024.0;
    const MIB: f64 = KIB * 1024.0;
    const GIB: f64 = MIB * 1024.0;
    let b = bytes as f64;
    if b >= GIB {
        format!("{:.2} GB", b / GIB)
    } else if b >= MIB {
        format!("{:.2} MB", b / MIB)
    } else if b >= KIB {
        format!("{:.2} KB", b / KIB)
    } else {
        format!("{bytes} B")
    }
}

/// RFC 8493 Section 2.1.3 path encoding (`%`, `\r`, `\n`).
fn encode_bagit_manifest_path(rel_path: &str) -> String {
    let mut out = String::with_capacity(rel_path.len());
    for ch in rel_path.chars() {
        match ch {
            '%' => out.push_str("%25"),
            '\r' => out.push_str("%0D"),
            '\n' => out.push_str("%0A"),
            _ => out.push(ch),
        }
    }
    out
}

fn decode_bagit_manifest_path(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let bytes = raw.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            let code = &raw[i + 1..i + 3];
            match code.to_ascii_uppercase().as_str() {
                "25" => {
                    out.push('%');
                    i += 3;
                    continue;
                }
                "0D" => {
                    out.push('\r');
                    i += 3;
                    continue;
                }
                "0A" => {
                    out.push('\n');
                    i += 3;
                    continue;
                }
                _ => {}
            }
        }
        if let Some(ch) = raw[i..].chars().next() {
            out.push(ch);
            i += ch.len_utf8();
        } else {
            break;
        }
    }
    out
}

fn sha256_file_streaming_64k(path: &Path) -> std::io::Result<(String, u64)> {
    let mut f = File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 65_536];
    let mut total = 0u64;
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
        total = total.saturating_add(n as u64);
    }
    Ok((hex_lower(&hasher.finalize()), total))
}

fn copy_and_sha256_streaming_64k(src: &Path, dst: &Path) -> std::io::Result<(String, u64)> {
    if let Some(parent) = dst.parent() {
        fs::create_dir_all(parent)?;
    }
    let mut reader = File::open(src)?;
    let mut writer = BufWriter::with_capacity(65_536, File::create(dst)?);
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 65_536];
    let mut total = 0u64;
    loop {
        let n = reader.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
        writer.write_all(&buf[..n])?;
        total = total.saturating_add(n as u64);
    }
    writer.flush()?;
    Ok((hex_lower(&hasher.finalize()), total))
}

/// Place a file (or macOS package bundle dir) from `src` to `dst` under `staging` using `mode`,
/// streaming SHA-256 of every placed file into `manifest` (keyed by `data/...` relative path).
/// Returns `(primary_sha256_hex, total_bytes_placed)`.
fn place_and_manifest_entry(
    src: &Path,
    dst: &Path,
    staging_root: &Path,
    mode: FileCopyMode,
    manifest: &mut BTreeMap<String, (String, u64)>,
) -> std::io::Result<(String, u64)> {
    if let Some(parent) = dst.parent() {
        fs::create_dir_all(parent)?;
    }
    let meta = fs::symlink_metadata(src)?;
    if meta.is_file() {
        let (sha, sz) = match mode {
            FileCopyMode::Copy => copy_and_sha256_streaming_64k(src, dst)?,
            FileCopyMode::HardLink => {
                if fs::hard_link(src, dst).is_ok() {
                    sha256_file_streaming_64k(dst)?
                } else {
                    copy_and_sha256_streaming_64k(src, dst)?
                }
            }
            FileCopyMode::CloneFile => {
                if place_entry(src, dst, FileCopyMode::CloneFile).is_ok() {
                    sha256_file_streaming_64k(dst)?
                } else {
                    copy_and_sha256_streaming_64k(src, dst)?
                }
            }
        };
        let rel = dst
            .strip_prefix(staging_root)
            .unwrap_or(dst)
            .to_string_lossy()
            .replace('\\', "/");
        manifest.insert(rel, (sha.clone(), sz));
        return Ok((sha, sz));
    }

    // Package directory (e.g., macOS bundle asset): place recursively and hash every leaf file.
    place_entry(src, dst, mode)?;
    let mut stack = vec![dst.to_path_buf()];
    let mut total_bytes = 0u64;
    let mut dir_hasher = Sha256::new();
    let mut leaf_files: Vec<PathBuf> = Vec::new();
    while let Some(dir) = stack.pop() {
        for entry in fs::read_dir(&dir)? {
            let entry = entry?;
            let p = entry.path();
            let ft = entry.file_type()?;
            if ft.is_dir() {
                stack.push(p);
            } else if ft.is_file() {
                leaf_files.push(p);
            }
        }
    }
    leaf_files.sort();
    for p in leaf_files {
        let (sha, sz) = sha256_file_streaming_64k(&p)?;
        let rel = p
            .strip_prefix(staging_root)
            .unwrap_or(&p)
            .to_string_lossy()
            .replace('\\', "/");
        dir_hasher.update(rel.as_bytes());
        dir_hasher.update(b"\0");
        dir_hasher.update(sha.as_bytes());
        dir_hasher.update(b"\n");
        total_bytes = total_bytes.saturating_add(sz);
        manifest.insert(rel, (sha, sz));
    }
    Ok((hex_lower(&dir_hasher.finalize()), total_bytes))
}

fn unique_dest_file(dir: &Path, stem: &str, ext: &str) -> PathBuf {
    let safe_stem = sanitize_filename_segment(stem, "asset", 0);
    let clean_ext = ext
        .trim()
        .trim_start_matches('.')
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '_' || *c == '-')
        .collect::<String>();
    let mk_name = |suffix: usize| -> String {
        let base = if suffix == 0 {
            safe_stem.clone()
        } else {
            format!("{safe_stem}-{suffix}")
        };
        if clean_ext.is_empty() {
            base
        } else {
            format!("{base}.{clean_ext}")
        }
    };
    for i in 0..10_000usize {
        let cand = dir.join(mk_name(i));
        if !cand.exists() {
            return cand;
        }
    }
    dir.join(format!("{safe_stem}_{}", now_ms()))
}

fn write_and_hash_bytes(
    path: &Path,
    bytes: &[u8],
) -> std::io::Result<(String, u64)> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let mut f = File::create(path)?;
    f.write_all(bytes)?;
    f.flush()?;
    let sha = hex_lower(&Sha256::digest(bytes));
    Ok((sha, bytes.len() as u64))
}

/// Escape inline JSON for embedding inside `<script type="application/json">`, eliminating
/// `</` script-breakout AND any literal `http://` / `https://` URLs while preserving 100% valid
/// RFC 8259 JSON (`JSON.parse` decodes `\u002f` back to `/`).
fn sanitize_embedded_json_for_offline_html(raw_json: &str) -> String {
    raw_json
        .replace("</", "<\\/")
        .replace("<!--", "<\\!--")
        .replace("https://", "https:\\u002f\\u002f")
        .replace("http://", "http:\\u002f\\u002f")
        .replace('\u{2028}', "\\u2028")
        .replace('\u{2029}', "\\u2029")
}

fn html_escape_text(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            _ => out.push(ch),
        }
    }
    out
}

/// Render a zero-external-URL, zero-CDN, single-file offline HTML/CSS/JS gallery (`data/index.html`)
/// that opens cleanly via `file://.../data/index.html` decades later with no server required.
fn render_offline_index_html(library_name: &str, bagging_date: &str, payload_data: &Value) -> String {
    let safe_title = html_escape_text(library_name);
    let safe_date = html_escape_text(bagging_date);
    let json_raw = serde_json::to_string(payload_data).unwrap_or_else(|_| "{}".to_string());
    let safe_json = sanitize_embedded_json_for_offline_html(&json_raw);

    format!(
        r##"<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>{safe_title} — Trove Offline Archive ({safe_date})</title>
<style>
:root {{
  color-scheme: light dark;
  --bg: #f6f6f8;
  --surface: #ffffff;
  --surface-2: #efeff2;
  --border: rgba(0, 0, 0, 0.10);
  --text: #16161a;
  --muted: #64646f;
  --accent: #0a84ff;
  --risk-low: #1d9a4f;
  --risk-moderate: #c67a00;
  --risk-high: #d9531e;
  --risk-legacy: #c92a2a;
}}
@media (prefers-color-scheme: dark) {{
  :root {{
    --bg: #111216;
    --surface: #1b1d23;
    --surface-2: #242731;
    --border: rgba(255, 255, 255, 0.11);
    --text: #f2f3f7;
    --muted: #9a9da9;
    --accent: #4aa3ff;
  }}
}}
* {{ box-sizing: border-box; }}
body {{
  margin: 0;
  font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", Roboto, Helvetica, Arial, sans-serif;
  background: var(--bg);
  color: var(--text);
  line-height: 1.45;
}}
header {{
  position: sticky;
  top: 0;
  z-index: 20;
  background: var(--surface);
  border-bottom: 1px solid var(--border);
  padding: 14px 20px;
}}
.header-top {{
  display: flex;
  flex-wrap: wrap;
  align-items: baseline;
  justify-content: space-between;
  gap: 8px 16px;
}}
h1 {{ margin: 0; font-size: 18px; font-weight: 600; letter-spacing: -0.01em; }}
.meta-strip {{ font-size: 12px; color: var(--muted); display: flex; flex-wrap: wrap; gap: 10px; }}
.controls {{
  margin-top: 12px;
  display: flex;
  flex-wrap: wrap;
  gap: 8px;
  align-items: center;
}}
input[type="search"], select {{
  padding: 7px 11px;
  border-radius: 8px;
  border: 1px solid var(--border);
  background: var(--surface-2);
  color: var(--text);
  font-size: 13px;
}}
input[type="search"] {{ flex: 1 1 240px; min-width: 180px; }}
.tabs {{ display: flex; gap: 6px; margin-left: auto; }}
.tab-btn {{
  border: 1px solid var(--border);
  background: var(--surface-2);
  color: var(--text);
  border-radius: 8px;
  padding: 6px 12px;
  font-size: 12px;
  cursor: pointer;
}}
.tab-btn.active {{
  background: var(--accent);
  color: #fff;
  border-color: var(--accent);
}}
main {{ padding: 18px 20px 48px; max-width: 1680px; margin: 0 auto; }}
.grid {{
  display: grid;
  grid-template-columns: repeat(auto-fill, minmax(210px, 1fr));
  gap: 14px;
}}
.card {{
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: 12px;
  overflow: hidden;
  cursor: pointer;
  display: flex;
  flex-direction: column;
  transition: transform 0.12s ease, border-color 0.12s ease;
}}
.card:hover {{ transform: translateY(-2px); border-color: var(--accent); }}
.thumb {{
  aspect-ratio: 4 / 3;
  background: var(--surface-2);
  display: flex;
  align-items: center;
  justify-content: center;
  overflow: hidden;
  position: relative;
}}
.thumb img {{ width: 100%; height: 100%; object-fit: cover; display: block; }}
.ext-badge {{
  font-size: 13px;
  font-weight: 700;
  letter-spacing: 0.05em;
  text-transform: uppercase;
  padding: 6px 10px;
  border-radius: 8px;
  background: var(--surface);
  border: 1px solid var(--border);
}}
.card-body {{ padding: 10px 11px; display: flex; flex-direction: column; gap: 5px; }}
.card-title {{
  font-size: 13px;
  font-weight: 600;
  white-space: nowrap;
  overflow: hidden;
  text-overflow: ellipsis;
}}
.card-sub {{ font-size: 11px; color: var(--muted); display: flex; justify-content: space-between; gap: 6px; }}
.chips {{ display: flex; flex-wrap: wrap; gap: 4px; margin-top: 2px; }}
.chip {{
  font-size: 10px;
  padding: 2px 6px;
  border-radius: 999px;
  background: var(--surface-2);
  color: var(--muted);
}}
.risk-low {{ color: var(--risk-low); }}
.risk-moderate {{ color: var(--risk-moderate); }}
.risk-high {{ color: var(--risk-high); }}
.risk-legacy {{ color: var(--risk-legacy); }}
.panel-list {{ display: flex; flex-direction: column; gap: 12px; }}
.panel-card {{
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: 12px;
  padding: 14px 16px;
}}
.panel-card h3 {{ margin: 0 0 6px; font-size: 15px; }}
.small {{ font-size: 12px; color: var(--muted); }}
.empty {{ padding: 48px 16px; text-align: center; color: var(--muted); font-size: 14px; }}
dialog {{
  width: min(980px, 94vw);
  max-height: 90vh;
  border: 1px solid var(--border);
  border-radius: 14px;
  padding: 0;
  background: var(--surface);
  color: var(--text);
}}
dialog::backdrop {{ background: rgba(0, 0, 0, 0.55); }}
.modal-head {{
  display: flex;
  justify-content: space-between;
  align-items: center;
  padding: 12px 16px;
  border-bottom: 1px solid var(--border);
}}
.modal-body {{
  display: grid;
  grid-template-columns: minmax(260px, 1.2fr) minmax(260px, 1fr);
  gap: 16px;
  padding: 16px;
  overflow-y: auto;
  max-height: calc(90vh - 56px);
}}
@media (max-width: 720px) {{
  .modal-body {{ grid-template-columns: 1fr; }}
}}
.modal-preview {{
  background: var(--surface-2);
  border-radius: 10px;
  padding: 10px;
  display: flex;
  align-items: center;
  justify-content: center;
  min-height: 240px;
}}
.modal-preview img, .modal-preview video {{ max-width: 100%; max-height: 62vh; border-radius: 6px; }}
.kv {{ width: 100%; border-collapse: collapse; font-size: 12px; }}
.kv th {{ text-align: left; color: var(--muted); font-weight: 500; padding: 5px 8px 5px 0; vertical-align: top; width: 120px; }}
.kv td {{ padding: 5px 0; word-break: break-word; }}
.mono {{ font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace; font-size: 11px; }}
.close-btn {{
  border: 1px solid var(--border);
  background: var(--surface-2);
  color: var(--text);
  border-radius: 8px;
  padding: 5px 10px;
  cursor: pointer;
}}
a {{ color: var(--accent); text-decoration: none; }}
a:hover {{ text-decoration: underline; }}
</style>
</head>
<body>
<header>
  <div class="header-top">
    <h1 id="lib-title">{safe_title}</h1>
    <div class="meta-strip" id="lib-meta"></div>
  </div>
  <div class="controls">
    <input type="search" id="search-input" placeholder="Search name, tags, folders, notes, OCR, AI prompt, EXIF..." autocomplete="off">
    <select id="folder-filter"><option value="">All Folders</option></select>
    <select id="tag-filter"><option value="">All Tags</option></select>
    <select id="risk-filter">
      <option value="">All Format Risks</option>
      <option value="low">Low (Archival Open)</option>
      <option value="moderate">Moderate</option>
      <option value="high">High (Proprietary)</option>
      <option value="legacy">Legacy (Endangered)</option>
    </select>
    <div class="tabs">
      <button class="tab-btn active" data-tab="assets">Assets</button>
      <button class="tab-btn" data-tab="moodboards">Moodboards</button>
      <button class="tab-btn" data-tab="trails">Visual Trails</button>
    </div>
  </div>
</header>
<main id="content"></main>
<dialog id="detail-modal">
  <div class="modal-head">
    <strong id="modal-title"></strong>
    <button class="close-btn" id="modal-close">Close</button>
  </div>
  <div class="modal-body">
    <div class="modal-preview" id="modal-preview"></div>
    <div id="modal-meta"></div>
  </div>
</dialog>
<script id="trove-bag-data" type="application/json">{safe_json}</script>
<script>
(function() {{
  "use strict";
  var DATA = JSON.parse(document.getElementById("trove-bag-data").textContent || "{{}}");
  var assets = DATA.assets || [];
  var folders = DATA.folders || [];
  var tags = DATA.tags || [];
  var moodboards = DATA.moodboards || [];
  var trails = DATA.trails || [];
  var activeTab = "assets";
  var imgExts = {{ jpg:1, jpeg:1, png:1, gif:1, webp:1, svg:1, avif:1, bmp:1, apng:1, ico:1 }};
  var vidExts = {{ mp4:1, webm:1, mov:1, m4v:1 }};
  var audExts = {{ mp3:1, wav:1, ogg:1, opus:1, flac:1, m4a:1, aac:1 }};

  var metaEl = document.getElementById("lib-meta");
  var lib = DATA.library || {{}};
  metaEl.textContent = "RFC 8493 BagIt Archive · " + (lib.baggingDate || "{safe_date}") +
    " · " + assets.length + " assets · " + moodboards.length + " moodboards · " +
    trails.length + " trails" + (lib.vaultExcluded ? " · Private Vault Excluded" : "");

  var folderSel = document.getElementById("folder-filter");
  folders.forEach(function(f) {{
    var opt = document.createElement("option");
    opt.value = f.path || f.name || f.id;
    opt.textContent = f.path || f.name || f.id;
    folderSel.appendChild(opt);
  }});
  var tagSel = document.getElementById("tag-filter");
  tags.forEach(function(t) {{
    var opt = document.createElement("option");
    opt.value = t;
    opt.textContent = "#" + t;
    tagSel.appendChild(opt);
  }});

  function fmtBytes(n) {{
    if (!n || n <= 0) return "0 B";
    var units = ["B", "KB", "MB", "GB"];
    var idx = 0, v = n;
    while (v >= 1024 && idx < units.length - 1) {{ v /= 1024; idx++; }}
    return (idx === 0 ? v : v.toFixed(1)) + " " + units[idx];
  }}

  function relFromData(path) {{
    if (!path) return "";
    return path.indexOf("data/") === 0 ? path.slice(5) : path;
  }}

  function openDetail(a) {{
    var dlg = document.getElementById("detail-modal");
    document.getElementById("modal-title").textContent = a.name || a.id;
    var prev = document.getElementById("modal-preview");
    prev.textContent = "";
    var rel = relFromData(a.exportedPath || "");
    var ext = (a.ext || "").toLowerCase();
    if (rel && imgExts[ext]) {{
      var img = document.createElement("img");
      img.src = rel;
      img.alt = a.name || a.id;
      prev.appendChild(img);
    }} else if (rel && vidExts[ext]) {{
      var vid = document.createElement("video");
      vid.src = rel;
      vid.controls = true;
      prev.appendChild(vid);
    }} else if (rel && audExts[ext]) {{
      var aud = document.createElement("audio");
      aud.src = rel;
      aud.controls = true;
      prev.appendChild(aud);
    }} else {{
      var box = document.createElement("div");
      box.className = "ext-badge";
      box.textContent = "." + (ext || "file");
      prev.appendChild(box);
    }}

    var meta = document.getElementById("modal-meta");
    meta.textContent = "";
    var tbl = document.createElement("table");
    tbl.className = "kv";
    function addRow(k, v, isMono) {{
      if (v === undefined || v === null || v === "") return;
      var tr = document.createElement("tr");
      var th = document.createElement("th");
      th.textContent = k;
      var td = document.createElement("td");
      if (isMono) td.className = "mono";
      if (typeof v === "string" || typeof v === "number") td.textContent = String(v);
      else td.appendChild(v);
      tr.appendChild(th);
      tr.appendChild(td);
      tbl.appendChild(tr);
    }}
    addRow("ID", a.id, true);
    if (rel) {{
      var link = document.createElement("a");
      link.href = rel;
      link.target = "_blank";
      link.textContent = rel;
      addRow("File", link, true);
    }}
    addRow("SHA-256", a.sha256 || "", true);
    addRow("Format", (a.ext || "").toUpperCase() + " · " + fmtBytes(a.sizeBytes || 0));
    if (a.width && a.height) addRow("Dimensions", Math.round(a.width) + " × " + Math.round(a.height));
    if (a.star > 0) addRow("Rating", "★".repeat(Math.min(5, a.star)));
    if (a.folders && a.folders.length) addRow("Folders", a.folders.join(", "));
    if (a.tags && a.tags.length) addRow("Tags", a.tags.map(function(t) {{ return "#" + t; }}).join(" "));
    if (a.annotation) addRow("Notes", a.annotation);
    if (a.formatObsolescence) {{
      var fo = a.formatObsolescence;
      addRow("Archival Risk", fo.risk + (fo.recommendedTarget ? " (target: " + fo.recommendedTarget + ")" : ""));
    }}
    if (a.c2paTrustStatus && a.c2paTrustStatus !== "none") addRow("C2PA Trust", a.c2paTrustStatus);
    if (a.exifSummary) addRow("EXIF", a.exifSummary);
    if (a.aiPrompt) addRow("AI Prompt", a.aiPrompt);
    if (a.ocr) addRow("OCR / Text", a.ocr);
    if (a.revisions && a.revisions.length) {{
      var ul = document.createElement("div");
      a.revisions.forEach(function(rv) {{
        var rrel = relFromData(rv.exportedPath || "");
        var p = document.createElement("div");
        var ra = document.createElement("a");
        ra.href = rrel;
        ra.target = "_blank";
        ra.textContent = "rev#" + rv.revNum + " " + (rv.label || rv.source || rrel);
        p.appendChild(ra);
        ul.appendChild(p);
      }});
      addRow("Revisions", ul, true);
    }}
    if (a.refs && a.refs.length) {{
      addRow("Refs / Used In", a.refs.map(function(r) {{ return (r.title || r.refKind) + " (" + r.targetUri + ")"; }}).join("; "));
    }}
    meta.appendChild(tbl);
    dlg.showModal();
  }}

  document.getElementById("modal-close").addEventListener("click", function() {{
    document.getElementById("detail-modal").close();
  }});

  function render() {{
    var root = document.getElementById("content");
    root.textContent = "";
    if (activeTab === "moodboards") {{
      if (!moodboards.length) {{
        var em = document.createElement("div");
        em.className = "empty";
        em.textContent = "No moodboards in this archive.";
        root.appendChild(em);
        return;
      }}
      var list = document.createElement("div");
      list.className = "panel-list";
      moodboards.forEach(function(mb) {{
        var c = document.createElement("div");
        c.className = "panel-card";
        var h = document.createElement("h3");
        h.textContent = mb.name || mb.id;
        var s = document.createElement("div");
        s.className = "small";
        s.textContent = (mb.nodes ? mb.nodes.length : 0) + " nodes · " + (mb.edges ? mb.edges.length : 0) + " edges";
        c.appendChild(h);
        c.appendChild(s);
        list.appendChild(c);
      }});
      root.appendChild(list);
      return;
    }}
    if (activeTab === "trails") {{
      if (!trails.length) {{
        var em2 = document.createElement("div");
        em2.className = "empty";
        em2.textContent = "No visual trails in this archive.";
        root.appendChild(em2);
        return;
      }}
      var tlist = document.createElement("div");
      tlist.className = "panel-list";
      trails.forEach(function(tr) {{
        var c = document.createElement("div");
        c.className = "panel-card";
        var h = document.createElement("h3");
        h.textContent = tr.name || tr.id;
        var s = document.createElement("div");
        s.className = "small";
        s.textContent = (tr.description ? tr.description + " · " : "") + (tr.steps ? tr.steps.length : 0) + " steps";
        c.appendChild(h);
        c.appendChild(s);
        tlist.appendChild(c);
      }});
      root.appendChild(tlist);
      return;
    }}

    var q = (document.getElementById("search-input").value || "").trim().toLowerCase();
    var ff = folderSel.value;
    var tf = tagSel.value;
    var rf = document.getElementById("risk-filter").value;

    var filtered = assets.filter(function(a) {{
      if (ff && !(a.folders || []).some(function(p) {{ return p === ff || p.indexOf(ff + "/") === 0; }})) return false;
      if (tf && (a.tags || []).indexOf(tf) < 0) return false;
      if (rf && (!a.formatObsolescence || a.formatObsolescence.risk !== rf)) return false;
      if (q) {{
        var hay = [a.name, a.id, a.ext, a.annotation, a.ocr, a.aiPrompt, a.exifSummary,
          (a.tags || []).join(" "), (a.folders || []).join(" ")].join(" ").toLowerCase();
        if (hay.indexOf(q) < 0) return false;
      }}
      return true;
    }});

    if (!filtered.length) {{
      var em3 = document.createElement("div");
      em3.className = "empty";
      em3.textContent = "No assets match the current filter.";
      root.appendChild(em3);
      return;
    }}

    var grid = document.createElement("div");
    grid.className = "grid";
    filtered.forEach(function(a) {{
      var card = document.createElement("div");
      card.className = "card";
      card.addEventListener("click", function() {{ openDetail(a); }});
      var thumb = document.createElement("div");
      thumb.className = "thumb";
      var rel = relFromData(a.exportedPath || "");
      var ext = (a.ext || "").toLowerCase();
      if (rel && imgExts[ext]) {{
        var img = document.createElement("img");
        img.loading = "lazy";
        img.src = rel;
        img.alt = a.name || a.id;
        thumb.appendChild(img);
      }} else {{
        var b = document.createElement("div");
        b.className = "ext-badge";
        b.textContent = "." + (ext || "file");
        thumb.appendChild(b);
      }}
      var body = document.createElement("div");
      body.className = "card-body";
      var title = document.createElement("div");
      title.className = "card-title";
      title.textContent = a.name || a.id;
      var sub = document.createElement("div");
      sub.className = "card-sub";
      var left = document.createElement("span");
      left.textContent = (ext ? ext.toUpperCase() : "FILE") + " · " + fmtBytes(a.sizeBytes || 0);
      var right = document.createElement("span");
      var rk = a.formatObsolescence ? a.formatObsolescence.risk : "low";
      right.className = "risk-" + rk;
      right.textContent = rk;
      sub.appendChild(left);
      sub.appendChild(right);
      body.appendChild(title);
      body.appendChild(sub);
      if (a.tags && a.tags.length) {{
        var chips = document.createElement("div");
        chips.className = "chips";
        a.tags.slice(0, 4).forEach(function(tg) {{
          var ch = document.createElement("span");
          ch.className = "chip";
          ch.textContent = "#" + tg;
          chips.appendChild(ch);
        }});
        body.appendChild(chips);
      }}
      card.appendChild(thumb);
      card.appendChild(body);
      grid.appendChild(card);
    }});
    root.appendChild(grid);
  }}

  document.getElementById("search-input").addEventListener("input", render);
  folderSel.addEventListener("change", render);
  tagSel.addEventListener("change", render);
  document.getElementById("risk-filter").addEventListener("change", render);
  document.querySelectorAll(".tab-btn").forEach(function(btn) {{
    btn.addEventListener("click", function() {{
      activeTab = btn.getAttribute("data-tab") || "assets";
      document.querySelectorAll(".tab-btn").forEach(function(b) {{
        b.classList.toggle("active", b === btn);
      }});
      render();
    }});
  }});
  render();
}})();
</script>
</body>
</html>
"##
    )
}

/// Export a `.trovelib` or In-Place library to a standards-compliant RFC 8493 BagIt v1.0 archival
/// escape hatch directory. Never modifies the source library.
pub fn export_library_to_bagit(
    src_lib: &Path,
    dst_dir: &Path,
    opts: BagItExportOptions,
    state_dir: Option<&Path>,
) -> MigrateResult<BagItExportReport> {
    let started = Instant::now();
    if !src_lib.is_dir() {
        return Err(MigrationError::InvalidSource(format!(
            "source library directory does not exist: {}",
            src_lib.display()
        )));
    }
    if dst_dir.as_os_str().is_empty() {
        return Err(MigrationError::InvalidDestination(
            "destination directory cannot be empty".into(),
        ));
    }
    if same_path(src_lib, dst_dir) || path_is_inside(dst_dir, src_lib) {
        return Err(MigrationError::InvalidDestination(
            "destination directory cannot lie inside source library".into(),
        ));
    }
    if !opts.dry_run && dst_dir.exists() {
        return Err(MigrationError::InvalidDestination(format!(
            "destination directory already exists: {}",
            dst_dir.display()
        )));
    }

    let eff_state = state_dir
        .map(Path::to_path_buf)
        .unwrap_or_else(|| state_dir_default(None));
    let probed = trove_store::probe_library(src_lib, Some(&eff_state));
    match probed.library_kind {
        trove_store::LibraryKind::TroveManaged | trove_store::LibraryKind::InPlace => {}
        trove_store::LibraryKind::EagleLegacy | trove_store::LibraryKind::PlainDir => {
            return Err(MigrationError::InvalidSource(format!(
                "BagIt export requires a native .trovelib or In-Place library (found {:?}): {}",
                probed.library_kind,
                src_lib.display()
            )));
        }
    }

    let store = match probed.library_kind {
        trove_store::LibraryKind::TroveManaged => Store::open_managed(src_lib)?,
        trove_store::LibraryKind::InPlace => Store::open_inplace_in_state_dir(
            src_lib,
            &eff_state,
            &InPlaceOpenOptions {
                initial_scan: Some(false),
                library_id: probed.library_id.clone(),
                ..Default::default()
            },
        )?,
        _ => unreachable!(),
    };

    let proj = store.load_projection()?;
    let lib_meta = store.load_library_meta_map().unwrap_or_default();
    let library_id = store.library_id().to_string();
    let library_name = lib_meta
        .get("name")
        .cloned()
        .filter(|s| !s.trim().is_empty())
        .or_else(|| {
            src_lib
                .file_stem()
                .and_then(|s| s.to_str())
                .map(str::to_string)
        })
        .unwrap_or_else(|| "Trove".to_string());
    let schema_version = lib_meta
        .get("schema_version")
        .cloned()
        .unwrap_or_else(|| trove_store::SCHEMA_VERSION.to_string());

    let vault_excluded = !opts.include_vault;
    let vault_fids: HashSet<String> = if vault_excluded {
        store.load_effective_vault_folder_ids_set()?
    } else {
        HashSet::new()
    };

    // Build folder_id -> human-readable relative path (excluding Private Vault folders!)
    let folder_by_id: HashMap<&str, &trove_store::FolderRow> =
        proj.folders.iter().map(|f| (f.id.as_str(), f)).collect();
    let mut folder_rel: HashMap<String, PathBuf> = HashMap::new();
    for f in &proj.folders {
        if vault_fids.contains(&f.id) {
            continue;
        }
        let mut chain = Vec::new();
        let mut cur = Some(f.id.as_str());
        let mut seen = HashSet::new();
        while let Some(cid) = cur {
            if !seen.insert(cid) {
                break;
            }
            if let Some(row) = folder_by_id.get(cid) {
                chain.push(sanitize_filename_segment(&row.name, cid, 0));
                cur = row.parent_id.as_deref();
            } else {
                break;
            }
        }
        chain.reverse();
        let mut rel = PathBuf::new();
        for seg in chain {
            rel.push(seg);
        }
        folder_rel.insert(f.id.clone(), rel);
    }

    let members_by_parent = store.load_all_asset_members_grouped()?;
    let domain_meta_map = store.load_all_asset_domain_meta().unwrap_or_default();
    let ai_enrich_map = store.load_all_asset_ai_enrichment().unwrap_or_default();
    let shadow_tags_map = store.load_all_shadow_tags().unwrap_or_default();
    let v3_ext_map = store.load_sparse_asset_v3_ext().unwrap_or_default();
    let traits_ext_map = store.load_sparse_asset_traits_ext().unwrap_or_default();

    let export_ts_ms = now_ms();
    let bagging_date = format_utc_date(export_ts_ms);
    let export_iso = format_utc_iso8601(export_ts_ms);

    let staging = staging_path_for(dst_dir);
    let mut guard = if opts.dry_run {
        None
    } else {
        fs::create_dir_all(staging.join("data").join("media"))?;
        Some(StagingGuard::new(staging.clone()))
    };

    // Map of `data/...` -> `(sha256_hex, size_bytes)` for RFC 8493 `manifest-sha256.txt`.
    let mut payload_manifest: BTreeMap<String, (String, u64)> = BTreeMap::new();

    let mut exported_asset_ids: HashSet<String> = HashSet::new();
    let mut exported_tags_set: BTreeSet<String> = BTreeSet::new();
    let mut vault_skipped_assets = 0usize;
    let mut exported_assets = 0usize;
    let mut exported_revisions = 0usize;
    let mut exported_members = 0usize;
    let mut missing_files = 0usize;

    let mut catalog_lines: Vec<String> = Vec::new();
    let mut premis_lines: Vec<String> = Vec::new();
    let mut html_assets: Vec<Value> = Vec::new();

    let mut premis_seq: u64 = 0;
    let mut push_premis =
        |event_type: &str, ts_ms: i64, outcome: &str, detail: &str, obj_type: &str, obj_id: &str| {
            premis_seq += 1;
            let ev = json!({
                "eventIdentifier": {
                    "eventIdentifierType": "local",
                    "eventIdentifierValue": format!("evt_{premis_seq:08}")
                },
                "eventType": event_type,
                "eventDateTime": format_utc_iso8601(ts_ms),
                "eventDetailInformation": { "eventDetail": detail },
                "eventOutcomeInformation": { "eventOutcome": outcome },
                "linkingAgentIdentifier": {
                    "linkingAgentIdentifierType": "software",
                    "linkingAgentIdentifierValue": format!("Trove/{}", env!("CARGO_PKG_VERSION"))
                },
                "linkingObjectIdentifier": {
                    "linkingObjectIdentifierType": obj_type,
                    "linkingObjectIdentifierValue": obj_id
                }
            });
            if let Ok(line) = serde_json::to_string(&ev) {
                premis_lines.push(line);
            }
        };

    // Library header record
    catalog_lines.push(
        json!({
            "recordType": "library",
            "libraryId": library_id,
            "name": library_name,
            "sourceKind": probed.library_kind.as_str(),
            "schemaVersion": schema_version,
            "exportedAtMs": export_ts_ms,
            "exportedAtIso": export_iso,
            "vaultExcluded": vault_excluded,
        })
        .to_string(),
    );

    // Non-vault folders
    let mut html_folders: Vec<Value> = Vec::new();
    for f in &proj.folders {
        if vault_fids.contains(&f.id) {
            continue;
        }
        let rel_p = folder_rel
            .get(f.id.as_str())
            .map(|p| p.to_string_lossy().replace('\\', "/"))
            .unwrap_or_else(|| sanitize_filename_segment(&f.name, &f.id, 0));
        catalog_lines.push(
            json!({
                "recordType": "folder",
                "id": f.id,
                "parentId": f.parent_id,
                "name": f.name,
                "description": f.description,
                "icon": f.icon,
                "iconColor": f.icon_color,
                "source": f.source,
                "sortOrder": f.sort_order,
                "path": rel_p,
                "createdAtMs": f.created_at_ms,
                "updatedAtMs": f.updated_at_ms,
            })
            .to_string(),
        );
        html_folders.push(json!({ "id": f.id, "name": f.name, "path": rel_p }));
    }

    // Export non-vault assets, companion members, and revision chains
    for asset in &proj.assets {
        if asset.is_deleted && !opts.include_deleted {
            continue;
        }
        let asset_folder_ids: Vec<String> = proj
            .asset_folders
            .get(asset.id.as_str())
            .cloned()
            .unwrap_or_default();
        if vault_excluded && asset_folder_ids.iter().any(|fid| vault_fids.contains(fid)) {
            vault_skipped_assets += 1;
            continue;
        }

        let visible_folder_ids: Vec<String> = asset_folder_ids
            .iter()
            .filter(|fid| !vault_fids.contains(fid.as_str()))
            .cloned()
            .collect();
        let asset_folder_paths: Vec<String> = visible_folder_ids
            .iter()
            .filter_map(|fid| folder_rel.get(fid.as_str()))
            .map(|p| p.to_string_lossy().replace('\\', "/"))
            .collect();
        let sub_dir_rel = visible_folder_ids
            .first()
            .and_then(|fid| folder_rel.get(fid.as_str()))
            .cloned()
            .unwrap_or_else(|| PathBuf::from("Unfiled"));

        let tags: Vec<String> = proj
            .asset_tags
            .get(asset.id.as_str())
            .cloned()
            .unwrap_or_default();
        let shadow_tags: Vec<String> = shadow_tags_map
            .get(asset.id.as_str())
            .cloned()
            .unwrap_or_default();

        let mut primary_exported_rel: Option<String> = None;
        let mut primary_sha_hex: Option<String> = None;
        let mut primary_bytes: u64 = 0;

        // 1. Place primary asset (Virtual or On-Disk)
        if asset.root_id == "virtual" {
            if let Ok(Some(payload)) = store.load_asset_payload(&asset.id) {
                if opts.dry_run {
                    exported_assets += 1;
                    exported_asset_ids.insert(asset.id.clone());
                    for t in &tags {
                        exported_tags_set.insert(t.clone());
                    }
                    continue;
                }
                let target_dir = staging.join("data").join("media").join(&sub_dir_rel);
                fs::create_dir_all(&target_dir)?;
                let dm = domain_meta_map.get(asset.id.as_str());
                let paths = trove_write::virtual_ops::materialize_payload_to_dir(
                    &asset.name,
                    &asset.url,
                    &tags,
                    &payload,
                    dm.and_then(|m| m.code_lang.as_deref()),
                    &target_dir,
                )
                .map_err(|e| MigrationError::Io(std::io::Error::other(e.to_string())))?;
                for p in &paths {
                    let (sha, sz) = sha256_file_streaming_64k(p)?;
                    let rel = p
                        .strip_prefix(&staging)
                        .unwrap_or(p)
                        .to_string_lossy()
                        .replace('\\', "/");
                    payload_manifest.insert(rel.clone(), (sha.clone(), sz));
                    if primary_exported_rel.is_none() {
                        primary_exported_rel = Some(rel);
                        primary_sha_hex = Some(sha);
                        primary_bytes = sz;
                    }
                }
            } else {
                missing_files += 1;
                continue;
            }
        } else {
            let Ok(src_media) = store.resolve_asset_abs_path(&asset.root_id, &asset.rel_path) else {
                missing_files += 1;
                continue;
            };
            if trove_store::is_cloud_evicted_path(&src_media) || !src_media.exists() {
                missing_files += 1;
                continue;
            }
            if opts.dry_run {
                exported_assets += 1;
                exported_asset_ids.insert(asset.id.clone());
                for t in &tags {
                    exported_tags_set.insert(t.clone());
                }
                if opts.include_revisions {
                    if let Some(mems) = members_by_parent.get(&asset.id) {
                        for m in mems {
                            if m.role == REVISION_MEMBER_ROLE && !m.is_missing {
                                exported_revisions += 1;
                            }
                        }
                    }
                }
                continue;
            }
            let target_dir = staging.join("data").join("media").join(&sub_dir_rel);
            fs::create_dir_all(&target_dir)?;
            let stem = clean_name(&asset.name).unwrap_or_else(|_| asset.id.clone());
            let dst_file = unique_dest_file(&target_dir, &stem, &asset.ext);
            let (sha, sz) =
                place_and_manifest_entry(&src_media, &dst_file, &staging, opts.file_mode, &mut payload_manifest)?;
            let rel = dst_file
                .strip_prefix(&staging)
                .unwrap_or(&dst_file)
                .to_string_lossy()
                .replace('\\', "/");
            primary_exported_rel = Some(rel);
            primary_sha_hex = Some(sha);
            primary_bytes = sz;
        }

        // Verify live SHA-256 against DB `content_sha256` and record PREMIS fixityCheck event
        let db_sha_hex = asset
            .content_sha256
            .as_ref()
            .filter(|b| b.len() == 32)
            .map(|b| hex_lower(b));
        if let Some(ref actual_sha) = primary_sha_hex {
            let (outcome, detail) = match db_sha_hex.as_deref() {
                Some(expected) if expected == actual_sha.as_str() => (
                    "success",
                    format!("Streaming SHA-256 matched catalog fixity ({actual_sha})"),
                ),
                Some(expected) => (
                    "mismatch",
                    format!("SHA-256 mismatch during BagIt export: expected={expected}, actual={actual_sha}"),
                ),
                None => (
                    "computed",
                    format!("Computed initial SHA-256 during BagIt export ({actual_sha})"),
                ),
            };
            push_premis(
                "fixityCheck",
                export_ts_ms,
                outcome,
                &detail,
                "trove_asset_id",
                &asset.id,
            );
        }

        // 2. Export companion members & revision chains
        let mut exported_member_entries: Vec<Value> = Vec::new();
        let mut exported_revision_entries: Vec<Value> = Vec::new();
        if let Some(members) = members_by_parent.get(&asset.id) {
            let media_target_dir = staging.join("data").join("media").join(&sub_dir_rel);
            let stem = clean_name(&asset.name).unwrap_or_else(|_| asset.id.clone());
            let mut rev_seq_fallback: i64 = 0;

            for mem in members {
                if mem.is_primary || mem.is_missing || mem.rel_path.trim().is_empty() {
                    continue;
                }
                let Ok(m_src) = store.resolve_asset_abs_path(&mem.root_id, &mem.rel_path) else {
                    continue;
                };
                if trove_store::is_cloud_evicted_path(&m_src) || !m_src.exists() {
                    continue;
                }
                if mem.role == REVISION_MEMBER_ROLE {
                    if !opts.include_revisions {
                        continue;
                    }
                    rev_seq_fallback += 1;
                    let meta_val = mem
                        .meta_json
                        .as_deref()
                        .and_then(|s| serde_json::from_str::<Value>(s).ok());
                    let rev_num = meta_val
                        .as_ref()
                        .and_then(|v| v.get("rev_num").or_else(|| v.get("revNum")).and_then(Value::as_i64))
                        .unwrap_or(rev_seq_fallback);
                    let rev_source = meta_val
                        .as_ref()
                        .and_then(|v| v.get("source").and_then(Value::as_str))
                        .unwrap_or("manual");
                    let rev_dir = staging
                        .join("data")
                        .join("revisions")
                        .join(sanitize_filename_segment(&asset.id, "asset", 0));
                    fs::create_dir_all(&rev_dir)?;
                    let r_stem = format!("rev{rev_num:03}_{stem}");
                    let r_dst = unique_dest_file(&rev_dir, &r_stem, &mem.ext);
                    if let Ok((r_sha, r_sz)) = place_and_manifest_entry(
                        &m_src,
                        &r_dst,
                        &staging,
                        opts.file_mode,
                        &mut payload_manifest,
                    ) {
                        let r_rel = r_dst
                            .strip_prefix(&staging)
                            .unwrap_or(&r_dst)
                            .to_string_lossy()
                            .replace('\\', "/");
                        exported_revisions += 1;
                        let mem_db_sha = mem
                            .content_sha256
                            .as_ref()
                            .filter(|b| b.len() == 32)
                            .map(|b| hex_lower(b));
                        let rev_outcome = match mem_db_sha.as_deref() {
                            Some(exp) if exp == r_sha.as_str() => "success",
                            Some(_) => "mismatch",
                            None => "computed",
                        };
                        push_premis(
                            "fixityCheck",
                            export_ts_ms,
                            rev_outcome,
                            &format!("Revision {rev_num} fixity ({r_sha})"),
                            "bagit_payload_path",
                            &r_rel,
                        );
                        exported_revision_entries.push(json!({
                            "memberId": mem.id,
                            "revNum": rev_num,
                            "label": mem.sub_label,
                            "source": rev_source,
                            "ext": mem.ext,
                            "sizeBytes": r_sz,
                            "sha256": r_sha,
                            "exportedPath": r_rel,
                            "meta": meta_val,
                        }));
                    }
                } else {
                    let m_stem = if !mem.sub_label.trim().is_empty() {
                        format!("{stem}_{}", mem.sub_label.trim())
                    } else {
                        format!("{stem}_{}", mem.role)
                    };
                    let m_dst = unique_dest_file(&media_target_dir, &m_stem, &mem.ext);
                    if let Ok((m_sha, m_sz)) = place_and_manifest_entry(
                        &m_src,
                        &m_dst,
                        &staging,
                        opts.file_mode,
                        &mut payload_manifest,
                    ) {
                        let m_rel = m_dst
                            .strip_prefix(&staging)
                            .unwrap_or(&m_dst)
                            .to_string_lossy()
                            .replace('\\', "/");
                        exported_members += 1;
                        exported_member_entries.push(json!({
                            "memberId": mem.id,
                            "role": mem.role,
                            "subLabel": mem.sub_label,
                            "ext": mem.ext,
                            "sizeBytes": m_sz,
                            "sha256": m_sha,
                            "exportedPath": m_rel,
                        }));
                    }
                }
            }
        }

        // 3. Gather rich metadata for `catalog-export.jsonl` + `premis-events.jsonl` + `index.html`
        let exif = store.load_asset_exif_full(&asset.id).ok().flatten();
        let ai_meta = store.load_asset_ai_meta_full(&asset.id).ok().flatten();
        let ai_enrich = ai_enrich_map.get(asset.id.as_str());
        let ocr_row = proj.asset_ocr.get(asset.id.as_str());
        let ocr_text = ocr_row
            .map(|r| r.text.clone())
            .filter(|s| !s.trim().is_empty());
        let text_chunks = store.load_asset_text_chunks(&asset.id, None).unwrap_or_default();
        let dm = domain_meta_map.get(asset.id.as_str());
        let c2pa = store.load_c2pa_for_asset(&asset.id).ok();
        let payload = if asset.root_id == "virtual" {
            store.load_asset_payload(&asset.id).ok().flatten()
        } else {
            None
        };
        let preservation = store.load_asset_preservation(&asset.id).unwrap_or_default();
        let asset_refs = store.load_asset_refs(&asset.id).unwrap_or_default();
        let v3 = v3_ext_map.get(asset.id.as_str());
        let traits_ext = traits_ext_map.get(asset.id.as_str()).copied().unwrap_or(0);
        let obs = trove_types::taxonomy::classify_format_obsolescence(&asset.ext);

        // Emit historical preservation / C2PA events into PREMIS ledger
        for pr in &preservation {
            if pr.last_scrub_at_ms > 0 {
                push_premis(
                    "fixityCheck",
                    pr.last_scrub_at_ms,
                    &pr.last_scrub_status,
                    &format!("Historical catalog scrub (member='{}', tier={})", pr.member_id, pr.preservation_tier),
                    "trove_asset_id",
                    &asset.id,
                );
            }
            if pr.c2pa_verified_at_ms > 0 && pr.c2pa_trust_status != "none" {
                push_premis(
                    "signatureValidation",
                    pr.c2pa_verified_at_ms,
                    &pr.c2pa_trust_status,
                    "C2PA provenance trust validation",
                    "trove_asset_id",
                    &asset.id,
                );
            }
        }

        let obs_json = json!({
            "risk": obs.risk.key(),
            "riskLabelZh": obs.risk.label_zh(),
            "riskLabelEn": obs.risk.label_en(),
            "recommendedTarget": obs.recommended_target,
            "reason": obs.reason,
        });

        let c2pa_trust_status = preservation
            .iter()
            .find(|p| p.member_id.is_empty() && p.c2pa_trust_status != "none")
            .map(|p| p.c2pa_trust_status.clone())
            .or_else(|| {
                c2pa.as_ref()
                    .filter(|v| v.get("hasC2pa").and_then(Value::as_bool).unwrap_or(false))
                    .and_then(|v| v.get("trustStatus").and_then(Value::as_str).map(str::to_string))
            })
            .unwrap_or_else(|| "none".to_string());

        let mut asset_record = json!({
            "recordType": "asset",
            "id": asset.id,
            "name": asset.name,
            "ext": asset.ext,
            "mime": asset.mime,
            "width": asset.width,
            "height": asset.height,
            "sizeBytes": if primary_bytes > 0 { primary_bytes as i64 } else { asset.size_bytes },
            "durationSec": asset.duration_sec,
            "btimeMs": asset.btime_ms,
            "mtimeMs": asset.mtime_ms,
            "star": asset.star,
            "triage": asset.triage,
            "url": asset.url,
            "annotation": asset.annotation,
            "dominantRgb": asset.dominant_rgb,
            "palettesJson": asset.palettes_json,
            "domain": v3.map(|x| x.domain).unwrap_or(0),
            "representation": v3.map(|x| x.representation).unwrap_or(0),
            "subtype": v3.map(|x| x.subtype).unwrap_or(0),
            "traits": v3.map(|x| x.traits).unwrap_or(0),
            "traitsExt": traits_ext,
        });
        if let Some(m) = asset_record.as_object_mut() {
            m.insert("exportedPath".into(), json!(primary_exported_rel));
            m.insert("sha256".into(), json!(primary_sha_hex));
            m.insert("contentSha256Db".into(), json!(db_sha_hex));
            m.insert("formatObsolescence".into(), obs_json.clone());
            m.insert("folderIds".into(), json!(visible_folder_ids));
            m.insert("folders".into(), json!(asset_folder_paths));
            m.insert("tags".into(), json!(tags));
            m.insert("shadowTags".into(), json!(shadow_tags));
            m.insert("exif".into(), json!(exif));
            m.insert("aiMeta".into(), json!(ai_meta));
            m.insert(
                "aiEnrichment".into(),
                json!(ai_enrich.map(|e| json!({
                    "caption": e.caption,
                    "style": e.style,
                    "lighting": e.lighting,
                    "mood": e.mood,
                    "shadowTags": e.shadow_tags,
                    "modelId": e.model_id,
                }))),
            );
            m.insert("ocr".into(), json!(ocr_text));
            if let Some(orow) = ocr_row {
                m.insert("ocrLang".into(), json!(orow.lang));
            }
            m.insert("textChunks".into(), json!(text_chunks));
            m.insert("domainMeta".into(), json!(dm));
            m.insert("c2pa".into(), json!(c2pa));
            m.insert("c2paTrustStatus".into(), json!(c2pa_trust_status));
            m.insert("payload".into(), json!(payload));
            m.insert("members".into(), json!(exported_member_entries));
            m.insert("revisions".into(), json!(exported_revision_entries));
            m.insert("preservation".into(), json!(preservation));
        }
        catalog_lines.push(asset_record.to_string());

        // Build compact card entry for offline `data/index.html`
        let exif_summary = exif.as_ref().and_then(|e| {
            let mut parts = Vec::new();
            if let Some(ref c) = e.camera {
                if !c.trim().is_empty() {
                    parts.push(c.trim().to_string());
                }
            }
            if let Some(ref l) = e.lens {
                if !l.trim().is_empty() {
                    parts.push(l.trim().to_string());
                }
            }
            if let Some(iso) = e.iso {
                parts.push(format!("ISO {iso}"));
            }
            if parts.is_empty() {
                None
            } else {
                Some(parts.join(" · "))
            }
        });
        let combined_ocr = {
            let mut buf = ocr_text.unwrap_or_default();
            for ch in &text_chunks {
                if !ch.text.trim().is_empty() {
                    if !buf.is_empty() {
                        buf.push('\n');
                    }
                    buf.push_str(ch.text.trim());
                }
            }
            if buf.chars().count() > 800 {
                let mut truncated: String = buf.chars().take(800).collect();
                truncated.push('…');
                truncated
            } else {
                buf
            }
        };
        html_assets.push(json!({
            "id": asset.id,
            "name": asset.name,
            "ext": asset.ext,
            "width": asset.width,
            "height": asset.height,
            "sizeBytes": if primary_bytes > 0 { primary_bytes as i64 } else { asset.size_bytes },
            "star": asset.star,
            "triage": asset.triage,
            "exportedPath": primary_exported_rel,
            "sha256": primary_sha_hex,
            "folders": asset_folder_paths,
            "tags": tags,
            "annotation": asset.annotation,
            "formatObsolescence": obs_json,
            "c2paTrustStatus": c2pa_trust_status,
            "exifSummary": exif_summary,
            "aiPrompt": ai_meta.as_ref().map(|m| m.prompt.as_str()).filter(|s| !s.trim().is_empty()),
            "ocr": if combined_ocr.is_empty() { None } else { Some(combined_ocr) },
            "revisions": exported_revision_entries,
            "refs": asset_refs.iter().map(|r| json!({
                "refKind": r.ref_kind,
                "targetUri": r.target_uri,
                "title": r.title,
            })).collect::<Vec<_>>(),
        }));

        exported_assets += 1;
        exported_asset_ids.insert(asset.id.clone());
        for t in &tags {
            exported_tags_set.insert(t.clone());
        }
    }

    // Exported tags (strictly only tags used by non-vault exported assets -> zero vault tag leak)
    for tag in &exported_tags_set {
        catalog_lines.push(json!({ "recordType": "tag", "name": tag }).to_string());
    }

    // Export `asset_links` where BOTH endpoints are in `exported_asset_ids`
    if let Ok(mut stmt) = store.conn().prepare(
        "SELECT src_asset_id, dst_asset_id, link_kind, meta_json, created_at_ms
         FROM asset_links ORDER BY created_at_ms ASC, src_asset_id ASC, dst_asset_id ASC",
    ) {
        if let Ok(mut rows) = stmt.query([]) {
            while let Ok(Some(r)) = rows.next() {
                if let (Ok(src), Ok(dst), Ok(kind), Ok(meta), Ok(ts)) = (
                    r.get::<_, String>(0),
                    r.get::<_, String>(1),
                    r.get::<_, String>(2),
                    r.get::<_, Option<String>>(3),
                    r.get::<_, i64>(4),
                ) {
                    if exported_asset_ids.contains(&src) && exported_asset_ids.contains(&dst) {
                        catalog_lines.push(
                            json!({
                                "recordType": "asset_link",
                                "srcAssetId": src,
                                "dstAssetId": dst,
                                "linkKind": kind,
                                "metaJson": meta,
                                "createdAtMs": ts,
                            })
                            .to_string(),
                        );
                    }
                }
            }
        }
    }

    // Export `moodboards` & `moodboard_edges` (filtering out nodes/edges referencing vault/excluded assets!)
    let mut exported_moodboards = 0usize;
    let mut exported_moodboard_edges = 0usize;
    let mut html_moodboards: Vec<Value> = Vec::new();
    if let Ok(mb_val) = store.workflow_get_json("moodboards") {
        if let Some(arr) = mb_val.get("moodboards").and_then(Value::as_array) {
            for mv in arr {
                let Some(mo) = mv.as_object() else { continue };
                let Some(bid) = mo.get("id").and_then(Value::as_str) else {
                    continue;
                };
                let mut kept_nodes: Vec<Value> = Vec::new();
                let mut kept_node_ids: HashSet<String> = HashSet::new();
                if let Some(nodes) = mo.get("items").and_then(Value::as_array) {
                    for nv in nodes {
                        let aid = nv
                            .get("assetId")
                            .or_else(|| nv.get("itemId"))
                            .and_then(Value::as_str)
                            .unwrap_or("")
                            .trim();
                        if !aid.is_empty() && !exported_asset_ids.contains(aid) {
                            continue;
                        }
                        if let Some(nid) = nv.get("id").and_then(Value::as_str) {
                            kept_node_ids.insert(nid.to_string());
                        }
                        kept_nodes.push(nv.clone());
                    }
                }
                let raw_edges = store.load_moodboard_edges(bid).unwrap_or_default();
                let kept_edges: Vec<trove_store::MoodboardEdgeRow> = raw_edges
                    .into_iter()
                    .filter(|e| {
                        kept_node_ids.contains(&e.from_node_id)
                            && kept_node_ids.contains(&e.to_node_id)
                    })
                    .collect();
                exported_moodboards += 1;
                exported_moodboard_edges += kept_edges.len();
                let mb_name = mo.get("name").and_then(Value::as_str).unwrap_or("");
                let mb_rec = json!({
                    "recordType": "moodboard",
                    "id": bid,
                    "name": mb_name,
                    "canvasState": mo.get("canvasState"),
                    "updatedAtMs": mo.get("updatedAtMs"),
                    "nodes": kept_nodes,
                    "edges": kept_edges,
                });
                catalog_lines.push(mb_rec.to_string());
                for edge in &kept_edges {
                    let mut em = Map::new();
                    em.insert("recordType".into(), json!("moodboard_edge"));
                    if let Ok(Value::Object(eo)) = serde_json::to_value(edge) {
                        for (k, v) in eo {
                            em.insert(k, v);
                        }
                    }
                    catalog_lines.push(Value::Object(em).to_string());
                }
                html_moodboards.push(json!({
                    "id": bid,
                    "name": mb_name,
                    "nodes": kept_nodes,
                    "edges": kept_edges,
                }));
            }
        }
    }

    // Export `asset_refs` for exported non-vault assets
    let mut exported_refs = 0usize;
    let mut sorted_exported_ids: Vec<&String> = exported_asset_ids.iter().collect();
    sorted_exported_ids.sort();
    for aid in &sorted_exported_ids {
        if let Ok(refs) = store.load_asset_refs(aid) {
            for r in refs {
                exported_refs += 1;
                let mut rm = Map::new();
                rm.insert("recordType".into(), json!("asset_ref"));
                if let Ok(Value::Object(ro)) = serde_json::to_value(&r) {
                    for (k, v) in ro {
                        rm.insert(k, v);
                    }
                }
                catalog_lines.push(Value::Object(rm).to_string());
            }
        }
    }

    // Export `visual_trails` & `trail_steps` (filtering out steps pointing to vault/excluded assets!)
    let mut exported_trails = 0usize;
    let mut html_trails: Vec<Value> = Vec::new();
    if let Ok(trails) = store.load_visual_trails() {
        for t in trails {
            let steps: Vec<trove_store::TrailStepRow> = store
                .load_trail_steps(&t.id)
                .unwrap_or_default()
                .into_iter()
                .filter(|s| {
                    s.asset_id
                        .as_deref()
                        .map(|aid| aid.is_empty() || exported_asset_ids.contains(aid))
                        .unwrap_or(true)
                })
                .collect();
            exported_trails += 1;
            let tr_rec = json!({
                "recordType": "visual_trail",
                "id": t.id,
                "name": t.name,
                "description": t.description,
                "createdAtMs": t.created_at_ms,
                "updatedAtMs": t.updated_at_ms,
                "steps": steps,
            });
            catalog_lines.push(tr_rec.to_string());
            html_trails.push(json!({
                "id": t.id,
                "name": t.name,
                "description": t.description,
                "steps": steps,
            }));
        }
    }

    // Export `asset_preservation` rows for exported non-vault assets
    for aid in &sorted_exported_ids {
        if let Ok(entries) = store.load_asset_preservation(aid) {
            for entry in entries {
                let mut pm = Map::new();
                pm.insert("recordType".into(), json!("preservation"));
                if let Ok(Value::Object(po)) = serde_json::to_value(&entry) {
                    for (k, v) in po {
                        pm.insert(k, v);
                    }
                }
                catalog_lines.push(Value::Object(pm).to_string());
            }
        }
    }

    if opts.dry_run {
        return Ok(BagItExportReport {
            ok: true,
            dry_run: true,
            src_path: src_lib.to_string_lossy().into_owned(),
            dst_path: dst_dir.to_string_lossy().into_owned(),
            library_id,
            library_name,
            source_kind: probed.library_kind.as_str().to_string(),
            vault_excluded,
            vault_skipped_assets,
            exported_assets,
            exported_revisions,
            exported_members,
            exported_moodboards,
            exported_moodboard_edges,
            exported_refs,
            exported_trails,
            missing_files,
            payload_octets: 0,
            payload_streams: 0,
            payload_oxum: "0.0".to_string(),
            merkle_root: String::new(),
            bagging_date,
            elapsed_ms: started.elapsed().as_millis() as u64,
        });
    }

    // Write `data/catalog-export.jsonl`
    let catalog_bytes = if catalog_lines.is_empty() {
        String::new()
    } else {
        format!("{}\n", catalog_lines.join("\n"))
    };
    let (cat_sha, cat_sz) = write_and_hash_bytes(
        &staging.join("data").join("catalog-export.jsonl"),
        catalog_bytes.as_bytes(),
    )?;
    payload_manifest.insert("data/catalog-export.jsonl".to_string(), (cat_sha, cat_sz));

    // Write `data/index.html` (zero external CDN / zero external URLs)
    let html_tags: Vec<String> = exported_tags_set.into_iter().collect();
    let html_payload = json!({
        "library": {
            "libraryId": library_id,
            "name": library_name,
            "baggingDate": bagging_date,
            "vaultExcluded": vault_excluded,
            "schemaVersion": schema_version,
        },
        "folders": html_folders,
        "tags": html_tags,
        "assets": html_assets,
        "moodboards": html_moodboards,
        "trails": html_trails,
    });
    let index_html = render_offline_index_html(&library_name, &bagging_date, &html_payload);
    let (idx_sha, idx_sz) = write_and_hash_bytes(
        &staging.join("data").join("index.html"),
        index_html.as_bytes(),
    )?;
    payload_manifest.insert("data/index.html".to_string(), (idx_sha, idx_sz));

    // Final PREMIS creation event -> write `data/premis-events.jsonl`
    push_premis(
        "creation",
        export_ts_ms,
        "success",
        &format!(
            "Created RFC 8493 BagIt archive ({exported_assets} assets, {exported_revisions} revisions, vault_excluded={vault_excluded})"
        ),
        "trove_library_id",
        &library_id,
    );
    let premis_bytes = format!("{}\n", premis_lines.join("\n"));
    let (premis_sha, premis_sz) = write_and_hash_bytes(
        &staging.join("data").join("premis-events.jsonl"),
        premis_bytes.as_bytes(),
    )?;
    payload_manifest.insert("data/premis-events.jsonl".to_string(), (premis_sha, premis_sz));

    // Compute exact RFC 8493 `Payload-Oxum` and deterministic `Trove-Merkle-Root` over sorted manifest
    let payload_streams = payload_manifest.len();
    let payload_octets: u64 = payload_manifest.values().map(|(_, sz)| *sz).sum();
    let payload_oxum = format!("{payload_octets}.{payload_streams}");

    let mut manifest_txt = String::new();
    let mut merkle_hasher = Sha256::new();
    for (rel, (sha, _sz)) in &payload_manifest {
        let enc_path = encode_bagit_manifest_path(rel);
        manifest_txt.push_str(sha);
        manifest_txt.push_str("  ");
        manifest_txt.push_str(&enc_path);
        manifest_txt.push('\n');
        merkle_hasher.update(sha.as_bytes());
        merkle_hasher.update(b"  ");
        merkle_hasher.update(enc_path.as_bytes());
        merkle_hasher.update(b"\n");
    }
    let merkle_root = hex_lower(&merkle_hasher.finalize());

    // Write RFC 8493 tag files: `bagit.txt`, `bag-info.txt`, `manifest-sha256.txt`, `tagmanifest-sha256.txt`
    let mut tag_manifest: BTreeMap<String, String> = BTreeMap::new();

    let bagit_txt = "BagIt-Version: 1.0\nTag-File-Character-Encoding: UTF-8\n";
    let (bagit_sha, _) = write_and_hash_bytes(&staging.join("bagit.txt"), bagit_txt.as_bytes())?;
    tag_manifest.insert("bagit.txt".to_string(), bagit_sha);

    let source_org = opts
        .source_organization
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("Trove Archival Export")
        .replace(['\r', '\n'], " ");
    let clean_lib_name = library_name.replace(['\r', '\n'], " ");
    let bag_info_txt = format!(
        "Source-Organization: {source_org}\n\
         Bagging-Date: {bagging_date}\n\
         Bag-Software-Agent: Trove/{ver} (RFC 8493 BagIt Archival Escape Hatch)\n\
         External-Identifier: {library_id}\n\
         External-Description: {clean_lib_name} (Trove {kind} archival export)\n\
         Payload-Oxum: {payload_oxum}\n\
         Bag-Size: {bag_size}\n\
         Trove-Schema-Version: {schema_version}\n\
         Trove-Library-Mode: {kind}\n\
         Trove-Vault-Excluded: {vault_excluded}\n\
         Trove-Merkle-Root: {merkle_root}\n",
        ver = env!("CARGO_PKG_VERSION"),
        kind = probed.library_kind.as_str(),
        bag_size = format_human_bytes(payload_octets),
    );
    let (baginfo_sha, _) =
        write_and_hash_bytes(&staging.join("bag-info.txt"), bag_info_txt.as_bytes())?;
    tag_manifest.insert("bag-info.txt".to_string(), baginfo_sha);

    let (man_sha, _) =
        write_and_hash_bytes(&staging.join("manifest-sha256.txt"), manifest_txt.as_bytes())?;
    tag_manifest.insert("manifest-sha256.txt".to_string(), man_sha);

    let mut tagmanifest_txt = String::new();
    for (tag_file, sha) in &tag_manifest {
        tagmanifest_txt.push_str(sha);
        tagmanifest_txt.push_str("  ");
        tagmanifest_txt.push_str(tag_file);
        tagmanifest_txt.push('\n');
    }
    write_and_hash_bytes(
        &staging.join("tagmanifest-sha256.txt"),
        tagmanifest_txt.as_bytes(),
    )?;

    // Atomic commit from staging -> dst_dir
    if let Some(parent) = dst_dir.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)?;
        }
    }
    fs::rename(&staging, dst_dir)?;
    if let Some(ref mut g) = guard {
        g.disarm();
    }

    Ok(BagItExportReport {
        ok: true,
        dry_run: false,
        src_path: src_lib.to_string_lossy().into_owned(),
        dst_path: dst_dir.to_string_lossy().into_owned(),
        library_id,
        library_name,
        source_kind: probed.library_kind.as_str().to_string(),
        vault_excluded,
        vault_skipped_assets,
        exported_assets,
        exported_revisions,
        exported_members,
        exported_moodboards,
        exported_moodboard_edges,
        exported_refs,
        exported_trails,
        missing_files,
        payload_octets,
        payload_streams,
        payload_oxum,
        merkle_root,
        bagging_date,
        elapsed_ms: started.elapsed().as_millis() as u64,
    })
}

/// Verify an RFC 8493 BagIt package directory: validates `bagit.txt`, `Payload-Oxum`,
/// every entry in `manifest-sha256.txt` (plus ensures zero unmanifested files exist under `data/`),
/// and every entry in `tagmanifest-sha256.txt`.
pub fn verify_bagit_package(bag_dir: &Path) -> MigrateResult<BagItVerifyReport> {
    let mut rep = BagItVerifyReport::default();
    let bagit_p = bag_dir.join("bagit.txt");
    let baginfo_p = bag_dir.join("bag-info.txt");
    let manifest_p = bag_dir.join("manifest-sha256.txt");
    let tagmanifest_p = bag_dir.join("tagmanifest-sha256.txt");
    let data_dir = bag_dir.join("data");

    if !bagit_p.is_file() {
        rep.errors.push("missing bagit.txt".into());
    } else {
        let content = fs::read_to_string(&bagit_p)?;
        if !content.contains("BagIt-Version: 1.0")
            || !content.contains("Tag-File-Character-Encoding: UTF-8")
        {
            rep.errors
                .push("bagit.txt missing required RFC 8493 version/encoding headers".into());
        }
    }

    if baginfo_p.is_file() {
        let info = fs::read_to_string(&baginfo_p)?;
        for line in info.lines() {
            if let Some(rest) = line.strip_prefix("Payload-Oxum:") {
                rep.declared_oxum = rest.trim().to_string();
            }
        }
    } else {
        rep.errors.push("missing bag-info.txt".into());
    }

    let mut manifested_paths: HashSet<String> = HashSet::new();
    if manifest_p.is_file() {
        let reader = BufReader::new(File::open(&manifest_p)?);
        for line_res in reader.lines() {
            let line = line_res?;
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let mut parts = trimmed.splitn(2, |c: char| c.is_ascii_whitespace());
            let Some(expected_sha) = parts.next() else {
                continue;
            };
            let Some(raw_rel) = parts.next().map(str::trim_start) else {
                rep.errors.push(format!("malformed manifest line: {line}"));
                continue;
            };
            let rel = decode_bagit_manifest_path(raw_rel);
            let target = bag_dir.join(&rel);
            if !target.is_file() {
                rep.errors.push(format!("missing payload file: {rel}"));
                continue;
            }
            let (actual_sha, sz) = sha256_file_streaming_64k(&target)?;
            rep.payload_files_checked += 1;
            rep.payload_octets = rep.payload_octets.saturating_add(sz);
            manifested_paths.insert(rel.clone());
            if actual_sha != expected_sha.to_ascii_lowercase() {
                rep.errors.push(format!(
                    "payload sha256 mismatch for {rel}: expected={expected_sha}, actual={actual_sha}"
                ));
            }
        }
    } else {
        rep.errors.push("missing manifest-sha256.txt".into());
    }

    // Ensure every file under `data/` is listed in `manifest-sha256.txt` (RFC 8493 completeness)
    if data_dir.is_dir() {
        let mut stack = vec![data_dir];
        while let Some(d) = stack.pop() {
            for entry in fs::read_dir(&d)? {
                let entry = entry?;
                let p = entry.path();
                let ft = entry.file_type()?;
                if ft.is_dir() {
                    stack.push(p);
                } else if ft.is_file() {
                    let rel = p
                        .strip_prefix(bag_dir)
                        .unwrap_or(&p)
                        .to_string_lossy()
                        .replace('\\', "/");
                    if !manifested_paths.contains(&rel) {
                        rep.errors
                            .push(format!("unmanifested file under data/: {rel}"));
                    }
                }
            }
        }
    } else {
        rep.errors.push("missing data/ directory".into());
    }

    rep.actual_oxum = format!("{}.{}", rep.payload_octets, rep.payload_files_checked);
    if !rep.declared_oxum.is_empty() && rep.declared_oxum != rep.actual_oxum {
        rep.errors.push(format!(
            "Payload-Oxum mismatch: declared={}, actual={}",
            rep.declared_oxum, rep.actual_oxum
        ));
    }

    if tagmanifest_p.is_file() {
        let reader = BufReader::new(File::open(&tagmanifest_p)?);
        for line_res in reader.lines() {
            let line = line_res?;
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let mut parts = trimmed.splitn(2, |c: char| c.is_ascii_whitespace());
            let Some(expected_sha) = parts.next() else {
                continue;
            };
            let Some(raw_rel) = parts.next().map(str::trim_start) else {
                rep.errors
                    .push(format!("malformed tagmanifest line: {line}"));
                continue;
            };
            let rel = decode_bagit_manifest_path(raw_rel);
            let target = bag_dir.join(&rel);
            if !target.is_file() {
                rep.errors.push(format!("missing tag file: {rel}"));
                continue;
            }
            let (actual_sha, _) = sha256_file_streaming_64k(&target)?;
            rep.tag_files_checked += 1;
            if actual_sha != expected_sha.to_ascii_lowercase() {
                rep.errors.push(format!(
                    "tag sha256 mismatch for {rel}: expected={expected_sha}, actual={actual_sha}"
                ));
            }
        }
    } else {
        rep.errors.push("missing tagmanifest-sha256.txt".into());
    }

    rep.ok = rep.errors.is_empty();
    Ok(rep)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};
    use trove_store::{AssetRow, AssetUpsert, CreateRevisionRequest, FolderCreate};

    fn make_png_bytes(tag: u8) -> Vec<u8> {
        let mut out = Vec::new();
        out.extend_from_slice(b"\x89PNG\r\n\x1a\n");
        out.extend_from_slice(&13u32.to_be_bytes());
        out.extend_from_slice(b"IHDR");
        out.extend_from_slice(&4u32.to_be_bytes());
        out.extend_from_slice(&4u32.to_be_bytes());
        out.extend_from_slice(&[8, 2, 0, 0, 0]);
        out.extend_from_slice(&[tag, tag, tag, tag]);
        out
    }

    #[test]
    fn bagit_e2e_managed_moodboards_edges_revisions_vault_isolation_and_offline_html() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_bagit_e2e_{}_{nanos}",
            std::process::id()
        ));
        std::fs::create_dir_all(&base).unwrap();
        let lib_dir = base.join("ArchiveSource.trovelib");
        let mut st = Store::create_managed(&lib_dir, "Archive Studio").unwrap();

        // Create Public folder + Private Vault folder (and nested child)
        st.create_folders_batch(
            &[
                FolderCreate {
                    id: "F_DESIGN".into(),
                    parent_id: None,
                    name: "Poster Series".into(),
                    description: "2026 campaign".into(),
                    icon: String::new(),
                    icon_color: String::new(),
                    source: "virtual".into(),
                    fs_rel_dir: None,
                    sort_order: 0,
                    order_by: "GLOBAL".into(),
                    sort_increase: true,
                    ai_indexing_allowed: true,
                    mcp_visible: true,
                    cloud_ai_allowed: false,
                    blueprint_json: None,
                    extra_json: None,
                },
                FolderCreate {
                    id: "F_SECRET".into(),
                    parent_id: None,
                    name: "TopSecretVault".into(),
                    description: String::new(),
                    icon: String::new(),
                    icon_color: String::new(),
                    source: "virtual".into(),
                    fs_rel_dir: None,
                    sort_order: 1,
                    order_by: "GLOBAL".into(),
                    sort_increase: true,
                    ai_indexing_allowed: true,
                    mcp_visible: true,
                    cloud_ai_allowed: false,
                    blueprint_json: None,
                    extra_json: None,
                },
                FolderCreate {
                    id: "F_SECRET_SUB".into(),
                    parent_id: Some("F_SECRET".into()),
                    name: "VaultSubfolder".into(),
                    description: String::new(),
                    icon: String::new(),
                    icon_color: String::new(),
                    source: "virtual".into(),
                    fs_rel_dir: None,
                    sort_order: 2,
                    order_by: "GLOBAL".into(),
                    sort_increase: true,
                    ai_indexing_allowed: true,
                    mcp_visible: true,
                    cloud_ai_allowed: false,
                    blueprint_json: None,
                    extra_json: None,
                },
            ],
            "folders",
        )
        .unwrap();
        st.workflow_mutate_json("vault_folders.set", r#"{"folderIds":["F_SECRET"]}"#)
            .unwrap();

        let seed = |store: &mut Store,
                    id: &str,
                    name: &str,
                    ext: &str,
                    bytes: &[u8],
                    fids: Vec<String>,
                    tags: Vec<String>,
                    url: &str| {
            let rel = trove_store::managed_media_rel_path(id, name, ext);
            let abs = store.resolve_asset_abs_path("managed", &rel).unwrap();
            std::fs::create_dir_all(abs.parent().unwrap()).unwrap();
            std::fs::write(&abs, bytes).unwrap();
            let sha = trove_store::sha256_bytes(bytes).to_vec();
            store
                .upsert_assets_batch(
                    &[AssetUpsert {
                        asset: AssetRow {
                            id: id.into(),
                            root_id: "managed".into(),
                            rel_path: rel,
                            fs_dev: None,
                            fs_ino: None,
                            content_prefix_sha1: None,
                            content_sha256: Some(sha),
                            name: name.into(),
                            ext: ext.into(),
                            mime: Some("image/png".into()),
                            width: Some(1200.0),
                            height: Some(800.0),
                            size_bytes: bytes.len() as i64,
                            duration_sec: None,
                            btime_ms: 1_700_000_000_000,
                            mtime_ms: 1_700_000_000_000,
                            file_mtime_ns: 0,
                            star: 5,
                            triage: 1,
                            is_deleted: false,
                            deleted_at_ms: None,
                            is_missing: false,
                            url: url.into(),
                            annotation: format!("Note for {name}"),
                            dominant_rgb: None,
                            palettes_json: None,
                            thumb_rel_path: None,
                            thumb_max_dim: 0,
                            ai_privacy: 0,
                            extra_json: None,
                        },
                        folder_ids: fids,
                        tags,
                        shadow_tags: vec![],
                        person_ids: vec![],
                        exif: None,
                        ai_meta: None,
                        ocr: None,
                    }],
                    "seed",
                )
                .unwrap();
        };

        let pub1_bytes = make_png_bytes(1);
        let pub2_bytes = make_png_bytes(2);
        let vault_bytes = b"ULTRA_SECRET_VAULT_PAYLOAD_BYTES_DO_NOT_LEAK".to_vec();

        seed(
            &mut st,
            "BAG_PUB1",
            "Kyoto Dusk",
            "png",
            &pub1_bytes,
            vec!["F_DESIGN".into()],
            vec!["poster".into(), "dusk".into()],
            "https://example.com/kyoto-ref",
        );
        seed(
            &mut st,
            "BAG_PUB2",
            "Color Comp",
            "psd",
            &pub2_bytes,
            vec!["F_DESIGN".into()],
            vec!["poster".into()],
            "",
        );
        seed(
            &mut st,
            "BAG_VAULT1",
            "ClassifiedPassportScan",
            "png",
            &vault_bytes,
            vec!["F_SECRET_SUB".into()],
            vec!["secret_only_tag".into()],
            "https://secret.internal/private",
        );

        // Create a revision on BAG_PUB1 and a revision on BAG_VAULT1 (vault revision MUST NOT leak!)
        st.create_revision(&CreateRevisionRequest {
            asset_id: "BAG_PUB1".into(),
            label: Some("v1 pre-grade".into()),
            source: Some("manual".into()),
        })
        .unwrap();
        st.create_revision(&CreateRevisionRequest {
            asset_id: "BAG_VAULT1".into(),
            label: Some("secret_rev".into()),
            source: Some("manual".into()),
        })
        .unwrap();

        // Seed moodboard + nodes (including a vault node!) + moodboard_edge + asset_ref + visual_trail + preservation
        st.workflow_mutate_json(
            "moodboard.upsert",
            r#"{"id":"MB_BAG","name":"Campaign Atlas","nodes":[
                {"id":"N1","assetId":"BAG_PUB1","x":0,"y":0,"w":200,"h":200},
                {"id":"N2","assetId":"BAG_PUB2","x":260,"y":0,"w":200,"h":200},
                {"id":"N_SEC","assetId":"BAG_VAULT1","x":520,"y":0,"w":200,"h":200}
            ]}"#,
        )
        .unwrap();
        st.workflow_mutate_json(
            "moodboard_edge.upsert",
            r#"{"id":"E_PUB","boardId":"MB_BAG","fromNodeId":"N1","toNodeId":"N2","relationKind":"derived_from","label":"source","syncAssetLink":true}"#,
        )
        .unwrap();
        st.workflow_mutate_json(
            "moodboard_edge.upsert",
            r#"{"id":"E_SEC","boardId":"MB_BAG","fromNodeId":"N1","toNodeId":"N_SEC","relationKind":"related","label":"secret_edge","syncAssetLink":true}"#,
        )
        .unwrap();
        st.workflow_mutate_json(
            "asset_ref.upsert",
            r#"{"id":"REF_PUB","assetId":"BAG_PUB1","refKind":"obsidian_backlink","targetUri":"obsidian://vault/poster.md","title":"Poster Brief"}"#,
        )
        .unwrap();
        st.workflow_mutate_json(
            "asset_ref.upsert",
            r#"{"id":"REF_SEC","assetId":"BAG_VAULT1","refKind":"obsidian_backlink","targetUri":"obsidian://vault/secret.md","title":"Secret Brief"}"#,
        )
        .unwrap();
        st.workflow_mutate_json("trail.create", r#"{"id":"TR_BAG","name":"Art Direction"}"#)
            .unwrap();
        st.workflow_mutate_json(
            "trail_step.add",
            r#"{"id":"TS_PUB","trailId":"TR_BAG","assetId":"BAG_PUB1","anchorUri":"trove://a/lib/BAG_PUB1","note":"start"}"#,
        )
        .unwrap();
        st.workflow_mutate_json(
            "trail_step.add",
            r#"{"id":"TS_SEC","trailId":"TR_BAG","parentStepId":"TS_PUB","assetId":"BAG_VAULT1","note":"secret_step"}"#,
        )
        .unwrap();
        st.workflow_mutate_json(
            "preservation.record_scrub",
            r#"{"entries":[{"assetId":"BAG_PUB1","status":"ok","c2paTrustStatus":"verified","preservationTier":2}]}"#,
        )
        .unwrap();
        drop(st);

        // 1. Default BagIt export (Private Vault excluded!)
        let bag_dir = base.join("Exported_BagIt");
        let rep = export_library_to_bagit(&lib_dir, &bag_dir, BagItExportOptions::default(), None)
            .unwrap();
        assert!(rep.ok);
        assert!(rep.vault_excluded);
        assert_eq!(rep.vault_skipped_assets, 1);
        assert_eq!(rep.exported_assets, 2);
        assert_eq!(rep.exported_revisions, 1);
        assert_eq!(rep.exported_moodboards, 1);
        assert_eq!(rep.exported_moodboard_edges, 1);
        assert_eq!(rep.exported_refs, 1);
        assert_eq!(rep.exported_trails, 1);

        // 2. Full RFC 8493 verification: manifest-sha256.txt, tagmanifest-sha256.txt, Payload-Oxum, completeness
        let ver = verify_bagit_package(&bag_dir).unwrap();
        assert!(ver.ok, "BagIt verification failed: {:?}", ver.errors);
        assert_eq!(ver.declared_oxum, ver.actual_oxum);
        assert_eq!(ver.tag_files_checked, 3); // bag-info.txt, bagit.txt, manifest-sha256.txt
        assert!(ver.payload_files_checked >= 6); // 2 media + 1 rev + catalog-export.jsonl + premis-events.jsonl + index.html

        // 3. Verify `data/index.html` is non-empty and contains ZERO external URLs (`http://`, `https://`, `//cdn`)
        let html = fs::read_to_string(bag_dir.join("data").join("index.html")).unwrap();
        assert!(html.len() > 2000);
        assert!(!html.contains("http://"), "index.html must contain 0 external http:// URLs");
        assert!(!html.contains("https://"), "index.html must contain 0 external https:// URLs");
        assert!(html.contains("Kyoto Dusk"));

        // 4. Verify ZERO Private Vault leakage across EVERY file in the BagIt archive!
        let forbidden = [
            "BAG_VAULT1",
            "ClassifiedPassportScan",
            "ULTRA_SECRET_VAULT_PAYLOAD_BYTES_DO_NOT_LEAK",
            "TopSecretVault",
            "VaultSubfolder",
            "secret_only_tag",
            "secret_edge",
            "Secret Brief",
            "secret_step",
            "secret_rev",
        ];
        let mut stack = vec![bag_dir.clone()];
        while let Some(d) = stack.pop() {
            for entry in fs::read_dir(&d).unwrap() {
                let p = entry.unwrap().path();
                if p.is_dir() {
                    stack.push(p);
                } else {
                    let raw_bytes = fs::read(&p).unwrap();
                    let text = String::from_utf8_lossy(&raw_bytes);
                    for needle in forbidden {
                        assert!(
                            !text.contains(needle),
                            "Private Vault token `{needle}` leaked into {}",
                            p.display()
                        );
                    }
                }
            }
        }

        // 5. Verify catalog-export.jsonl contains moodboard, edge, ref, trail, preservation, revision
        let cat_jsonl = fs::read_to_string(bag_dir.join("data").join("catalog-export.jsonl")).unwrap();
        assert!(cat_jsonl.contains("\"recordType\":\"moodboard\""));
        assert!(cat_jsonl.contains("\"recordType\":\"moodboard_edge\""));
        assert!(cat_jsonl.contains("\"recordType\":\"asset_ref\""));
        assert!(cat_jsonl.contains("\"recordType\":\"visual_trail\""));
        assert!(cat_jsonl.contains("\"recordType\":\"preservation\""));
        assert!(cat_jsonl.contains("data/revisions/BAG_PUB1/"));

        // 6. Verify premis-events.jsonl has valid PREMIS 3.0 fixityCheck + signatureValidation + creation
        let premis_jsonl = fs::read_to_string(bag_dir.join("data").join("premis-events.jsonl")).unwrap();
        assert!(premis_jsonl.contains("\"eventType\":\"fixityCheck\""));
        assert!(premis_jsonl.contains("\"eventType\":\"signatureValidation\""));
        assert!(premis_jsonl.contains("\"eventType\":\"creation\""));

        // 7. Explicit `include_vault: true` includes the vault asset & verifies cleanly!
        let bag_with_vault = base.join("Exported_BagIt_WithVault");
        let rep_v = export_library_to_bagit(
            &lib_dir,
            &bag_with_vault,
            BagItExportOptions {
                include_vault: true,
                ..Default::default()
            },
            None,
        )
        .unwrap();
        assert!(rep_v.ok);
        assert!(!rep_v.vault_excluded);
        assert_eq!(rep_v.exported_assets, 3);
        assert_eq!(rep_v.exported_revisions, 2);
        assert!(verify_bagit_package(&bag_with_vault).unwrap().ok);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn bagit_supports_inplace_library_with_zero_source_pollution() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_bagit_inplace_{}_{nanos}",
            std::process::id()
        ));
        let root_dir = base.join("MyPhotos");
        let state_dir = base.join("StateDir");
        fs::create_dir_all(root_dir.join("Trips")).unwrap();
        fs::create_dir_all(&state_dir).unwrap();
        fs::write(root_dir.join("Trips").join("sunset.png"), make_png_bytes(9)).unwrap();

        let _store = Store::open_inplace_in_state_dir(
            &root_dir,
            &state_dir,
            &InPlaceOpenOptions {
                name: Some("MyPhotos".into()),
                initial_scan: Some(true),
                ..Default::default()
            },
        )
        .unwrap();
        drop(_store);

        let bag_dir = base.join("InPlace_BagIt");
        let rep = export_library_to_bagit(
            &root_dir,
            &bag_dir,
            BagItExportOptions {
                file_mode: FileCopyMode::Copy,
                ..Default::default()
            },
            Some(&state_dir),
        )
        .unwrap();
        assert!(rep.ok);
        assert_eq!(rep.source_kind, "in_place");
        assert_eq!(rep.exported_assets, 1);
        let ver = verify_bagit_package(&bag_dir).unwrap();
        assert!(ver.ok, "In-Place BagIt verification failed: {:?}", ver.errors);

        // Source In-Place folder MUST remain 100% unpolluted (only `Trips/sunset.png`)
        let top_entries: Vec<String> = fs::read_dir(&root_dir)
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        assert_eq!(top_entries, vec!["Trips"]);

        let _ = fs::remove_dir_all(&base);
    }
}
