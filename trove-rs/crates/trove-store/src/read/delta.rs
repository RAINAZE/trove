//! Incremental reads. The asset rows, associated tables, metadata and history
//! must all belong to the same SQLite snapshot before the caller publishes them.
use super::*;

pub struct LibraryMetaDelta {
    pub snapshot: StoreMetaSnapshot,
    pub synonyms: HashMap<String, String>,
    pub parents: HashMap<String, Vec<String>>,
    pub vault_folders: Vec<String>,
}

pub struct LibraryDeltaProjection {
    pub present: Vec<AssetDeltaProjection>,
    pub missing: Vec<String>,
    pub quality: HashMap<String, AssetQualityRow>,
    pub enrichment: HashMap<String, AssetAiEnrichmentRow>,
    pub shadow_tags: HashMap<String, Vec<String>>,
    pub rev_links: HashMap<String, RevLinkSummary>,
    pub meta: Option<LibraryMetaDelta>,
    pub history: HistoryState,
    pub has_text_content: bool,
    pub sync_safe: bool,
    pub xmp_mode: crate::XmpMode,
}

impl Store {
    /// Retry only transient SQLite contention, once, on this same open catalog.
    /// Neither attempt can invoke a write, change the undo cursor, or reopen a path.
    pub fn load_library_delta(
        &self,
        ids: &[String],
        meta_changed: bool,
        history: Option<&HistoryState>,
        has_text_content: bool,
    ) -> StoreResult<LibraryDeltaProjection> {
        let read = || with_deferred_read_tx(&self.conn, || {
            let (present, missing) = self.read_asset_deltas(ids)?;
            let present_ids: Vec<_> = present.iter().map(|d| d.asset.id.clone()).collect();
            let meta = meta_changed.then(|| {
                let (synonyms, parents) = self.load_tag_ontology()?;
                Ok::<_, StoreError>(LibraryMetaDelta {
                    snapshot: load_meta_snapshot_in_conn(&self.conn)?,
                    synonyms,
                    parents,
                    vault_folders: self.load_vault_folders()?,
                })
            }).transpose()?;
            let history = match (history, &meta) {
                (Some(h), _) => h.clone(),
                (_, Some(m)) => m.snapshot.history.clone(),
                _ => self.history_state()?,
            };
            Ok(LibraryDeltaProjection {
                present,
                missing,
                quality: self.load_asset_quality_by_ids(&present_ids)?,
                enrichment: self.load_asset_ai_enrichment_by_ids(&present_ids)?,
                shadow_tags: self.load_shadow_tags_by_ids(&present_ids)?,
                rev_links: self.load_rev_link_summaries_by_ids(&present_ids)?,
                meta,
                history,
                has_text_content: has_text_content || self.has_any_text_content()?,
                sync_safe: self.is_sync_safe_mode(),
                xmp_mode: self.xmp_mode(),
            })
        });
        match read() {
            Err(StoreError::Sql(rusqlite::Error::SqliteFailure(err, _)))
                if matches!(err.code, rusqlite::ErrorCode::DatabaseBusy | rusqlite::ErrorCode::DatabaseLocked) => read(),
            result => result,
        }
    }

    /// Fetch the unique requested IDs in input order, separating absent IDs from read failures.
    pub fn load_asset_deltas_by_ids(
        &self,
        ids: &[String],
    ) -> StoreResult<(Vec<AssetDeltaProjection>, Vec<String>)> {
        with_deferred_read_tx(&self.conn, || self.read_asset_deltas(ids))
    }

