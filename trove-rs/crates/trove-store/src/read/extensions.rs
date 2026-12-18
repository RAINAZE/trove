use super::*;

impl Store {
    /// Load sparse Schema v2 extended per-asset columns (only rows with non-default values).
    pub fn load_sparse_asset_v2_ext(&self) -> StoreResult<HashMap<String, AssetV2ExtRow>> {
        let mut out = HashMap::new();
        if let Ok(mut stmt) = self.conn.prepare(
            "SELECT id, rotation_deg, focal_x, focal_y, media_flags, frame_count, \
                    raw_preview_offset, raw_preview_len, color_profile, xmp_mtime_ns \
             FROM assets \
             WHERE rotation_deg != 0 OR focal_x IS NOT NULL OR focal_y IS NOT NULL \
                OR media_flags != 0 OR frame_count > 1 OR raw_preview_offset IS NOT NULL \
                OR color_profile IS NOT NULL OR xmp_mtime_ns != 0",
        ) {
            if let Ok(mut rows) = stmt.query([]) {
                while let Ok(Some(r)) = rows.next() {
                    if let Ok(aid) = r.get::<_, String>(0) {
                        out.insert(
                            aid,
                            AssetV2ExtRow {
                                rotation_deg: r.get::<_, i64>(1).unwrap_or(0),
                                focal_x: r.get(2).ok().flatten(),
                                focal_y: r.get(3).ok().flatten(),
                                media_flags: r.get::<_, i64>(4).unwrap_or(0).max(0) as u32,
                                frame_count: r.get::<_, i64>(5).unwrap_or(1).max(1) as u32,
                                raw_preview_offset: r.get(6).ok().flatten(),
                                raw_preview_len: r.get(7).ok().flatten(),
                                color_profile: r.get(8).ok().flatten(),
                                xmp_mtime_ns: r.get::<_, i64>(9).unwrap_or(0),
                            },
                        );
                    }
                }
            }
        }
        Ok(out)
    }

    /// Load sparse Schema v3 taxonomy/compound columns (gracefully empty on conflict-readonly v1/v2 DBs).
    pub fn load_sparse_asset_v3_ext(&self) -> StoreResult<HashMap<String, AssetV3ExtRow>> {
        let mut out = HashMap::new();
        let sql = format!(
            "SELECT id, {ASSET_V3_EXT_COLS} FROM assets \
             WHERE domain != 0 OR representation != 0 OR subtype != 0 OR card_grammar != 0 \
                OR traits != 0 OR compound_kind != 0 OR compound_count != 0 OR bundle_policy != 0"
        );
        if let Ok(mut stmt) = self.conn.prepare(&sql) {
            if let Ok(mut rows) = stmt.query([]) {
                while let Ok(Some(r)) = rows.next() {
                    if let (Ok(aid), Ok(ext)) = (r.get::<_, String>(0), map_v3_ext_at(r, 1)) {
                        out.insert(aid, ext);
                    }
                }
            }
        }
        Ok(out)
    }

    /// Load single-asset Schema v3 columns.
    pub fn load_asset_v3_ext(&self, asset_id: &str) -> StoreResult<Option<AssetV3ExtRow>> {
        let sql = format!("SELECT {ASSET_V3_EXT_COLS} FROM assets WHERE id = ?1");
        let Ok(mut stmt) = self.conn.prepare_cached(&sql) else {
            return Ok(None);
        };
        Ok(stmt.query_row(params![asset_id], |r| map_v3_ext_at(r, 0)).optional()?)
    }

    /// Load Schema v4 extended trait bitmask (`assets.traits_ext: u64`) for a single asset.
    pub fn load_asset_traits_ext(&self, asset_id: &str) -> StoreResult<Option<u64>> {
        let Ok(mut stmt) = self
            .conn
            .prepare_cached("SELECT traits_ext FROM assets WHERE id = ?1")
        else {
            return Ok(None);
        };
        Ok(stmt
            .query_row(params![asset_id], |r| r.get::<_, i64>(0))
            .optional()?
            .map(|v| v as u64))
    }

    /// Load sparse Schema v4 `assets.traits_ext` bitmasks (`!= 0`), gracefully empty on pre-v4 DBs.
    pub fn load_sparse_asset_traits_ext(&self) -> StoreResult<HashMap<String, u64>> {
        let mut out = HashMap::new();
        if let Ok(mut stmt) = self
            .conn
            .prepare("SELECT id, traits_ext FROM assets WHERE traits_ext != 0")
        {
            if let Ok(mut rows) = stmt.query([]) {
                while let Ok(Some(r)) = rows.next() {
                    if let (Ok(aid), Ok(bits)) = (r.get::<_, String>(0), r.get::<_, i64>(1)) {
                        let u = bits as u64;
                        if u != 0 {
                            out.insert(aid, u);
                        }
                    }
                }
            }
        }
        Ok(out)
    }

