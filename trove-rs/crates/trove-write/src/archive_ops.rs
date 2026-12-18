//! Read-only ZIP archive inspection (`archive.list`) and safe out-of-library single-entry
//! extraction (`archive.extract_entry`) with four-tier zip-slip/symlink/decompression-bomb
//! circuit breakers and strict In-Place / Managed library-root non-pollution guards.

use serde_json::{json, Map, Value};
use std::fs::{self, File};
use std::path::{Component, Path, PathBuf};
use trove_core::platform::path_is_inside;
use trove_core::zip_probe::{ZipArchiveIndex, ZipProbeError};
use trove_core::Library;

use crate::atomic::{WResult, WriteError};
use crate::export::validate_out_dir;

fn extract_asset_id<'a>(kw: &'a Map<String, Value>, action: &str) -> WResult<&'a str> {
    kw.get("id")
        .or_else(|| kw.get("iid"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| WriteError::BadRequest(format!("{action}：缺少资产 id / iid")))
}

fn map_zip_err(action: &str, err: ZipProbeError) -> WriteError {
    match err {
        ZipProbeError::UnsafePath(_)
        | ZipProbeError::UnsafeSymlink(_)
        | ZipProbeError::DecompressionBomb { .. }
        | ZipProbeError::TooManyEntries { .. }
        | ZipProbeError::CentralDirectoryTooLarge { .. }
        | ZipProbeError::EntryTooLarge { .. }
        | ZipProbeError::EncryptedEntry(_) => {
            WriteError::Refused(format!("{action} 安全拦截：{err}"))
        }
        other => WriteError::BadRequest(format!("{action} 归档解析失败：{other}")),
    }
}

fn resolve_archive_file_path(
    lib: &Path,
    loaded_lib: Option<&Library>,
    asset_id: &str,
    action: &str,
) -> WResult<PathBuf> {
    let owned;
    let l = match loaded_lib {
        Some(existing) => existing,
        None => {
            owned = Library::open_auto(lib, None, None).map_err(WriteError::Io)?;
            &owned
        }
    };
    let &idx = l
        .id_to_idx
        .get(asset_id)
        .ok_or_else(|| WriteError::NotFound(format!("{action}：条目不存在：{asset_id}")))?;
    let rec = &l.records[idx];
    let path = rec
        .original
        .clone()
        .ok_or_else(|| WriteError::NotFound(format!("{action}：条目没有磁盘原文件：{asset_id}")))?;
    if !path.is_file() {
        return Err(WriteError::NotFound(format!(
            "{action}：归档原文件缺失或不可读：{}",
            path.display()
        )));
    }
    Ok(path)
}

fn sanitize_extract_entry_rel(raw: &str) -> WResult<Vec<String>> {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.starts_with('/')
        || trimmed.starts_with('\\')
        || trimmed.contains('\\')
        || trimmed.contains('\0')
        || trimmed.bytes().any(|b| b < 0x20)
    {
        return Err(WriteError::Refused(format!(
            "archive.extract_entry 安全拦截：非法归档条目路径 {raw:?}"
        )));
    }
    let mut parts = Vec::new();
    for seg in trimmed.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." || seg.contains(':') {
            return Err(WriteError::Refused(format!(
                "archive.extract_entry 安全拦截：禁止路径穿越 {raw:?}"
            )));
        }
        parts.push(seg.to_string());
    }
    if parts.is_empty() {
        return Err(WriteError::BadRequest(
            "archive.extract_entry：entry_path 不能为空".into(),
        ));
    }
    Ok(parts)
}

