//! Shared streaming ZIP / ZIP64 reader, fail-closed zip-slip & symlink validator,
//! and constant-RAM (64 KiB) extractor backed by `flate2` + `crc32fast`.
//!
//! Shared by `.eaglepack` (`eaglepack.rs`) and `.trovepack` (`trovepack.rs`).

use crc32fast::Hasher as Crc32Hasher;
use flate2::read::DeflateDecoder;
use sha2::{Digest, Sha256};
use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::Path;
use trove_core::platform::is_junk_name;

use crate::{MigrateResult, MigrationError};

pub(crate) const ZIP_LOCAL_SIG: u32 = 0x0403_4B50;
pub(crate) const ZIP_CD_SIG: u32 = 0x0201_4B50;
pub(crate) const ZIP_EOCD_SIG: u32 = 0x0605_4B50;
pub(crate) const ZIP64_EOCD_SIG: u32 = 0x0606_4B50;
pub(crate) const ZIP64_EOCD_LOC_SIG: u32 = 0x0706_4B50;
pub(crate) const ZIP64_EXTRA_ID: u16 = 0x0001;

pub(crate) const STREAM_BUF_BYTES: usize = 64 * 1024;
pub(crate) const SKIP_DIR_NAMES: &[&str] = &["__MACOSX", ".DS_Store"];

#[derive(Debug, Clone)]
pub(crate) struct ZipEntry {
    pub raw_name: String,
    pub method: u16,
    pub crc32: u32,
    pub compressed_size: u64,
    pub uncompressed_size: u64,
    pub local_header_offset: u64,
    pub is_dir: bool,
    pub is_symlink: bool,
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum PathCheck {
    Valid(Vec<String>),
    SkipJunk,
    Unsafe(String),
}

#[inline]
pub(crate) fn u16_le(b: &[u8], off: usize) -> u16 {
    u16::from_le_bytes([b[off], b[off + 1]])
}

#[inline]
pub(crate) fn u32_le(b: &[u8], off: usize) -> u32 {
    u32::from_le_bytes([b[off], b[off + 1], b[off + 2], b[off + 3]])
}

#[inline]
pub(crate) fn u64_le(b: &[u8], off: usize) -> u64 {
    u64::from_le_bytes([
        b[off],
        b[off + 1],
        b[off + 2],
        b[off + 3],
        b[off + 4],
        b[off + 5],
        b[off + 6],
        b[off + 7],
    ])
}

pub(crate) fn hex_sha256(digest: &[u8]) -> String {
    let mut s = String::with_capacity(digest.len() * 2);
    for b in digest {
        use std::fmt::Write as _;
        let _ = write!(&mut s, "{b:02x}");
    }
    s
}

/// Fail-closed archive member path validation:
/// - Rejects NUL bytes, absolute paths, Windows drive prefixes (`C:...`), and `..` traversal.
/// - Preserves legal macOS filenames containing `:` (e.g. `Shot 16:9 12:30.png`, `1:1_ratio.png`).
/// - Skips `__MACOSX`, `.DS_Store`, and platform junk files.
pub(crate) fn validate_member_path(raw: &str) -> PathCheck {
    if raw.contains('\0') {
        return PathCheck::Unsafe("NUL byte in archive entry path".into());
    }
    let norm = raw.replace('\\', "/");
    if norm.starts_with('/') {
        return PathCheck::Unsafe("absolute path not allowed".into());
    }
    let b = norm.as_bytes();
    if b.len() >= 2 && b[0].is_ascii_alphabetic() && b[1] == b':' {
        return PathCheck::Unsafe("Windows drive prefix not allowed".into());
    }
    let mut parts = Vec::new();
    let mut saw_junk = false;
    for seg in norm.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." {
            return PathCheck::Unsafe("parent directory traversal ('..') not allowed".into());
        }
        if SKIP_DIR_NAMES.contains(&seg) || is_junk_name(seg) {
            saw_junk = true;
            continue;
        }
        parts.push(seg.to_string());
    }
    if saw_junk || parts.is_empty() {
        PathCheck::SkipJunk
    } else {
        PathCheck::Valid(parts)
    }
}

