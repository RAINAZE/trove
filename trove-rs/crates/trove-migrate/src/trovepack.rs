//! Bidirectional streaming `.trovepack` (ZIP / ZIP64) pack & unpack for `.trovelib` libraries.
//!
//! Guarantees:
//! - **True streaming I/O (64 KiB fixed buffers)**: NEVER loads entire media files or SQLite DBs
//!   into RAM when packing or unpacking.
//! - **Consistent live snapshots**: uses SQLite `VACUUM INTO` so live WAL `.trovelib` packages
//!   export cleanly without WAL/SHM corruption.
//! - **Fail-closed zip-slip & symlink protection**: validates every archive path before extracting
//!   a single byte and enforces canonical staging containment + decompression-bomb limits.
//! - **Dual integrity verification**: verifies ZIP CRC-32 + exact uncompressed byte length AND
//!   `trovepack.json` per-entry SHA-256 checksums before atomic staging commit.

use crc32fast::Hasher as Crc32Hasher;
use flate2::write::DeflateEncoder;
use flate2::Compression;
use rusqlite::{params, Connection};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Instant;
use trove_core::platform::{path_is_inside, same_path};
use trove_store::{now_ms, topo_sort_folders, Store};

use crate::clone_fs::{place_entry, FileCopyMode};
use crate::zip_io::{
    extract_zip_entry_streaming, hex_sha256, read_zip_central_directory,
    read_zip_entry_bytes_capped, validate_member_path, PathCheck, ZipEntry as ReadZipEntry,
    STREAM_BUF_BYTES, ZIP64_EOCD_LOC_SIG, ZIP64_EOCD_SIG, ZIP64_EXTRA_ID, ZIP_CD_SIG, ZIP_EOCD_SIG,
    ZIP_LOCAL_SIG,
};
use crate::{staging_path_for, MigrateResult, MigrationError, StagingGuard};

const MAX_PACK_ENTRIES: usize = 500_000;
const MAX_SINGLE_UNPACK_BYTES: u64 = 16 * 1024 * 1024 * 1024;
const MAX_TOTAL_UNPACK_BYTES: u64 = 64 * 1024 * 1024 * 1024;

static TMP_SEQ: AtomicU64 = AtomicU64::new(1);

/// Returns `true` if `path` looks like a `.trovepack` archive file.
pub fn is_trovepack_file(path: &Path) -> bool {
    if !path.is_file() {
        return false;
    }
    if let Some(ext) = path.extension().and_then(|s| s.to_str()) {
        if ext.eq_ignore_ascii_case("trovepack") {
            return true;
        }
    }
    false
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PackEntryManifest {
    pub path: String,
    pub size: u64,
    pub sha256: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrovePackManifest {
    pub format: String,
    pub version: u32,
    pub created_at_ms: i64,
    pub library_id: String,
    pub library_name: String,
    pub subset: bool,
    pub item_count: usize,
    pub folder_count: usize,
    pub entries: Vec<PackEntryManifest>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrovePackOptions {
    /// Optional subset of item IDs to pack (None = pack entire library).
    #[serde(default)]
    pub item_ids: Option<Vec<String>>,
    /// Optional folder ID (recursive subtree) to pack.
    #[serde(default)]
    pub folder_id: Option<String>,
    /// Compress media files with DEFLATE (default `false` stores media for max speed).
    #[serde(default)]
    pub compress_media: bool,
    #[serde(default)]
    pub dry_run: bool,
    /// When `true`, exclude all Private Vault folders, descendant assets, and `attachments/vault/`
    /// (enforced by default in CLI `--privacy-safe` fail-closed mode).
    #[serde(default)]
    pub exclude_vault: bool,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrovePackReport {
    pub ok: bool,
    pub dry_run: bool,
    pub src_path: String,
    pub dst_path: String,
    pub library_id: String,
    pub library_name: String,
    pub subset: bool,
    pub item_count: usize,
    pub folder_count: usize,
    pub entry_count: usize,
    pub raw_bytes: u64,
    pub archive_bytes: u64,
    pub elapsed_ms: u64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TroveUnpackOptions {
    /// If `true` and `dst_trovelib` already exists, merge items into existing `.trovelib`.
    #[serde(default)]
    pub merge_into_existing: bool,
    #[serde(default)]
    pub dry_run: bool,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TroveUnpackReport {
    pub ok: bool,
    pub dry_run: bool,
    pub src_path: String,
    pub dst_path: String,
    pub library_id: String,
    pub library_name: String,
    pub created_new_library: bool,
    pub item_count: usize,
    pub folder_count: usize,
    pub files_extracted: usize,
    pub sha256_verified: usize,
    pub total_bytes: u64,
    pub elapsed_ms: u64,
}

// ============================================================================
// Pure-Rust Streaming ZIP / ZIP64 Writer (64 KiB fixed memory footprint)
// ============================================================================

struct ZipCdEntry {
    name_bytes: Vec<u8>,
    method: u16,
    crc32: u32,
    compressed_size: u64,
    uncompressed_size: u64,
    local_header_offset: u64,
}

pub(crate) struct StreamingZipWriter {
    file: File,
    entries: Vec<ZipCdEntry>,
    buf: Vec<u8>,
}

impl StreamingZipWriter {
    pub fn create(path: &Path) -> io::Result<Self> {
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent)?;
            }
        }
        let file = File::create(path)?;
        Ok(Self {
            file,
            entries: Vec::new(),
            buf: vec![0u8; STREAM_BUF_BYTES],
        })
    }

    pub fn add_bytes(
        &mut self,
        archive_name: &str,
        data: &[u8],
        compress: bool,
    ) -> MigrateResult<PackEntryManifest> {
        let mut cursor = io::Cursor::new(data);
        self.add_reader_stream(archive_name, &mut cursor, compress)
    }

    pub fn add_file_stream(
        &mut self,
        archive_name: &str,
        src_path: &Path,
        compress: bool,
    ) -> MigrateResult<PackEntryManifest> {
        if trove_store::is_cloud_evicted_path(src_path) {
            return Err(MigrationError::InvalidSource(format!(
                "refusing to pack cloud-evicted (dataless) file without local hydration: {}",
                src_path.display()
            )));
        }
        let mut f = File::open(src_path)?;
        self.add_reader_stream(archive_name, &mut f, compress)
    }

    fn add_reader_stream<R: Read>(
        &mut self,
        archive_name: &str,
        reader: &mut R,
        compress: bool,
    ) -> MigrateResult<PackEntryManifest> {
        let norm_name = archive_name.replace('\\', "/");
        let name_bytes = norm_name.as_bytes().to_vec();
        if name_bytes.len() > u16::MAX as usize {
            return Err(MigrationError::Other(format!(
                "ZIP entry name too long: {norm_name}"
            )));
        }

        let local_offset = self.file.stream_position()?;
        let method: u16 = if compress { 8 } else { 0 };
        let flags: u16 = 0x0800; // UTF-8 filename flag

        // Always reserve 20-byte ZIP64 extra field in Local File Header so patching large >4GiB
        // files works in constant O(1) seek with zero data shifting.
        let mut lfh = [0u8; 30];
        lfh[0..4].copy_from_slice(&ZIP_LOCAL_SIG.to_le_bytes());
        lfh[4..6].copy_from_slice(&45u16.to_le_bytes()); // version needed 4.5 (ZIP64)
        lfh[6..8].copy_from_slice(&flags.to_le_bytes());
        lfh[8..10].copy_from_slice(&method.to_le_bytes());
        lfh[26..28].copy_from_slice(&(name_bytes.len() as u16).to_le_bytes());
        lfh[28..30].copy_from_slice(&20u16.to_le_bytes()); // ZIP64 extra len = 20

        self.file.write_all(&lfh)?;
        self.file.write_all(&name_bytes)?;
        let z64_extra_pos = self.file.stream_position()?;
        let mut z64_placeholder = [0u8; 20];
        z64_placeholder[0..2].copy_from_slice(&ZIP64_EXTRA_ID.to_le_bytes());
        z64_placeholder[2..4].copy_from_slice(&16u16.to_le_bytes());
        self.file.write_all(&z64_placeholder)?;

        let data_start = self.file.stream_position()?;
        let mut crc_hasher = Crc32Hasher::new();
        let mut sha_hasher = Sha256::new();
        let mut uncomp_bytes = 0u64;

        if compress {
            let mut encoder = DeflateEncoder::new(&mut self.file, Compression::fast());
            loop {
                let n = reader.read(&mut self.buf)?;
                if n == 0 {
                    break;
                }
                let slice = &self.buf[..n];
                crc_hasher.update(slice);
                sha_hasher.update(slice);
                uncomp_bytes = uncomp_bytes.saturating_add(n as u64);
                encoder.write_all(slice)?;
            }
            encoder.finish()?;
        } else {
            loop {
                let n = reader.read(&mut self.buf)?;
                if n == 0 {
                    break;
                }
                let slice = &self.buf[..n];
                crc_hasher.update(slice);
                sha_hasher.update(slice);
                uncomp_bytes = uncomp_bytes.saturating_add(n as u64);
                self.file.write_all(slice)?;
            }
        }

        let data_end = self.file.stream_position()?;
        let comp_bytes = data_end.saturating_sub(data_start);
        let crc32 = crc_hasher.finalize();
        let sha_hex = hex_sha256(&sha_hasher.finalize());

        // Patch CRC32, compressed size, uncompressed size into Local File Header & ZIP64 extra.
        let lfh_comp32 = if comp_bytes >= 0xFFFF_FFFF {
            0xFFFF_FFFFu32
        } else {
            comp_bytes as u32
        };
        let lfh_uncomp32 = if uncomp_bytes >= 0xFFFF_FFFF {
            0xFFFF_FFFFu32
        } else {
            uncomp_bytes as u32
        };
        let mut patch = [0u8; 12];
        patch[0..4].copy_from_slice(&crc32.to_le_bytes());
        patch[4..8].copy_from_slice(&lfh_comp32.to_le_bytes());
        patch[8..12].copy_from_slice(&lfh_uncomp32.to_le_bytes());
        self.file.seek(SeekFrom::Start(local_offset + 14))?;
        self.file.write_all(&patch)?;

        let mut z64_patch = [0u8; 16];
        z64_patch[0..8].copy_from_slice(&uncomp_bytes.to_le_bytes());
        z64_patch[8..16].copy_from_slice(&comp_bytes.to_le_bytes());
        self.file.seek(SeekFrom::Start(z64_extra_pos + 4))?;
        self.file.write_all(&z64_patch)?;
        self.file.seek(SeekFrom::Start(data_end))?;

        self.entries.push(ZipCdEntry {
            name_bytes,
            method,
            crc32,
            compressed_size: comp_bytes,
            uncompressed_size: uncomp_bytes,
            local_header_offset: local_offset,
        });

        Ok(PackEntryManifest {
            path: norm_name,
            size: uncomp_bytes,
            sha256: sha_hex,
        })
    }

    pub fn finish(mut self) -> MigrateResult<u64> {
        let cd_offset = self.file.stream_position()?;
        let mut need_zip64_eocd = self.entries.len() >= 0xFFFF || cd_offset >= 0xFFFF_FFFF;

        for e in &self.entries {
            let need_z64_uncomp = e.uncompressed_size >= 0xFFFF_FFFF;
            let need_z64_comp = e.compressed_size >= 0xFFFF_FFFF;
            let need_z64_off = e.local_header_offset >= 0xFFFF_FFFF;
            let mut z64_payload = Vec::new();
            if need_z64_uncomp {
                z64_payload.extend_from_slice(&e.uncompressed_size.to_le_bytes());
            }
            if need_z64_comp {
                z64_payload.extend_from_slice(&e.compressed_size.to_le_bytes());
            }
            if need_z64_off {
                z64_payload.extend_from_slice(&e.local_header_offset.to_le_bytes());
            }
            let mut extra = Vec::new();
            if !z64_payload.is_empty() {
                need_zip64_eocd = true;
                extra.extend_from_slice(&ZIP64_EXTRA_ID.to_le_bytes());
                extra.extend_from_slice(&(z64_payload.len() as u16).to_le_bytes());
                extra.extend_from_slice(&z64_payload);
            }

            let mut cd = [0u8; 46];
            cd[0..4].copy_from_slice(&ZIP_CD_SIG.to_le_bytes());
            cd[4..6].copy_from_slice(&((3u16 << 8) | 45u16).to_le_bytes()); // UNIX, v4.5
            cd[6..8].copy_from_slice(&45u16.to_le_bytes());
            cd[8..10].copy_from_slice(&0x0800u16.to_le_bytes()); // UTF-8
            cd[10..12].copy_from_slice(&e.method.to_le_bytes());
            cd[16..20].copy_from_slice(&e.crc32.to_le_bytes());
            cd[20..24].copy_from_slice(
                &(if need_z64_comp { 0xFFFF_FFFFu32 } else { e.compressed_size as u32 })
                    .to_le_bytes(),
            );
            cd[24..28].copy_from_slice(
                &(if need_z64_uncomp { 0xFFFF_FFFFu32 } else { e.uncompressed_size as u32 })
                    .to_le_bytes(),
            );
            cd[28..30].copy_from_slice(&(e.name_bytes.len() as u16).to_le_bytes());
            cd[30..32].copy_from_slice(&(extra.len() as u16).to_le_bytes());
            // Regular file mode 0o100644 in upper 16 bits of external attributes
            cd[38..42].copy_from_slice(&(0o100644u32 << 16).to_le_bytes());
            cd[42..46].copy_from_slice(
                &(if need_z64_off { 0xFFFF_FFFFu32 } else { e.local_header_offset as u32 })
                    .to_le_bytes(),
            );
            self.file.write_all(&cd)?;
            self.file.write_all(&e.name_bytes)?;
            if !extra.is_empty() {
                self.file.write_all(&extra)?;
            }
        }

        let cd_end = self.file.stream_position()?;
        let cd_size = cd_end.saturating_sub(cd_offset);
        if cd_size >= 0xFFFF_FFFF {
            need_zip64_eocd = true;
        }

        if need_zip64_eocd {
            let z64_eocd_offset = self.file.stream_position()?;
            let mut z64 = [0u8; 56];
            z64[0..4].copy_from_slice(&ZIP64_EOCD_SIG.to_le_bytes());
            z64[4..12].copy_from_slice(&44u64.to_le_bytes());
            z64[12..14].copy_from_slice(&45u16.to_le_bytes());
            z64[14..16].copy_from_slice(&45u16.to_le_bytes());
            z64[24..32].copy_from_slice(&(self.entries.len() as u64).to_le_bytes());
            z64[32..40].copy_from_slice(&(self.entries.len() as u64).to_le_bytes());
            z64[40..48].copy_from_slice(&cd_size.to_le_bytes());
            z64[48..56].copy_from_slice(&cd_offset.to_le_bytes());
            self.file.write_all(&z64)?;

            let mut loc = [0u8; 20];
            loc[0..4].copy_from_slice(&ZIP64_EOCD_LOC_SIG.to_le_bytes());
            loc[8..16].copy_from_slice(&z64_eocd_offset.to_le_bytes());
            loc[16..20].copy_from_slice(&1u32.to_le_bytes());
            self.file.write_all(&loc)?;
        }

        let mut eocd = [0u8; 22];
        eocd[0..4].copy_from_slice(&ZIP_EOCD_SIG.to_le_bytes());
        let cnt16 = if self.entries.len() >= 0xFFFF {
            0xFFFFu16
        } else {
            self.entries.len() as u16
        };
        eocd[8..10].copy_from_slice(&cnt16.to_le_bytes());
        eocd[10..12].copy_from_slice(&cnt16.to_le_bytes());
        eocd[12..16].copy_from_slice(
            &(if cd_size >= 0xFFFF_FFFF { 0xFFFF_FFFFu32 } else { cd_size as u32 }).to_le_bytes(),
        );
        eocd[16..20].copy_from_slice(
            &(if cd_offset >= 0xFFFF_FFFF { 0xFFFF_FFFFu32 } else { cd_offset as u32 })
                .to_le_bytes(),
        );
        self.file.write_all(&eocd)?;
        self.file.flush()?;
        let final_len = self.file.stream_position()?;
        Ok(final_len)
    }
}

// ============================================================================
// Pack `.trovelib` → `.trovepack` (Streaming)
// ============================================================================

fn collect_folder_subtree(conn: &Connection, root_fid: &str) -> MigrateResult<HashSet<String>> {
    let mut children: HashMap<String, Vec<String>> = HashMap::new();
    let mut all_ids: HashSet<String> = HashSet::new();
    let mut stmt = conn.prepare("SELECT id, parent_id FROM folders")?;
    let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, Option<String>>(1)?)))?;
    for row in rows {
        let (id, pid) = row?;
        all_ids.insert(id.clone());
        if let Some(p) = pid {
            children.entry(p).or_default().push(id);
        }
    }
    if !all_ids.contains(root_fid) {
        return Err(MigrationError::InvalidSource(format!(
            "folder not found in library: {root_fid}"
        )));
    }
    let mut out = HashSet::new();
    let mut stack = vec![root_fid.to_string()];
    while let Some(cur) = stack.pop() {
        if out.insert(cur.clone()) {
            if let Some(ch) = children.get(&cur) {
                stack.extend(ch.iter().cloned());
            }
        }
    }
    Ok(out)
}