/// Read-only ZIP archive listing (`archive.list`): returns Central Directory stats + entry tree
/// capped at `max_entries` (default 500, max 5000), writing 0 bytes to disk.
pub fn archive_list(
    lib: &Path,
    loaded_lib: Option<&Library>,
    kw: &Map<String, Value>,
) -> WResult<Value> {
    let asset_id = extract_asset_id(kw, "archive.list")?;
    let max_entries = kw
        .get("max_entries")
        .and_then(|v| v.as_u64())
        .unwrap_or(500)
        .clamp(1, 5000) as usize;

    let archive_path = resolve_archive_file_path(lib, loaded_lib, asset_id, "archive.list")?;
    let idx = ZipArchiveIndex::open(&archive_path).map_err(|e| map_zip_err("archive.list", e))?;
    let summary = idx.build_archive_probe_meta(max_entries);

    let entries: Vec<Value> = summary
        .tree_entries
        .iter()
        .map(|n| {
            json!({
                "path": n.path,
                "size": n.size,
                "sizeBytes": n.size,
                "uncompressedSize": n.size,
                "compressedSize": n.compressed_size,
                "compressedBytes": n.compressed_size,
                "isDir": n.is_dir,
            })
        })
        .collect();

    Ok(json!({
        "action": "archive.list",
        "id": asset_id,
        "entryCount": summary.entry_count,
        "fileCount": summary.file_count,
        "dirCount": summary.dir_count,
        "totalUncompressedBytes": summary.total_uncompressed_bytes,
        "totalCompressedBytes": summary.total_compressed_bytes,
        "previewEntry": summary.preview_entry,
        "isAppPackage": summary.is_app_package,
        "truncated": summary.truncated,
        "extCounts": summary.ext_counts,
        "extHistogram": summary.ext_counts,
        "entries": entries,
        "treeEntries": summary.tree_entries,
    }))
}