/// Parse ZIP / ZIP64 Central Directory records with fail-closed encryption & symlink detection
/// (detects symlinks for both Unix `host_os == 3` and macOS Darwin `host_os == 19`).
pub(crate) fn read_zip_central_directory(
    f: &mut File,
    max_entries: usize,
    archive_label: &str,
) -> MigrateResult<Vec<ZipEntry>> {
    let file_len = f.metadata()?.len();
    if file_len < 22 {
        return Err(MigrationError::InvalidSource(format!(
            "file too small to be a valid {archive_label} ZIP archive"
        )));
    }
    let tail_len = file_len.min(65_557) as usize;
    f.seek(SeekFrom::Start(file_len - tail_len as u64))?;
    let mut tail = vec![0u8; tail_len];
    f.read_exact(&mut tail)?;

    let mut eocd_rel: Option<usize> = None;
    for i in (0..=tail_len - 22).rev() {
        if u32_le(&tail, i) == ZIP_EOCD_SIG {
            let comment_len = u16_le(&tail, i + 20) as usize;
            if i + 22 + comment_len == tail_len {
                eocd_rel = Some(i);
                break;
            }
        }
    }
    let eocd_pos = eocd_rel.ok_or_else(|| {
        MigrationError::InvalidSource(format!(
            "invalid {archive_label}: ZIP EOCD record not found"
        ))
    })?;

    let mut total_entries = u64::from(u16_le(&tail, eocd_pos + 10));
    let mut cd_size = u64::from(u32_le(&tail, eocd_pos + 12));
    let mut cd_offset = u64::from(u32_le(&tail, eocd_pos + 16));

    if (total_entries == 0xFFFF || cd_size == 0xFFFF_FFFF || cd_offset == 0xFFFF_FFFF)
        && eocd_pos >= 20
        && u32_le(&tail, eocd_pos - 20) == ZIP64_EOCD_LOC_SIG
    {
        let z64_off = u64_le(&tail, eocd_pos - 12);
        if z64_off.checked_add(56).is_some_and(|end| end <= file_len) {
            f.seek(SeekFrom::Start(z64_off))?;
            let mut z64 = [0u8; 56];
            f.read_exact(&mut z64)?;
            if u32_le(&z64, 0) == ZIP64_EOCD_SIG {
                total_entries = u64_le(&z64, 32);
                cd_size = u64_le(&z64, 40);
                cd_offset = u64_le(&z64, 48);
            }
        }
    }

    if total_entries > max_entries as u64 {
        return Err(MigrationError::InvalidSource(format!(
            "{archive_label} contains too many ZIP entries ({total_entries})"
        )));
    }
    if cd_offset.checked_add(cd_size).is_none_or(|end| end > file_len)
        || cd_size > 256 * 1024 * 1024
    {
        return Err(MigrationError::InvalidSource(format!(
            "invalid {archive_label}: central directory bounds out of range"
        )));
    }

    f.seek(SeekFrom::Start(cd_offset))?;
    let mut cd_buf = vec![0u8; cd_size as usize];
    f.read_exact(&mut cd_buf)?;

    let mut entries = Vec::with_capacity(
        (total_entries as usize)
            .min(cd_buf.len() / 46)
            .min(max_entries)
            .min(4096),
    );
    let mut cur = 0usize;
    while cur + 46 <= cd_buf.len() {
        if u32_le(&cd_buf, cur) != ZIP_CD_SIG {
            break;
        }
        if entries.len() >= max_entries {
            return Err(MigrationError::InvalidSource(format!(
                "{archive_label} central directory exceeds max ZIP entries ({max_entries})"
            )));
        }
        let ver_made_by = u16_le(&cd_buf, cur + 4);
        let flags = u16_le(&cd_buf, cur + 8);
        let method = u16_le(&cd_buf, cur + 10);
        let crc32 = u32_le(&cd_buf, cur + 16);
        let mut comp_sz = u64::from(u32_le(&cd_buf, cur + 20));
        let mut uncomp_sz = u64::from(u32_le(&cd_buf, cur + 24));
        let name_len = u16_le(&cd_buf, cur + 28) as usize;
        let extra_len = u16_le(&cd_buf, cur + 30) as usize;
        let comment_len = u16_le(&cd_buf, cur + 32) as usize;
        let ext_attr = u32_le(&cd_buf, cur + 38);
        let mut local_off = u64::from(u32_le(&cd_buf, cur + 42));

        let name_start = cur + 46;
        let name_end = name_start + name_len;
        let extra_end = name_end + extra_len;
        let next = extra_end + comment_len;
        if next > cd_buf.len() {
            return Err(MigrationError::InvalidSource(
                "truncated ZIP central directory entry".into(),
            ));
        }
        if (flags & 0x01) != 0 {
            return Err(MigrationError::InvalidSource(format!(
                "encrypted {archive_label} archives are not supported"
            )));
        }
        let raw_name = String::from_utf8_lossy(&cd_buf[name_start..name_end]).into_owned();

        if comp_sz == 0xFFFF_FFFF || uncomp_sz == 0xFFFF_FFFF || local_off == 0xFFFF_FFFF {
            let extra = &cd_buf[name_end..extra_end];
            let mut ep = 0usize;
            while ep + 4 <= extra.len() {
                let hid = u16_le(extra, ep);
                let dsz = u16_le(extra, ep + 2) as usize;
                ep += 4;
                if ep + dsz > extra.len() {
                    break;
                }
                if hid == ZIP64_EXTRA_ID {
                    let mut p = ep;
                    if uncomp_sz == 0xFFFF_FFFF && p + 8 <= ep + dsz {
                        uncomp_sz = u64_le(extra, p);
                        p += 8;
                    }
                    if comp_sz == 0xFFFF_FFFF && p + 8 <= ep + dsz {
                        comp_sz = u64_le(extra, p);
                        p += 8;
                    }
                    if local_off == 0xFFFF_FFFF && p + 8 <= ep + dsz {
                        local_off = u64_le(extra, p);
                    }
                    break;
                }
                ep += dsz;
            }
        }

        let unix_mode = (ext_attr >> 16) & 0xFFFF;
        let host_os = ver_made_by >> 8;
        let is_unix = host_os == 3 || host_os == 19; // 3 = Unix, 19 = macOS / OSX (Darwin)
        let is_symlink = is_unix && (unix_mode & 0o170_000) == 0o120_000;
        let is_dir = raw_name.ends_with('/') || raw_name.ends_with('\\');

        entries.push(ZipEntry {
            raw_name,
            method,
            crc32,
            compressed_size: comp_sz,
            uncompressed_size: uncomp_sz,
            local_header_offset: local_off,
            is_dir,
            is_symlink,
        });
        cur = next;
    }
    if total_entries > 0 && (entries.is_empty() || (total_entries == 0xFFFF && entries.len() < 0xFFFF)) {
        return Err(MigrationError::InvalidSource(format!(
            "invalid {archive_label}: central directory truncated or entry count mismatch (declared {total_entries}, parsed {})",
            entries.len()
        )));
    }
    Ok(entries)
}

