//! Trove v1.0.0 Stage 4: Frozen Historical Library Upgrade Canary Suite.
//!
//! Constructs authentic frozen historical fixtures matching:
//! - v0.8 Eagle `.library` + Schema v1 `.trovelib`
//! - v0.9 Schema v2 `.trovelib` (legacy `media_flags`, `audio_waveforms.bpm`, `workflow_kv` tombstones)
//! - v0.9.5 Schema v3 `.trovelib` (hard-coded `CHECK (... IN (...))` constraints on payloads/text/links)
//! - Mixed NFC (`caf\u{00E9}`) and NFD (`cafe\u{0301}`) filenames
//! - Simulated cloud sync conflict copies (`*sync-conflict*`, `*conflicted copy*`, `*.sqlite-conflict*`)
//! - Forward-compatible future Schema v5 (`min_reader_schema <= 4` vs `> 4`)
//!
//! Verifies lossless upgrade to Schema v4 AND mandatory out-of-library `VACUUM INTO` hot backup
//! into `STATE_DIR/backups/` with zero private backup leakage inside `.trovelib`.

use rusqlite::{params, Connection, OpenFlags};
use serde_json::{json, Value};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;
use trove_store::schema::{SCHEMA_V1_DDL, SCHEMA_V2_TABLES_DDL, SCHEMA_VERSION};
use trove_store::{
    probe_library, AssetRow, AssetUpsert, FolderCreate, LibraryKind, Store, StoreError,
};

static ENV_LOCK: Mutex<()> = Mutex::new(());
static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

struct TempDirGuard(PathBuf);