/// Strict `workflow_kv` section allowlist permitted in subset `.trovepack` exports.
/// Every private/machine-local section (e.g. `vault_folders`, `collected_source_urls`,
/// `shelf`, `apple_photos`, `font_activated`) is stripped, and allowed per-asset sections
/// are further restricted to keys belonging to exported asset IDs.
const SUBSET_WORKFLOW_KV_ALLOWED_SECTIONS: &[&str] = &["video_bookmarks", "watch_stats"];

fn sqlite_table_exists(conn: &Connection, name: &str) -> rusqlite::Result<bool> {
    let cnt: i64 = conn.query_row(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?1",
        params![name],
        |r| r.get(0),
    )?;
    Ok(cnt > 0)
}

fn prune_snapshot_to_subset(
    snap_path: &Path,
    keep_item_ids: &HashSet<String>,
) -> MigrateResult<(usize, usize)> {
    let conn = Connection::open(snap_path)?;
    conn.execute_batch("PRAGMA foreign_keys = ON;")?;
    let tx = conn.unchecked_transaction()?;

    // 1. Delete non-subset assets (ON DELETE CASCADE cleans asset_* child rows, stack_members,
    //    and stacks whose lead_asset_id was pruned).
    {
        let mut all_ids = Vec::new();
        {
            let mut stmt = tx.prepare("SELECT id FROM assets")?;
            let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
            for r in rows {
                all_ids.push(r?);
            }
        }
        let mut del = tx.prepare("DELETE FROM assets WHERE id = ?1")?;
        for aid in all_ids {
            if !keep_item_ids.contains(&aid) {
                del.execute(params![aid])?;
            }
        }
    }

    // 2. Prune stacks with < 2 remaining members so partial/empty stacks do not leak metadata.
    if sqlite_table_exists(&tx, "stacks")? && sqlite_table_exists(&tx, "stack_members")? {
        tx.execute(
            "DELETE FROM stacks
             WHERE (SELECT COUNT(*) FROM stack_members sm WHERE sm.stack_id = stacks.id) < 2",
            [],
        )?;
    }

    // 3. Folder closure: keep ONLY folders referenced by exported assets + their ancestor chain
    //    so private/vault/unrelated folders never leak into subset `.trovepack`.
    let mut kept_folders: HashSet<String> = HashSet::new();
    {
        let mut parent_of: HashMap<String, Option<String>> = HashMap::new();
        {
            let mut stmt = tx.prepare("SELECT id, parent_id FROM folders")?;
            let rows =
                stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, Option<String>>(1)?)))?;
            for r in rows {
                let (fid, pid) = r?;
                parent_of.insert(fid, pid);
            }
        }
        {
            let mut stmt = tx.prepare("SELECT DISTINCT folder_id FROM asset_folders")?;
            let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
            for r in rows {
                let mut cur = Some(r?);
                let mut depth = 0usize;
                while let Some(fid) = cur {
                    if depth >= 64 || !kept_folders.insert(fid.clone()) {
                        break;
                    }
                    cur = parent_of.get(&fid).cloned().flatten();
                    depth += 1;
                }
            }
        }
        let mut del_folder = tx.prepare("DELETE FROM folders WHERE id = ?1")?;
        for fid in parent_of.keys() {
            if !kept_folders.contains(fid) {
                del_folder.execute(params![fid])?;
            }
        }
    }

    // Prune `exclusive_folder_groups` to kept folders (drop groups with < 2 kept folders).
    if sqlite_table_exists(&tx, "exclusive_folder_groups")? {
        let mut groups: Vec<(String, String)> = Vec::new();
        {
            let mut stmt = tx.prepare("SELECT id, folder_ids_json FROM exclusive_folder_groups")?;
            let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
            for r in rows {
                groups.push(r?);
            }
        }
        let mut del_grp = tx.prepare("DELETE FROM exclusive_folder_groups WHERE id = ?1")?;
        let mut upd_grp = tx.prepare(
            "UPDATE exclusive_folder_groups SET folder_ids_json = ?1 WHERE id = ?2",
        )?;
        for (gid, raw_json) in groups {
            let filtered: Vec<String> = serde_json::from_str::<Vec<String>>(&raw_json)
                .unwrap_or_default()
                .into_iter()
                .filter(|fid| kept_folders.contains(fid))
                .collect();
            if filtered.len() < 2 {
                del_grp.execute(params![gid])?;
            } else if let Ok(next_json) = serde_json::to_string(&filtered) {
                upd_grp.execute(params![next_json, gid])?;
            }
        }
    }

    // 4. Tags closure: keep ONLY tags attached to exported assets (+ non-empty tag groups/synonyms/parents).
    tx.execute(
        "DELETE FROM tags WHERE id NOT IN (SELECT DISTINCT tag_id FROM asset_tags)",
        [],
    )?;
    if sqlite_table_exists(&tx, "tag_group_members")? {
        tx.execute(
            "DELETE FROM tag_group_members WHERE tag_name_lower NOT IN (SELECT name_lower FROM tags)",
            [],
        )?;
        if sqlite_table_exists(&tx, "tag_groups")? {
            tx.execute(
                "DELETE FROM tag_groups WHERE id NOT IN (SELECT DISTINCT group_id FROM tag_group_members)",
                [],
            )?;
        }
    } else if sqlite_table_exists(&tx, "tag_groups")? {
        tx.execute("DELETE FROM tag_groups", [])?;
    }
    if sqlite_table_exists(&tx, "tag_synonyms")? {
        tx.execute(
            "DELETE FROM tag_synonyms WHERE lower(canonical) NOT IN (SELECT name_lower FROM tags)",
            [],
        )?;
    }
    if sqlite_table_exists(&tx, "tag_parents")? {
        tx.execute(
            "DELETE FROM tag_parents
             WHERE child_lower NOT IN (SELECT name_lower FROM tags)
                OR lower(parent_canonical) NOT IN (SELECT name_lower FROM tags)",
            [],
        )?;
    }

    // 5. Moodboards & nodes closure (note `moodboard_nodes.asset_id` has no FK cascade).
    if sqlite_table_exists(&tx, "moodboard_nodes")? {
        tx.execute(
            "DELETE FROM moodboard_nodes
             WHERE asset_id != '' AND asset_id NOT IN (SELECT id FROM assets)",
            [],
        )?;
        if sqlite_table_exists(&tx, "moodboards")? {
            tx.execute(
                "DELETE FROM moodboards
                 WHERE id NOT IN (
                     SELECT DISTINCT board_id FROM moodboard_nodes
                     WHERE asset_id != '' AND asset_id IN (SELECT id FROM assets)
                 )",
                [],
            )?;
        }
    } else if sqlite_table_exists(&tx, "moodboards")? {
        tx.execute("DELETE FROM moodboards", [])?;
    }

    // 6. People closure: keep ONLY people linked to exported assets.
    if sqlite_table_exists(&tx, "people")? && sqlite_table_exists(&tx, "asset_people")? {
        tx.execute(
            "DELETE FROM people WHERE id NOT IN (SELECT DISTINCT person_id FROM asset_people)",
            [],
        )?;
    }

    // 7. Library-wide / history / privacy tables: strip non-subset rules, undo snapshots, and
    //    apply strict allowlist on `workflow_kv` (ZERO leakage of `vault_folders`, etc.).
    if sqlite_table_exists(&tx, "dup_ignore_pairs")? {
        tx.execute(
            "DELETE FROM dup_ignore_pairs
             WHERE asset_a NOT IN (SELECT id FROM assets)
                OR asset_b NOT IN (SELECT id FROM assets)",
            [],
        )?;
    }
    for clear_tbl in [
        "undo_log",
        "smart_folders",
        "saved_filters",
        "auto_triage_rules",
        "bundle_suppressions",
        "sync_tombstones",
    ] {
        if sqlite_table_exists(&tx, clear_tbl)? {
            tx.execute(&format!("DELETE FROM {clear_tbl}"), [])?;
        }
    }
    if sqlite_table_exists(&tx, "visual_trails")? && sqlite_table_exists(&tx, "trail_steps")? {
        tx.execute(
            "DELETE FROM visual_trails
             WHERE id NOT IN (SELECT DISTINCT trail_id FROM trail_steps)",
            [],
        )?;
    }
    if sqlite_table_exists(&tx, "workflow_kv")? {
        let mut all_kv: Vec<(String, String)> = Vec::new();
        {
            let mut stmt = tx.prepare("SELECT section, key FROM workflow_kv")?;
            let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
            for r in rows {
                all_kv.push(r?);
            }
        }
        let mut del_kv = tx.prepare("DELETE FROM workflow_kv WHERE section = ?1 AND key = ?2")?;
        for (sec, key) in all_kv {
            let allowed = SUBSET_WORKFLOW_KV_ALLOWED_SECTIONS.contains(&sec.as_str())
                && keep_item_ids.contains(&key);
            if !allowed {
                del_kv.execute(params![sec, key])?;
            }
        }
    }

    // 8. Prune FTS5 index (if enabled) so deleted private asset tokens never linger in `fts_assets`.
    if sqlite_table_exists(&tx, "fts_assets")? {
        tx.execute(
            "DELETE FROM fts_assets WHERE asset_id NOT IN (SELECT id FROM assets)",
            [],
        )?;
    }

    let item_count: i64 = tx.query_row("SELECT COUNT(*) FROM assets", [], |r| r.get(0))?;
    let folder_count: i64 = tx.query_row("SELECT COUNT(*) FROM folders", [], |r| r.get(0))?;
    tx.commit()?;
    conn.execute_batch("VACUUM;")?;
    Ok((item_count.max(0) as usize, folder_count.max(0) as usize))
}