    fn read_asset_deltas(
        &self,
        ids: &[String],
    ) -> StoreResult<(Vec<AssetDeltaProjection>, Vec<String>)> {
        if ids.is_empty() {
            return Ok((Vec::new(), Vec::new()));
        }
        let mut uniq_ids: Vec<&str> = Vec::with_capacity(ids.len());
        {
            let mut seen: HashSet<&str> = HashSet::with_capacity(ids.len());
            for id in ids {
                if seen.insert(id.as_str()) {
                    uniq_ids.push(id.as_str());
                }
            }
        }

        let conn = &self.conn;

        let table_nonempty = |sql: &str| conn.prepare_cached(sql)?.exists([]);
        let has_people = table_nonempty("SELECT 1 FROM asset_people LIMIT 1")?;
        let has_ocr = table_nonempty("SELECT 1 FROM asset_ocr LIMIT 1")?;
        let has_exif = table_nonempty("SELECT 1 FROM asset_exif LIMIT 1")?;
        let has_ai_meta = table_nonempty("SELECT 1 FROM asset_ai_meta LIMIT 1")?;
        let has_domain_meta = table_nonempty("SELECT 1 FROM asset_domain_meta LIMIT 1")?;
        let has_payloads = table_nonempty("SELECT 1 FROM asset_payloads LIMIT 1")?;
        let mut activated_fonts = HashSet::new();
        let mut video_bookmarks = HashMap::new();
        let mut watch_stats = HashMap::new();
        let mut assets_map = HashMap::with_capacity(uniq_ids.len());
        let mut folders_map: HashMap<String, Vec<String>> = HashMap::with_capacity(uniq_ids.len());
        let mut tags_map: HashMap<String, Vec<String>> = HashMap::with_capacity(uniq_ids.len());
        let mut people_map: HashMap<String, Vec<String>> = HashMap::new();
        let mut ocr_map: HashMap<String, String> = HashMap::new();
        let mut exif_map: HashMap<String, AssetExifRow> = HashMap::new();
        let mut ai_map: HashMap<String, AssetAiMetaSummary> = HashMap::new();
        let mut dm_map: HashMap<String, AssetDomainMetaRow> = HashMap::new();
        let mut payload_map: HashMap<String, String> = HashMap::new();

        for chunk in uniq_ids.chunks(500) {
            let placeholders: String = std::iter::repeat_n("?", chunk.len())
                .collect::<Vec<_>>()
                .join(",");
            let params_vec = rusqlite::params_from_iter(chunk.iter().copied());

            {
                let sql = format!(
                    "SELECT {ASSET_SELECT_COLS}, {ASSET_V3_EXT_COLS}, traits_ext, \
                     rotation_deg, focal_x, focal_y, media_flags, frame_count, \
                     raw_preview_offset, raw_preview_len, color_profile, xmp_mtime_ns \
                     FROM assets WHERE id IN ({placeholders})"
                );
                let mut stmt = conn.prepare_cached(&sql)?;
                let mut rows = stmt.query(params_vec.clone())?;
                while let Some(r) = rows.next()? {
                    let asset = map_asset_row(r)?;
                    let v3 = map_v3_ext_at(r, 30)?;
                    let traits = r.get::<_, i64>(38)? as u64;
                    let v2 = AssetV2ExtRow {
                        rotation_deg: r.get(39)?,
                        focal_x: r.get(40)?,
                        focal_y: r.get(41)?,
                        media_flags: r.get::<_, i64>(42)?.max(0) as u32,
                        frame_count: r.get::<_, i64>(43)?.max(1) as u32,
                        raw_preview_offset: r.get(44)?,
                        raw_preview_len: r.get(45)?,
                        color_profile: r.get(46)?,
                        xmp_mtime_ns: r.get(47)?,
                    };
                    assets_map.insert(asset.id.clone(), (asset, v2, v3, traits));
                }
            }
            {
                let sql = format!(
                    "SELECT section, key, value_json FROM workflow_kv \
                     WHERE section IN ('video_bookmarks','watch_stats','font_activated') \
                     AND key IN ({placeholders})"
                );
                let mut stmt = conn.prepare_cached(&sql)?;
                let mut rows = stmt.query(params_vec.clone())?;
                while let Some(r) = rows.next()? {
                    let id: String = r.get(1)?;
                    let raw: String = r.get(2)?;
                    match r.get::<_, String>(0)?.as_str() {
                        "video_bookmarks" => { video_bookmarks.insert(id, serde_json::from_str(&raw)?); }
                        "watch_stats" => {
                            let stat: WatchStat = serde_json::from_str(&raw)?;
                            if stat.pc > 0 || stat.ws > 0 || stat.lv > 0 {
                                watch_stats.insert(id, stat);
                            }
                        }
                        "font_activated" if font_activated(&serde_json::from_str(&raw)?) => { activated_fonts.insert(id); }
                        _ => {}
                    }
                }
            }
            {
                let sql = format!(
                    "SELECT asset_id, folder_id FROM asset_folders WHERE asset_id IN ({placeholders})"
                );
                let mut stmt = conn.prepare_cached(&sql)?;
                let mut rows = stmt.query(params_vec.clone())?;
                while let Some(r) = rows.next()? {
                    folders_map.entry(r.get(0)?).or_default().push(r.get(1)?);
                }
            }
            {
                let sql = format!(
                    "SELECT at.asset_id, t.name FROM asset_tags at JOIN tags t ON t.id = at.tag_id \
                     WHERE at.is_shadow = 0 AND at.asset_id IN ({placeholders})"
                );
                let mut stmt = conn.prepare_cached(&sql)?;
                let mut rows = stmt.query(params_vec.clone())?;
                while let Some(r) = rows.next()? {
                    tags_map.entry(r.get(0)?).or_default().push(r.get(1)?);
                }
            }
            if has_people {
                let sql = format!(
                    "SELECT ap.asset_id, p.name FROM asset_people ap JOIN people p ON p.id = ap.person_id \
                     WHERE ap.asset_id IN ({placeholders}) AND p.name != '' ORDER BY ap.asset_id, p.seq, p.id"
                );
                let mut stmt = conn.prepare_cached(&sql)?;
                let mut rows = stmt.query(params_vec.clone())?;
                while let Some(r) = rows.next()? {
                    people_map.entry(r.get(0)?).or_default().push(r.get(1)?);
                }
            }
            if has_ocr {
                let sql = format!(
                    "SELECT asset_id, text FROM asset_ocr WHERE asset_id IN ({placeholders})"
                );
                let mut stmt = conn.prepare_cached(&sql)?;
                let mut rows = stmt.query(params_vec.clone())?;
                while let Some(r) = rows.next()? {
                    let aid: String = r.get(0)?;
                    let txt: String = r.get(1)?;
                    if !txt.is_empty() {
                        ocr_map.insert(aid, txt);
                    }
                }
            }
            if has_exif {
                let sql = format!(
                    "SELECT {EXIF_SUMMARY_COLS} FROM asset_exif WHERE asset_id IN ({placeholders})"
                );
                let mut stmt = conn.prepare_cached(&sql)?;
                let mut rows = stmt.query(params_vec.clone())?;
                while let Some(r) = rows.next()? {
                    let row = map_exif_row(r, false)?;
                    exif_map.insert(row.asset_id.clone(), row);
                }
            }
            if has_ai_meta {
                let sql = format!(
                    "SELECT {AI_SUMMARY_COLS} FROM asset_ai_meta WHERE asset_id IN ({placeholders})"
                );
                let mut stmt = conn.prepare_cached(&sql)?;
                let mut rows = stmt.query(params_vec.clone())?;
                while let Some(r) = rows.next()? {
                    let row = map_ai_summary_row(r)?;
                    ai_map.insert(row.asset_id.clone(), row);
                }
            }
            if has_domain_meta {
                let sql = format!(
                    "SELECT {DOMAIN_META_COLS} FROM asset_domain_meta WHERE asset_id IN ({placeholders})"
                );
                let mut stmt = conn.prepare_cached(&sql)?;
                let mut rows = stmt.query(params_vec.clone())?;
                while let Some(r) = rows.next()? {
                    let row = map_domain_meta_row(r)?;
                    dm_map.insert(row.asset_id.clone(), row);
                }
            }
            if has_payloads {
                let sql = format!(
                    "SELECT asset_id, body_text FROM asset_payloads \
                     WHERE asset_id IN ({placeholders}) AND length(body_text) > 0 AND length(body_text) <= 8192"
                );
                let mut stmt = conn.prepare_cached(&sql)?;
                let mut rows = stmt.query(params_vec)?;
                while let Some(r) = rows.next()? {
                    let aid: String = r.get(0)?;
                    let txt: String = r.get(1)?;
                    if !txt.is_empty() && txt.len() <= 8192 {
                        payload_map.insert(aid, txt);
                    }
                }
            }
        }

        let mut present = Vec::with_capacity(assets_map.len());
        let mut missing = Vec::new();
        for id in &uniq_ids {
            if let Some((asset, v2_ext, v3_ext, traits_ext)) = assets_map.remove(*id) {
                let mut domain_meta = dm_map.remove(*id);
                if activated_fonts.contains(*id) {
                    let row = domain_meta.get_or_insert_with(|| AssetDomainMetaRow {
                        asset_id: (*id).to_owned(),
                        ..Default::default()
                    });
                    row.meta_json = merge_font_activated_into_meta_json(row.meta_json.take());
                }
                present.push(AssetDeltaProjection {
                    asset,
                    folder_ids: folders_map.remove(*id).unwrap_or_default(),
                    tags: tags_map.remove(*id).unwrap_or_default(),
                    people: people_map.remove(*id).unwrap_or_default(),
                    ocr_text: ocr_map.remove(*id),
                    exif: exif_map.remove(*id),
                    ai_meta: ai_map.remove(*id),
                    v2_ext,
                    v3_ext: Some(v3_ext),
                    video_bookmarks: video_bookmarks.remove(*id),
                    watch_stat: watch_stats.remove(*id),
                    traits_ext,
                    domain_meta,
                    short_payload_text: payload_map.remove(*id),
                });
            } else {
                missing.push((*id).to_string());
            }
        }
        Ok((present, missing))
    }
}