impl TempDirGuard {
    fn new(tag: &str) -> Self {
        let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "trove_s4_canary_{tag}_{}_{}",
            std::process::id(),
            seq
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("create temp canary dir");
        Self(dir)
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempDirGuard {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

struct ScopedStateDir {
    prev: Option<String>,
    dir: PathBuf,
}

impl ScopedStateDir {
    fn set(dir: PathBuf) -> Self {
        let prev = std::env::var("TROVE_STATE_DIR").ok();
        fs::create_dir_all(&dir).expect("create isolated STATE_DIR");
        std::env::set_var("TROVE_STATE_DIR", &dir);
        Self { prev, dir }
    }

    fn backups_dir(&self) -> PathBuf {
        self.dir.join("backups")
    }
}

impl Drop for ScopedStateDir {
    fn drop(&mut self) {
        match &self.prev {
            Some(v) => std::env::set_var("TROVE_STATE_DIR", v),
            None => std::env::remove_var("TROVE_STATE_DIR"),
        }
    }
}

fn list_sqlite_files(dir: &Path) -> Vec<PathBuf> {
    let Ok(rd) = fs::read_dir(dir) else {
        return Vec::new();
    };
    let mut out: Vec<PathBuf> = rd
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.extension().and_then(|s| s.to_str()) == Some("sqlite"))
        .collect();
    out.sort();
    out
}

fn assert_no_backup_inside_package(lib_dir: &Path) {
    assert!(
        !lib_dir.join("backups").exists(),
        "hot backup must NEVER be written inside .trovelib"
    );
    for entry in fs::read_dir(lib_dir).unwrap().flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        assert!(
            !name.contains("_pre_v4_"),
            "unexpected backup file leaked into .trovelib root: {name}"
        );
    }
}

fn build_frozen_v2_trovelib(lib_dir: &Path, lib_id: &str) {
    fs::create_dir_all(lib_dir.join("media/01")).unwrap();
    fs::create_dir_all(lib_dir.join("media/02")).unwrap();
    fs::create_dir_all(lib_dir.join("attachments")).unwrap();

    // NFC vs NFD mixed filenames
    let rel_nfc = "01/V2A001__caf\u{00E9}_海报.png";
    let rel_nfd = "02/V2A002__re\u{0301}sume\u{0301}_设计.wav";
    fs::write(lib_dir.join("media").join(rel_nfc), b"V2_NFC_PNG_BYTES").unwrap();
    fs::write(lib_dir.join("media").join(rel_nfd), b"V2_NFD_WAV_BYTES").unwrap();

    // Legacy v0.9 manifest.json (format_version: 2, no min_reader_schema / capabilities)
    let manifest = json!({
        "format_version": 2,
        "mode": "managed",
        "library_id": lib_id,
        "name": "CanaryV09SchemaV2",
        "created_at_ms": 1_700_000_000_000i64
    });
    fs::write(
        lib_dir.join("manifest.json"),
        serde_json::to_vec_pretty(&manifest).unwrap(),
    )
    .unwrap();

    let conn = Connection::open(lib_dir.join("catalog.sqlite")).unwrap();
    conn.execute_batch(
        "PRAGMA journal_mode = WAL;
         PRAGMA foreign_keys = ON;",
    )
    .unwrap();
    conn.execute_batch(SCHEMA_V1_DDL).unwrap();
    conn.execute_batch(SCHEMA_V2_TABLES_DDL).unwrap();
    // Exact v0.9 Schema v2 column additions (NO v3/v4 tables or columns!)
    conn.execute_batch(
        "ALTER TABLE assets ADD COLUMN xmp_mtime_ns INTEGER NOT NULL DEFAULT 0;
         ALTER TABLE assets ADD COLUMN rotation_deg INTEGER NOT NULL DEFAULT 0;
         ALTER TABLE assets ADD COLUMN focal_x REAL;
         ALTER TABLE assets ADD COLUMN focal_y REAL;
         ALTER TABLE assets ADD COLUMN media_flags INTEGER NOT NULL DEFAULT 0;
         ALTER TABLE assets ADD COLUMN frame_count INTEGER NOT NULL DEFAULT 1;
         ALTER TABLE assets ADD COLUMN raw_preview_offset INTEGER;
         ALTER TABLE assets ADD COLUMN raw_preview_len INTEGER;
         ALTER TABLE assets ADD COLUMN color_profile TEXT;
         ALTER TABLE moodboard_nodes ADD COLUMN rotation REAL NOT NULL DEFAULT 0.0;
         ALTER TABLE moodboard_nodes ADD COLUMN locked INTEGER NOT NULL DEFAULT 0;
         ALTER TABLE moodboard_nodes ADD COLUMN kind TEXT NOT NULL DEFAULT 'asset';
         ALTER TABLE moodboard_nodes ADD COLUMN meta_json TEXT;",
    )
    .unwrap();

    conn.execute(
        "INSERT INTO library_meta (key, value) VALUES
            ('schema_version', '2'),
            ('library_id', ?1),
            ('mode', 'managed'),
            ('name', 'CanaryV09SchemaV2'),
            ('created_at_ms', '1700000000000'),
            ('updated_at_ms', '1700000000000'),
            ('undo_cursor', '0'),
            ('sync_safe_mode', '0')",
        params![lib_id],
    )
    .unwrap();

    conn.execute(
        "INSERT INTO folders (id, parent_id, name, created_at_ms, updated_at_ms)
         VALUES ('F_V2_ROOT', NULL, 'V09 Design', 1700000000000, 1700000000000)",
        [],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO tags (id, name, name_lower, is_starred, in_history, updated_at_ms)
         VALUES (1, 'LegacyV2', 'legacyv2', 1, 1, 1700000000000)",
        [],
    )
    .unwrap();

    // Asset 1: NFC path + legacy media_flags = 5 (HAS_ALPHA | HDR)
    conn.execute(
        "INSERT INTO assets (id, root_id, rel_path, name, ext, width, height, size_bytes, btime_ms, mtime_ms, star, media_flags)
         VALUES ('V2A001', 'managed', ?1, 'caf\u{00E9}_海报', 'png', 1920, 1080, 16, 1700000001000, 1700000001000, 5, 5)",
        params![rel_nfc],
    )
    .unwrap();
    // Asset 2: NFD path + audio_waveforms BPM for v2->v3 backfill verification
    conn.execute(
        "INSERT INTO assets (id, root_id, rel_path, name, ext, size_bytes, duration_sec, btime_ms, mtime_ms, star, media_flags)
         VALUES ('V2A002', 'managed', ?1, 're\u{0301}sume\u{0301}_设计', 'wav', 16, 12.5, 1700000002000, 1700000002000, 4, 0)",
        params![rel_nfd],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO asset_folders (asset_id, folder_id, added_at_ms) VALUES ('V2A001', 'F_V2_ROOT', 1700000001000)",
        [],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO asset_tags (asset_id, tag_id, is_shadow) VALUES ('V2A001', 1, 0)",
        [],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO audio_waveforms (asset_id, peaks, sample_rate, bitrate_kbps, bpm, updated_at_ms)
         VALUES ('V2A002', X'01020304', 48000, 1536, 128.5, 1700000002000)",
        [],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO moodboards (id, name, canvas_state_json, updated_at_ms)
         VALUES ('MB_V2', 'V2 Board', '{\"zoom\":1.0}', 1700000002000)",
        [],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO moodboard_nodes (id, board_id, asset_id, x, y, w, h, z_index, note, rotation, locked, kind)
         VALUES ('N_V2_1', 'MB_V2', 'V2A001', 10.0, 20.0, 300.0, 200.0, 1, 'v2 note', 0.0, 0, 'asset')",
        [],
    )
    .unwrap();
    // Legacy v2 workflow_kv sync_tombstones entry -> must migrate to Schema v4 `sync_tombstones`!
    conn.execute(
        "INSERT INTO workflow_kv (section, key, value_json, updated_at_ms)
         VALUES ('sync_tombstones', 'tag:deleted_v2_tag', '{\"deletedAtMs\":1700000009000}', 1700000009000)",
        [],
    )
    .unwrap();
    conn.execute_batch("PRAGMA user_version = 2; PRAGMA wal_checkpoint(TRUNCATE);")
        .unwrap();
}

fn build_frozen_v3_trovelib(lib_dir: &Path, lib_id: &str) {
    fs::create_dir_all(lib_dir.join("media/0a")).unwrap();
    fs::create_dir_all(lib_dir.join("media/0b")).unwrap();
    fs::create_dir_all(lib_dir.join("attachments")).unwrap();

    let rel_nfc = "0a/V3A001__e\u{0301}clair_v3.png"; // NFD on disk
    let rel_nfd = "0b/V3A002__na\u{00EF}ve_v3.md"; // NFC on disk
    fs::write(lib_dir.join("media").join(rel_nfc), b"V3_IMG_BYTES").unwrap();
    fs::write(lib_dir.join("media").join(rel_nfd), b"# V3 Markdown Note").unwrap();

    let manifest = json!({
        "format_version": 3,
        "mode": "managed",
        "library_id": lib_id,
        "name": "CanaryV095SchemaV3",
        "created_at_ms": 1_710_000_000_000i64
    });
    fs::write(
        lib_dir.join("manifest.json"),
        serde_json::to_vec_pretty(&manifest).unwrap(),
    )
    .unwrap();

    let conn = Connection::open(lib_dir.join("catalog.sqlite")).unwrap();
    conn.execute_batch(
        "PRAGMA journal_mode = WAL;
         PRAGMA foreign_keys = ON;",
    )
    .unwrap();
    conn.execute_batch(SCHEMA_V1_DDL).unwrap();
    conn.execute_batch(SCHEMA_V2_TABLES_DDL).unwrap();
    // Apply exact historical v0.9.5 Schema v3 DDL WITH the legacy hard-coded enum CHECK constraints!
    conn.execute_batch(
        "ALTER TABLE assets ADD COLUMN xmp_mtime_ns INTEGER NOT NULL DEFAULT 0;
         ALTER TABLE assets ADD COLUMN rotation_deg INTEGER NOT NULL DEFAULT 0;
         ALTER TABLE assets ADD COLUMN focal_x REAL;
         ALTER TABLE assets ADD COLUMN focal_y REAL;
         ALTER TABLE assets ADD COLUMN media_flags INTEGER NOT NULL DEFAULT 0;
         ALTER TABLE assets ADD COLUMN frame_count INTEGER NOT NULL DEFAULT 1;
         ALTER TABLE assets ADD COLUMN raw_preview_offset INTEGER;
         ALTER TABLE assets ADD COLUMN raw_preview_len INTEGER;
         ALTER TABLE assets ADD COLUMN color_profile TEXT;
         ALTER TABLE assets ADD COLUMN domain INTEGER NOT NULL DEFAULT 0;
         ALTER TABLE assets ADD COLUMN representation INTEGER NOT NULL DEFAULT 0;
         ALTER TABLE assets ADD COLUMN subtype INTEGER NOT NULL DEFAULT 0;
         ALTER TABLE assets ADD COLUMN card_grammar INTEGER NOT NULL DEFAULT 0;
         ALTER TABLE assets ADD COLUMN traits INTEGER NOT NULL DEFAULT 0;
         ALTER TABLE assets ADD COLUMN compound_kind INTEGER NOT NULL DEFAULT 0;
         ALTER TABLE assets ADD COLUMN compound_count INTEGER NOT NULL DEFAULT 0;
         ALTER TABLE assets ADD COLUMN bundle_policy INTEGER NOT NULL DEFAULT 0;
         ALTER TABLE moodboard_nodes ADD COLUMN rotation REAL NOT NULL DEFAULT 0.0;
         ALTER TABLE moodboard_nodes ADD COLUMN locked INTEGER NOT NULL DEFAULT 0;
         ALTER TABLE moodboard_nodes ADD COLUMN kind TEXT NOT NULL DEFAULT 'asset';
         ALTER TABLE moodboard_nodes ADD COLUMN meta_json TEXT;

         CREATE TABLE asset_members (
             id                  TEXT PRIMARY KEY,
             parent_asset_id     TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
             root_id             TEXT NOT NULL DEFAULT 'managed',
             rel_path            TEXT NOT NULL,
             role                TEXT NOT NULL,
             is_primary          INTEGER NOT NULL DEFAULT 0,
             sort_order          INTEGER NOT NULL DEFAULT 0,
             frame_index         INTEGER,
             weight_value        INTEGER,
             sub_label           TEXT NOT NULL DEFAULT '',
             ext                 TEXT NOT NULL DEFAULT '',
             size_bytes          INTEGER NOT NULL DEFAULT 0,
             width               REAL,
             height              REAL,
             fs_dev              INTEGER,
             fs_ino              INTEGER,
             file_mtime_ns       INTEGER NOT NULL DEFAULT 0,
             content_prefix_sha1 BLOB,
             content_sha256      BLOB,
             is_missing          INTEGER NOT NULL DEFAULT 0,
             meta_json           TEXT,
             UNIQUE(root_id, rel_path)
         ) STRICT;

         CREATE TABLE bundle_suppressions (
             root_id       TEXT NOT NULL,
             dir_rel       TEXT NOT NULL,
             group_key     TEXT NOT NULL,
             created_at_ms INTEGER NOT NULL,
             PRIMARY KEY (root_id, dir_rel, group_key)
         ) STRICT;

         CREATE TABLE asset_payloads (
             asset_id       TEXT PRIMARY KEY REFERENCES assets(id) ON DELETE CASCADE,
             payload_kind   TEXT NOT NULL CHECK (payload_kind IN ('bookmark','palette','prompt','note','clip','snippet')),
             schema_version INTEGER NOT NULL DEFAULT 1,
             mime           TEXT NOT NULL DEFAULT 'application/json',
             body_text      TEXT NOT NULL DEFAULT '',
             body_json      TEXT,
             preview_text   TEXT NOT NULL DEFAULT '',
             content_sha256 BLOB,
             updated_at_ms  INTEGER NOT NULL
         ) STRICT;

         CREATE TABLE asset_domain_meta (
             asset_id              TEXT PRIMARY KEY REFERENCES assets(id) ON DELETE CASCADE,
             font_family           TEXT,
             font_subfamily        TEXT,
             font_style_cls        TEXT,
             font_license          TEXT,
             font_cjk_mask         INTEGER NOT NULL DEFAULT 0,
             font_axes_json        TEXT,
             audio_bpm             REAL,
             audio_key             TEXT,
             audio_lufs            REAL,
             audio_ucs_cat         TEXT,
             mesh_triangles        INTEGER,
             mesh_materials        INTEGER,
             pbr_slots_mask        INTEGER NOT NULL DEFAULT 0,
             aigc_arch             TEXT,
             page_count            INTEGER,
             code_lang             TEXT,
             aggregation_key       TEXT,
             embedded_preview_json TEXT,
             meta_json             TEXT,
             updated_at_ms         INTEGER NOT NULL
         ) STRICT;

         CREATE TABLE asset_text_content (
             asset_id      TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
             source_kind   TEXT NOT NULL CHECK (source_kind IN ('ocr','transcript','markdown','pdf','epub','code','subtitle')),
             chunk_index   INTEGER NOT NULL DEFAULT 0,
             ts_start_sec  REAL,
             ts_end_sec    REAL,
             lang          TEXT,
             text          TEXT NOT NULL DEFAULT '',
             updated_at_ms INTEGER NOT NULL,
             PRIMARY KEY (asset_id, source_kind, chunk_index)
         ) STRICT;

         CREATE TABLE asset_links (
             src_asset_id  TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
             dst_asset_id  TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
             link_kind     TEXT NOT NULL CHECK (link_kind IN ('derived','reference','variant','source','board_edge')),
             meta_json     TEXT,
             created_at_ms INTEGER NOT NULL,
             PRIMARY KEY (src_asset_id, dst_asset_id, link_kind)
         ) STRICT;",
    )
    .unwrap();

    conn.execute(
        "INSERT INTO library_meta (key, value) VALUES
            ('schema_version', '3'),
            ('library_id', ?1),
            ('mode', 'managed'),
            ('name', 'CanaryV095SchemaV3'),
            ('created_at_ms', '1710000000000'),
            ('updated_at_ms', '1710000000000'),
            ('undo_cursor', '0'),
            ('sync_safe_mode', '0')",
        params![lib_id],
    )
    .unwrap();

    conn.execute(
        "INSERT INTO assets (id, root_id, rel_path, name, ext, size_bytes, btime_ms, mtime_ms, star, domain, traits)
         VALUES ('V3A001', 'managed', ?1, 'e\u{0301}clair_v3', 'png', 12, 1710000001000, 1710000001000, 5, 1, 7)",
        params![rel_nfc],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO assets (id, root_id, rel_path, name, ext, size_bytes, btime_ms, mtime_ms, star, domain, traits)
         VALUES ('V3A002', 'managed', ?1, 'na\u{00EF}ve_v3', 'md', 18, 1710000002000, 1710000002000, 3, 6, 0)",
        params![rel_nfd],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO asset_payloads (asset_id, payload_kind, body_text, updated_at_ms)
         VALUES ('V3A002', 'note', 'v3 frozen markdown note', 1710000002000)",
        [],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO asset_text_content (asset_id, source_kind, chunk_index, text, updated_at_ms)
         VALUES ('V3A002', 'markdown', 0, 'searchable v3 markdown body', 1710000002000)",
        [],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO asset_links (src_asset_id, dst_asset_id, link_kind, created_at_ms)
         VALUES ('V3A001', 'V3A002', 'reference', 1710000002000)",
        [],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO asset_domain_meta (asset_id, code_lang, page_count, updated_at_ms)
         VALUES ('V3A002', 'markdown', 2, 1710000002000)",
        [],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO workflow_kv (section, key, value_json, updated_at_ms)
         VALUES ('watch_stats', 'V3A001', '{\"pc\":3,\"ws\":42}', 1710000002000)",
        [],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO workflow_kv (section, key, value_json, updated_at_ms)
         VALUES ('sync_tombstones', 'folder:OLD_V3_FOLDER', '{\"deletedAtMs\":1710000005000}', 1710000005000)",
        [],
    )
    .unwrap();
    conn.execute_batch("PRAGMA user_version = 3; PRAGMA wal_checkpoint(TRUNCATE);")
        .unwrap();
}

#[test]
fn golden_v08_eagle_library_and_schema_v1_upgrade_canary() {
    let _env_guard = ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let tmp = TempDirGuard::new("v08_eagle_and_v1");
    let state = ScopedStateDir::set(tmp.path().join("state"));

    // --- Part A: Authentic frozen v0.8 Eagle `.library` fixture with NFC + NFD filenames ---
    let eagle_dir = tmp.path().join("CanaryV08.library");
    let item1_dir = eagle_dir.join("images/EAG0000000001.info");
    let item2_dir = eagle_dir.join("images/EAG0000000002.info");
    fs::create_dir_all(&item1_dir).unwrap();
    fs::create_dir_all(&item2_dir).unwrap();

    let eagle_meta = json!({
        "folders": [{
            "id": "EF_ROOT",
            "name": "v0.8 Reference",
            "description": "Frozen Eagle v0.8 folder",
            "children": [{
                "id": "EF_CHILD",
                "name": "Posters",
                "children": []
            }]
        }],
        "smartFolders": [{
            "id": "ESF_1",
            "name": "5 Star",
            "conditions": [{"match": "AND", "rules": [{"property": "star", "method": "equal", "value": 5}]}]
        }],
        "modificationTime": 1_690_000_000_000i64,
        "applicationVersion": "4.0.0"
    });
    fs::write(
        eagle_dir.join("metadata.json"),
        serde_json::to_vec_pretty(&eagle_meta).unwrap(),
    )
    .unwrap();
    fs::write(
        eagle_dir.join("tags.json"),
        br#"{"historyTags":["v08","poster"],"starredTags":["v08"]}"#,
    )
    .unwrap();
    fs::write(
        eagle_dir.join("mtime.json"),
        br#"{"EAG0000000001":1690000001000,"EAG0000000002":1690000002000,"all":2}"#,
    )
    .unwrap();

    let nfc_name = "caf\u{00E9}_海报";
    let nfd_name = "cafe\u{0301}_草图";
    fs::write(
        item1_dir.join("metadata.json"),
        serde_json::to_vec(&json!({
            "id": "EAG0000000001",
            "name": nfc_name,
            "ext": "png",
            "size": 12,
            "btime": 1_690_000_001_000i64,
            "mtime": 1_690_000_001_000i64,
            "tags": ["v08", "poster"],
            "folders": ["EF_CHILD"],
            "isDeleted": false,
            "star": 5,
            "width": 800,
            "height": 600
        }))
        .unwrap(),
    )
    .unwrap();
    fs::write(item1_dir.join(format!("{nfc_name}.png")), b"EAGLE_V08_01").unwrap();

    fs::write(
        item2_dir.join("metadata.json"),
        serde_json::to_vec(&json!({
            "id": "EAG0000000002",
            "name": nfd_name,
            "ext": "jpg",
            "size": 12,
            "btime": 1_690_000_002_000i64,
            "mtime": 1_690_000_002_000i64,
            "tags": ["v08"],
            "folders": ["EF_ROOT"],
            "isDeleted": false,
            "star": 4,
            "width": 1200,
            "height": 900
        }))
        .unwrap(),
    )
    .unwrap();
    fs::write(item2_dir.join(format!("{nfd_name}.jpg")), b"EAGLE_V08_02").unwrap();

    let eagle_meta_before = fs::read(eagle_dir.join("metadata.json")).unwrap();
    let probe = probe_library(&eagle_dir, Some(&state.dir));
    assert_eq!(probe.library_kind, LibraryKind::EagleLegacy);

    // Losslessly ingest v0.8 Eagle fixture into a Schema v4 `.trovelib` and verify source untouched
    let converted_dir = tmp.path().join("FromV08Eagle.trovelib");
    let mut store_v4 = Store::create_managed(&converted_dir, "FromV08Eagle").unwrap();
    store_v4
        .create_folders_batch(
            &[
                FolderCreate {
                    id: "EF_ROOT".into(),
                    parent_id: None,
                    name: "v0.8 Reference".into(),
                    description: "Frozen Eagle v0.8 folder".into(),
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
                    id: "EF_CHILD".into(),
                    parent_id: Some("EF_ROOT".into()),
                    name: "Posters".into(),
                    description: String::new(),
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
            ],
            "ingest eagle folders",
        )
        .unwrap();

    let rel1 = format!("01/EAG0000000001__{nfc_name}.png");
    let rel2 = format!("02/EAG0000000002__{nfd_name}.jpg");
    fs::create_dir_all(converted_dir.join("media/01")).unwrap();
    fs::create_dir_all(converted_dir.join("media/02")).unwrap();
    fs::copy(
        item1_dir.join(format!("{nfc_name}.png")),
        converted_dir.join("media").join(&rel1),
    )
    .unwrap();
    fs::copy(
        item2_dir.join(format!("{nfd_name}.jpg")),
        converted_dir.join("media").join(&rel2),
    )
    .unwrap();
    store_v4
        .upsert_assets_batch(
            &[
                AssetUpsert {
                    asset: AssetRow {
                        id: "EAG0000000001".into(),
                        root_id: "managed".into(),
                        rel_path: rel1.clone(),
                        fs_dev: None,
                        fs_ino: None,
                        content_prefix_sha1: None,
                        content_sha256: None,
                        name: nfc_name.into(),
                        ext: "png".into(),
                        mime: Some("image/png".into()),
                        width: Some(800.0),
                        height: Some(600.0),
                        size_bytes: 12,
                        duration_sec: None,
                        btime_ms: 1_690_000_001_000,
                        mtime_ms: 1_690_000_001_000,
                        file_mtime_ns: 0,
                        star: 5,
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
                        extra_json: None,
                    },
                    folder_ids: vec!["EF_CHILD".into()],
                    tags: vec!["v08".into(), "poster".into()],
                    shadow_tags: Vec::new(),
                    exif: None,
                    ai_meta: None,
                    ocr: None,
                    person_ids: Vec::new(),
                },
                AssetUpsert {
                    asset: AssetRow {
                        id: "EAG0000000002".into(),
                        root_id: "managed".into(),
                        rel_path: rel2.clone(),
                        fs_dev: None,
                        fs_ino: None,
                        content_prefix_sha1: None,
                        content_sha256: None,
                        name: nfd_name.into(),
                        ext: "jpg".into(),
                        mime: Some("image/jpeg".into()),
                        width: Some(1200.0),
                        height: Some(900.0),
                        size_bytes: 12,
                        duration_sec: None,
                        btime_ms: 1_690_000_002_000,
                        mtime_ms: 1_690_000_002_000,
                        file_mtime_ns: 0,
                        star: 4,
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
                        extra_json: None,
                    },
                    folder_ids: vec!["EF_ROOT".into()],
                    tags: vec!["v08".into()],
                    shadow_tags: Vec::new(),
                    exif: None,
                    ai_meta: None,
                    ocr: None,
                    person_ids: Vec::new(),
                },
            ],
            "ingest v0.8 eagle assets",
        )
        .unwrap();
    assert_eq!(fs::read(eagle_dir.join("metadata.json")).unwrap(), eagle_meta_before);
    assert_eq!(
        fs::read(store_v4.resolve_asset_abs_path("managed", &rel1).unwrap()).unwrap(),
        b"EAGLE_V08_01"
    );
    assert_eq!(
        fs::read(store_v4.resolve_asset_abs_path("managed", &rel2).unwrap()).unwrap(),
        b"EAGLE_V08_02"
    );

    // --- Part B: Frozen Schema v1 `.trovelib` -> Schema v4 lossless upgrade + VACUUM INTO backup ---
    let v1_dir = tmp.path().join("CanaryV08SchemaV1.trovelib");
    fs::create_dir_all(v1_dir.join("media/01")).unwrap();
    fs::create_dir_all(v1_dir.join("attachments")).unwrap();
    fs::write(v1_dir.join("media/01/V1A001.png"), b"V1_BYTES").unwrap();
    fs::write(
        v1_dir.join("manifest.json"),
        serde_json::to_vec_pretty(&json!({
            "format_version": 1,
            "mode": "managed",
            "library_id": "canary_v1_lib",
            "name": "CanaryV1",
            "created_at_ms": 1_690_000_000_000i64
        }))
        .unwrap(),
    )
    .unwrap();
    {
        let conn = Connection::open(v1_dir.join("catalog.sqlite")).unwrap();
        conn.execute_batch("PRAGMA journal_mode = WAL; PRAGMA foreign_keys = ON;")
            .unwrap();
        conn.execute_batch(SCHEMA_V1_DDL).unwrap();
        conn.execute(
            "INSERT INTO library_meta (key, value) VALUES
                ('schema_version', '1'), ('library_id', 'canary_v1_lib'),
                ('mode', 'managed'), ('name', 'CanaryV1'), ('undo_cursor', '0')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO assets (id, root_id, rel_path, name, ext, size_bytes, btime_ms, mtime_ms, star)
             VALUES ('V1A001', 'managed', '01/V1A001.png', 'V1Hero', 'png', 8, 1690000000000, 1690000000000, 5)",
            [],
        )
        .unwrap();
        conn.execute_batch("PRAGMA user_version = 1; PRAGMA wal_checkpoint(TRUNCATE);")
            .unwrap();
    }

    let upgraded_v1 = Store::open_managed(&v1_dir).expect("upgrade Schema v1 -> v4");
    let uv: i32 = upgraded_v1
        .conn()
        .query_row("PRAGMA user_version", [], |r| r.get(0))
        .unwrap();
    assert_eq!(uv, SCHEMA_VERSION);
    let cnt: i64 = upgraded_v1
        .conn()
        .query_row("SELECT COUNT(*) FROM assets WHERE id = 'V1A001'", [], |r| r.get(0))
        .unwrap();
    assert_eq!(cnt, 1);
    assert_no_backup_inside_package(&v1_dir);

    let backups = list_sqlite_files(&state.backups_dir());
    let v1_bak = backups
        .iter()
        .find(|p| p.file_name().unwrap().to_string_lossy().contains("canary_v1_lib_v1_pre_v4_"))
        .expect("mandatory out-of-library VACUUM INTO backup missing for Schema v1 -> v4");
    let bak_conn = Connection::open_with_flags(v1_bak, OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
    let bak_ver: i32 = bak_conn.query_row("PRAGMA user_version", [], |r| r.get(0)).unwrap();
    assert_eq!(bak_ver, 1, "hot backup must preserve pre-upgrade Schema v1 snapshot");
}

#[test]
fn golden_v09_schema_v2_upgrade_canary_with_nfc_nfd_and_hot_backup() {
    let _env_guard = ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let tmp = TempDirGuard::new("v09_schema_v2");
    let state = ScopedStateDir::set(tmp.path().join("state"));

    let v2_dir = tmp.path().join("CanaryV09.trovelib");
    build_frozen_v2_trovelib(&v2_dir, "canary_v2_lib");

    let store = Store::open_managed(&v2_dir).expect("lossless Schema v2 -> v4 upgrade");
    assert!(store.is_writable());
    assert!(!store.has_sync_conflict());

    // 1. Verify Schema v4 version & upgraded manifest.json
    let ver: i32 = store
        .conn()
        .query_row("PRAGMA user_version", [], |r| r.get(0))
        .unwrap();
    assert_eq!(ver, SCHEMA_VERSION);
    let manifest: Value =
        serde_json::from_str(&fs::read_to_string(v2_dir.join("manifest.json")).unwrap()).unwrap();
    assert_eq!(manifest["format_version"], json!(4));
    assert_eq!(manifest["min_reader_schema"], json!(4));
    assert!(manifest["capabilities"].as_array().is_some_and(|a| !a.is_empty()));

    // 2. Verify mandatory out-of-library VACUUM INTO backup
    assert_no_backup_inside_package(&v2_dir);
    let backups = list_sqlite_files(&state.backups_dir());
    let v2_bak = backups
        .iter()
        .find(|p| p.file_name().unwrap().to_string_lossy().contains("canary_v2_lib_v2_pre_v4_"))
        .expect("mandatory out-of-library VACUUM INTO backup missing for Schema v2 -> v4");
    assert!(fs::metadata(v2_bak).unwrap().len() > 0);
    let bak_conn = Connection::open_with_flags(v2_bak, OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
    let bak_ver: i32 = bak_conn.query_row("PRAGMA user_version", [], |r| r.get(0)).unwrap();
    assert_eq!(bak_ver, 2, "pre-upgrade hot backup must capture exact Schema v2 state");
    let bak_assets: i64 = bak_conn
        .query_row("SELECT COUNT(*) FROM assets", [], |r| r.get(0))
        .unwrap();
    assert_eq!(bak_assets, 2);

    // 3. Verify 100% lossless preservation & migrations:
    //    - media_flags -> traits
    //    - audio_waveforms.bpm -> asset_domain_meta.audio_bpm
    //    - workflow_kv(sync_tombstones) -> sync_tombstones
    //    - NFC + NFD files intact & resolvable
    let traits_a1: i64 = store
        .conn()
        .query_row("SELECT traits FROM assets WHERE id = 'V2A001'", [], |r| r.get(0))
        .unwrap();
    assert_eq!(traits_a1, 5, "legacy v2 media_flags must be preserved into traits");

    let bpm_a2: f64 = store
        .conn()
        .query_row(
            "SELECT audio_bpm FROM asset_domain_meta WHERE asset_id = 'V2A002'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert!((bpm_a2 - 128.5).abs() < 1e-6, "audio_waveforms.bpm must backfill to asset_domain_meta");

    let tomb_cnt: i64 = store
        .conn()
        .query_row(
            "SELECT COUNT(*) FROM sync_tombstones WHERE entity_type = 'tag' AND entity_id = 'deleted_v2_tag'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(tomb_cnt, 1, "legacy workflow_kv sync_tombstone must migrate to sync_tombstones");

    let rel1: String = store
        .conn()
        .query_row("SELECT rel_path FROM assets WHERE id = 'V2A001'", [], |r| r.get(0))
        .unwrap();
    let rel2: String = store
        .conn()
        .query_row("SELECT rel_path FROM assets WHERE id = 'V2A002'", [], |r| r.get(0))
        .unwrap();
    assert_eq!(
        fs::read(store.resolve_asset_abs_path("managed", &rel1).unwrap()).unwrap(),
        b"V2_NFC_PNG_BYTES"
    );
    assert_eq!(
        fs::read(store.resolve_asset_abs_path("managed", &rel2).unwrap()).unwrap(),
        b"V2_NFD_WAV_BYTES"
    );

    // 4. Verify all 5 Schema v4 tables exist + traits_ext column accepts writes
    for tbl in [
        "moodboard_edges",
        "asset_refs",
        "visual_trails",
        "trail_steps",
        "asset_preservation",
        "sync_tombstones",
    ] {
        let exists: i64 = store
            .conn()
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?1",
                params![tbl],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(exists, 1, "Schema v4 table {tbl} missing after v2->v4 upgrade");
    }
    store
        .conn()
        .execute("UPDATE assets SET traits_ext = 42 WHERE id = 'V2A001'", [])
        .unwrap();
    let hc = store.health_check().unwrap();
    assert!(hc.quick_check_ok);
}

#[test]
fn golden_v095_schema_v3_strict_check_relaxation_upgrade_canary() {
    let _env_guard = ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let tmp = TempDirGuard::new("v095_schema_v3");
    let state = ScopedStateDir::set(tmp.path().join("state"));

    let v3_dir = tmp.path().join("CanaryV095.trovelib");
    build_frozen_v3_trovelib(&v3_dir, "canary_v3_lib");

    let store = Store::open_managed(&v3_dir).expect("lossless Schema v3 -> v4 upgrade");
    let ver: i32 = store
        .conn()
        .query_row("PRAGMA user_version", [], |r| r.get(0))
        .unwrap();
    assert_eq!(ver, SCHEMA_VERSION);

    // 1. Mandatory out-of-library VACUUM INTO backup captured exact v3 state
    assert_no_backup_inside_package(&v3_dir);
    let backups = list_sqlite_files(&state.backups_dir());
    let v3_bak = backups
        .iter()
        .find(|p| p.file_name().unwrap().to_string_lossy().contains("canary_v3_lib_v3_pre_v4_"))
        .expect("mandatory out-of-library VACUUM INTO backup missing for Schema v3 -> v4");
    let bak_conn = Connection::open_with_flags(v3_bak, OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
    let bak_ver: i32 = bak_conn.query_row("PRAGMA user_version", [], |r| r.get(0)).unwrap();
    assert_eq!(bak_ver, 3);

    // 2. All pre-existing v3 rows in rebuilt tables (`asset_payloads`, `asset_text_content`, `asset_links`) survived 100%!
    let payload_text: String = store
        .conn()
        .query_row(
            "SELECT body_text FROM asset_payloads WHERE asset_id = 'V3A002'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(payload_text, "v3 frozen markdown note");

    let text_chunk: String = store
        .conn()
        .query_row(
            "SELECT text FROM asset_text_content WHERE asset_id = 'V3A002' AND source_kind = 'markdown'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(text_chunk, "searchable v3 markdown body");

    let link_cnt: i64 = store
        .conn()
        .query_row(
            "SELECT COUNT(*) FROM asset_links WHERE src_asset_id = 'V3A001' AND dst_asset_id = 'V3A002' AND link_kind = 'reference'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(link_cnt, 1);

    // 3. Relaxed v4 open-enum CHECK constraints now accept new kinds (legacy v3 CHECK would reject these!)
    store
        .conn()
        .execute(
            "INSERT INTO asset_payloads (asset_id, payload_kind, body_text, updated_at_ms)
             VALUES ('V3A001', 'v4_open_payload', 'ok', 1720000000000)",
            [],
        )
        .expect("v4 relaxed asset_payloads must accept open payload_kind");
    store
        .conn()
        .execute(
            "INSERT INTO asset_text_content (asset_id, source_kind, chunk_index, text, updated_at_ms)
             VALUES ('V3A001', 'v4_asr_chunk', 0, 'ok', 1720000000000)",
            [],
        )
        .expect("v4 relaxed asset_text_content must accept open source_kind");
    store
        .conn()
        .execute(
            "INSERT INTO asset_links (src_asset_id, dst_asset_id, link_kind, created_at_ms)
             VALUES ('V3A002', 'V3A001', 'v4_warburg_edge', 1720000000000)",
            [],
        )
        .expect("v4 relaxed asset_links must accept open link_kind");

    // 4. Legacy workflow_kv tombstones migrated to `sync_tombstones`
    let tomb_cnt: i64 = store
        .conn()
        .query_row(
            "SELECT COUNT(*) FROM sync_tombstones WHERE entity_type = 'folder' AND entity_id = 'OLD_V3_FOLDER'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(tomb_cnt, 1);

    // 5. v4 cascade trigger cleans orphan `workflow_kv` (`watch_stats`) on asset deletion
    store
        .conn()
        .execute("DELETE FROM assets WHERE id = 'V3A001'", [])
        .unwrap();
    let orphan_kv: i64 = store
        .conn()
        .query_row(
            "SELECT COUNT(*) FROM workflow_kv WHERE section = 'watch_stats' AND key = 'V3A001'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(orphan_kv, 0, "v4 trigger must clean orphan workflow_kv on asset delete");

    let hc = store.health_check().unwrap();
    assert!(hc.quick_check_ok);
}

#[test]
fn golden_legacy_sync_conflict_blocks_upgrade_until_resolved() {
    let _env_guard = ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let tmp = TempDirGuard::new("sync_conflict_canary");
    let state = ScopedStateDir::set(tmp.path().join("state"));

    let conflict_patterns = [
        "catalog.sync-conflict-20260101-120000-ABCD123.sqlite",
        "catalog (Mac's conflicted copy 2026-01-01).sqlite",
        "catalog.sqlite-conflict",
    ];

    for (idx, conflict_name) in conflict_patterns.iter().enumerate() {
        let lib_dir = tmp.path().join(format!("ConflictedV3_{idx}.trovelib"));
        let lib_id = format!("canary_conflict_{idx}");
        build_frozen_v3_trovelib(&lib_dir, &lib_id);

        // Plant simulated cloud sync conflict copy alongside catalog.sqlite
        let conflict_file = lib_dir.join(conflict_name);
        fs::copy(lib_dir.join("catalog.sqlite"), &conflict_file).unwrap();
        let catalog_bytes_before = fs::read(lib_dir.join("catalog.sqlite")).unwrap();

        // Opening conflicted legacy library MUST enter read-only protection with ZERO writes/upgrades!
        {
            let ro_store = Store::open_managed(&lib_dir).expect("open conflicted v3 read-only");
            assert!(
                ro_store.has_sync_conflict(),
                "must detect conflict copy {conflict_name}"
            );
            assert!(
                !ro_store.is_writable(),
                "conflicted library must set is_writable=false"
            );
            let ver: i32 = ro_store
                .conn()
                .query_row("PRAGMA user_version", [], |r| r.get(0))
                .unwrap();
            assert_eq!(
                ver, 3,
                "conflicted v3 library must NOT silently mutate/upgrade schema"
            );
            // Any mutation attempt must fail closed
            assert!(
                ro_store.checkpoint(true).is_err(),
                "writes/checkpoints must be refused while conflicted"
            );
        }
        assert_eq!(
            fs::read(lib_dir.join("catalog.sqlite")).unwrap(),
            catalog_bytes_before,
            "catalog.sqlite bytes must remain untouched while conflicted"
        );

        // Once user resolves/removes the conflict copy, reopening upgrades cleanly to Schema v4 + VACUUM INTO backup!
        fs::remove_file(&conflict_file).unwrap();
        let rw_store = Store::open_managed(&lib_dir).expect("upgrade after conflict cleared");
        assert!(!rw_store.has_sync_conflict());
        assert!(rw_store.is_writable());
        let ver_after: i32 = rw_store
            .conn()
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .unwrap();
        assert_eq!(ver_after, SCHEMA_VERSION);
        assert_no_backup_inside_package(&lib_dir);

        let expected_prefix = format!("{lib_id}_v3_pre_v4_");
        let backups = list_sqlite_files(&state.backups_dir());
        assert!(
            backups
                .iter()
                .any(|p| p.file_name().unwrap().to_string_lossy().contains(&expected_prefix)),
            "expected out-of-library hot backup matching {expected_prefix}"
        );
    }
}

#[test]
fn forward_compat_schema_v5_read_only_downgrade_canary() {
    let tmp = TempDirGuard::new("forward_compat_v5");

    // Case 1: Schema v5 declaring min_reader_schema = 4 -> automatic read-only preview!
    let lib_compat = tmp.path().join("FutureV5Compat.trovelib");
    {
        let st = Store::create_managed(&lib_compat, "FutureCompat").unwrap();
        st.conn()
            .execute(
                "INSERT INTO library_meta (key, value) VALUES ('schema_version', '5'), ('min_reader_schema', '4')
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                [],
            )
            .unwrap();
        st.conn()
            .execute_batch("PRAGMA user_version = 5; PRAGMA wal_checkpoint(TRUNCATE);")
            .unwrap();
    }
    let m_path = lib_compat.join("manifest.json");
    let mut m: Value = serde_json::from_str(&fs::read_to_string(&m_path).unwrap()).unwrap();
    m["format_version"] = json!(5);
    m["min_reader_schema"] = json!(4);
    fs::write(&m_path, serde_json::to_vec_pretty(&m).unwrap()).unwrap();

    let ro = Store::open_managed(&lib_compat).expect("v5 with min_reader_schema=4 opens read-only");
    assert!(ro.is_forward_compat_readonly());
    assert!(!ro.is_writable());

    // Case 2: Schema v5 declaring min_reader_schema = 5 -> fail-closed UnsupportedSchemaVersion(5)!
    let lib_incompat = tmp.path().join("FutureV5Strict.trovelib");
    {
        let st = Store::create_managed(&lib_incompat, "FutureStrict").unwrap();
        st.conn()
            .execute(
                "INSERT INTO library_meta (key, value) VALUES ('schema_version', '5'), ('min_reader_schema', '5')
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                [],
            )
            .unwrap();
        st.conn()
            .execute_batch("PRAGMA user_version = 5; PRAGMA wal_checkpoint(TRUNCATE);")
            .unwrap();
    }
    let m2_path = lib_incompat.join("manifest.json");
    let mut m2: Value = serde_json::from_str(&fs::read_to_string(&m2_path).unwrap()).unwrap();
    m2["format_version"] = json!(5);
    m2["min_reader_schema"] = json!(5);
    fs::write(&m2_path, serde_json::to_vec_pretty(&m2).unwrap()).unwrap();

    let err = Store::open_managed(&lib_incompat).err().expect("v5 with min_reader_schema=5 must fail closed");
    assert!(
        matches!(err, StoreError::UnsupportedSchemaVersion(5)),
        "expected UnsupportedSchemaVersion(5), got {err:?}"
    );
}