/// Returns `true` for ephemeral iCloud soft-lease files under `attachments/sync-leases/`
/// that must never be packed into or restored from portable `.trovepack` archives.
pub(crate) fn is_ephemeral_sync_lease_rel(rel: &str) -> bool {
    let norm = rel.replace('\\', "/");
    let trimmed = norm.trim_start_matches('/');
    trimmed == "attachments/sync-leases" || trimmed.starts_with("attachments/sync-leases/")
}

/// Returns `true` for reserved Private Vault attachments under `attachments/vault/`
/// that must never be leaked into subset or privacy-safe `.trovepack` archives.
pub(crate) fn is_vault_attachment_rel(rel: &str) -> bool {
    let norm = rel.replace('\\', "/");
    let trimmed = norm.trim_start_matches('/');
    trimmed == "attachments/vault" || trimmed.starts_with("attachments/vault/")
}

/// Read `workflow_kv(section='vault_folders', key IN ('default', 'list'))` and expand all descendant folder IDs.
fn collect_effective_vault_folder_ids(conn: &Connection) -> HashSet<String> {
    let mut roots: Vec<String> = Vec::new();
    if let Ok(mut stmt) = conn.prepare(
        "SELECT value_json FROM workflow_kv WHERE section = 'vault_folders' AND key IN ('default', 'list')",
    ) {
        if let Ok(rows) = stmt.query_map([], |r| r.get::<_, String>(0)) {
            for raw in rows.flatten() {
                if let Ok(parsed) = serde_json::from_str::<Vec<String>>(&raw) {
                    roots.extend(parsed);
                }
            }
        }
    }
    if roots.is_empty() {
        return HashSet::new();
    }
    let mut children: HashMap<String, Vec<String>> = HashMap::new();
    if let Ok(mut stmt) = conn.prepare("SELECT id, parent_id FROM folders") {
        if let Ok(rows) =
            stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, Option<String>>(1)?)))
        {
            for r in rows.flatten() {
                if let Some(pid) = r.1 {
                    children.entry(pid).or_default().push(r.0);
                }
            }
        }
    }
    let mut out = HashSet::new();
    let mut stack = roots;
    while let Some(cur) = stack.pop() {
        if cur.is_empty() || !out.insert(cur.clone()) {
            continue;
        }
        if let Some(ch) = children.get(&cur) {
            stack.extend(ch.iter().cloned());
        }
    }
    out
}

