//! SQLite Schema v4 DDL (`PRAGMA user_version = 4; STRICT`), transactional `v1/v2/v3 -> v4`
//! migrator with mandatory pre-upgrade `VACUUM INTO` hot backup, forward-compatible read-only
//! downgrade (`user_version > 4` with `min_reader_schema <= 4`), and connection PRAGMA contract.
//!
//! Hard rule:
//! - Small/medium libraries (`< 50,000` assets) NEVER create an `fts_assets` FTS5 virtual table
//!   (zero DB bloat, zero write amplification; Rust memory substring search runs in `<1 ms`).
//! - Large libraries (`>= 50,000` assets or explicit `ensure_fts_index()`) may opt into
//!   `fts_assets` (`trigram`), with the non-negotiable invariant that ANY query term with
//!   `< 3` Unicode chars (e.g. 1–2 char CJK `"设计"`) ALWAYS falls back to Rust in-memory search
//!   (and SQL `instr` over `asset_text_content` only when cold text chunks exist).

use rusqlite::{params, Connection, OptionalExtension};
use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};

use crate::{now_ms, StoreError, StoreResult};

pub const SCHEMA_VERSION: i32 = 4;
pub const MIN_SUPPORTED_SCHEMA_VERSION: i32 = 1;

/// Reserved `.trovelib/attachments/` subdirectories pre-whitelisted in Schema v4 for v1.0/v1.1
/// causal oplog, encrypted vault containers, and Reed-Solomon parity shields.
pub const MANAGED_ATTACHMENTS_RESERVED_SUBDIRS: &[&str] = &["oplog", "vault", "parity"];

/// All recognized `.trovelib/attachments/` subdirectories (current + reserved v1.1).
pub const MANAGED_ATTACHMENTS_ALLOWED_SUBDIRS: &[&str] = &[
    "previews",
    "sync-leases",
    "web_archives",
    "oplog",
    "vault",
    "parity",
];

/// Returns `true` when `rel_path` (normalized with `/`) lies inside one of the reserved
/// `.trovelib/attachments/{oplog,vault,parity}/` subdirectories.
pub fn is_reserved_attachment_rel(rel_path: &str) -> bool {
    let norm = rel_path.replace('\\', "/");
    let trimmed = norm.trim_start_matches('/');
    let Some(rest) = trimmed.strip_prefix("attachments/") else {
        return false;
    };
    let head = rest.split('/').next().unwrap_or("");
    MANAGED_ATTACHMENTS_RESERVED_SUBDIRS.contains(&head)
}

/// Outcome of `check_or_migrate_schema_with_hint`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SchemaCheckOutcome {
    /// Database is at `SCHEMA_VERSION` and ready for normal read/write operations.
    Ready { backup_path: Option<PathBuf> },
    /// Database has `user_version > SCHEMA_VERSION`, but explicitly declares
    /// `min_reader_schema <= SCHEMA_VERSION`, so the connection was downgraded to
    /// `PRAGMA query_only = ON` read-only preview mode instead of rejecting the library.
    ForwardCompatReadOnly {
        schema_version: i32,
        min_reader_schema: i32,
    },
}

/// Minimum asset count for automatic on-demand FTS5 activation (`maybe_ensure_fts_index`).
pub const FTS_AUTO_THRESHOLD: usize = 50_000;

/// Connection initialization PRAGMAs enforced on every WAL-mode open/create.
/// Explicitly disables Apple `libsqlite3`'s `DEFAULT_CKPTFULLFSYNC` (`F_FULLFSYNC`) 10x cliff.
pub const INIT_PRAGMAS_WAL: &str = r#"
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA fullfsync = OFF;
PRAGMA checkpoint_fullfsync = OFF;
PRAGMA busy_timeout = 5000;
PRAGMA foreign_keys = ON;
"#;

/// Journal-mode-neutral PRAGMAs applied before checking `library_meta['sync_safe_mode']`
/// so opening a Sync-Safe (`DELETE`) library never transiently switches it to `WAL`.
pub const COMMON_SAFE_PRAGMAS: &str = r#"
PRAGMA synchronous = NORMAL;
PRAGMA fullfsync = OFF;
PRAGMA checkpoint_fullfsync = OFF;
PRAGMA busy_timeout = 5000;
PRAGMA foreign_keys = ON;
"#;

/// Sync-Safe mode PRAGMAs (single-file `DELETE` journal for iCloud / Syncthing folders).
pub const SYNC_SAFE_PRAGMAS: &str = r#"
PRAGMA wal_checkpoint(TRUNCATE);
PRAGMA journal_mode = DELETE;
PRAGMA synchronous = NORMAL;
PRAGMA fullfsync = OFF;
PRAGMA checkpoint_fullfsync = OFF;
PRAGMA busy_timeout = 5000;
PRAGMA foreign_keys = ON;
"#;

/// Strict read-only PRAGMAs applied when a sync-conflict copy is detected.
pub const READONLY_CONFLICT_PRAGMAS: &str = r#"
PRAGMA busy_timeout = 5000;
PRAGMA query_only = ON;
"#;

/// On-demand FTS5 virtual table DDL (v3: includes `body_text` & `domain_text`; only created
/// explicitly or for `>= 50,000` assets).
pub const FTS5_CREATE_DDL: &str = r#"
CREATE VIRTUAL TABLE IF NOT EXISTS fts_assets USING fts5(
    asset_id UNINDEXED,
    name,
    annotation,
    url,
    tags,
    ai_text,
    exif_text,
    ocr_text,
    body_text,
    domain_text,
    tokenize = 'trigram'
);
"#;