fn seek_to_local_entry_data(src_file: &mut File, entry: &ZipEntry) -> MigrateResult<()> {
    src_file.seek(SeekFrom::Start(entry.local_header_offset))?;
    let mut lfh = [0u8; 30];
    src_file.read_exact(&mut lfh)?;
    if u32_le(&lfh, 0) != ZIP_LOCAL_SIG {
        return Err(MigrationError::InvalidSource(format!(
            "corrupt ZIP local file header for {}",
            entry.raw_name
        )));
    }
    let name_len = u64::from(u16_le(&lfh, 26));
    let extra_len = u64::from(u16_le(&lfh, 28));
    let data_offset = entry
        .local_header_offset
        .checked_add(30)
        .and_then(|v| v.checked_add(name_len))
        .and_then(|v| v.checked_add(extra_len))
        .ok_or_else(|| MigrationError::InvalidSource("ZIP offset overflow".into()))?;
    src_file.seek(SeekFrom::Start(data_offset))?;
    Ok(())
}

fn stream_copy_verified(
    src_file: &mut File,
    entry: &ZipEntry,
    max_single_bytes: u64,
    buf: &mut [u8],
    sink: &mut dyn Write,
    mut sha_hasher: Option<&mut Sha256>,
    verify_err_as_verification_failed: bool,
) -> MigrateResult<u64> {
    if entry.uncompressed_size > max_single_bytes {
        return Err(MigrationError::InvalidSource(format!(
            "archive entry exceeds safety size cap: {}",
            entry.raw_name
        )));
    }
    seek_to_local_entry_data(src_file, entry)?;

    let mut crc_hasher = Crc32Hasher::new();
    let mut written = 0u64;

    let mut pump = |reader: &mut dyn Read| -> MigrateResult<()> {
        loop {
            let n = reader.read(buf)?;
            if n == 0 {
                break;
            }
            written = written.saturating_add(n as u64);
            if written > entry.uncompressed_size || written > max_single_bytes {
                return Err(MigrationError::InvalidSource(format!(
                    "decompression bomb / size overflow while unpacking {}",
                    entry.raw_name
                )));
            }
            let slice = &buf[..n];
            crc_hasher.update(slice);
            if let Some(ref mut sha) = sha_hasher {
                sha.update(slice);
            }
            sink.write_all(slice)?;
        }
        Ok(())
    };

    let mut limited = src_file.take(entry.compressed_size);
    match entry.method {
        0 => pump(&mut limited)?,
        8 => {
            let mut dec = DeflateDecoder::new(&mut limited);
            pump(&mut dec).map_err(|e| match e {
                MigrationError::Io(ioe) => MigrationError::InvalidSource(format!(
                    "DEFLATE decompression failed for {}: {ioe}",
                    entry.raw_name
                )),
                other => other,
            })?;
        }
        m => {
            return Err(MigrationError::InvalidSource(format!(
                "unsupported ZIP compression method {m} for {}",
                entry.raw_name
            )));
        }
    }
    sink.flush()?;

    let mk_err = |msg: String| {
        if verify_err_as_verification_failed {
            MigrationError::VerificationFailed(msg)
        } else {
            MigrationError::InvalidSource(msg)
        }
    };
    if written != entry.uncompressed_size {
        return Err(mk_err(format!(
            "uncompressed size mismatch for {} (expected {}, got {written})",
            entry.raw_name, entry.uncompressed_size
        )));
    }
    if crc_hasher.finalize() != entry.crc32 {
        return Err(mk_err(format!("CRC-32 mismatch for {}", entry.raw_name)));
    }
    Ok(written)
}