/// Stream-pack a `.trovelib` library (or filtered subset) into a `.trovepack` archive.
pub fn pack_trovelib_to_trovepack(
    src_trovelib: &Path,
    dst_pack: &Path,
    opts: TrovePackOptions,
) -> MigrateResult<TrovePackReport> {
    let started = Instant::now();
    let manifest_path = src_trovelib.join("manifest.json");
    let catalog_path = src_trovelib.join("catalog.sqlite");
    if trove_store::is_cloud_evicted_path(&manifest_path)
        || trove_store::is_cloud_evicted_path(&catalog_path)
    {
        return Err(MigrationError::InvalidSource(format!(
            "cannot pack cloud-evicted (dataless) .trovelib catalog before local hydration: {}",
            src_trovelib.display()
        )));
    }
    if !src_trovelib.is_dir() || !manifest_path.is_file() || !catalog_path.is_file() {
        return Err(MigrationError::InvalidSource(format!(
            "not a valid .trovelib package: {}",
            src_trovelib.display()
        )));
    }
    if dst_pack.as_os_str().is_empty() {
        return Err(MigrationError::InvalidDestination(
            "destination .trovepack path cannot be empty".into(),
        ));
    }
    if same_path(src_trovelib, dst_pack) || path_is_inside(dst_pack, src_trovelib) {
        return Err(MigrationError::InvalidDestination(
            "destination .trovepack cannot be placed inside source .trovelib".into(),
        ));
    }

    let store = Store::open_managed(src_trovelib)?;
    let library_id = store.library_id().to_string();
    let library_name = store.name().to_string();

    // Resolve optional subset filter (and Private Vault isolation when `opts.exclude_vault`)
    let vault_fids: HashSet<String> = if opts.exclude_vault {
        collect_effective_vault_folder_ids(store.conn())
    } else {
        HashSet::new()
    };
    let mut keep_ids: Option<HashSet<String>> = None;
    if let Some(ref fid) = opts.folder_id.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        if vault_fids.contains(*fid) {
            return Err(MigrationError::InvalidSource(format!(
                "folder is protected by Private Vault: {fid}"
            )));
        }
        let fset = collect_folder_subtree(store.conn(), fid)?;
        let mut s = HashSet::new();
        let mut stmt = store.conn().prepare("SELECT asset_id, folder_id FROM asset_folders")?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            let aid: String = r.get(0)?;
            let f: String = r.get(1)?;
            if fset.contains(&f) {
                s.insert(aid);
            }
        }
        keep_ids = Some(s);
    }
    if let Some(ref ids) = opts.item_ids {
        let req: HashSet<String> = ids.iter().map(|s| s.trim().to_string()).filter(|s| !s.is_empty()).collect();
        keep_ids = Some(match keep_ids {
            Some(prev) => prev.intersection(&req).cloned().collect(),
            None => req,
        });
    }
    if !vault_fids.is_empty() {
        let mut vault_assets: HashSet<String> = HashSet::new();
        let mut stmt = store.conn().prepare("SELECT asset_id, folder_id FROM asset_folders")?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            let aid: String = r.get(0)?;
            let f: String = r.get(1)?;
            if vault_fids.contains(&f) {
                vault_assets.insert(aid);
            }
        }
        let mut non_vault_ids: HashSet<String> = HashSet::new();
        let mut astmt = store.conn().prepare("SELECT id FROM assets")?;
        let mut arows = astmt.query([])?;
        while let Some(r) = arows.next()? {
            let aid: String = r.get(0)?;
            if !vault_assets.contains(&aid) {
                non_vault_ids.insert(aid);
            }
        }
        keep_ids = Some(match keep_ids {
            Some(prev) => prev.intersection(&non_vault_ids).cloned().collect(),
            None => non_vault_ids,
        });
    }
    let is_subset = keep_ids.is_some();

    // Collect media & attachment relative paths referenced by assets + compound members to pack,
    // enforcing a fail-closed `is_cloud_evicted_path` gate to prevent iCloud download storms.
    let mut media_files: Vec<(String, PathBuf)> = Vec::new();
    let mut seen_media_rels: HashSet<String> = HashSet::new();
    let mut attachment_files: Vec<(String, PathBuf)> = Vec::new();
    let mut evicted_files: Vec<String> = Vec::new();
    let mut item_count = 0usize;
    {
        let mut stmt = store
            .conn()
            .prepare("SELECT id, root_id, rel_path, thumb_rel_path FROM assets ORDER BY id ASC")?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            let id: String = r.get(0)?;
            if let Some(ref keep) = keep_ids {
                if !keep.contains(&id) {
                    continue;
                }
            }
            item_count += 1;
            let root_id: String = r.get(1)?;
            let rel: String = r.get(2)?;
            if root_id != "virtual" && !rel.trim().is_empty() {
                let norm = format!("media/{}", rel.replace('\\', "/"));
                let media_abs = src_trovelib.join("media").join(&rel);
                if trove_store::is_cloud_evicted_path(&media_abs) {
                    if evicted_files.len() < 16 {
                        evicted_files.push(norm);
                    }
                } else if media_abs.is_file() && seen_media_rels.insert(norm.clone()) {
                    media_files.push((norm, media_abs));
                }
            }
            let thumb_rel: Option<String> = r.get(3)?;
            if let Some(tr) = thumb_rel.filter(|s| !s.is_empty()) {
                let norm_tr = tr.replace('\\', "/");
                if !is_ephemeral_sync_lease_rel(&norm_tr)
                    && !((is_subset || opts.exclude_vault) && is_vault_attachment_rel(&norm_tr))
                {
                    let thumb_abs = if norm_tr.starts_with(trove_store::STATE_ATTACHMENTS_PREFIX) {
                        trove_store::resolve_state_attachment_path(store.db_path(), &norm_tr)
                    } else {
                        Some(src_trovelib.join(&tr))
                    };
                    if let Some(ta) = thumb_abs {
                        if trove_store::is_cloud_evicted_path(&ta) {
                            if evicted_files.len() < 16 {
                                evicted_files.push(norm_tr);
                            }
                        } else if ta.is_file() {
                            attachment_files.push((norm_tr, ta));
                        }
                    }
                }
            }
            // Include non-primary companion members of Compound assets
            if let Ok(members) = store.load_asset_members(&id) {
                for mem in members {
                    if mem.is_missing || mem.rel_path.trim().is_empty() {
                        continue;
                    }
                    let m_norm = format!("media/{}", mem.rel_path.replace('\\', "/"));
                    let m_abs = src_trovelib.join("media").join(&mem.rel_path);
                    if trove_store::is_cloud_evicted_path(&m_abs) {
                        if evicted_files.len() < 16 {
                            evicted_files.push(m_norm);
                        }
                    } else if m_abs.is_file() && seen_media_rels.insert(m_norm.clone()) {
                        media_files.push((m_norm, m_abs));
                    }
                }
            }
        }
    }
    if !evicted_files.is_empty() {
        return Err(MigrationError::InvalidSource(format!(
            "refusing to pack .trovepack: {} file(s) are cloud-evicted (dataless) and must be hydrated locally first (e.g. {})",
            evicted_files.len(),
            evicted_files.iter().take(3).cloned().collect::<Vec<_>>().join(", ")
        )));
    }
    let mut folder_count: usize = store
        .conn()
        .query_row("SELECT COUNT(*) FROM folders", [], |r| r.get::<_, i64>(0))?
        .max(0) as usize;

    if opts.dry_run {
        let mut raw_bytes = fs::metadata(src_trovelib.join("manifest.json")).map(|m| m.len()).unwrap_or(0)
            + fs::metadata(src_trovelib.join("catalog.sqlite")).map(|m| m.len()).unwrap_or(0);
        for (_, p) in media_files.iter().chain(attachment_files.iter()) {
            raw_bytes = raw_bytes.saturating_add(fs::metadata(p).map(|m| m.len()).unwrap_or(0));
        }
        return Ok(TrovePackReport {
            ok: true,
            dry_run: true,
            src_path: src_trovelib.to_string_lossy().into_owned(),
            dst_path: dst_pack.to_string_lossy().into_owned(),
            library_id,
            library_name,
            subset: is_subset,
            item_count,
            folder_count,
            entry_count: media_files.len() + attachment_files.len() + 3,
            raw_bytes,
            archive_bytes: 0,
            elapsed_ms: started.elapsed().as_millis() as u64,
        });
    }

    // Create consistent WAL-safe SQLite snapshot via `VACUUM INTO` in temp dir
    let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp_dir = std::env::temp_dir().join(format!("trove_pack_snap_{}_{seq}", std::process::id()));
    let _ = fs::remove_dir_all(&tmp_dir);
    fs::create_dir_all(&tmp_dir)?;
    let _tmp_guard = StagingGuard::new(tmp_dir.clone());
    let snap_sqlite = tmp_dir.join("catalog.sqlite");
    store.create_snapshot_vacuum_into(&snap_sqlite)?;
    drop(store);

    if let Some(ref keep) = keep_ids {
        let (ic, fc) = prune_snapshot_to_subset(&snap_sqlite, keep)?;
        item_count = ic;
        folder_count = fc;
    }

    let tmp_pack_path = {
        let mut os = dst_pack.as_os_str().to_os_string();
        os.push(format!(".packing.{seq}"));
        PathBuf::from(os)
    };
    let mut writer = StreamingZipWriter::create(&tmp_pack_path)?;
    let mut manifest_entries: Vec<PackEntryManifest> =
        Vec::with_capacity(media_files.len() + attachment_files.len() + 4);
    let mut raw_bytes = 0u64;

    let write_res: MigrateResult<u64> = (|| {
        // 1. manifest.json
        let e = writer.add_file_stream("manifest.json", &src_trovelib.join("manifest.json"), true)?;
        raw_bytes = raw_bytes.saturating_add(e.size);
        manifest_entries.push(e);

        // 2. .stignore (if present)
        let stignore = src_trovelib.join(".stignore");
        if stignore.is_file() {
            let e = writer.add_file_stream(".stignore", &stignore, true)?;
            raw_bytes = raw_bytes.saturating_add(e.size);
            manifest_entries.push(e);
        }

        // 3. Consistent SQLite catalog snapshot (compressed)
        let e = writer.add_file_stream("catalog.sqlite", &snap_sqlite, true)?;
        raw_bytes = raw_bytes.saturating_add(e.size);
        manifest_entries.push(e);

        // 4. Media & attachment files (streamed in 64 KiB chunks; skip ephemeral sync-leases)
        let mut seen_paths: HashSet<String> = HashSet::new();
        for (arc_path, abs_path) in media_files.into_iter().chain(attachment_files.into_iter()) {
            if is_ephemeral_sync_lease_rel(&arc_path) {
                continue;
            }
            if !seen_paths.insert(arc_path.clone()) {
                continue;
            }
            let e = writer.add_file_stream(&arc_path, &abs_path, opts.compress_media)?;
            raw_bytes = raw_bytes.saturating_add(e.size);
            manifest_entries.push(e);
        }

        // 5. trovepack.json checksum manifest
        let pack_manifest = TrovePackManifest {
            format: "trovepack".to_string(),
            version: 1,
            created_at_ms: now_ms(),
            library_id: library_id.clone(),
            library_name: library_name.clone(),
            subset: is_subset,
            item_count,
            folder_count,
            entries: manifest_entries.clone(),
        };
        let manifest_bytes = serde_json::to_vec_pretty(&pack_manifest)?;
        let e = writer.add_bytes("trovepack.json", &manifest_bytes, true)?;
        raw_bytes = raw_bytes.saturating_add(e.size);
        writer.finish()
    })();

    let archive_bytes = match write_res {
        Ok(sz) => sz,
        Err(err) => {
            let _ = fs::remove_file(&tmp_pack_path);
            return Err(err);
        }
    };

    if let Err(e) = fs::rename(&tmp_pack_path, dst_pack) {
        let _ = fs::remove_file(&tmp_pack_path);
        return Err(MigrationError::Io(e));
    }

    Ok(TrovePackReport {
        ok: true,
        dry_run: false,
        src_path: src_trovelib.to_string_lossy().into_owned(),
        dst_path: dst_pack.to_string_lossy().into_owned(),
        library_id,
        library_name,
        subset: is_subset,
        item_count,
        folder_count,
        entry_count: manifest_entries.len() + 1,
        raw_bytes,
        archive_bytes,
        elapsed_ms: started.elapsed().as_millis() as u64,
    })
}