    /// Load active font asset IDs recorded in `workflow_kv` (`section = 'font_activated'`).
    pub(crate) fn load_activated_font_id_set(&self) -> HashSet<String> {
        let mut out = HashSet::new();
        let Ok(mut stmt) = self.conn.prepare_cached(
            "SELECT key, value_json FROM workflow_kv WHERE section = 'font_activated'",
        ) else {
            return out;
        };
        if let Ok(mut rows) = stmt.query([]) {
            while let Ok(Some(r)) = rows.next() {
                if let (Ok(aid), Ok(vraw)) = (r.get::<_, String>(0), r.get::<_, String>(1)) {
                    if aid.is_empty() {
                        continue;
                    }
                    let is_active = serde_json::from_str::<Value>(&vraw)
                        .map(|v| font_activated(&v))
                        .unwrap_or(true);
                    if is_active {
                        out.insert(aid);
                    }
                }
            }
        }
        out
    }

    /// Load all sparse `asset_domain_meta` rows (0 rows on pure visual/photo libraries),
    /// overlaying active font states from `workflow_kv(section='font_activated')` in memory.
    pub fn load_all_asset_domain_meta(&self) -> StoreResult<HashMap<String, AssetDomainMetaRow>> {
        let mut out = HashMap::new();
        let Ok(mut stmt) = self.conn.prepare(
            "SELECT asset_id, font_family, font_subfamily, font_style_cls, font_license, \
                    font_cjk_mask, font_axes_json, audio_bpm, audio_key, audio_lufs, \
                    audio_ucs_cat, mesh_triangles, mesh_materials, pbr_slots_mask, \
                    aigc_arch, page_count, code_lang, aggregation_key, \
                    embedded_preview_json, meta_json, updated_at_ms \
             FROM asset_domain_meta",
        ) else {
            return Ok(out);
        };
        if let Ok(mut rows) = stmt.query([]) {
            while let Ok(Some(r)) = rows.next() {
                if let Ok(row) = map_domain_meta_row(r) {
                    out.insert(row.asset_id.clone(), row);
                }
            }
        }
        let activated = self.load_activated_font_id_set();
        for aid in activated {
            if let Some(row) = out.get_mut(&aid) {
                row.meta_json = merge_font_activated_into_meta_json(row.meta_json.take());
            } else {
                out.insert(
                    aid.clone(),
                    AssetDomainMetaRow {
                        asset_id: aid,
                        meta_json: Some(r#"{"fontActivated":true}"#.to_string()),
                        ..Default::default()
                    },
                );
            }
        }
        Ok(out)
    }

    /// Load single-asset `asset_domain_meta`.
    pub fn load_asset_domain_meta(&self, asset_id: &str) -> StoreResult<Option<AssetDomainMetaRow>> {
        let Ok(mut stmt) = self.conn.prepare_cached(
            "SELECT asset_id, font_family, font_subfamily, font_style_cls, font_license, \
                    font_cjk_mask, font_axes_json, audio_bpm, audio_key, audio_lufs, \
                    audio_ucs_cat, mesh_triangles, mesh_materials, pbr_slots_mask, \
                    aigc_arch, page_count, code_lang, aggregation_key, \
                    embedded_preview_json, meta_json, updated_at_ms \
             FROM asset_domain_meta WHERE asset_id = ?1",
        ) else {
            return Ok(None);
        };
        Ok(stmt.query_row(params![asset_id], map_domain_meta_row).optional()?)
    }

    /// Load all members of a Compound asset ordered by `(sort_order, id)`.
    pub fn load_asset_members(&self, parent_asset_id: &str) -> StoreResult<Vec<AssetMemberRow>> {
        let mut out = Vec::new();
        let sql = format!(
            "SELECT {ASSET_MEMBER_COLS} FROM asset_members WHERE parent_asset_id = ?1 ORDER BY sort_order ASC, id ASC"
        );
        let Ok(mut stmt) = self.conn.prepare_cached(&sql) else {
            return Ok(out);
        };
        let mut rows = stmt.query(params![parent_asset_id])?;
        while let Some(r) = rows.next()? {
            out.push(map_asset_member_row(r)?);
        }
        Ok(out)
    }

    /// Bulk-load all `asset_members` grouped by `parent_asset_id` in one streaming scan
    /// (O(1) empty map when the library has zero compound assets; eliminates N+1 scans during export/migrate).
    pub fn load_all_asset_members_grouped(&self) -> StoreResult<HashMap<String, Vec<AssetMemberRow>>> {
        let mut out: HashMap<String, Vec<AssetMemberRow>> = HashMap::new();
        let sql = format!(
            "SELECT {ASSET_MEMBER_COLS} FROM asset_members ORDER BY parent_asset_id ASC, sort_order ASC, id ASC"
        );
        let Ok(mut stmt) = self.conn.prepare_cached(&sql) else {
            return Ok(out);
        };
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            let row = map_asset_member_row(r)?;
            out.entry(row.parent_asset_id.clone()).or_default().push(row);
        }
        Ok(out)
    }