/// Connection-local cursor. External commits change data_version, and writes on
/// this connection change total_changes, including edits that keep mtime intact.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StoreSyncCursor {
    data_version: i64,
    total_changes: i64,
}

pub struct AssetSyncRow {
    pub id: String,
    pub mtime_ms: i64,
    pub deleted: bool,
    pub star: i64,
    pub triage: u8,
    pub name: String,
    pub privacy: u8,
}

impl Store {
    pub fn sync_cursor(&self) -> StoreResult<StoreSyncCursor> {
        Ok(StoreSyncCursor {
            data_version: self.conn.prepare_cached("PRAGMA data_version")?
                .query_row([], |row| row.get(0))?,
            total_changes: self.conn.prepare_cached("SELECT total_changes()")?
                .query_row([], |row| row.get(0))?,
        })
    }

    pub fn visit_sync_rows(&self, mut visit: impl FnMut(AssetSyncRow)) -> StoreResult<()> {
        let mut stmt = self.conn.prepare_cached(
            "SELECT id, mtime_ms, is_deleted, star, triage, name, ai_privacy FROM assets",
        )?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            visit(AssetSyncRow {
                id: r.get(0)?,
                mtime_ms: r.get(1)?,
                deleted: r.get::<_, i64>(2)? != 0,
                star: r.get(3)?,
                triage: r.get::<_, i64>(4)?.clamp(0, 2) as u8,
                name: r.get(5)?,
                privacy: (r.get::<_, i64>(6)?.max(0) as u8) & 0x07,
            });
        }
        Ok(())
    }
}