// ============================================================================
// Unpack `.trovepack` → `.trovelib` (Streaming + Strict Security & SHA-256)
// ============================================================================

/// Inspect `.trovepack` archive security & manifest without writing to disk.
pub fn inspect_trovepack(src_pack: &Path) -> MigrateResult<TroveUnpackReport> {
    unpack_trovepack_to_trovelib(
        src_pack,
        Path::new("dry-run.trovelib"),
        TroveUnpackOptions {
            merge_into_existing: false,
            dry_run: true,
        },
    )
}

/// Stream-unpack a `.trovepack` archive into a brand-new `.trovelib` (atomic staging rename)
/// or merge into an existing `.trovelib` (when `opts.merge_into_existing == true`).
pub fn unpack_trovepack_to_trovelib(
    src_pack: &Path,
    dst_trovelib: &Path,
    opts: TroveUnpackOptions,
) -> MigrateResult<TroveUnpackReport> {
    let started = Instant::now();
    if !src_pack.is_file() {
        return Err(MigrationError::InvalidSource(format!(
            "trovepack file not found: {}",
            src_pack.display()
        )));
    }
    let dst_exists = dst_trovelib.exists();
    if !opts.dry_run && dst_exists && !opts.merge_into_existing {
        return Err(MigrationError::InvalidDestination(format!(
            "destination already exists (pass merge_into_existing=true to merge): {}",
            dst_trovelib.display()
        )));
    }

    let mut f = File::open(src_pack)?;
    let entries = read_zip_central_directory(&mut f, MAX_PACK_ENTRIES, ".trovepack")?;

    // Pass 1: Fail-closed security check on EVERY archive member BEFORE writing a single byte!
    let mut validated: Vec<(Vec<String>, ReadZipEntry)> = Vec::with_capacity(entries.len());
    let mut total_uncomp = 0u64;
    for entry in entries {
        if entry.is_symlink {
            return Err(MigrationError::InvalidSource(format!(
                "zip-slip symlink entry rejected in trovepack: {:?}",
                entry.raw_name
            )));
        }
        match validate_member_path(&entry.raw_name) {
            PathCheck::Unsafe(reason) => {
                return Err(MigrationError::InvalidSource(format!(
                    "zip-slip path traversal rejected in trovepack entry {:?}: {reason}",
                    entry.raw_name
                )));
            }
            PathCheck::SkipJunk => continue,
            PathCheck::Valid(parts) => {
                total_uncomp = total_uncomp.saturating_add(entry.uncompressed_size);
                if total_uncomp > MAX_TOTAL_UNPACK_BYTES {
                    return Err(MigrationError::InvalidSource(
                        "trovepack total uncompressed size exceeds safety cap".into(),
                    ));
                }
                validated.push((parts, entry));
            }
        }
    }

    if opts.dry_run {
        let mut item_count = 0usize;
        let mut folder_count = 0usize;
        let mut library_id = String::new();
        let mut library_name = String::new();
        if let Some((_, m_entry)) = validated
            .iter()
            .find(|(parts, _)| parts.len() == 1 && parts[0] == "trovepack.json")
        {
            if let Ok(raw) = read_zip_entry_bytes_capped(&mut f, m_entry, 64 * 1024 * 1024) {
                if let Ok(pm) = serde_json::from_slice::<TrovePackManifest>(&raw) {
                    item_count = pm.item_count;
                    folder_count = pm.folder_count;
                    library_id = pm.library_id;
                    library_name = pm.library_name;
                }
            }
        }
        return Ok(TroveUnpackReport {
            ok: true,
            dry_run: true,
            src_path: src_pack.to_string_lossy().into_owned(),
            dst_path: dst_trovelib.to_string_lossy().into_owned(),
            library_id,
            library_name,
            created_new_library: !dst_exists,
            item_count,
            folder_count,
            files_extracted: validated.iter().filter(|(_, e)| !e.is_dir).count(),
            sha256_verified: 0,
            total_bytes: total_uncomp,
            elapsed_ms: started.elapsed().as_millis() as u64,
        });
    }

    // Pass 2: True streaming extraction into staging directory with canonical containment check
    let staging = if dst_exists {
        let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        std::env::temp_dir().join(format!("trove_unpack_merge_{}_{seq}", std::process::id()))
    } else {
        staging_path_for(dst_trovelib)
    };
    if staging.exists() {
        return Err(MigrationError::InvalidDestination(format!(
            "staging directory already exists: {}",
            staging.display()
        )));
    }
    fs::create_dir_all(&staging)?;
    let mut guard = StagingGuard::new(staging.clone());
    let canon_stage = fs::canonicalize(&staging).unwrap_or_else(|_| staging.clone());

    let mut buf = vec![0u8; STREAM_BUF_BYTES];
    let mut extracted_hashes: HashMap<String, (u64, String)> = HashMap::new();
    let mut files_extracted = 0usize;
    let mut total_bytes = 0u64;

    for (parts, entry) in &validated {
        let rel_key = parts.join("/");
        if is_ephemeral_sync_lease_rel(&rel_key) {
            continue;
        }
        let mut target = canon_stage.clone();
        for seg in parts {
            target.push(seg);
        }
        if !path_is_inside(&target, &canon_stage) {
            return Err(MigrationError::InvalidSource(format!(
                "zip-slip canonical escape rejected: {:?}",
                entry.raw_name
            )));
        }
        if entry.is_dir {
            fs::create_dir_all(&target)?;
            continue;
        }
        let (sz, sha) = extract_zip_entry_streaming(
            &mut f,
            entry,
            &target,
            &mut buf,
            MAX_SINGLE_UNPACK_BYTES,
            true,
            true,
        )?;
        extracted_hashes.insert(rel_key, (sz, sha));
        files_extracted += 1;
        total_bytes = total_bytes.saturating_add(sz);
    }

    // Pass 3: Verify `trovepack.json` manifest & per-entry SHA-256 checksums!
    let manifest_path = staging.join("trovepack.json");
    if !manifest_path.is_file() {
        return Err(MigrationError::InvalidSource(
            "invalid .trovepack: missing trovepack.json manifest".into(),
        ));
    }
    let pm: TrovePackManifest = serde_json::from_str(&fs::read_to_string(&manifest_path)?)?;
    if pm.format != "trovepack" {
        return Err(MigrationError::InvalidSource(format!(
            "unexpected trovepack format: {:?}",
            pm.format
        )));
    }
    let mut sha256_verified = 0usize;
    for ent in &pm.entries {
        let Some((got_sz, got_sha)) = extracted_hashes.get(&ent.path) else {
            return Err(MigrationError::VerificationFailed(format!(
                "missing file listed in trovepack.json: {}",
                ent.path
            )));
        };
        if *got_sz != ent.size {
            return Err(MigrationError::VerificationFailed(format!(
                "size mismatch for {} (manifest {}, extracted {})",
                ent.path, ent.size, got_sz
            )));
        }
        if !got_sha.eq_ignore_ascii_case(&ent.sha256) {
            return Err(MigrationError::VerificationFailed(format!(
                "SHA-256 checksum mismatch for {} (manifest {}, got {})",
                ent.path, ent.sha256, got_sha
            )));
        }
        sha256_verified += 1;
    }

    // Remove packaging manifest so `.trovelib` stays clean
    let _ = fs::remove_file(&manifest_path);

    if !staging.join("manifest.json").is_file() || !staging.join("catalog.sqlite").is_file() {
        return Err(MigrationError::InvalidSource(
            "invalid .trovepack: missing manifest.json or catalog.sqlite".into(),
        ));
    }

    // Verify unpacked SQLite catalog opens cleanly and passes quick_check
    let (verified_items, verified_folders, verified_lib_id, verified_lib_name) = {
        let st = Store::open_managed(&staging)?;
        let hc = st.health_check()?;
        if !hc.quick_check_ok || hc.foreign_key_violations > 0 {
            return Err(MigrationError::VerificationFailed(format!(
                "unpacked catalog failed integrity check: {:?}",
                hc.quick_check_messages
            )));
        }
        let fc: i64 = st
            .conn()
            .query_row("SELECT COUNT(*) FROM folders", [], |r| r.get(0))?;
        st.checkpoint(true)?;
        (
            hc.asset_count,
            fc.max(0) as usize,
            st.library_id().to_string(),
            st.name().to_string(),
        )
    };

    if !dst_exists {
        fs::rename(&staging, dst_trovelib)?;
        guard.disarm();
        return Ok(TroveUnpackReport {
            ok: true,
            dry_run: false,
            src_path: src_pack.to_string_lossy().into_owned(),
            dst_path: dst_trovelib.to_string_lossy().into_owned(),
            library_id: verified_lib_id,
            library_name: verified_lib_name,
            created_new_library: true,
            item_count: verified_items,
            folder_count: verified_folders,
            files_extracted,
            sha256_verified,
            total_bytes,
            elapsed_ms: started.elapsed().as_millis() as u64,
        });
    }

    // Merge unpacked assets into existing `.trovelib`
    let merged_count = merge_unpacked_into_existing(&staging, dst_trovelib)?;
    let dst_store = Store::open_managed(dst_trovelib)?;
    let dst_id = dst_store.library_id().to_string();
    let dst_name = dst_store.name().to_string();
    let dst_folders: i64 = dst_store
        .conn()
        .query_row("SELECT COUNT(*) FROM folders", [], |r| r.get(0))?;

    Ok(TroveUnpackReport {
        ok: true,
        dry_run: false,
        src_path: src_pack.to_string_lossy().into_owned(),
        dst_path: dst_trovelib.to_string_lossy().into_owned(),
        library_id: dst_id,
        library_name: dst_name,
        created_new_library: false,
        item_count: merged_count,
        folder_count: dst_folders.max(0) as usize,
        files_extracted,
        sha256_verified,
        total_bytes,
        elapsed_ms: started.elapsed().as_millis() as u64,
    })
}