/// Complete Schema v1 DDL (STRICT tables, foreign keys, covering indexes, NO `fts_assets`).
pub const SCHEMA_V1_DDL: &str = r#"
CREATE TABLE IF NOT EXISTS library_meta (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS in_place_roots (
    root_id           TEXT PRIMARY KEY,
    label             TEXT NOT NULL,
    abs_path          TEXT NOT NULL,
    volume_uuid       TEXT,
    root_dev          INTEGER,
    root_ino          INTEGER,
    ignore_globs_json TEXT NOT NULL DEFAULT '[]',
    xmp_mode          TEXT NOT NULL DEFAULT 'off' CHECK (xmp_mode IN ('off','read','readwrite'))
) STRICT;

CREATE TABLE IF NOT EXISTS assets (
    id                  TEXT PRIMARY KEY,
    root_id             TEXT NOT NULL DEFAULT 'managed',
    rel_path            TEXT NOT NULL,
    fs_dev              INTEGER,
    fs_ino              INTEGER,
    content_prefix_sha1 BLOB,
    content_sha256      BLOB,
    name                TEXT NOT NULL,
    ext                 TEXT NOT NULL,
    mime                TEXT,
    width               REAL,
    height              REAL,
    size_bytes          INTEGER NOT NULL DEFAULT 0,
    duration_sec        REAL,
    btime_ms            INTEGER NOT NULL,
    mtime_ms            INTEGER NOT NULL,
    file_mtime_ns       INTEGER NOT NULL DEFAULT 0,
    star                INTEGER NOT NULL DEFAULT 0 CHECK (star BETWEEN 0 AND 5),
    triage              INTEGER NOT NULL DEFAULT 0 CHECK (triage BETWEEN 0 AND 2),
    is_deleted          INTEGER NOT NULL DEFAULT 0,
    deleted_at_ms       INTEGER,
    is_missing          INTEGER NOT NULL DEFAULT 0,
    url                 TEXT NOT NULL DEFAULT '',
    annotation          TEXT NOT NULL DEFAULT '',
    dominant_rgb        INTEGER,
    palettes_json       TEXT,
    thumb_rel_path      TEXT,
    thumb_max_dim       INTEGER NOT NULL DEFAULT 0,
    ai_privacy          INTEGER NOT NULL DEFAULT 0,
    extra_json          TEXT,
    UNIQUE(root_id, rel_path)
) STRICT;

CREATE INDEX IF NOT EXISTS idx_assets_dev_ino   ON assets(fs_dev, fs_ino) WHERE fs_ino IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_assets_btime     ON assets(is_deleted, btime_ms DESC);
CREATE INDEX IF NOT EXISTS idx_assets_size_pref ON assets(size_bytes, content_prefix_sha1);
CREATE INDEX IF NOT EXISTS idx_assets_root_del  ON assets(root_id, is_deleted);

CREATE TABLE IF NOT EXISTS asset_exif (
    asset_id      TEXT PRIMARY KEY REFERENCES assets(id) ON DELETE CASCADE,
    camera        TEXT,
    lens          TEXT,
    iso           REAL,
    aperture      REAL,
    focal_length  REAL,
    shutter_sec   REAL,
    taken_at_ms   INTEGER,
    orientation   INTEGER,
    color_space   TEXT,
    gps_lat       REAL,
    gps_lon       REAL,
    raw_exif_json TEXT
) STRICT;

CREATE TABLE IF NOT EXISTS asset_ai_meta (
    asset_id        TEXT PRIMARY KEY REFERENCES assets(id) ON DELETE CASCADE,
    generator       TEXT,
    prompt          TEXT NOT NULL DEFAULT '',
    negative_prompt TEXT NOT NULL DEFAULT '',
    model_name      TEXT,
    model_hash      TEXT,
    sampler         TEXT,
    scheduler       TEXT,
    seed            TEXT,
    steps           INTEGER,
    cfg_scale       REAL,
    loras_json      TEXT,
    workflow_json   TEXT,
    raw_params_text TEXT
) STRICT;

CREATE TABLE IF NOT EXISTS asset_ocr (
    asset_id      TEXT PRIMARY KEY REFERENCES assets(id) ON DELETE CASCADE,
    text          TEXT NOT NULL DEFAULT '',
    empty_stamp   TEXT,
    lang          TEXT,
    updated_at_ms INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS folders (
    id                  TEXT PRIMARY KEY,
    parent_id           TEXT REFERENCES folders(id) ON DELETE SET NULL,
    name                TEXT NOT NULL,
    description         TEXT NOT NULL DEFAULT '',
    icon                TEXT NOT NULL DEFAULT '',
    icon_color          TEXT NOT NULL DEFAULT '',
    source              TEXT NOT NULL DEFAULT 'virtual' CHECK (source IN ('virtual','fs')),
    fs_rel_dir          TEXT,
    sort_order          INTEGER NOT NULL DEFAULT 0,
    order_by            TEXT NOT NULL DEFAULT 'GLOBAL',
    sort_increase       INTEGER NOT NULL DEFAULT 1,
    password_hash       TEXT NOT NULL DEFAULT '',
    password_tips       TEXT NOT NULL DEFAULT '',
    ai_indexing_allowed INTEGER NOT NULL DEFAULT 1,
    mcp_visible         INTEGER NOT NULL DEFAULT 1,
    cloud_ai_allowed    INTEGER NOT NULL DEFAULT 0,
    blueprint_json      TEXT,
    created_at_ms       INTEGER NOT NULL,
    updated_at_ms       INTEGER NOT NULL,
    extra_json          TEXT
) STRICT;

CREATE INDEX IF NOT EXISTS idx_folders_parent ON folders(parent_id, sort_order);
CREATE INDEX IF NOT EXISTS idx_folders_fs_rel ON folders(fs_rel_dir) WHERE fs_rel_dir IS NOT NULL;

CREATE TABLE IF NOT EXISTS asset_folders (
    asset_id    TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
    folder_id   TEXT NOT NULL REFERENCES folders(id) ON DELETE CASCADE,
    added_at_ms INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (asset_id, folder_id)
) STRICT;

CREATE INDEX IF NOT EXISTS idx_af_folder ON asset_folders(folder_id);

CREATE TABLE IF NOT EXISTS tags (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    name          TEXT NOT NULL,
    name_lower    TEXT NOT NULL UNIQUE,
    is_starred    INTEGER NOT NULL DEFAULT 0,
    in_history    INTEGER NOT NULL DEFAULT 1,
    color         TEXT,
    updated_at_ms INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS asset_tags (
    asset_id  TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
    tag_id    INTEGER NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
    is_shadow INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (asset_id, tag_id, is_shadow)
) STRICT;

CREATE INDEX IF NOT EXISTS idx_at_tag ON asset_tags(tag_id);

CREATE TABLE IF NOT EXISTS tag_groups (
    id          TEXT PRIMARY KEY,
    name        TEXT NOT NULL,
    color       TEXT,
    description TEXT,
    sort_order  INTEGER NOT NULL DEFAULT 0
) STRICT;

CREATE TABLE IF NOT EXISTS tag_group_members (
    group_id       TEXT NOT NULL REFERENCES tag_groups(id) ON DELETE CASCADE,
    tag_name_lower TEXT NOT NULL,
    sort_order     INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (group_id, tag_name_lower)
) STRICT;

CREATE TABLE IF NOT EXISTS smart_folders (
    id              TEXT PRIMARY KEY,
    parent_id       TEXT,
    name            TEXT NOT NULL,
    icon            TEXT NOT NULL DEFAULT '',
    icon_color      TEXT NOT NULL DEFAULT '',
    description     TEXT NOT NULL DEFAULT '',
    conditions_json TEXT NOT NULL,
    sort_order      INTEGER NOT NULL DEFAULT 0,
    updated_at_ms   INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS saved_filters (
    id            TEXT PRIMARY KEY,
    name          TEXT NOT NULL,
    rule_json     TEXT NOT NULL,
    sort_order    INTEGER NOT NULL DEFAULT 0,
    updated_at_ms INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS stacks (
    id            TEXT PRIMARY KEY,
    name          TEXT NOT NULL,
    lead_asset_id TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
    created_at_ms INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS stack_members (
    stack_id TEXT NOT NULL REFERENCES stacks(id) ON DELETE CASCADE,
    asset_id TEXT NOT NULL UNIQUE REFERENCES assets(id) ON DELETE CASCADE,
    position INTEGER NOT NULL,
    PRIMARY KEY (stack_id, asset_id)
) STRICT;

CREATE TABLE IF NOT EXISTS tag_synonyms (
    alias_lower TEXT PRIMARY KEY,
    canonical   TEXT NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS tag_parents (
    child_lower      TEXT NOT NULL,
    parent_canonical TEXT NOT NULL,
    PRIMARY KEY (child_lower, parent_canonical)
) STRICT;

CREATE TABLE IF NOT EXISTS exclusive_folder_groups (
    id              TEXT PRIMARY KEY,
    name            TEXT NOT NULL,
    folder_ids_json TEXT NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS auto_triage_rules (
    id         TEXT PRIMARY KEY,
    name       TEXT NOT NULL,
    enabled    INTEGER NOT NULL DEFAULT 1,
    rule_json  TEXT NOT NULL,
    sort_order INTEGER NOT NULL DEFAULT 0
) STRICT;

CREATE TABLE IF NOT EXISTS moodboards (
    id                TEXT PRIMARY KEY,
    name              TEXT NOT NULL,
    canvas_state_json TEXT,
    updated_at_ms     INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS moodboard_nodes (
    id       TEXT PRIMARY KEY,
    board_id TEXT NOT NULL REFERENCES moodboards(id) ON DELETE CASCADE,
    asset_id TEXT NOT NULL,
    x        REAL NOT NULL,
    y        REAL NOT NULL,
    w        REAL NOT NULL,
    h        REAL NOT NULL,
    z_index  INTEGER NOT NULL,
    note     TEXT NOT NULL DEFAULT ''
) STRICT;

CREATE INDEX IF NOT EXISTS idx_moodboard_nodes_board ON moodboard_nodes(board_id, z_index);

CREATE TABLE IF NOT EXISTS people (
    id       TEXT PRIMARY KEY,
    name     TEXT NOT NULL DEFAULT '',
    seq      INTEGER NOT NULL,
    favorite INTEGER NOT NULL DEFAULT 0,
    hidden   INTEGER NOT NULL DEFAULT 0
) STRICT;

CREATE TABLE IF NOT EXISTS asset_people (
    asset_id  TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
    person_id TEXT NOT NULL REFERENCES people(id) ON DELETE CASCADE,
    PRIMARY KEY (asset_id, person_id)
) STRICT;

CREATE INDEX IF NOT EXISTS idx_ap_person ON asset_people(person_id);

CREATE TABLE IF NOT EXISTS undo_log (
    seq           INTEGER PRIMARY KEY AUTOINCREMENT,
    op            TEXT NOT NULL,
    label         TEXT NOT NULL,
    created_at_ms INTEGER NOT NULL,
    undo_ops_json TEXT NOT NULL,
    redo_ops_json TEXT NOT NULL,
    fs_state      TEXT NOT NULL DEFAULT 'committed' CHECK (fs_state IN ('pending','committed'))
) STRICT;
"#;

/// Incremental Schema v2 tables & indexes (idempotent, applied on both fresh v2 creation and `v1 -> v2` migration).
pub const SCHEMA_V2_TABLES_DDL: &str = r#"
CREATE INDEX IF NOT EXISTS idx_assets_sha256 ON assets(content_sha256) WHERE content_sha256 IS NOT NULL;

CREATE TABLE IF NOT EXISTS asset_quality (
    asset_id        TEXT PRIMARY KEY REFERENCES assets(id) ON DELETE CASCADE,
    aesthetic_score REAL,
    is_utility      INTEGER NOT NULL DEFAULT 0,
    blur_score      REAL,
    eyes_closed     INTEGER NOT NULL DEFAULT 0,
    sharp_score     REAL,
    updated_at_ms   INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS asset_ai_enrichment (
    asset_id         TEXT PRIMARY KEY REFERENCES assets(id) ON DELETE CASCADE,
    caption          TEXT NOT NULL DEFAULT '',
    style            TEXT NOT NULL DEFAULT '',
    lighting         TEXT NOT NULL DEFAULT '',
    mood             TEXT NOT NULL DEFAULT '',
    shadow_tags_json TEXT,
    model_id         TEXT,
    updated_at_ms    INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS video_keyframes (
    asset_id       TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
    frame_idx      INTEGER NOT NULL,
    ts_sec         REAL NOT NULL,
    thumb_rel_path TEXT,
    extra_json     TEXT,
    PRIMARY KEY (asset_id, frame_idx)
) STRICT;

CREATE INDEX IF NOT EXISTS idx_vkf_asset_ts ON video_keyframes(asset_id, ts_sec);

CREATE TABLE IF NOT EXISTS dup_ignore_pairs (
    asset_a       TEXT NOT NULL,
    asset_b       TEXT NOT NULL,
    created_at_ms INTEGER NOT NULL,
    PRIMARY KEY (asset_a, asset_b)
) STRICT;

CREATE TABLE IF NOT EXISTS audio_waveforms (
    asset_id      TEXT PRIMARY KEY REFERENCES assets(id) ON DELETE CASCADE,
    peaks         BLOB NOT NULL,
    sample_rate   INTEGER,
    bitrate_kbps  INTEGER,
    bpm           REAL,
    updated_at_ms INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS workflow_kv (
    section       TEXT NOT NULL,
    key           TEXT NOT NULL,
    value_json    TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL,
    PRIMARY KEY (section, key)
) STRICT;
"#;

/// Schema v3 additive DDL: 6 STRICT tables for Compound Bundles, Virtual Payloads,
/// Sparse Domain Metadata, Chunked Full-Text Content, and Cross-Asset Links.
/// Existing Schema v2 `audio_waveforms` is preserved and inherited without duplication.
pub const SCHEMA_V3_TABLES_DDL: &str = r#"
CREATE TABLE IF NOT EXISTS asset_members (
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

CREATE INDEX IF NOT EXISTS idx_am_parent  ON asset_members(parent_asset_id, sort_order, id);
CREATE INDEX IF NOT EXISTS idx_am_dev_ino ON asset_members(fs_dev, fs_ino) WHERE fs_ino IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_am_role    ON asset_members(parent_asset_id, role);

CREATE TABLE IF NOT EXISTS bundle_suppressions (
    root_id       TEXT NOT NULL,
    dir_rel       TEXT NOT NULL,
    group_key     TEXT NOT NULL,
    created_at_ms INTEGER NOT NULL,
    PRIMARY KEY (root_id, dir_rel, group_key)
) STRICT;

CREATE TABLE IF NOT EXISTS asset_payloads (
    asset_id       TEXT PRIMARY KEY REFERENCES assets(id) ON DELETE CASCADE,
    payload_kind   TEXT NOT NULL CHECK (length(payload_kind) > 0),
    schema_version INTEGER NOT NULL DEFAULT 1,
    mime           TEXT NOT NULL DEFAULT 'application/json',
    body_text      TEXT NOT NULL DEFAULT '',
    body_json      TEXT,
    preview_text   TEXT NOT NULL DEFAULT '',
    content_sha256 BLOB,
    updated_at_ms  INTEGER NOT NULL
) STRICT;

CREATE INDEX IF NOT EXISTS idx_ap_kind ON asset_payloads(payload_kind);

CREATE TABLE IF NOT EXISTS asset_domain_meta (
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

CREATE INDEX IF NOT EXISTS idx_adm_font_fam       ON asset_domain_meta(font_family COLLATE NOCASE) WHERE font_family IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_adm_font_fam_lower ON asset_domain_meta(lower(font_family)) WHERE font_family IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_adm_audio_bpm      ON asset_domain_meta(audio_bpm) WHERE audio_bpm IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_adm_code_lang      ON asset_domain_meta(code_lang) WHERE code_lang IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_adm_agg_key        ON asset_domain_meta(aggregation_key) WHERE aggregation_key IS NOT NULL;

CREATE TABLE IF NOT EXISTS asset_text_content (
    asset_id      TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
    source_kind   TEXT NOT NULL CHECK (length(source_kind) > 0),
    chunk_index   INTEGER NOT NULL DEFAULT 0,
    ts_start_sec  REAL,
    ts_end_sec    REAL,
    lang          TEXT,
    text          TEXT NOT NULL DEFAULT '',
    updated_at_ms INTEGER NOT NULL,
    PRIMARY KEY (asset_id, source_kind, chunk_index)
) STRICT;

DROP INDEX IF EXISTS idx_atc_asset;

CREATE TABLE IF NOT EXISTS asset_links (
    src_asset_id  TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
    dst_asset_id  TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
    link_kind     TEXT NOT NULL CHECK (length(link_kind) > 0),
    meta_json     TEXT,
    created_at_ms INTEGER NOT NULL,
    PRIMARY KEY (src_asset_id, dst_asset_id, link_kind)
) STRICT;

CREATE INDEX IF NOT EXISTS idx_al_dst ON asset_links(dst_asset_id);
"#;

/// Schema v4 additive STRICT DDL: 5 strict-FK tables (`moodboard_edges`, `asset_refs`,
/// `visual_trails` + `trail_steps`, `asset_preservation`, `sync_tombstones`) plus
/// cascade cleanup trigger for direct asset-keyed `workflow_kv` rows on `DELETE FROM assets`.
pub const SCHEMA_V4_TABLES_DDL: &str = r#"
-- 1. Moodboard edges (replaces machine-local JSON; syncs with catalog)
CREATE TABLE IF NOT EXISTS moodboard_edges (
    id              TEXT PRIMARY KEY,
    board_id        TEXT NOT NULL REFERENCES moodboards(id) ON DELETE CASCADE,
    from_node_id    TEXT NOT NULL REFERENCES moodboard_nodes(id) ON DELETE CASCADE,
    to_node_id      TEXT NOT NULL REFERENCES moodboard_nodes(id) ON DELETE CASCADE,
    relation_kind   TEXT NOT NULL DEFAULT 'related' CHECK (length(relation_kind) > 0),
    label           TEXT NOT NULL DEFAULT '',
    color_hex       TEXT NOT NULL DEFAULT '#38BDF8',
    sync_asset_link INTEGER NOT NULL DEFAULT 1,
    updated_at_ms   INTEGER NOT NULL
) STRICT;
CREATE INDEX IF NOT EXISTS idx_mbe_board ON moodboard_edges(board_id);

-- 2. Unified asset references (cross-modal excerpts + external document backlinks)
CREATE TABLE IF NOT EXISTS asset_refs (
    id             TEXT PRIMARY KEY,
    asset_id       TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
    ref_kind       TEXT NOT NULL CHECK (length(ref_kind) > 0),
    target_uri     TEXT NOT NULL,
    title          TEXT NOT NULL DEFAULT '',
    anchor_json    TEXT,
    note           TEXT NOT NULL DEFAULT '',
    verified_at_ms INTEGER NOT NULL DEFAULT 0,
    updated_at_ms  INTEGER NOT NULL
) STRICT;
CREATE INDEX IF NOT EXISTS idx_arefs_asset ON asset_refs(asset_id, ref_kind);
CREATE INDEX IF NOT EXISTS idx_arefs_uri   ON asset_refs(target_uri);

-- 3. Branchable visual trails
CREATE TABLE IF NOT EXISTS visual_trails (
    id            TEXT PRIMARY KEY,
    name          TEXT NOT NULL,
    description   TEXT NOT NULL DEFAULT '',
    created_at_ms INTEGER NOT NULL,
    updated_at_ms INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS trail_steps (
    id             TEXT PRIMARY KEY,
    trail_id       TEXT NOT NULL REFERENCES visual_trails(id) ON DELETE CASCADE,
    parent_step_id TEXT REFERENCES trail_steps(id) ON DELETE SET NULL,
    asset_id       TEXT REFERENCES assets(id) ON DELETE CASCADE,
    ref_id         TEXT REFERENCES asset_refs(id) ON DELETE SET NULL,
    anchor_uri     TEXT NOT NULL DEFAULT '',
    note           TEXT NOT NULL DEFAULT '',
    sort_order     INTEGER NOT NULL DEFAULT 0,
    created_at_ms  INTEGER NOT NULL
) STRICT;
CREATE INDEX IF NOT EXISTS idx_tsteps_trail ON trail_steps(trail_id, sort_order);

-- 4. Archival fixity & C2PA verification status (composite PK covers primary asset, members & revisions)
CREATE TABLE IF NOT EXISTS asset_preservation (
    asset_id            TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
    member_id           TEXT NOT NULL DEFAULT '',
    preservation_tier   INTEGER NOT NULL DEFAULT 0,
    last_scrub_at_ms    INTEGER NOT NULL DEFAULT 0,
    last_scrub_status   TEXT NOT NULL DEFAULT 'pending' CHECK (length(last_scrub_status) > 0),
    parity_rel_path     TEXT,
    parity_redundancy   INTEGER NOT NULL DEFAULT 0,
    c2pa_trust_status   TEXT NOT NULL DEFAULT 'none' CHECK (length(c2pa_trust_status) > 0),
    c2pa_verified_at_ms INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (asset_id, member_id)
) STRICT;
CREATE INDEX IF NOT EXISTS idx_ap_scrub ON asset_preservation(last_scrub_status, last_scrub_at_ms);

-- 5. Structured edge & entity tombstones (prevents M:N zombie resurrection & 20k truncation)
CREATE TABLE IF NOT EXISTS sync_tombstones (
    entity_type TEXT NOT NULL,
    entity_id   TEXT NOT NULL,
    edge_key    TEXT NOT NULL DEFAULT '',
    hlc         TEXT NOT NULL,
    PRIMARY KEY (entity_type, entity_id, edge_key)
) STRICT;
CREATE INDEX IF NOT EXISTS idx_stomb_hlc ON sync_tombstones(hlc);

-- Cascade cleanup for direct asset-keyed workflow_kv sections on DELETE FROM assets
CREATE TRIGGER IF NOT EXISTS trg_assets_delete_cleanup_workflow_kv
AFTER DELETE ON assets
BEGIN
    DELETE FROM workflow_kv
    WHERE section IN ('watch_stats', 'video_bookmarks', 'font_activated')
      AND key = OLD.id;
END;
"#;

pub(crate) const FTS5_V3_INSERT_SELECT_SQL: &str = "\
INSERT INTO fts_assets (rowid, asset_id, name, annotation, url, tags, ai_text, exif_text, ocr_text, body_text, domain_text)
SELECT
    a.rowid,
    a.id,
    a.name,
    a.annotation,
    a.url,
    COALESCE((
        SELECT group_concat(t.name, ' ')
        FROM asset_tags at JOIN tags t ON t.id = at.tag_id
        WHERE at.asset_id = a.id
    ), ''),
    trim(
        COALESCE((
            SELECT trim(COALESCE(ai.prompt, '') || ' ' || COALESCE(ai.negative_prompt, '') || ' ' || COALESCE(ai.model_name, '') || ' ' || COALESCE(ai.generator, '') || ' ' || COALESCE(ai.seed, '') || ' ' || COALESCE(ai.sampler, ''))
            FROM asset_ai_meta ai WHERE ai.asset_id = a.id
        ), '')
        || ' ' ||
        COALESCE((
            SELECT trim(COALESCE(ae.caption, '') || ' ' || COALESCE(ae.style, '') || ' ' || COALESCE(ae.lighting, '') || ' ' || COALESCE(ae.mood, ''))
            FROM asset_ai_enrichment ae WHERE ae.asset_id = a.id
        ), '')
    ),
    COALESCE((
        SELECT trim(COALESCE(ex.camera, '') || ' ' || COALESCE(ex.lens, ''))
        FROM asset_exif ex WHERE ex.asset_id = a.id
    ), ''),
    COALESCE((
        SELECT ocr.text FROM asset_ocr ocr WHERE ocr.asset_id = a.id
    ), ''),
    COALESCE((
        SELECT trim(
            COALESCE((SELECT p.body_text FROM asset_payloads p WHERE p.asset_id = a.id), '')
            || ' ' ||
            COALESCE((SELECT group_concat(tc.text, ' ') FROM asset_text_content tc WHERE tc.asset_id = a.id), '')
        )
    ), ''),
    COALESCE((
        SELECT trim(
            COALESCE(dm.font_family, '') || ' ' || COALESCE(dm.font_subfamily, '') || ' ' ||
            COALESCE(dm.font_license, '') || ' ' || COALESCE(dm.audio_key, '') || ' ' ||
            COALESCE(dm.audio_ucs_cat, '') || ' ' || COALESCE(dm.aigc_arch, '') || ' ' ||
            COALESCE(dm.code_lang, '')
        )
        FROM asset_domain_meta dm WHERE dm.asset_id = a.id
    ), '')
FROM assets a";

pub(crate) const FTS5_V2_INSERT_SELECT_SQL: &str = "\
INSERT INTO fts_assets (rowid, asset_id, name, annotation, url, tags, ai_text, exif_text, ocr_text)
SELECT
    a.rowid,
    a.id,
    a.name,
    a.annotation,
    a.url,
    COALESCE((
        SELECT group_concat(t.name, ' ')
        FROM asset_tags at JOIN tags t ON t.id = at.tag_id
        WHERE at.asset_id = a.id
    ), ''),
    trim(
        COALESCE((
            SELECT trim(COALESCE(ai.prompt, '') || ' ' || COALESCE(ai.negative_prompt, '') || ' ' || COALESCE(ai.model_name, '') || ' ' || COALESCE(ai.generator, '') || ' ' || COALESCE(ai.seed, '') || ' ' || COALESCE(ai.sampler, ''))
            FROM asset_ai_meta ai WHERE ai.asset_id = a.id
        ), '')
        || ' ' ||
        COALESCE((
            SELECT trim(COALESCE(ae.caption, '') || ' ' || COALESCE(ae.style, '') || ' ' || COALESCE(ae.lighting, '') || ' ' || COALESCE(ae.mood, ''))
            FROM asset_ai_enrichment ae WHERE ae.asset_id = a.id
        ), '')
    ),
    COALESCE((
        SELECT trim(COALESCE(ex.camera, '') || ' ' || COALESCE(ex.lens, ''))
        FROM asset_exif ex WHERE ex.asset_id = a.id
    ), ''),
    COALESCE((
        SELECT ocr.text FROM asset_ocr ocr WHERE ocr.asset_id = a.id
    ), '')
FROM assets a";

pub(crate) fn table_columns(conn: &Connection, table: &str) -> StoreResult<HashSet<String>> {
    let sql = format!("PRAGMA table_info({table})");
    let mut stmt = conn.prepare(&sql)?;
    let rows = stmt.query_map([], |r| r.get::<_, String>(1))?;
    let mut out = HashSet::new();
    for item in rows {
        out.insert(item?.to_ascii_lowercase());
    }
    Ok(out)
}

/// Rebuild all rows in `fts_assets` inside the caller's open transaction/connection.
/// Automatically detects v3 (`body_text`/`domain_text`) vs legacy v2 FTS5 schema.
pub(crate) fn rebuild_fts_in_tx(conn: &Connection) -> StoreResult<()> {
    let fts_cols = table_columns(conn, "fts_assets")?;
    conn.execute("DELETE FROM fts_assets", [])?;
    if fts_cols.contains("body_text") && fts_cols.contains("domain_text") {
        conn.execute(FTS5_V3_INSERT_SELECT_SQL, [])?;
    } else {
        conn.execute(FTS5_V2_INSERT_SELECT_SQL, [])?;
    }
    Ok(())
}

fn ensure_v2_columns(conn: &Connection) -> StoreResult<()> {
    let asset_cols = table_columns(conn, "assets")?;
    let asset_additions: &[(&str, &str)] = &[
        ("xmp_mtime_ns", "ALTER TABLE assets ADD COLUMN xmp_mtime_ns INTEGER NOT NULL DEFAULT 0"),
        ("rotation_deg", "ALTER TABLE assets ADD COLUMN rotation_deg INTEGER NOT NULL DEFAULT 0"),
        ("focal_x", "ALTER TABLE assets ADD COLUMN focal_x REAL"),
        ("focal_y", "ALTER TABLE assets ADD COLUMN focal_y REAL"),
        ("media_flags", "ALTER TABLE assets ADD COLUMN media_flags INTEGER NOT NULL DEFAULT 0"),
        ("frame_count", "ALTER TABLE assets ADD COLUMN frame_count INTEGER NOT NULL DEFAULT 1"),
        ("raw_preview_offset", "ALTER TABLE assets ADD COLUMN raw_preview_offset INTEGER"),
        ("raw_preview_len", "ALTER TABLE assets ADD COLUMN raw_preview_len INTEGER"),
        ("color_profile", "ALTER TABLE assets ADD COLUMN color_profile TEXT"),
    ];
    for &(col, ddl) in asset_additions {
        if !asset_cols.contains(col) {
            conn.execute_batch(ddl)?;
        }
    }

    let mb_cols = table_columns(conn, "moodboard_nodes")?;
    let mb_additions: &[(&str, &str)] = &[
        ("rotation", "ALTER TABLE moodboard_nodes ADD COLUMN rotation REAL NOT NULL DEFAULT 0.0"),
        ("locked", "ALTER TABLE moodboard_nodes ADD COLUMN locked INTEGER NOT NULL DEFAULT 0"),
        ("kind", "ALTER TABLE moodboard_nodes ADD COLUMN kind TEXT NOT NULL DEFAULT 'asset'"),
        ("meta_json", "ALTER TABLE moodboard_nodes ADD COLUMN meta_json TEXT"),
    ];
    for &(col, ddl) in mb_additions {
        if !mb_cols.contains(col) {
            conn.execute_batch(ddl)?;
        }
    }
    Ok(())
}

fn ensure_v3_columns(conn: &Connection) -> StoreResult<()> {
    let asset_cols = table_columns(conn, "assets")?;
    let asset_additions: &[(&str, &str)] = &[
        ("domain", "ALTER TABLE assets ADD COLUMN domain INTEGER NOT NULL DEFAULT 0"),
        ("representation", "ALTER TABLE assets ADD COLUMN representation INTEGER NOT NULL DEFAULT 0"),
        ("subtype", "ALTER TABLE assets ADD COLUMN subtype INTEGER NOT NULL DEFAULT 0"),
        ("card_grammar", "ALTER TABLE assets ADD COLUMN card_grammar INTEGER NOT NULL DEFAULT 0"),
        ("traits", "ALTER TABLE assets ADD COLUMN traits INTEGER NOT NULL DEFAULT 0"),
        ("compound_kind", "ALTER TABLE assets ADD COLUMN compound_kind INTEGER NOT NULL DEFAULT 0"),
        ("compound_count", "ALTER TABLE assets ADD COLUMN compound_count INTEGER NOT NULL DEFAULT 0"),
        ("bundle_policy", "ALTER TABLE assets ADD COLUMN bundle_policy INTEGER NOT NULL DEFAULT 0"),
    ];
    for &(col, ddl) in asset_additions {
        if !asset_cols.contains(col) {
            conn.execute_batch(ddl)?;
        }
    }
    conn.execute_batch(
        "CREATE INDEX IF NOT EXISTS idx_assets_domain ON assets(domain, is_deleted);
         CREATE INDEX IF NOT EXISTS idx_assets_repr ON assets(representation, is_deleted);",
    )?;
    ensure_v3_indexes(conn)?;
    Ok(())
}

/// Idempotently ensure performance-critical indexes exist and drop redundant `idx_atc_asset`
/// across fresh creation, v1/v2->v3 migration, and existing v3 DB opens (zero-write fast path
/// when already converged).
fn ensure_v3_indexes(conn: &Connection) -> StoreResult<()> {
    let mut has_root_del = false;
    let mut has_font_lower = false;
    let mut has_redundant_atc = false;
    {
        let mut stmt = conn.prepare(
            "SELECT name FROM sqlite_master
             WHERE type = 'index'
               AND name IN ('idx_assets_root_del', 'idx_adm_font_fam_lower', 'idx_atc_asset')",
        )?;
        let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
        for row in rows {
            match row?.as_str() {
                "idx_assets_root_del" => has_root_del = true,
                "idx_adm_font_fam_lower" => has_font_lower = true,
                "idx_atc_asset" => has_redundant_atc = true,
                _ => {}
            }
        }
    }
    if has_root_del && has_font_lower && !has_redundant_atc {
        return Ok(());
    }
    conn.execute_batch(
        "CREATE INDEX IF NOT EXISTS idx_assets_root_del ON assets(root_id, is_deleted);
         CREATE INDEX IF NOT EXISTS idx_adm_font_fam_lower ON asset_domain_meta(lower(font_family)) WHERE font_family IS NOT NULL;
         DROP INDEX IF EXISTS idx_atc_asset;",
    )?;
    Ok(())
}

fn maybe_upgrade_existing_fts_to_v3(conn: &Connection) -> StoreResult<()> {
    let has_fts: bool = conn
        .query_row(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'fts_assets'",
            [],
            |_| Ok(true),
        )
        .unwrap_or(false);
    if !has_fts {
        return Ok(());
    }
    let fts_cols = table_columns(conn, "fts_assets")?;
    if fts_cols.contains("body_text") && fts_cols.contains("domain_text") {
        return Ok(());
    }
    conn.execute_batch("DROP TABLE IF EXISTS fts_assets;")?;
    conn.execute_batch(FTS5_CREATE_DDL)?;
    conn.execute(FTS5_V3_INSERT_SELECT_SQL, [])?;
    Ok(())
}

/// Resolve the default out-of-library Trove state directory (`STATE_DIR`).
pub(crate) fn default_state_dir() -> PathBuf {
    if let Ok(raw) = std::env::var("TROVE_STATE_DIR") {
        if let Some(safe) = crate::resolve_safe_state_dir_override(&raw) {
            return safe;
        }
    }
    if let Ok(home) = std::env::var("HOME") {
        let h = home.trim();
        if !h.is_empty() {
            #[cfg(target_os = "macos")]
            {
                return PathBuf::from(h)
                    .join("Library")
                    .join("Application Support")
                    .join("Trove");
            }
            #[cfg(not(target_os = "macos"))]
            {
                return PathBuf::from(h)
                    .join(".local")
                    .join("share")
                    .join("trove");
            }
        }
    }
    std::env::temp_dir().join("trove-state")
}

/// Resolve the default out-of-library backup directory (`STATE_DIR/backups/`).
/// NEVER writes backups inside `.trovelib` or an In-Place user folder!
pub fn default_backups_dir() -> PathBuf {
    default_state_dir().join("backups")
}

/// Enforce the mandatory Trove connection PRAGMAs on every newly opened connection.
pub fn apply_connection_pragmas(conn: &Connection) -> StoreResult<()> {
    conn.execute_batch(INIT_PRAGMAS_WAL)?;
    Ok(())
}

fn ensure_v4_columns(conn: &Connection) -> StoreResult<()> {
    let asset_cols = table_columns(conn, "assets")?;
    if !asset_cols.contains("traits_ext") {
        conn.execute_batch(
            "ALTER TABLE assets ADD COLUMN traits_ext INTEGER NOT NULL DEFAULT 0;",
        )?;
    }
    Ok(())
}

/// Losslessly rebuild v3 `asset_payloads`, `asset_text_content`, and `asset_links` tables if
/// their DDL still carries legacy hard-coded `CHECK (col IN (...))` constraints, relaxing them
/// to `CHECK (length(col) > 0)` (write-layer Rust validation remains enforced).
fn relax_v3_enum_checks_to_v4(conn: &Connection) -> StoreResult<()> {
    let table_sql = |name: &str| -> String {
        conn.query_row(
            "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?1",
            params![name],
            |r| r.get::<_, String>(0),
        )
        .unwrap_or_default()
    };

    let ap_sql = table_sql("asset_payloads");
    if ap_sql.contains("payload_kind IN") || ap_sql.contains("payload_kind in") {
        conn.execute_batch(
            r#"
            ALTER TABLE asset_payloads RENAME TO _v3_asset_payloads;
            CREATE TABLE asset_payloads (
                asset_id       TEXT PRIMARY KEY REFERENCES assets(id) ON DELETE CASCADE,
                payload_kind   TEXT NOT NULL CHECK (length(payload_kind) > 0),
                schema_version INTEGER NOT NULL DEFAULT 1,
                mime           TEXT NOT NULL DEFAULT 'application/json',
                body_text      TEXT NOT NULL DEFAULT '',
                body_json      TEXT,
                preview_text   TEXT NOT NULL DEFAULT '',
                content_sha256 BLOB,
                updated_at_ms  INTEGER NOT NULL
            ) STRICT;
            INSERT INTO asset_payloads (
                asset_id, payload_kind, schema_version, mime, body_text,
                body_json, preview_text, content_sha256, updated_at_ms
            )
            SELECT
                asset_id, payload_kind, schema_version, mime, body_text,
                body_json, preview_text, content_sha256, updated_at_ms
            FROM _v3_asset_payloads;
            DROP TABLE _v3_asset_payloads;
            CREATE INDEX IF NOT EXISTS idx_ap_kind ON asset_payloads(payload_kind);
            "#,
        )?;
    }

    let atc_sql = table_sql("asset_text_content");
    if atc_sql.contains("source_kind IN") || atc_sql.contains("source_kind in") {
        conn.execute_batch(
            r#"
            ALTER TABLE asset_text_content RENAME TO _v3_asset_text_content;
            CREATE TABLE asset_text_content (
                asset_id      TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
                source_kind   TEXT NOT NULL CHECK (length(source_kind) > 0),
                chunk_index   INTEGER NOT NULL DEFAULT 0,
                ts_start_sec  REAL,
                ts_end_sec    REAL,
                lang          TEXT,
                text          TEXT NOT NULL DEFAULT '',
                updated_at_ms INTEGER NOT NULL,
                PRIMARY KEY (asset_id, source_kind, chunk_index)
            ) STRICT;
            INSERT INTO asset_text_content (
                asset_id, source_kind, chunk_index, ts_start_sec, ts_end_sec,
                lang, text, updated_at_ms
            )
            SELECT
                asset_id, source_kind, chunk_index, ts_start_sec, ts_end_sec,
                lang, text, updated_at_ms
            FROM _v3_asset_text_content;
            DROP TABLE _v3_asset_text_content;
            "#,
        )?;
    }

    let al_sql = table_sql("asset_links");
    if al_sql.contains("link_kind IN") || al_sql.contains("link_kind in") {
        conn.execute_batch(
            r#"
            ALTER TABLE asset_links RENAME TO _v3_asset_links;
            CREATE TABLE asset_links (
                src_asset_id  TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
                dst_asset_id  TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
                link_kind     TEXT NOT NULL CHECK (length(link_kind) > 0),
                meta_json     TEXT,
                created_at_ms INTEGER NOT NULL,
                PRIMARY KEY (src_asset_id, dst_asset_id, link_kind)
            ) STRICT;
            INSERT INTO asset_links (
                src_asset_id, dst_asset_id, link_kind, meta_json, created_at_ms
            )
            SELECT
                src_asset_id, dst_asset_id, link_kind, meta_json, created_at_ms
            FROM _v3_asset_links;
            DROP TABLE _v3_asset_links;
            CREATE INDEX IF NOT EXISTS idx_al_dst ON asset_links(dst_asset_id);
            "#,
        )?;
    }

    Ok(())
}

/// Migrate legacy `workflow_kv(section = 'sync_tombstones')` records into the first-class
/// Schema v4 `sync_tombstones` table so upgraded libraries keep full tombstone history.
fn migrate_legacy_workflow_kv_tombstones_to_v4(conn: &Connection) -> StoreResult<()> {
    let has_kv: bool = conn
        .query_row(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'workflow_kv' LIMIT 1",
            [],
            |_| Ok(true),
        )
        .optional()?
        .unwrap_or(false);
    if !has_kv {
        return Ok(());
    }
    let mut rows_to_copy: Vec<(String, String, String)> = Vec::new();
    {
        let mut stmt = conn.prepare(
            "SELECT key, value_json, updated_at_ms FROM workflow_kv WHERE section IN ('sync_tombstones', 'sync_tombstone')",
        )?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            let key: String = r.get(0)?;
            let val_s: String = r.get(1)?;
            let upd: i64 = r.get(2)?;
            let parsed_ts = serde_json::from_str::<serde_json::Value>(&val_s)
                .ok()
                .and_then(|v| {
                    v.get("deletedAtMs")
                        .or_else(|| v.get("deleted_at_ms"))
                        .and_then(|x| x.as_i64())
                })
                .unwrap_or(0);
            let ts = upd.max(parsed_ts).max(0) as u64;
            if let Some((et, eid)) = key.split_once(':') {
                if !et.is_empty() && !eid.is_empty() {
                    let hlc = crate::tx::format_hlc_b32(ts, 0, 0);
                    rows_to_copy.push((et.to_string(), eid.to_string(), hlc));
                }
            }
        }
    }
    if !rows_to_copy.is_empty() {
        let mut ins = conn.prepare(
            "INSERT INTO sync_tombstones (entity_type, entity_id, edge_key, hlc)
             VALUES (?1, ?2, '', ?3)
             ON CONFLICT(entity_type, entity_id, edge_key) DO UPDATE SET
                hlc = CASE WHEN excluded.hlc > sync_tombstones.hlc THEN excluded.hlc ELSE sync_tombstones.hlc END",
        )?;
        for (et, eid, hlc) in rows_to_copy {
            let _ = ins.execute(params![et, eid, hlc]);
        }
    }
    Ok(())
}

/// Read `min_reader_schema` from `library_meta` (if present, parseable, and authoritative for
/// `db_user_version`). If `library_meta['schema_version']` is recorded and `< db_user_version`,
/// then `min_reader_schema` is stale from an earlier schema writer and is ignored (fail-closed).
pub(crate) fn read_min_reader_schema_from_meta(
    conn: &Connection,
    db_user_version: i32,
) -> Option<i32> {
    let has_meta: bool = conn
        .query_row(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'library_meta' LIMIT 1",
            [],
            |_| Ok(true),
        )
        .optional()
        .ok()
        .flatten()
        .unwrap_or(false);
    if !has_meta {
        return None;
    }
    if let Ok(Some(sv_raw)) = conn
        .query_row(
            "SELECT value FROM library_meta WHERE key = 'schema_version'",
            [],
            |r| r.get::<_, String>(0),
        )
        .optional()
    {
        if let Ok(sv) = sv_raw.trim().parse::<i32>() {
            if sv < db_user_version {
                return None;
            }
        }
    }
    for key in ["min_reader_schema", "min_reader_schema_version"] {
        if let Ok(Some(raw)) = conn
            .query_row(
                "SELECT value FROM library_meta WHERE key = ?1",
                params![key],
                |r| r.get::<_, String>(0),
            )
            .optional()
        {
            if let Ok(parsed) = raw.trim().parse::<i32>() {
                if parsed >= 1 {
                    return Some(parsed);
                }
            }
        }
    }
    None
}

/// Apply Schema v4 DDL if `user_version == 0`, transactionally migrate `v1/v2/v3 -> v4` (after a
/// mandatory `VACUUM INTO` hot backup to `STATE_DIR/backups/`), validate `user_version == 4`,
/// or automatically downgrade to read-only (`PRAGMA query_only = ON`) if `user_version > 4`
/// while `min_reader_schema <= 4`.
pub fn init_or_validate_schema(conn: &Connection) -> StoreResult<()> {
    init_or_validate_schema_with_backup(conn, None, None).map(|_| ())
}

/// Same as `init_or_validate_schema`, returning the path of the automatic `VACUUM INTO` hot backup
/// created when migrating from Schema v1/v2/v3 to v4 (or `None` when no migration was needed).
pub fn init_or_validate_schema_with_backup(
    conn: &Connection,
    db_path: Option<&Path>,
    backup_dir_override: Option<&Path>,
) -> StoreResult<Option<PathBuf>> {
    match check_or_migrate_schema_with_hint(conn, db_path, backup_dir_override, None)? {
        SchemaCheckOutcome::Ready { backup_path } => Ok(backup_path),
        SchemaCheckOutcome::ForwardCompatReadOnly { .. } => Ok(None),
    }
}

/// Full Schema v4 initializer/migrator returning `SchemaCheckOutcome` so callers (`Store::open_managed`
/// / `Store::open_inplace`) can distinguish normal read-write ready state from automatic
/// forward-compatible read-only downgrade (`user_version > SCHEMA_VERSION` with
/// `min_reader_schema <= SCHEMA_VERSION`).
pub fn check_or_migrate_schema_with_hint(
    conn: &Connection,
    db_path: Option<&Path>,
    backup_dir_override: Option<&Path>,
    manifest_min_reader_schema: Option<i32>,
) -> StoreResult<SchemaCheckOutcome> {
    let ver: i32 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    if ver == 0 {
        conn.execute_batch("BEGIN IMMEDIATE;")?;
        let res = (|| -> StoreResult<()> {
            conn.execute_batch(SCHEMA_V1_DDL)?;
            conn.execute_batch(SCHEMA_V2_TABLES_DDL)?;
            ensure_v2_columns(conn)?;
            conn.execute_batch(SCHEMA_V3_TABLES_DDL)?;
            ensure_v3_columns(conn)?;
            ensure_v4_columns(conn)?;
            conn.execute_batch(SCHEMA_V4_TABLES_DDL)?;
            conn.execute_batch(&format!("PRAGMA user_version = {SCHEMA_VERSION};"))?;
            Ok(())
        })();
        match res {
            Ok(()) => {
                conn.execute_batch("COMMIT;")?;
                Ok(SchemaCheckOutcome::Ready { backup_path: None })
            }
            Err(e) => {
                let _ = conn.execute_batch("ROLLBACK;");
                Err(e)
            }
        }
    } else if ver == 1 || ver == 2 || ver == 3 {
        // Mandatory pre-migration hot backup via `VACUUM INTO` into out-of-library `STATE_DIR/backups/`.
        // Skip only for pure `:memory:` connections (where db_path is None and SQLite file is empty).
        let main_db_file: String = conn
            .query_row("PRAGMA database_list", [], |r| r.get::<_, String>(2))
            .unwrap_or_default();
        let is_file_backed = db_path.is_some() || !main_db_file.trim().is_empty();
        let backup_path = if is_file_backed {
            let bdir = backup_dir_override
                .map(Path::to_path_buf)
                .unwrap_or_else(default_backups_dir);
            fs::create_dir_all(&bdir)?;
            let lib_id: String = conn
                .query_row(
                    "SELECT value FROM library_meta WHERE key = 'library_id'",
                    [],
                    |r| r.get(0),
                )
                .ok()
                .filter(|s: &String| !s.trim().is_empty())
                .unwrap_or_else(|| {
                    db_path
                        .and_then(|p| p.parent())
                        .and_then(|p| p.file_stem())
                        .and_then(|s| s.to_str())
                        .unwrap_or("catalog")
                        .to_string()
                });
            let safe_id: String = lib_id
                .chars()
                .map(|c| if c.is_ascii_alphanumeric() || c == '_' || c == '-' { c } else { '_' })
                .take(48)
                .collect();
            let ts = now_ms();
            let dst = bdir.join(format!(
                "{safe_id}_v{ver}_pre_v{SCHEMA_VERSION}_{ts}_{}.sqlite",
                std::process::id()
            ));
            if dst.exists() {
                let _ = fs::remove_file(&dst);
            }
            let dst_str = dst.to_string_lossy().into_owned();
            conn.execute("VACUUM INTO ?1", params![dst_str])?;
            let meta = fs::metadata(&dst).ok();
            if !dst.is_file() || meta.is_none_or(|m| m.len() == 0) {
                return Err(StoreError::Io(std::io::Error::new(
                    std::io::ErrorKind::Other,
                    format!(
                        "Schema v{ver}->v{SCHEMA_VERSION} 升级前热备失败，备份文件缺失或为空：{}",
                        dst.display()
                    ),
                )));
            }
            Some(dst)
        } else {
            None
        };

        conn.execute_batch("BEGIN IMMEDIATE;")?;
        let res = (|| -> StoreResult<()> {
            if ver == 1 {
                conn.execute_batch(SCHEMA_V2_TABLES_DDL)?;
                ensure_v2_columns(conn)?;
            }
            if ver <= 2 {
                conn.execute_batch(SCHEMA_V3_TABLES_DDL)?;
                ensure_v3_columns(conn)?;
                // Preserve legacy v2 media_flags into v3 traits (bits 0..=6 identical)
                conn.execute(
                    "UPDATE assets SET traits = media_flags WHERE traits = 0 AND media_flags != 0",
                    [],
                )?;
                // Backfill legacy audio_waveforms.bpm into asset_domain_meta if any exist
                conn.execute(
                    "INSERT INTO asset_domain_meta (asset_id, audio_bpm, updated_at_ms)
                     SELECT aw.asset_id, aw.bpm, aw.updated_at_ms
                     FROM audio_waveforms aw
                     WHERE aw.bpm IS NOT NULL
                     ON CONFLICT(asset_id) DO UPDATE SET
                        audio_bpm = COALESCE(asset_domain_meta.audio_bpm, excluded.audio_bpm)",
                    [],
                )?;
                maybe_upgrade_existing_fts_to_v3(conn)?;
            }
            // v3 -> v4 additive & open-enum upgrade
            ensure_v4_columns(conn)?;
            relax_v3_enum_checks_to_v4(conn)?;
            conn.execute_batch(SCHEMA_V4_TABLES_DDL)?;
            migrate_legacy_workflow_kv_tombstones_to_v4(conn)?;
            conn.execute(
                "INSERT INTO library_meta (key, value) VALUES ('schema_version', ?1)
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                params![SCHEMA_VERSION.to_string()],
            )?;
            conn.execute(
                "INSERT INTO library_meta (key, value) VALUES ('min_reader_schema', ?1)
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                params![SCHEMA_VERSION.to_string()],
            )?;
            conn.execute_batch(&format!("PRAGMA user_version = {SCHEMA_VERSION};"))?;
            Ok(())
        })();
        match res {
            Ok(()) => {
                conn.execute_batch("COMMIT;")?;
                Ok(SchemaCheckOutcome::Ready { backup_path })
            }
            Err(e) => {
                let _ = conn.execute_batch("ROLLBACK;");
                Err(e)
            }
        }
    } else if ver == SCHEMA_VERSION {
        let qonly: i64 = conn
            .query_row("PRAGMA query_only", [], |r| r.get(0))
            .unwrap_or(0);
        if qonly == 0 {
            ensure_v3_indexes(conn)?;
        }
        Ok(SchemaCheckOutcome::Ready { backup_path: None })
    } else if ver > SCHEMA_VERSION {
        let meta_min = read_min_reader_schema_from_meta(conn, ver);
        let eff_min = match (manifest_min_reader_schema, meta_min) {
            (Some(a), Some(b)) => Some(a.max(b)),
            (Some(a), None) => Some(a),
            (None, Some(b)) => Some(b),
            (None, None) => None,
        };
        if let Some(min_reader) = eff_min {
            if min_reader <= SCHEMA_VERSION {
                conn.execute_batch("PRAGMA query_only = ON;")?;
                return Ok(SchemaCheckOutcome::ForwardCompatReadOnly {
                    schema_version: ver,
                    min_reader_schema: min_reader,
                });
            }
        }
        Err(StoreError::UnsupportedSchemaVersion(ver))
    } else {
        Err(StoreError::UnsupportedSchemaVersion(ver))
    }
}

/// Validate an existing database schema version without performing any writes
/// (used when opening a sync-conflicted or forward-compat read-only library).
pub fn validate_schema_readonly(conn: &Connection) -> StoreResult<()> {
    validate_schema_readonly_with_hint(conn, None).map(|_| ())
}

/// Validate an existing database schema version without writes, honoring an optional
/// `manifest_min_reader_schema` hint. Returns `Ok(true)` if the database is a forward-compatible
/// higher schema (`user_version > SCHEMA_VERSION` with `min_reader_schema <= SCHEMA_VERSION`),
/// or `Ok(false)` for normal supported versions (`1..=SCHEMA_VERSION`).
pub fn validate_schema_readonly_with_hint(
    conn: &Connection,
    manifest_min_reader_schema: Option<i32>,
) -> StoreResult<bool> {
    let ver: i32 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    if (MIN_SUPPORTED_SCHEMA_VERSION..=SCHEMA_VERSION).contains(&ver) {
        return Ok(false);
    }
    if ver > SCHEMA_VERSION {
        let meta_min = read_min_reader_schema_from_meta(conn, ver);
        let eff_min = match (manifest_min_reader_schema, meta_min) {
            (Some(a), Some(b)) => Some(a.max(b)),
            (Some(a), None) => Some(a),
            (None, Some(b)) => Some(b),
            (None, None) => None,
        };
        if let Some(min_reader) = eff_min {
            if min_reader <= SCHEMA_VERSION {
                return Ok(true);
            }
        }
    }
    Err(StoreError::UnsupportedSchemaVersion(ver))
}