    /// Load a Virtual / Inline asset's payload (`asset_payloads`).
    pub fn load_asset_payload(&self, asset_id: &str) -> StoreResult<Option<AssetPayloadRow>> {
        let Ok(mut stmt) = self.conn.prepare_cached(
            "SELECT asset_id, payload_kind, schema_version, mime, body_text, body_json, \
                    preview_text, content_sha256, updated_at_ms \
             FROM asset_payloads WHERE asset_id = ?1",
        ) else {
            return Ok(None);
        };
        let row = stmt
            .query_row(params![asset_id], |r| {
                Ok(AssetPayloadRow {
                    asset_id: r.get(0)?,
                    payload_kind: r.get(1)?,
                    schema_version: r.get(2)?,
                    mime: r.get(3)?,
                    body_text: r.get(4)?,
                    body_json: r.get(5)?,
                    preview_text: r.get(6)?,
                    content_sha256: r.get(7)?,
                    updated_at_ms: r.get(8)?,
                })
            })
            .optional()?;
        Ok(row)
    }

    /// Load short virtual asset `body_text` (`<= max_bytes`) into memory for instant `<3`-char search.
    pub fn load_short_payload_texts(&self, max_bytes: usize) -> StoreResult<HashMap<String, String>> {
        let mut out = HashMap::new();
        let Ok(mut stmt) = self.conn.prepare(
            "SELECT asset_id, body_text FROM asset_payloads WHERE length(body_text) > 0 AND length(body_text) <= ?1",
        ) else {
            return Ok(out);
        };
        if let Ok(mut rows) = stmt.query(params![max_bytes as i64]) {
            while let Ok(Some(r)) = rows.next() {
                if let (Ok(aid), Ok(txt)) = (r.get::<_, String>(0), r.get::<_, String>(1)) {
                    out.insert(aid, txt);
                }
            }
        }
        Ok(out)
    }

    /// Load chunked full-text rows for one asset (`source_kind` optional filter).
    pub fn load_asset_text_chunks(
        &self,
        asset_id: &str,
        source_kind: Option<&str>,
    ) -> StoreResult<Vec<AssetTextChunkRow>> {
        let mut out = Vec::new();
        let sql = if source_kind.is_some() {
            "SELECT asset_id, source_kind, chunk_index, ts_start_sec, ts_end_sec, lang, text, updated_at_ms \
             FROM asset_text_content WHERE asset_id = ?1 AND source_kind = ?2 ORDER BY chunk_index ASC"
        } else {
            "SELECT asset_id, source_kind, chunk_index, ts_start_sec, ts_end_sec, lang, text, updated_at_ms \
             FROM asset_text_content WHERE asset_id = ?1 ORDER BY source_kind ASC, chunk_index ASC"
        };
        let Ok(mut stmt) = self.conn.prepare_cached(sql) else {
            return Ok(out);
        };
        let mut rows = if let Some(sk) = source_kind {
            stmt.query(params![asset_id, sk])?
        } else {
            stmt.query(params![asset_id])?
        };
        while let Some(r) = rows.next()? {
            out.push(AssetTextChunkRow {
                asset_id: r.get(0)?,
                source_kind: r.get(1)?,
                chunk_index: r.get(2)?,
                ts_start_sec: r.get(3)?,
                ts_end_sec: r.get(4)?,
                lang: r.get(5)?,
                text: r.get(6)?,
                updated_at_ms: r.get(7)?,
            });
        }
        Ok(out)
    }

    /// O(1) check whether `asset_text_content` has any rows (pure photo libraries return `false`).
    pub fn has_any_text_content(&self) -> StoreResult<bool> {
        Ok(self.conn.prepare_cached("SELECT 1 FROM asset_text_content LIMIT 1")?.exists([])?)
    }