/// Validate a relative path from an untrusted `.trovepack` `catalog.sqlite` before joining it
/// against `staged_base` or `dst_base`: enforces `validate_member_path`, optional required prefix,
/// `path_is_inside` containment, and rejects symlinks.
fn resolve_safe_merge_pair(
    staged_base: &Path,
    dst_base: &Path,
    raw_rel: &str,
    required_prefix: Option<&str>,
    field_label: &str,
) -> MigrateResult<(PathBuf, PathBuf)> {
    let parts = match validate_member_path(raw_rel) {
        PathCheck::Valid(p) => p,
        PathCheck::Unsafe(reason) => {
            return Err(MigrationError::InvalidSource(format!(
                "unsafe {field_label} in trovepack catalog ({raw_rel:?}): {reason}"
            )));
        }
        PathCheck::SkipJunk => {
            return Err(MigrationError::InvalidSource(format!(
                "invalid/empty {field_label} in trovepack catalog ({raw_rel:?})"
            )));
        }
    };
    if let Some(prefix) = required_prefix {
        if parts.first().map(String::as_str) != Some(prefix) {
            return Err(MigrationError::InvalidSource(format!(
                "{field_label} must stay under '{prefix}/' (got {raw_rel:?})"
            )));
        }
    }
    let mut src_path = staged_base.to_path_buf();
    let mut dst_path = dst_base.to_path_buf();
    for seg in &parts {
        src_path.push(seg);
        dst_path.push(seg);
    }
    if !path_is_inside(&src_path, staged_base) || !path_is_inside(&dst_path, dst_base) {
        return Err(MigrationError::InvalidSource(format!(
            "{field_label} escapes library boundary ({raw_rel:?})"
        )));
    }
    if fs::symlink_metadata(&src_path).is_ok_and(|m| m.file_type().is_symlink()) {
        return Err(MigrationError::InvalidSource(format!(
            "{field_label} points to a symlink ({raw_rel:?})"
        )));
    }
    Ok((src_path, dst_path))
}

fn merge_unpacked_into_existing(staged_src: &Path, dst_trovelib: &Path) -> MigrateResult<usize> {
    let src_store = Store::open_managed(staged_src)?;
    let mut dst_store = Store::open_managed(dst_trovelib)?;
    let src_proj = src_store.load_projection()?;

    let mut existing_aids: HashSet<String> = HashSet::new();
    {
        let mut stmt = dst_store.conn().prepare("SELECT id FROM assets")?;
        let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
        for r in rows {
            existing_aids.insert(r?);
        }
    }

    // Pre-validate EVERY incoming asset path (`rel_path`, `thumb_rel_path`, compound
    // `asset_members.rel_path`, and `video_keyframes.thumb_rel_path`) fail-closed BEFORE
    // mutating any folder rows or copying any files into `dst_trovelib`.
    let staged_media_root = staged_src.join("media");
    let dst_media_root = dst_trovelib.join("media");
    fs::create_dir_all(&dst_media_root)?;
    let mut incoming_aggregates: Vec<trove_store::AssetAggregate> = Vec::new();
    let mut validated_files: Vec<(PathBuf, PathBuf)> = Vec::new();
    for asset in &src_proj.assets {
        if existing_aids.contains(&asset.id) {
            continue;
        }
        let Some(agg) = src_store.load_asset_aggregate_by_id(&asset.id)? else {
            continue;
        };
        if agg.asset.root_id != "virtual" {
            let (src_media, dst_media) = resolve_safe_merge_pair(
                &staged_media_root,
                &dst_media_root,
                &agg.asset.rel_path,
                None,
                "asset.rel_path",
            )?;
            validated_files.push((src_media, dst_media));
        }
        if let Some(ref tr) = agg.asset.thumb_rel_path {
            let (st_p, dt_p) = resolve_safe_merge_pair(
                staged_src,
                dst_trovelib,
                tr,
                Some("attachments"),
                "asset.thumb_rel_path",
            )?;
            validated_files.push((st_p, dt_p));
        }
        for mem in &agg.members {
            if !mem.rel_path.trim().is_empty() && mem.root_id != "virtual" {
                let (sm, dm) = resolve_safe_merge_pair(
                    &staged_media_root,
                    &dst_media_root,
                    &mem.rel_path,
                    None,
                    "asset_members.rel_path",
                )?;
                validated_files.push((sm, dm));
            }
        }
        for kf in &agg.video_keyframes {
            if let Some(ref tr) = kf.thumb_rel_path {
                if !tr.trim().is_empty() {
                    let (sk, dk) = resolve_safe_merge_pair(
                        staged_src,
                        dst_trovelib,
                        tr,
                        Some("attachments"),
                        "video_keyframes.thumb_rel_path",
                    )?;
                    validated_files.push((sk, dk));
                }
            }
        }
        incoming_aggregates.push(agg);
    }

    // Copy missing folders first in strict topological (parent-before-child) order
    let dst_meta = dst_store.load_meta_snapshot()?;
    let mut known_fids: HashSet<String> = dst_meta.folders.iter().map(|f| f.id.clone()).collect();
    let missing_folders: Vec<trove_store::FolderRow> = src_proj
        .folders
        .iter()
        .filter(|f| !known_fids.contains(&f.id))
        .cloned()
        .collect();
    let sorted_folders = topo_sort_folders(missing_folders);
    let mut ordered_folders: Vec<trove_store::FolderCreate> = Vec::with_capacity(sorted_folders.len());
    for f in sorted_folders {
        // Detach dangling/cyclic parents to root so FK constraints always hold cleanly
        let parent_id = f
            .parent_id
            .filter(|pid| !pid.is_empty() && known_fids.contains(pid));
        known_fids.insert(f.id.clone());
        ordered_folders.push(trove_store::FolderCreate {
            id: f.id,
            parent_id,
            name: f.name,
            description: f.description,
            icon: f.icon,
            icon_color: f.icon_color,
            source: "virtual".into(),
            fs_rel_dir: None,
            sort_order: f.sort_order,
            order_by: f.order_by,
            sort_increase: f.sort_increase,
            ai_indexing_allowed: f.ai_indexing_allowed,
            mcp_visible: f.mcp_visible,
            cloud_ai_allowed: f.cloud_ai_allowed,
            blueprint_json: f.blueprint_json,
            extra_json: f.extra_json,
        });
    }
    if !ordered_folders.is_empty() {
        dst_store.create_folders_batch(&ordered_folders, "merge trovepack folders")?;
    }

    // Ensure any referenced `people` rows exist in `dst_store` before restoring `asset_people`.
    {
        let needed_people: HashSet<&str> = incoming_aggregates
            .iter()
            .flat_map(|a| a.person_ids.iter().map(String::as_str))
            .collect();
        if !needed_people.is_empty() {
            let mut src_people: Vec<(String, String, i64, i64, i64)> = Vec::new();
            let mut stmt = src_store
                .conn()
                .prepare("SELECT id, name, seq, favorite, hidden FROM people")?;
            let rows = stmt.query_map([], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, i64>(2)?,
                    r.get::<_, i64>(3)?,
                    r.get::<_, i64>(4)?,
                ))
            })?;
            for row in rows {
                let p = row?;
                if needed_people.contains(p.0.as_str()) {
                    src_people.push(p);
                }
            }
            if !src_people.is_empty() {
                let mut ins = dst_store.conn().prepare(
                    "INSERT OR IGNORE INTO people (id, name, seq, favorite, hidden)
                     VALUES (?1, ?2, ?3, ?4, ?5)",
                )?;
                for (id, name, seq, fav, hid) in src_people {
                    ins.execute(rusqlite::params![id, name, seq, fav, hid])?;
                }
            }
        }
    }

    // Copy validated primary media, compound member companions, and attachments.
    for (src_p, dst_p) in &validated_files {
        if src_p.is_file() && !dst_p.exists() {
            place_entry(src_p, dst_p, FileCopyMode::CloneFile)?;
        }
    }

    let count = incoming_aggregates.len();
    if !incoming_aggregates.is_empty() {
        dst_store.upsert_asset_aggregates_batch(&incoming_aggregates, "merge trovepack assets")?;
    }
    Ok(count)
}