/// Safe single-entry ZIP extraction (`archive.extract_entry`) strictly to an existing external
/// directory outside the library root (never writes into In-Place / Managed / Legacy library dirs).
pub fn archive_extract_entry(
    lib: &Path,
    loaded_lib: Option<&Library>,
    kw: &Map<String, Value>,
) -> WResult<Value> {
    let asset_id = extract_asset_id(kw, "archive.extract_entry")?;
    let entry_raw = kw
        .get("entry_path")
        .or_else(|| kw.get("entry"))
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let dest_raw = kw
        .get("dest_dir")
        .or_else(|| kw.get("out_dir"))
        .and_then(|v| v.as_str())
        .unwrap_or("");

    let rel_parts = sanitize_extract_entry_rel(entry_raw)?;
    let canon_dest = validate_out_dir(lib, dest_raw).map_err(|e| {
        WriteError::Refused(format!(
            "archive.extract_entry：目标目录必须是库外已存在的绝对目录（{e}）"
        ))
    })?;
    if let Some(l) = loaded_lib {
        if path_is_inside(&canon_dest, &l.path) {
            return Err(WriteError::Refused(
                "archive.extract_entry：安全护栏禁止向资源库（含原位库）根目录内提取归档条目".into(),
            ));
        }
        for root_path in l.in_place_roots.values() {
            if path_is_inside(&canon_dest, root_path) {
                return Err(WriteError::Refused(
                    "archive.extract_entry：安全护栏禁止向任意原位根目录内提取归档条目".into(),
                ));
            }
        }
    }

    const MAX_STREAM_EXTRACT_BYTES: usize = 256 * 1024 * 1024;
    let max_bytes = kw
        .get("max_bytes")
        .and_then(|v| v.as_u64())
        .map(|v| (v as usize).clamp(1, MAX_STREAM_EXTRACT_BYTES))
        .unwrap_or(MAX_STREAM_EXTRACT_BYTES);
    let overwrite = kw
        .get("overwrite")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);

    let archive_path =
        resolve_archive_file_path(lib, loaded_lib, asset_id, "archive.extract_entry")?;
    let idx = ZipArchiveIndex::open(&archive_path)
        .map_err(|e| map_zip_err("archive.extract_entry", e))?;

    let normalized_entry = rel_parts.join("/");
    let entry = idx
        .find(&normalized_entry)
        .ok_or_else(|| {
            WriteError::NotFound(format!(
                "archive.extract_entry：归档内未找到条目：{normalized_entry}"
            ))
        })?
        .clone();
    if entry.is_dir {
        return Err(WriteError::BadRequest(format!(
            "archive.extract_entry：目标条目是目录而非文件：{normalized_entry}"
        )));
    }

    // Construct validated output path strictly within `canon_dest` (reject symlinks along the path).
    let mut out_path = canon_dest.clone();
    for seg in &rel_parts {
        let comp = Path::new(seg);
        if comp.components().count() != 1
            || !matches!(comp.components().next(), Some(Component::Normal(_)))
        {
            return Err(WriteError::Refused(format!(
                "archive.extract_entry 安全拦截：非法路径段 {seg:?}"
            )));
        }
        out_path.push(seg);
    }
    if let Some(parent) = out_path.parent() {
        if parent != canon_dest {
            // Walk ancestor chain and reject pre-existing symlinks before creating subdirs
            let mut cur = canon_dest.clone();
            for seg in &rel_parts[..rel_parts.len() - 1] {
                cur.push(seg);
                if let Ok(meta) = fs::symlink_metadata(&cur) {
                    if meta.file_type().is_symlink() {
                        return Err(WriteError::Refused(format!(
                            "archive.extract_entry 安全拦截：目标路径包含符号链接 {}",
                            cur.display()
                        )));
                    }
                }
            }
            fs::create_dir_all(parent).map_err(|e| WriteError::Io(e.to_string()))?;
            let canon_parent = fs::canonicalize(parent).map_err(|e| WriteError::Io(e.to_string()))?;
            if !path_is_inside(&canon_parent, &canon_dest) {
                return Err(WriteError::Refused(
                    "archive.extract_entry 安全拦截：提取目录越界".into(),
                ));
            }
        }
    }
    if let Ok(meta) = fs::symlink_metadata(&out_path) {
        if meta.file_type().is_symlink() {
            return Err(WriteError::Refused(format!(
                "archive.extract_entry 安全拦截：禁止覆写符号链接 {}",
                out_path.display()
            )));
        }
    }
    // Never silently overwrite existing destination files unless caller explicitly passes `overwrite: true`
    let mut renamed = false;
    if !overwrite && out_path.exists() {
        let parent = out_path.parent().unwrap_or(&canon_dest).to_path_buf();
        let stem = out_path
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("extracted")
            .to_string();
        let ext = out_path.extension().and_then(|s| s.to_str()).map(str::to_string);
        let mut found = None;
        for n in 1..=9999u32 {
            let fname = match &ext {
                Some(e) if !e.is_empty() => format!("{stem} ({n}).{e}"),
                _ => format!("{stem} ({n})"),
            };
            let cand = parent.join(&fname);
            if fs::symlink_metadata(&cand).is_err() {
                found = Some(cand);
                break;
            }
        }
        let Some(unique_path) = found else {
            return Err(WriteError::Io(
                "archive.extract_entry：目标目录存在过多同名冲突文件".into(),
            ));
        };
        out_path = unique_path;
        renamed = true;
    }
    if !path_is_inside(&out_path, &canon_dest) {
        return Err(WriteError::Refused(
            "archive.extract_entry 安全拦截：输出路径越界目标目录".into(),
        ));
    }

    // Stream extraction into a sibling temp file, then atomically rename into place (zero partial files on bomb/error!)
    let parent_dir = out_path.parent().unwrap_or(&canon_dest);
    let tmp_name = format!(
        ".trove_extract_{}_{}.tmp",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0)
    );
    let tmp_path = parent_dir.join(tmp_name);
    let mut file = File::open(&archive_path).map_err(|e| WriteError::Io(e.to_string()))?;
    let bytes_written = {
        let tmp_file = File::create(&tmp_path).map_err(|e| WriteError::Io(e.to_string()))?;
        let mut buf_w = std::io::BufWriter::new(tmp_file);
        match idx.extract_entry_to_writer(&mut file, &entry, &mut buf_w, max_bytes) {
            Ok(n) => n,
            Err(e) => {
                drop(buf_w);
                let _ = fs::remove_file(&tmp_path);
                return Err(map_zip_err("archive.extract_entry", e));
            }
        }
    };
    if let Err(e) = fs::rename(&tmp_path, &out_path) {
        let _ = fs::remove_file(&tmp_path);
        return Err(WriteError::Io(format!("atomic rename failed: {e}")));
    }

    let out_str = out_path.to_string_lossy().into_owned();
    Ok(json!({
        "action": "archive.extract_entry",
        "id": asset_id,
        "entryPath": entry.name,
        "extractedPath": out_str,
        "extracted_path": out_str,
        "renamed": renamed,
        "bytes": bytes_written,
        "crc32": entry.crc32,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{run_action_with_lib, run_action_with_lib_ex};

    fn crc32_bytes(data: &[u8]) -> u32 {
        let mut crc: u32 = 0xFFFF_FFFF;
        for &b in data {
            crc ^= b as u32;
            for _ in 0..8 {
                crc = if (crc & 1) != 0 { (crc >> 1) ^ 0xEDB8_8320 } else { crc >> 1 };
            }
        }
        crc ^ 0xFFFF_FFFF
    }

    /// Encode `n` zero bytes into a tiny valid raw RFC-1951 fixed-Huffman DEFLATE stream (~1000x ratio).
    fn deflate_zeros_raw(n: usize) -> Vec<u8> {
        let mut out = Vec::new();
        let mut bitbuf: u64 = 0;
        let mut nbits: u32 = 0;
        let mut push_bits = |val: u64, count: u32| {
            bitbuf |= val << nbits;
            nbits += count;
            while nbits >= 8 {
                out.push((bitbuf & 0xFF) as u8);
                bitbuf >>= 8;
                nbits -= 8;
            }
        };
        let rev = |code: u16, bits: u32| -> u64 {
            let mut r = 0u64;
            for i in 0..bits {
                if ((code >> (bits - 1 - i)) & 1) != 0 {
                    r |= 1 << i;
                }
            }
            r
        };
        // BFINAL=1 (1b), BTYPE=01 fixed Huffman (2b)
        push_bits(1, 1);
        push_bits(1, 2);
        if n > 0 {
            // Literal 0: fixed Huffman code 0b00110000 (8 bits, MSB-first)
            push_bits(rev(0x30, 8), 8);
            let mut rem = n - 1;
            while rem >= 258 {
                // Symbol 285 (length 258): 8-bit fixed code 0b11000101 (197), dist 0 (dist=1): 5-bit 0
                push_bits(rev(197, 8), 8);
                push_bits(0, 5);
                rem -= 258;
            }
            for _ in 0..rem {
                push_bits(rev(0x30, 8), 8);
            }
        }
        // End-of-block symbol 256: 7-bit 0b0000000
        push_bits(0, 7);
        if nbits > 0 {
            out.push((bitbuf & 0xFF) as u8);
        }
        out
    }

    fn build_zip(entries: &[(&str, &[u8], u16, Option<&[u8]>, u32)]) -> Vec<u8> {
        let mut out = Vec::new();
        let mut cd = Vec::new();
        for &(name, data, method, precomp, ext_attr) in entries {
            let name_b = name.as_bytes();
            let crc = crc32_bytes(data);
            let payload = precomp.unwrap_or(data);
            let local_off = out.len() as u32;
            out.extend_from_slice(&0x0403_4B50u32.to_le_bytes());
            out.extend_from_slice(&20u16.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&method.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&crc.to_le_bytes());
            out.extend_from_slice(&(payload.len() as u32).to_le_bytes());
            out.extend_from_slice(&(data.len() as u32).to_le_bytes());
            out.extend_from_slice(&(name_b.len() as u16).to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(name_b);
            out.extend_from_slice(payload);

            cd.extend_from_slice(&0x0201_4B50u32.to_le_bytes());
            cd.extend_from_slice(&0x031Eu16.to_le_bytes());
            cd.extend_from_slice(&20u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&method.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&crc.to_le_bytes());
            cd.extend_from_slice(&(payload.len() as u32).to_le_bytes());
            cd.extend_from_slice(&(data.len() as u32).to_le_bytes());
            cd.extend_from_slice(&(name_b.len() as u16).to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&ext_attr.to_le_bytes());
            cd.extend_from_slice(&local_off.to_le_bytes());
            cd.extend_from_slice(name_b);
        }
        let cd_off = out.len() as u32;
        out.extend_from_slice(&cd);
        out.extend_from_slice(&0x0605_4B50u32.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
        out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
        out.extend_from_slice(&(cd.len() as u32).to_le_bytes());
        out.extend_from_slice(&cd_off.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out
    }

    #[test]
    fn phase4_archive_list_extract_security_and_mcp_guard() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_write_archive_ops_{}_{nanos}",
            std::process::id()
        ));
        let root = base.join("InPlaceArch");
        let state = base.join("state");
        let ext_out = base.join("external_out");
        fs::create_dir_all(&root).unwrap();
        fs::create_dir_all(&state).unwrap();
        fs::create_dir_all(&ext_out).unwrap();

        let reg_attr = 0o100644u32 << 16;
        let sym_attr = 0o120777u32 << 16;
        fs::write(
            root.join("clean_pack.zip"),
            build_zip(&[
                ("readme.txt", b"Hello Trove Archive", 0, None, reg_attr),
                ("nested/sub.txt", b"Nested File", 0, None, reg_attr),
                ("preview.png", b"\x89PNG\r\n\x1a\n", 0, None, reg_attr),
            ]),
        )
        .unwrap();
        fs::write(
            root.join("malicious_zipslip.zip"),
            build_zip(&[("../escape.txt", b"ESCAPED", 0, None, reg_attr)]),
        )
        .unwrap();
        fs::write(
            root.join("malicious_symlink.zip"),
            build_zip(&[("link_passwd", b"/etc/passwd", 0, None, sym_attr)]),
        )
        .unwrap();
        let bomb_zeros = vec![0u8; 6 * 1024 * 1024];
        let bomb_deflated = deflate_zeros_raw(bomb_zeros.len());
        fs::write(
            root.join("malicious_bomb.cbz"),
            build_zip(&[("page_01.bin", &bomb_zeros, 8, Some(&bomb_deflated), reg_attr)]),
        )
        .unwrap();

        let lib = Library::open_inplace(
            &root,
            &state,
            &trove_store::InPlaceOpenOptions::default(),
        )
        .unwrap();
        let id_of = |stem: &str| -> String {
            lib.records
                .iter()
                .find(|r| r.name == stem)
                .unwrap_or_else(|| panic!("missing {stem}"))
                .id
                .clone()
        };
        let clean_id = id_of("clean_pack");
        let slip_id = id_of("malicious_zipslip");
        let sym_id = id_of("malicious_symlink");
        let bomb_id = id_of("malicious_bomb");

        // 1. archive.list read-only succeeds & returns entries
        let listed = run_action_with_lib(
            "archive.list",
            &root,
            Some(&lib),
            Some(json!({"id": clean_id}).as_object().unwrap()),
            false,
        )
        .unwrap();
        assert_eq!(listed["fileCount"].as_u64(), Some(3));
        assert_eq!(listed["previewEntry"].as_str(), Some("preview.png"));
        assert_eq!(listed["entries"].as_array().unwrap().len(), 3);

        // 2. archive.extract_entry REFUSES extracting into In-Place library root!
        let err_inplace = run_action_with_lib(
            "archive.extract_entry",
            &root,
            Some(&lib),
            Some(
                json!({
                    "id": clean_id,
                    "entry_path": "readme.txt",
                    "dest_dir": root.to_string_lossy()
                })
                .as_object()
                .unwrap(),
            ),
            false,
        );
        assert!(err_inplace.is_err());
        assert!(!root.join("readme.txt").exists());

        // 3. archive.extract_entry SUCCEEDS extracting into external dir (flat & nested)
        let ext_res = run_action_with_lib(
            "archive.extract_entry",
            &root,
            Some(&lib),
            Some(
                json!({
                    "id": clean_id,
                    "entry_path": "readme.txt",
                    "dest_dir": ext_out.to_string_lossy()
                })
                .as_object()
                .unwrap(),
            ),
            false,
        )
        .unwrap();
        assert_eq!(ext_res["bytes"].as_u64(), Some(19));
        assert_eq!(fs::read(ext_out.join("readme.txt")).unwrap(), b"Hello Trove Archive");

        let nested_res = run_action_with_lib(
            "archive.extract_entry",
            &root,
            Some(&lib),
            Some(
                json!({
                    "id": clean_id,
                    "entry_path": "nested/sub.txt",
                    "dest_dir": ext_out.to_string_lossy()
                })
                .as_object()
                .unwrap(),
            ),
            false,
        )
        .unwrap();
        assert_eq!(nested_res["bytes"].as_u64(), Some(11));
        assert_eq!(fs::read(ext_out.join("nested/sub.txt")).unwrap(), b"Nested File");

        // 4. Malicious archives MUST fail-closed (zip-slip, symlink, 6 MiB 1000x deflate bomb)
        for (aid, entry) in [
            (&slip_id, "../escape.txt"),
            (&sym_id, "link_passwd"),
            (&bomb_id, "page_01.bin"),
        ] {
            let err = run_action_with_lib(
                "archive.extract_entry",
                &root,
                Some(&lib),
                Some(
                    json!({
                        "id": aid,
                        "entry_path": entry,
                        "dest_dir": ext_out.to_string_lossy()
                    })
                    .as_object()
                    .unwrap(),
                ),
                false,
            );
            assert!(err.is_err(), "malicious {entry} must fail closed");
        }
        assert!(!base.join("escape.txt").exists());
        assert!(!ext_out.join("page_01.bin").exists());

        // 5. MCP context MUST strictly refuse archive.extract_entry (both dry_run & execute)
        for dry in [true, false] {
            let err_mcp = run_action_with_lib_ex(
                "archive.extract_entry",
                &root,
                Some(&lib),
                Some(
                    json!({
                        "id": clean_id,
                        "entry_path": "readme.txt",
                        "dest_dir": ext_out.to_string_lossy()
                    })
                    .as_object()
                    .unwrap(),
                ),
                dry,
                true,
            );
            assert!(err_mcp.is_err(), "MCP must block archive.extract_entry (dry={dry})");
        }

        // Verify zero pollution in In-Place root (still only the 4 original archive files)
        let root_files: usize = fs::read_dir(&root).unwrap().count();
        assert_eq!(root_files, 4);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn wave1_archive_extract_streaming_auto_rename_overwrite_and_multiroot_guard() {
        use crate::actions::run_action_with_lib;
        use std::time::{SystemTime, UNIX_EPOCH};

        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_arc_w1_{}_{nanos}",
            std::process::id()
        ));
        let root1 = base.join("root1");
        let root2 = base.join("root2");
        let state = base.join("state");
        let ext_out = base.join("ext_out");
        fs::create_dir_all(&root1).unwrap();
        fs::create_dir_all(&root2).unwrap();
        fs::create_dir_all(&state).unwrap();
        fs::create_dir_all(&ext_out).unwrap();

        let reg_attr = (0o100644u32) << 16;
        let zip_path = root1.join("sample.zip");
        fs::write(&zip_path, build_zip(&[("readme.txt", b"payload-v1", 0, None, reg_attr)])).unwrap();

        let mut lib = Library::open_inplace(
            &root1,
            &state,
            &trove_store::InPlaceOpenOptions::default(),
        )
        .unwrap();
        lib.in_place_roots.insert("r2".into(), root2.clone());
        assert_eq!(lib.records.len(), 1);
        let zip_id = lib.records[0].id.clone();

        // 1. Refuse extraction into secondary In-Place root2!
        let err_r2 = run_action_with_lib(
            "archive.extract_entry",
            &root1,
            Some(&lib),
            Some(
                json!({
                    "id": zip_id,
                    "entry_path": "readme.txt",
                    "dest_dir": root2.to_string_lossy()
                })
                .as_object()
                .unwrap(),
            ),
            false,
        );
        assert!(err_r2.is_err(), "must refuse extraction into secondary In-Place root");
        assert_eq!(fs::read_dir(&root2).unwrap().count(), 0);

        // 2. First extract writes readme.txt; second extract (overwrite=false default) auto-renames to readme (1).txt!
        let r1 = run_action_with_lib(
            "archive.extract_entry",
            &root1,
            Some(&lib),
            Some(
                json!({
                    "id": zip_id,
                    "entry_path": "readme.txt",
                    "dest_dir": ext_out.to_string_lossy()
                })
                .as_object()
                .unwrap(),
            ),
            false,
        )
        .unwrap();
        assert_eq!(r1["renamed"], json!(false));
        assert_eq!(fs::read(ext_out.join("readme.txt")).unwrap(), b"payload-v1");

        fs::write(ext_out.join("readme.txt"), b"do-not-clobber").unwrap();
        let r2 = run_action_with_lib(
            "archive.extract_entry",
            &root1,
            Some(&lib),
            Some(
                json!({
                    "id": zip_id,
                    "entry_path": "readme.txt",
                    "dest_dir": ext_out.to_string_lossy()
                })
                .as_object()
                .unwrap(),
            ),
            false,
        )
        .unwrap();
        assert_eq!(r2["renamed"], json!(true));
        assert_eq!(fs::read(ext_out.join("readme.txt")).unwrap(), b"do-not-clobber");
        assert_eq!(fs::read(ext_out.join("readme (1).txt")).unwrap(), b"payload-v1");

        // 3. Explicit overwrite=true replaces existing target atomically
        let r3 = run_action_with_lib(
            "archive.extract_entry",
            &root1,
            Some(&lib),
            Some(
                json!({
                    "id": zip_id,
                    "entry_path": "readme.txt",
                    "dest_dir": ext_out.to_string_lossy(),
                    "overwrite": true
                })
                .as_object()
                .unwrap(),
            ),
            false,
        )
        .unwrap();
        assert_eq!(r3["renamed"], json!(false));
        assert_eq!(fs::read(ext_out.join("readme.txt")).unwrap(), b"payload-v1");

        let _ = fs::remove_dir_all(&base);
    }
}