    /// Load all persisted `video_bookmarks` entries from `workflow_kv` (`asset_id -> parsed JSON`).
    /// Zero allocations when no bookmarks exist.
    pub fn load_all_video_bookmarks(&self) -> StoreResult<HashMap<String, Value>> {
        let mut out = HashMap::new();
        let Ok(mut stmt) = self.conn.prepare_cached(
            "SELECT key, value_json FROM workflow_kv WHERE section = 'video_bookmarks'",
        ) else {
            return Ok(out);
        };
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            let aid: String = r.get(0)?;
            let raw: String = r.get(1)?;
            if let Ok(val) = serde_json::from_str::<Value>(&raw) {
                out.insert(aid, val);
            }
        }
        Ok(out)
    }

    /// Load persisted `video_bookmarks` JSON for a single asset (`workflow_kv`).
    pub fn load_video_bookmarks_for_asset(&self, asset_id: &str) -> StoreResult<Option<Value>> {
        let Ok(mut stmt) = self.conn.prepare_cached(
            "SELECT value_json FROM workflow_kv WHERE section = 'video_bookmarks' AND key = ?1",
        ) else {
            return Ok(None);
        };
        let raw: Option<String> = stmt.query_row(params![asset_id], |r| r.get(0)).optional()?;
        Ok(raw.and_then(|s| serde_json::from_str::<Value>(&s).ok()))
    }

    /// Load all persisted `watch_stats` entries from `workflow_kv` (`asset_id -> WatchStat`).
    /// Zero allocations when no watch footprints exist.
    pub fn load_all_watch_stats(&self) -> StoreResult<HashMap<String, WatchStat>> {
        let mut out = HashMap::new();
        let Ok(mut stmt) = self.conn.prepare_cached(
            "SELECT key, value_json FROM workflow_kv WHERE section = 'watch_stats'",
        ) else {
            return Ok(out);
        };
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            let aid: String = r.get(0)?;
            let raw: String = r.get(1)?;
            if let Ok(stat) = serde_json::from_str::<WatchStat>(&raw) {
                if stat.pc > 0 || stat.ws > 0 || stat.lv > 0 {
                    out.insert(aid, stat);
                }
            }
        }
        Ok(out)
    }

    /// Load persisted `watch_stats` for a single asset (`workflow_kv`).
    pub fn load_watch_stat_for_asset(&self, asset_id: &str) -> StoreResult<Option<WatchStat>> {
        let Ok(mut stmt) = self.conn.prepare_cached(
            "SELECT value_json FROM workflow_kv WHERE section = 'watch_stats' AND key = ?1",
        ) else {
            return Ok(None);
        };
        let raw: Option<String> = stmt.query_row(params![asset_id], |r| r.get(0)).optional()?;
        Ok(raw
            .and_then(|s| serde_json::from_str::<WatchStat>(&s).ok())
            .filter(|st| st.pc > 0 || st.ws > 0 || st.lv > 0))
    }

    /// Load sorted, deduplicated private vault folder IDs from `workflow_kv` (`section = 'vault_folders'`).
    pub fn load_vault_folders(&self) -> StoreResult<Vec<String>> {
        let mut stmt = self.conn.prepare_cached(
            "SELECT value_json FROM workflow_kv WHERE section = 'vault_folders' AND key = 'default'",
        )?;
        let raw: Option<String> = stmt.query_row([], |r| r.get(0)).optional()?;
        let mut out: Vec<String> = raw
            .map(|s| serde_json::from_str::<Vec<String>>(&s)).transpose()?
            .unwrap_or_default()
            .into_iter()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .collect();
        out.sort();
        out.dedup();
        Ok(out)
    }

    /// Load persisted collected source CDN URL -> asset_id ledger from `workflow_kv`
    /// (`section = 'collected_source_urls'`, `key = 'default'`).
    pub fn load_collected_source_urls(&self) -> StoreResult<Vec<(String, String)>> {
        let Ok(mut stmt) = self.conn.prepare_cached(
            "SELECT value_json FROM workflow_kv WHERE section = 'collected_source_urls' AND key = 'default'",
        ) else {
            return Ok(Vec::new());
        };
        let raw: Option<String> = stmt.query_row([], |r| r.get(0)).optional()?;
        let out = raw
            .and_then(|s| serde_json::from_str::<Vec<(String, String)>>(&s).ok())
            .unwrap_or_default()
            .into_iter()
            .filter(|(u, iid)| !u.trim().is_empty() && !iid.trim().is_empty())
            .collect();
        Ok(out)
    }
}