#[cfg(test)]
mod icloud_migrate_tests {
    use super::*;
    use crate::convert::migrate_inplace_to_trovelib;
    use crate::MigrationOptions;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn trovepack_skips_sync_leases_and_migrate_auto_enables_sync_safe_on_cloud_path() {
        assert!(is_ephemeral_sync_lease_rel("attachments/sync-leases/dev-1.json"));
        assert!(is_ephemeral_sync_lease_rel("attachments\\sync-leases\\dev-1.json"));
        assert!(is_ephemeral_sync_lease_rel("/attachments/sync-leases"));
        assert!(!is_ephemeral_sync_lease_rel("attachments/previews/ab/item.jpg"));

        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_mig_icloud_{}_{nanos}",
            std::process::id()
        ));
        let src_dir = base.join("InPlaceSrc");
        let state_dir = base.join("state");
        let icloud_dir = base
            .join("Library")
            .join("Mobile Documents")
            .join("com~apple~CloudDocs")
            .join("Trove");
        fs::create_dir_all(&src_dir).unwrap();
        fs::create_dir_all(&icloud_dir).unwrap();
        fs::write(src_dir.join("pic.jpg"), b"\xFF\xD8\xFF\xD9").unwrap();

        let mut ip = Store::open_inplace_in_state_dir(
            &src_dir,
            &state_dir,
            &trove_store::InPlaceOpenOptions::default(),
        )
        .unwrap();
        ip.reconcile_paths(&[], true).unwrap();
        drop(ip);

        // Migrate In-Place -> iCloud Drive `.trovelib`: MUST auto-enable Sync-Safe (`DELETE` journal)!
        let dst_cloud = icloud_dir.join("Upgraded.trovelib");
        let rep = migrate_inplace_to_trovelib(
            &src_dir,
            &dst_cloud,
            Some(&state_dir),
            MigrationOptions::default(),
        )
        .unwrap();
        assert!(rep.ok);
        let opened = Store::open_managed(&dst_cloud).unwrap();
        assert!(opened.is_sync_safe_mode());
        assert!(!dst_cloud.join("catalog.sqlite-wal").exists());
        drop(opened);

        // Explicit opt-out (`sync_safe_mode: Some(false)`) is respected even on iCloud Drive!
        let dst_optout = icloud_dir.join("OptOut.trovelib");
        let mut opts_off = MigrationOptions::default();
        opts_off.sync_safe_mode = Some(false);
        let rep2 = migrate_inplace_to_trovelib(&src_dir, &dst_optout, Some(&state_dir), opts_off)
            .unwrap();
        assert!(rep2.ok);
        let opened2 = Store::open_managed(&dst_optout).unwrap();
        assert!(!opened2.is_sync_safe_mode());
        drop(opened2);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn trovepack_member_path_allows_macos_colons_while_blocking_traversal_and_drive_prefix() {
        assert_eq!(
            validate_member_path("media/ab/Shot 16:9 12:30.png"),
            PathCheck::Valid(vec![
                "media".into(),
                "ab".into(),
                "Shot 16:9 12:30.png".into()
            ])
        );
        assert_eq!(
            validate_member_path("1:1_aspect.png"),
            PathCheck::Valid(vec!["1:1_aspect.png".into()])
        );
        assert!(matches!(validate_member_path("../escape.png"), PathCheck::Unsafe(_)));
        assert!(matches!(validate_member_path("/etc/passwd"), PathCheck::Unsafe(_)));
        assert!(matches!(validate_member_path("C:/Windows/win.ini"), PathCheck::Unsafe(_)));
        assert!(matches!(validate_member_path("media/a\0b.png"), PathCheck::Unsafe(_)));
    }

    #[test]
    fn p1_6_trovepack_merge_preserves_v2_v3_payloads_compound_members_ocr_shadow_tags_and_people() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_p1_6_pack_merge_{}_{nanos}",
            std::process::id()
        ));
        let src_lib = base.join("SrcRich.trovelib");
        let dst_lib = base.join("DstExisting.trovelib");
        let pack_file = base.join("RichExport.trovepack");

        let mut src = Store::create_managed(&src_lib, "SrcRich").unwrap();
        let now = trove_store::now_ms();

        // 1. Virtual note asset (`asset_payloads`)
        let v_id = src
            .create_virtual_asset(
                trove_store::VirtualAssetCreate {
                    id: Some("VIRT_NOTE".into()),
                    name: "Design Spec".into(),
                    payload_kind: "markdown_note".into(),
                    mime: Some("text/markdown".into()),
                    body_text: "# Spec\nKeep this body!".into(),
                    body_json: Some("{\"ver\":2}".into()),
                    ..Default::default()
                },
                "create virtual",
            )
            .unwrap()
            .0;

        // 2. Compound asset (primary + companion) + v2/v3 cols + ocr + shadow_tags + people + all child tables
        let prim_rel = "0c/photo.jpg";
        let comp_rel = "0c/photo.cr3";
        fs::create_dir_all(src_lib.join("media/0c")).unwrap();
        fs::write(src_lib.join("media").join(prim_rel), b"JPG_DATA").unwrap();
        fs::write(src_lib.join("media").join(comp_rel), b"CR3_DATA").unwrap();

        src.conn()
            .execute(
                "INSERT INTO people (id, name, seq, favorite, hidden) VALUES ('PER1', 'Alice', 1, 1, 0)",
                [],
            )
            .unwrap();
        src.upsert_assets_batch(
            &[trove_store::AssetUpsert {
                asset: trove_store::AssetRow {
                    id: "CMP_RICH".into(),
                    root_id: "managed".into(),
                    rel_path: prim_rel.into(),
                    fs_dev: None,
                    fs_ino: None,
                    content_prefix_sha1: None,
                    content_sha256: None,
                    name: "photo".into(),
                    ext: "jpg".into(),
                    mime: Some("image/jpeg".into()),
                    width: Some(1200.0),
                    height: Some(800.0),
                    size_bytes: 8,
                    duration_sec: None,
                    btime_ms: now,
                    mtime_ms: now,
                    file_mtime_ns: 0,
                    star: 5,
                    triage: 1,
                    is_deleted: false,
                    deleted_at_ms: None,
                    is_missing: false,
                    url: String::new(),
                    annotation: "rich compound".into(),
                    dominant_rgb: None,
                    palettes_json: None,
                    thumb_rel_path: None,
                    thumb_max_dim: 0,
                    ai_privacy: 0,
                    extra_json: None,
                },
                folder_ids: vec![],
                tags: vec!["landscape".into()],
                shadow_tags: vec!["ai_sunset".into()],
                exif: None,
                ai_meta: None,
                ocr: Some(trove_store::AssetOcrRow {
                    asset_id: "CMP_RICH".into(),
                    text: "OCR TEXT 2026".into(),
                    empty_stamp: None,
                    lang: Some("en".into()),
                    updated_at_ms: now,
                }),
                person_ids: vec!["PER1".into()],
            }],
            "seed CMP_RICH",
        )
        .unwrap();
        {
            let c = src.conn();
            c.execute(
                "UPDATE assets SET rotation_deg = 270, focal_x = 0.4, focal_y = 0.6,
                    color_profile = 'Display P3', domain = 1, representation = 2,
                    compound_kind = 2, compound_count = 2
                 WHERE id = 'CMP_RICH'",
                [],
            )
            .unwrap();
            c.execute(
                "INSERT INTO asset_members (id, parent_asset_id, root_id, rel_path, role, is_primary, sort_order, ext, size_bytes)
                 VALUES ('cm1', 'CMP_RICH', 'managed', ?1, 'primary', 1, 0, 'jpg', 8),
                        ('cm2', 'CMP_RICH', 'managed', ?2, 'raw', 0, 1, 'cr3', 8)",
                rusqlite::params![prim_rel, comp_rel],
            )
            .unwrap();
            c.execute(
                "INSERT INTO asset_quality (asset_id, aesthetic_score, is_utility, updated_at_ms)
                 VALUES ('CMP_RICH', 0.95, 0, ?1)",
                rusqlite::params![now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO asset_ai_enrichment (asset_id, caption, style, lighting, mood, updated_at_ms)
                 VALUES ('CMP_RICH', 'golden hour', 'photo', 'warm', 'calm', ?1)",
                rusqlite::params![now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO asset_domain_meta (asset_id, font_family, code_lang, updated_at_ms)
                 VALUES ('CMP_RICH', 'Helvetica', 'swift', ?1)",
                rusqlite::params![now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO asset_text_content (asset_id, source_kind, chunk_index, text, updated_at_ms)
                 VALUES ('CMP_RICH', 'body', 0, 'chunk text', ?1)",
                rusqlite::params![now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO asset_links (src_asset_id, dst_asset_id, link_kind, created_at_ms)
                 VALUES ('CMP_RICH', ?1, 'related', ?2)",
                rusqlite::params![v_id, now],
            )
            .unwrap();
        }
        drop(src);

        // Create pre-existing destination library so unpack runs `merge_unpacked_into_existing`
        let dst = Store::create_managed(&dst_lib, "DstExisting").unwrap();
        drop(dst);

        let pack_rep =
            pack_trovelib_to_trovepack(&src_lib, &pack_file, TrovePackOptions::default()).unwrap();
        assert!(pack_rep.ok);
        let unpack_rep = unpack_trovepack_to_trovelib(
            &pack_file,
            &dst_lib,
            TroveUnpackOptions {
                merge_into_existing: true,
                dry_run: false,
            },
        )
        .unwrap();
        assert!(unpack_rep.ok);
        assert!(!unpack_rep.created_new_library);
        assert_eq!(unpack_rep.item_count, 2);

        let merged = Store::open_managed(&dst_lib).unwrap();
        let v_agg = merged.load_asset_aggregate_by_id("VIRT_NOTE").unwrap().unwrap();
        assert_eq!(
            v_agg.payload.as_ref().unwrap().body_text,
            "# Spec\nKeep this body!",
            "virtual payload must survive trovepack merge"
        );

        let c_agg = merged.load_asset_aggregate_by_id("CMP_RICH").unwrap().unwrap();
        assert_eq!(c_agg.v2_ext.as_ref().unwrap().rotation_deg, 270);
        assert_eq!(c_agg.v3_ext.as_ref().unwrap().compound_count, 2);
        assert_eq!(c_agg.members.len(), 2);
        assert_eq!(c_agg.shadow_tags, vec!["ai_sunset"]);
        assert_eq!(c_agg.person_ids, vec!["PER1"]);
        assert_eq!(c_agg.ocr.as_ref().unwrap().text, "OCR TEXT 2026");
        assert!(c_agg.quality.is_some());
        assert_eq!(c_agg.ai_enrichment.as_ref().unwrap().caption, "golden hour");
        assert_eq!(
            c_agg.domain_meta.as_ref().unwrap().font_family.as_deref(),
            Some("Helvetica")
        );
        assert_eq!(c_agg.text_chunks.len(), 1);
        assert_eq!(c_agg.links.len(), 1);
        assert_eq!(
            fs::read(dst_lib.join("media").join(comp_rel)).unwrap(),
            b"CR3_DATA",
            "companion member file must be copied on trovepack merge"
        );

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn v095_p0_trovepack_subset_prunes_private_metadata_and_blocks_cloud_evicted() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_v095_subset_privacy_{}_{nanos}",
            std::process::id()
        ));
        let src_lib = base.join("Source.trovelib");
        let dst_pack = base.join("PublicOnly.trovepack");
        let unpacked_lib = base.join("Unpacked.trovelib");

        let mut src = Store::create_managed(&src_lib, "Source").unwrap();
        let now = trove_store::now_ms();
        src.ensure_fts_index().unwrap();

        fs::create_dir_all(src_lib.join("media/0a")).unwrap();
        fs::write(src_lib.join("media/0a/pub1.jpg"), b"PUB1").unwrap();
        fs::write(src_lib.join("media/0a/pub2.jpg"), b"PUB2").unwrap();
        fs::write(src_lib.join("media/0a/sec.jpg"), b"SECRET").unwrap();

        {
            let c = src.conn();
            c.execute(
                "INSERT INTO folders (id, parent_id, name, created_at_ms, updated_at_ms)
                 VALUES ('F_PARENT', NULL, 'Projects', ?1, ?1),
                        ('F_PUB', 'F_PARENT', 'PublicShare', ?1, ?1),
                        ('F_VAULT', NULL, 'TopSecretVault', ?1, ?1)",
                params![now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO people (id, name, seq, favorite, hidden)
                 VALUES ('P_PUB', 'PublicPerson', 1, 0, 0),
                        ('P_SECRET', 'HiddenPerson', 2, 0, 1)",
                [],
            )
            .unwrap();
        }

        let mk = |id: &str, rel: &str, name: &str, fid: &str, tag: &str, person: &str| {
            trove_store::AssetUpsert {
                asset: trove_store::AssetRow {
                    id: id.into(),
                    root_id: "managed".into(),
                    rel_path: rel.into(),
                    fs_dev: None,
                    fs_ino: None,
                    content_prefix_sha1: None,
                    content_sha256: None,
                    name: name.into(),
                    ext: "jpg".into(),
                    mime: Some("image/jpeg".into()),
                    width: Some(100.0),
                    height: Some(100.0),
                    size_bytes: 4,
                    duration_sec: None,
                    btime_ms: now,
                    mtime_ms: now,
                    file_mtime_ns: 0,
                    star: 4,
                    triage: 0,
                    is_deleted: false,
                    deleted_at_ms: None,
                    is_missing: false,
                    url: String::new(),
                    annotation: format!("note-{name}"),
                    dominant_rgb: None,
                    palettes_json: None,
                    thumb_rel_path: None,
                    thumb_max_dim: 0,
                    ai_privacy: 0,
                    extra_json: None,
                },
                folder_ids: vec![fid.into()],
                tags: vec![tag.into()],
                shadow_tags: vec![],
                exif: None,
                ai_meta: None,
                ocr: None,
                person_ids: vec![person.into()],
            }
        };
        src.upsert_assets_batch(
            &[
                mk("A_PUB1", "0a/pub1.jpg", "PublicShot1", "F_PUB", "pub_tag", "P_PUB"),
                mk("A_PUB2", "0a/pub2.jpg", "PublicShot2", "F_PUB", "pub_tag", "P_PUB"),
                mk("A_SEC", "0a/sec.jpg", "UltraPrivateSecretToken", "F_VAULT", "secret_tag", "P_SECRET"),
            ],
            "seed subset privacy test",
        )
        .unwrap();

        {
            let c = src.conn();
            c.execute(
                "INSERT INTO tag_groups (id, name) VALUES ('TG_PUB', 'PubGrp'), ('TG_SEC', 'SecretGrp')",
                [],
            )
            .unwrap();
            c.execute(
                "INSERT INTO tag_group_members (group_id, tag_name_lower) VALUES ('TG_PUB', 'pub_tag'), ('TG_SEC', 'secret_tag')",
                [],
            )
            .unwrap();
            c.execute(
                "INSERT INTO stacks (id, name, lead_asset_id, created_at_ms)
                 VALUES ('ST_PUB', 'PubStack', 'A_PUB1', ?1),
                        ('ST_SEC', 'SecretStack', 'A_SEC', ?1)",
                params![now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO stack_members (stack_id, asset_id, position)
                 VALUES ('ST_PUB', 'A_PUB1', 0), ('ST_PUB', 'A_PUB2', 1),
                        ('ST_SEC', 'A_SEC', 0)",
                [],
            )
            .unwrap();
            c.execute(
                "INSERT INTO moodboards (id, name, updated_at_ms)
                 VALUES ('MB_PUB', 'PubBoard', ?1), ('MB_SEC', 'SecretBoard', ?1)",
                params![now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO moodboard_nodes (id, board_id, asset_id, x, y, w, h, z_index, note)
                 VALUES ('N_PUB', 'MB_PUB', 'A_PUB1', 0, 0, 100, 100, 1, 'ok'),
                        ('N_SEC', 'MB_SEC', 'A_SEC', 0, 0, 100, 100, 1, 'confidential')",
                [],
            )
            .unwrap();
            c.execute(
                "INSERT INTO smart_folders (id, name, conditions_json, updated_at_ms)
                 VALUES ('SF_SEC', 'PrivateSmart', '[]', ?1)",
                params![now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO workflow_kv (section, key, value_json, updated_at_ms)
                 VALUES ('vault_folders', 'default', '[\"F_VAULT\"]', ?1),
                        ('collected_source_urls', 'default', '{\"https://secret.local\":\"A_SEC\"}', ?1),
                        ('shelf', 'default', '[\"A_SEC\"]', ?1),
                        ('video_bookmarks', 'A_PUB1', '[{\"t\":1.5}]', ?1),
                        ('video_bookmarks', 'A_SEC', '[{\"t\":9.9}]', ?1),
                        ('watch_stats', 'A_PUB1', '{\"count\":2}', ?1)",
                params![now],
            )
            .unwrap();
        }
        drop(src);

        // 1. Export ONLY `F_PUB` subset
        let pack_rep = pack_trovelib_to_trovepack(
            &src_lib,
            &dst_pack,
            TrovePackOptions {
                folder_id: Some("F_PUB".into()),
                ..Default::default()
            },
        )
        .unwrap();
        assert!(pack_rep.ok);
        assert!(pack_rep.subset);
        assert_eq!(pack_rep.item_count, 2);
        assert_eq!(pack_rep.folder_count, 2, "must keep ONLY F_PARENT + F_PUB, pruning F_VAULT");

        let unpack_rep = unpack_trovepack_to_trovelib(
            &dst_pack,
            &unpacked_lib,
            TroveUnpackOptions::default(),
        )
        .unwrap();
        assert!(unpack_rep.ok);
        assert_eq!(unpack_rep.item_count, 2);

        let opened = Store::open_managed(&unpacked_lib).unwrap();
        let c = opened.conn();

        // Folders: ONLY F_PARENT and F_PUB (zero F_VAULT leakage)
        let fids: Vec<String> = {
            let mut s = c.prepare("SELECT id FROM folders ORDER BY id").unwrap();
            s.query_map([], |r| r.get(0)).unwrap().collect::<Result<Vec<_>, _>>().unwrap()
        };
        assert_eq!(fids, vec!["F_PARENT", "F_PUB"]);

        // Tags & tag_groups pruned to public closure
        let tnames: Vec<String> = {
            let mut s = c.prepare("SELECT name_lower FROM tags ORDER BY name_lower").unwrap();
            s.query_map([], |r| r.get(0)).unwrap().collect::<Result<Vec<_>, _>>().unwrap()
        };
        assert_eq!(tnames, vec!["pub_tag"]);
        let tg_ids: Vec<String> = {
            let mut s = c.prepare("SELECT id FROM tag_groups ORDER BY id").unwrap();
            s.query_map([], |r| r.get(0)).unwrap().collect::<Result<Vec<_>, _>>().unwrap()
        };
        assert_eq!(tg_ids, vec!["TG_PUB"]);

        // People, moodboards, stacks pruned to public closure
        let pids: Vec<String> = {
            let mut s = c.prepare("SELECT id FROM people ORDER BY id").unwrap();
            s.query_map([], |r| r.get(0)).unwrap().collect::<Result<Vec<_>, _>>().unwrap()
        };
        assert_eq!(pids, vec!["P_PUB"]);
        let mb_ids: Vec<String> = {
            let mut s = c.prepare("SELECT id FROM moodboards ORDER BY id").unwrap();
            s.query_map([], |r| r.get(0)).unwrap().collect::<Result<Vec<_>, _>>().unwrap()
        };
        assert_eq!(mb_ids, vec!["MB_PUB"]);
        let st_ids: Vec<String> = {
            let mut s = c.prepare("SELECT id FROM stacks ORDER BY id").unwrap();
            s.query_map([], |r| r.get(0)).unwrap().collect::<Result<Vec<_>, _>>().unwrap()
        };
        assert_eq!(st_ids, vec!["ST_PUB"]);

        // Strict workflow_kv allowlist: ZERO vault_folders / shelf / collected_source_urls / A_SEC!
        let kv_pairs: Vec<(String, String)> = {
            let mut s = c
                .prepare("SELECT section, key FROM workflow_kv ORDER BY section, key")
                .unwrap();
            s.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
                .unwrap()
                .collect::<Result<Vec<_>, _>>()
                .unwrap()
        };
        assert_eq!(
            kv_pairs,
            vec![
                ("video_bookmarks".to_string(), "A_PUB1".to_string()),
                ("watch_stats".to_string(), "A_PUB1".to_string()),
            ],
            "workflow_kv must allowlist ONLY exported asset video_bookmarks/watch_stats (0 vault_folders leakage)"
        );

        // Undo log, smart_folders, and pruned FTS tokens must be completely absent
        let undo_cnt: i64 = c.query_row("SELECT COUNT(*) FROM undo_log", [], |r| r.get(0)).unwrap();
        let sf_cnt: i64 = c.query_row("SELECT COUNT(*) FROM smart_folders", [], |r| r.get(0)).unwrap();
        assert_eq!(undo_cnt, 0);
        assert_eq!(sf_cnt, 0);
        if opened.has_fts_index() {
            let sec_hits = opened
                .fts_search_ids(&["UltraPrivateSecretToken"])
                .unwrap()
                .unwrap_or_default();
            assert!(sec_hits.is_empty(), "pruned asset tokens must not linger in fts_assets");
        }
        drop(opened);

        // 2. Cloud-evicted gate: replace a media file with a legacy `.icloud` placeholder -> fail closed!
        fs::remove_file(src_lib.join("media/0a/pub1.jpg")).unwrap();
        fs::write(src_lib.join("media/0a/.pub1.jpg.icloud"), b"evicted-placeholder").unwrap();
        let evicted_pack = base.join("ShouldFailEvicted.trovepack");
        let err = pack_trovelib_to_trovepack(
            &src_lib,
            &evicted_pack,
            TrovePackOptions {
                folder_id: Some("F_PUB".into()),
                ..Default::default()
            },
        )
        .expect_err("must fail-closed when packing cloud-evicted media file");
        assert!(
            err.to_string().contains("cloud-evicted"),
            "unexpected error: {err}"
        );
        assert!(!evicted_pack.exists());

        let _ = fs::remove_dir_all(&base);
    }
}