/// Stream-extract a single ZIP entry directly to `dst_path` in 64 KiB chunks while validating
/// exact uncompressed byte limit, CRC-32, and optionally computing SHA-256 on the fly.
pub(crate) fn extract_zip_entry_streaming(
    src_file: &mut File,
    entry: &ZipEntry,
    dst_path: &Path,
    buf: &mut [u8],
    max_single_bytes: u64,
    compute_sha256: bool,
    verify_err_as_verification_failed: bool,
) -> MigrateResult<(u64, String)> {
    if let Some(parent) = dst_path.parent() {
        fs::create_dir_all(parent)?;
    }
    let mut out_file = File::create(dst_path)?;
    if compute_sha256 {
        let mut sha = Sha256::new();
        let written = stream_copy_verified(
            src_file,
            entry,
            max_single_bytes,
            buf,
            &mut out_file,
            Some(&mut sha),
            verify_err_as_verification_failed,
        )?;
        Ok((written, hex_sha256(&sha.finalize())))
    } else {
        let written = stream_copy_verified(
            src_file,
            entry,
            max_single_bytes,
            buf,
            &mut out_file,
            None,
            verify_err_as_verification_failed,
        )?;
        Ok((written, String::new()))
    }
}

/// Read a small ZIP entry (e.g. `pack.json` / `metadata.json`) into memory with a strict byte cap
/// and full CRC-32 + exact-size verification.
pub(crate) fn read_zip_entry_bytes_capped(
    src_file: &mut File,
    entry: &ZipEntry,
    max_bytes: u64,
) -> MigrateResult<Vec<u8>> {
    let cap = entry.uncompressed_size.min(max_bytes) as usize;
    let mut out = Vec::with_capacity(cap.min(256 * 1024));
    let mut buf = [0u8; 16 * 1024];
    stream_copy_verified(src_file, entry, max_bytes, &mut buf, &mut out, None, false)?;
    Ok(out)
}

/// Decompress a raw RFC 1951 DEFLATE byte slice with a strict output-size ceiling via `flate2`.
#[cfg(test)]
pub(crate) fn inflate_raw_deflate(src: &[u8], max_out: usize) -> Result<Vec<u8>, String> {
    let mut dec = DeflateDecoder::new(src).take(max_out as u64 + 1);
    let mut out = Vec::new();
    dec.read_to_end(&mut out).map_err(|e| e.to_string())?;
    if out.len() > max_out {
        return Err("DEFLATE output exceeded max_out cap".into());
    }
    Ok(out)
}
