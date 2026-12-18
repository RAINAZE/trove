use super::*;

impl Store {
    /// Read structured v7 workflow metadata sections directly from SQLite as JSON aligned with
    /// Swift `V7LibraryMetadataDoc` (`all`, `triage`, `stacks`, `tag_synonyms`, `tag_parents`,
    /// `shadow_tags`, `exclusive_folder_groups`, `folder_blueprints`, `auto_triage_rules`,
    /// `moodboards`, `people`, `ocr`).
    pub fn workflow_get_json(&self, section: &str) -> StoreResult<Value> {
        if let Some(graph_res) = self.graph_workflow_get_json(section) {
            return graph_res;
        }
        let sec = section.trim().to_ascii_lowercase();
        let key = if sec.is_empty() { "all" } else { sec.as_str() };
        let conn = &self.conn;

        let load_triage = || -> StoreResult<Value> {
            let mut map = Map::new();
            let mut stmt = conn.prepare_cached("SELECT id, triage FROM assets WHERE triage != 0")?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                let id: String = r.get(0)?;
                let tr: i64 = r.get(1)?;
                map.insert(id, json!(tr));
            }
            Ok(Value::Object(map))
        };

        let load_stacks = || -> StoreResult<Value> {
            let mut members: HashMap<String, Vec<String>> = HashMap::new();
            {
                let mut stmt = conn.prepare_cached(
                    "SELECT stack_id, asset_id FROM stack_members ORDER BY stack_id, position ASC",
                )?;
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    members
                        .entry(r.get::<_, String>(0)?)
                        .or_default()
                        .push(r.get::<_, String>(1)?);
                }
            }
            let mut out = Vec::new();
            let mut stmt = conn.prepare_cached(
                "SELECT id, name, lead_asset_id, created_at_ms FROM stacks ORDER BY created_at_ms DESC, id ASC",
            )?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                let id: String = r.get(0)?;
                let name: String = r.get(1)?;
                let lead: String = r.get(2)?;
                let created: i64 = r.get(3)?;
                let mids = members.remove(&id).unwrap_or_default();
                out.push(json!({
                    "id": id,
                    "name": name,
                    "leadItemId": lead,
                    "leadAssetId": lead,
                    "memberIds": mids,
                    "createdAtMs": created,
                }));
            }
            Ok(Value::Array(out))
        };

        let load_tag_synonyms = || -> StoreResult<Value> {
            let mut map = Map::new();
            let mut stmt = conn.prepare_cached(
                "SELECT alias_lower, canonical FROM tag_synonyms ORDER BY alias_lower ASC",
            )?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                map.insert(r.get::<_, String>(0)?, Value::String(r.get::<_, String>(1)?));
            }
            Ok(Value::Object(map))
        };

        let load_tag_parents = || -> StoreResult<Value> {
            let mut by_child: HashMap<String, Vec<String>> = HashMap::new();
            let mut stmt = conn.prepare_cached(
                "SELECT child_lower, parent_canonical FROM tag_parents ORDER BY child_lower, parent_canonical",
            )?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                by_child
                    .entry(r.get::<_, String>(0)?)
                    .or_default()
                    .push(r.get::<_, String>(1)?);
            }
            let mut map = Map::new();
            for (c, ps) in by_child {
                map.insert(c, json!(ps));
            }
            Ok(Value::Object(map))
        };

        let load_shadow_tags = || -> StoreResult<Value> {
            let mut by_asset: HashMap<String, Vec<String>> = HashMap::new();
            let mut stmt = conn.prepare_cached(
                "SELECT at.asset_id, t.name \
                 FROM asset_tags at JOIN tags t ON t.id = at.tag_id \
                 WHERE at.is_shadow = 1 ORDER BY at.asset_id, t.name_lower ASC",
            )?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                by_asset
                    .entry(r.get::<_, String>(0)?)
                    .or_default()
                    .push(r.get::<_, String>(1)?);
            }
            let mut map = Map::new();
            for (aid, tags) in by_asset {
                map.insert(aid, json!(tags));
            }
            Ok(Value::Object(map))
        };

        let load_exclusive_groups = || -> StoreResult<Value> {
            let mut out = Vec::new();
            let mut stmt = conn.prepare_cached(
                "SELECT id, name, folder_ids_json FROM exclusive_folder_groups ORDER BY name ASC, id ASC",
            )?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                let id: String = r.get(0)?;
                let name: String = r.get(1)?;
                let fids_raw: String = r.get(2)?;
                let fids: Vec<String> = serde_json::from_str(&fids_raw).unwrap_or_default();
                out.push(json!({
                    "id": id,
                    "name": name,
                    "folderIds": fids,
                }));
            }
            Ok(Value::Array(out))
        };

        let load_folder_blueprints = || -> StoreResult<Value> {
            let mut map = Map::new();
            let mut stmt = conn.prepare_cached(
                "SELECT id, blueprint_json FROM folders WHERE blueprint_json IS NOT NULL AND blueprint_json != ''",
            )?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                let fid: String = r.get(0)?;
                let raw: String = r.get(1)?;
                if let Ok(parsed) = serde_json::from_str::<Value>(&raw) {
                    map.insert(fid, parsed);
                }
            }
            Ok(Value::Object(map))
        };

        let load_auto_triage_rules = || -> StoreResult<Value> {
            let mut out = Vec::new();
            let mut stmt = conn.prepare_cached(
                "SELECT id, name, enabled, rule_json, sort_order \
                 FROM auto_triage_rules ORDER BY sort_order ASC, id ASC",
            )?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                let id: String = r.get(0)?;
                let name: String = r.get(1)?;
                let enabled = r.get::<_, i64>(2)? != 0;
                let rule_raw: String = r.get(3)?;
                let sort_order: i64 = r.get(4)?;
                let mut obj = match serde_json::from_str::<Value>(&rule_raw) {
                    Ok(Value::Object(m)) => m,
                    Ok(other) => {
                        let mut m = Map::new();
                        m.insert("rule".into(), other);
                        m
                    }
                    Err(_) => Map::new(),
                };
                obj.insert("id".into(), json!(id));
                obj.insert("name".into(), json!(name));
                obj.insert("enabled".into(), json!(enabled));
                obj.insert("sortOrder".into(), json!(sort_order));
                out.push(Value::Object(obj));
            }
            Ok(Value::Array(out))
        };

        let load_moodboards = || -> StoreResult<Value> {
            let mut nodes_by_board: HashMap<String, Vec<Value>> = HashMap::new();
            {
                let mut stmt = conn.prepare_cached(
                    "SELECT id, board_id, asset_id, x, y, w, h, z_index, note, rotation, locked, kind, meta_json \
                     FROM moodboard_nodes ORDER BY board_id, z_index ASC, id ASC",
                )?;
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    let nid: String = r.get(0)?;
                    let bid: String = r.get(1)?;
                    let aid: String = r.get(2)?;
                    let x: f64 = r.get(3)?;
                    let y: f64 = r.get(4)?;
                    let w: f64 = r.get(5)?;
                    let h: f64 = r.get(6)?;
                    let z: i64 = r.get(7)?;
                    let note: String = r.get(8)?;
                    let rotation: f64 = r.get::<_, f64>(9).unwrap_or(0.0);
                    let locked: bool = r.get::<_, i64>(10).unwrap_or(0) != 0;
                    let kind: String = r.get::<_, String>(11).unwrap_or_else(|_| "asset".into());
                    let meta_val: Option<Value> = r
                        .get::<_, Option<String>>(12)
                        .ok()
                        .flatten()
                        .and_then(|s| serde_json::from_str(&s).ok());
                    nodes_by_board.entry(bid).or_default().push(json!({
                        "id": nid,
                        "itemId": aid,
                        "assetId": aid,
                        "x": x,
                        "y": y,
                        "w": w,
                        "h": h,
                        "zIndex": z,
                        "note": note,
                        "rotation": rotation,
                        "locked": locked,
                        "kind": kind,
                        "meta": meta_val,
                    }));
                }
            }
            let mut out = Vec::new();
            let mut stmt = conn.prepare_cached(
                "SELECT id, name, canvas_state_json, updated_at_ms \
                 FROM moodboards ORDER BY updated_at_ms DESC, id ASC",
            )?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                let id: String = r.get(0)?;
                let name: String = r.get(1)?;
                let canvas_raw: Option<String> = r.get(2)?;
                let updated_ms: i64 = r.get(3)?;
                let canvas_val = canvas_raw
                    .as_deref()
                    .and_then(|s| serde_json::from_str::<Value>(s).ok());
                let items = nodes_by_board.remove(&id).unwrap_or_default();
                out.push(json!({
                    "id": id,
                    "name": name,
                    "items": items,
                    "updatedAt": (updated_ms as f64) / 1000.0,
                    "updatedAtMs": updated_ms,
                    "canvasState": canvas_val,
                }));
            }
            Ok(Value::Array(out))
        };

        let load_people = || -> StoreResult<(Value, Value)> {
            let mut people_arr = Vec::new();
            {
                let mut stmt = conn.prepare_cached(
                    "SELECT id, name, seq, favorite, hidden FROM people ORDER BY seq ASC, id ASC",
                )?;
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    people_arr.push(json!({
                        "id": r.get::<_, String>(0)?,
                        "name": r.get::<_, String>(1)?,
                        "seq": r.get::<_, i64>(2)?,
                        "favorite": r.get::<_, i64>(3)? != 0,
                        "hidden": r.get::<_, i64>(4)? != 0,
                    }));
                }
            }
            let mut by_asset: HashMap<String, Vec<String>> = HashMap::new();
            {
                let mut stmt = conn.prepare_cached(
                    "SELECT asset_id, person_id FROM asset_people ORDER BY asset_id, person_id",
                )?;
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    by_asset
                        .entry(r.get::<_, String>(0)?)
                        .or_default()
                        .push(r.get::<_, String>(1)?);
                }
            }
            let mut ap_map = Map::new();
            for (aid, pids) in by_asset {
                ap_map.insert(aid, json!(pids));
            }
            Ok((Value::Array(people_arr), Value::Object(ap_map)))
        };

        let load_ocr = || -> StoreResult<(Value, Value)> {
            let mut ocr_map = Map::new();
            let mut empty_map = Map::new();
            let mut stmt =
                conn.prepare_cached("SELECT asset_id, text, empty_stamp FROM asset_ocr")?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                let aid: String = r.get(0)?;
                let text: String = r.get(1)?;
                let empty_stamp: Option<String> = r.get(2)?;
                if !text.trim().is_empty() {
                    ocr_map.insert(aid, Value::String(text));
                } else if let Some(stamp) = empty_stamp {
                    if !stamp.is_empty() {
                        empty_map.insert(aid, Value::String(stamp));
                    }
                }
            }
            Ok((Value::Object(ocr_map), Value::Object(empty_map)))
        };

        let load_kv_section = |sec_name: &str| -> StoreResult<Value> {
            let mut map = Map::new();
            if let Ok(mut stmt) = conn.prepare_cached(
                "SELECT key, value_json FROM workflow_kv WHERE section = ?1 ORDER BY key ASC",
            ) {
                let mut rows = stmt.query(params![sec_name])?;
                while let Some(r) = rows.next()? {
                    let k: String = r.get(0)?;
                    let raw: String = r.get(1)?;
                    let v = serde_json::from_str::<Value>(&raw).unwrap_or(Value::String(raw));
                    map.insert(k, v);
                }
            }
            Ok(Value::Object(map))
        };

        let load_dup_ignore_pairs = || -> StoreResult<Value> {
            let mut out = Vec::new();
            if let Ok(mut stmt) = conn.prepare_cached(
                "SELECT asset_a, asset_b, created_at_ms FROM dup_ignore_pairs ORDER BY asset_a, asset_b",
            ) {
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    out.push(json!({
                        "assetA": r.get::<_, String>(0)?,
                        "assetB": r.get::<_, String>(1)?,
                        "createdAtMs": r.get::<_, i64>(2)?,
                    }));
                }
            }
            Ok(Value::Array(out))
        };

        let load_asset_rotations = || -> StoreResult<Value> {
            let mut map = Map::new();
            if let Ok(mut stmt) =
                conn.prepare_cached("SELECT id, rotation_deg FROM assets WHERE rotation_deg != 0")
            {
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    map.insert(r.get::<_, String>(0)?, json!(r.get::<_, i64>(1)?));
                }
            }
            Ok(Value::Object(map))
        };

        let load_asset_focals = || -> StoreResult<Value> {
            let mut map = Map::new();
            if let Ok(mut stmt) = conn.prepare_cached(
                "SELECT id, focal_x, focal_y FROM assets WHERE focal_x IS NOT NULL AND focal_y IS NOT NULL",
            ) {
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    map.insert(
                        r.get::<_, String>(0)?,
                        json!({"x": r.get::<_, f64>(1)?, "y": r.get::<_, f64>(2)?}),
                    );
                }
            }
            Ok(Value::Object(map))
        };

        let load_asset_quality = || -> StoreResult<Value> {
            let mut map = Map::new();
            if let Ok(mut stmt) = conn.prepare_cached(
                "SELECT asset_id, aesthetic_score, is_utility, blur_score, eyes_closed, sharp_score, updated_at_ms FROM asset_quality",
            ) {
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    map.insert(
                        r.get::<_, String>(0)?,
                        json!({
                            "aestheticScore": r.get::<_, Option<f64>>(1)?,
                            "isUtility": r.get::<_, i64>(2)? != 0,
                            "blurScore": r.get::<_, Option<f64>>(3)?,
                            "eyesClosed": r.get::<_, i64>(4)? != 0,
                            "sharpScore": r.get::<_, Option<f64>>(5)?,
                            "updatedAtMs": r.get::<_, i64>(6)?,
                        }),
                    );
                }
            }
            Ok(Value::Object(map))
        };

        let load_asset_ai_enrichment = || -> StoreResult<Value> {
            let mut map = Map::new();
            if let Ok(mut stmt) = conn.prepare_cached(
                "SELECT asset_id, caption, style, lighting, mood, shadow_tags_json, model_id, updated_at_ms FROM asset_ai_enrichment",
            ) {
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    let stags: Value = r
                        .get::<_, Option<String>>(5)?
                        .and_then(|s| serde_json::from_str(&s).ok())
                        .unwrap_or_else(|| json!([]));
                    map.insert(
                        r.get::<_, String>(0)?,
                        json!({
                            "caption": r.get::<_, String>(1)?,
                            "style": r.get::<_, String>(2)?,
                            "lighting": r.get::<_, String>(3)?,
                            "mood": r.get::<_, String>(4)?,
                            "shadowTags": stags,
                            "modelId": r.get::<_, Option<String>>(6)?,
                            "updatedAtMs": r.get::<_, i64>(7)?,
                        }),
                    );
                }
            }
            Ok(Value::Object(map))
        };

        let load_video_keyframes = || -> StoreResult<Value> {
            let mut by_asset: HashMap<String, Vec<Value>> = HashMap::new();
            if let Ok(mut stmt) = conn.prepare_cached(
                "SELECT asset_id, frame_idx, ts_sec, thumb_rel_path, extra_json FROM video_keyframes ORDER BY asset_id, frame_idx ASC",
            ) {
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    let extra: Option<Value> = r
                        .get::<_, Option<String>>(4)?
                        .and_then(|s| serde_json::from_str(&s).ok());
                    by_asset.entry(r.get::<_, String>(0)?).or_default().push(json!({
                        "frameIdx": r.get::<_, i64>(1)?,
                        "tsSec": r.get::<_, f64>(2)?,
                        "thumbRelPath": r.get::<_, Option<String>>(3)?,
                        "extra": extra,
                    }));
                }
            }
            let mut map = Map::new();
            for (aid, arr) in by_asset {
                map.insert(aid, Value::Array(arr));
            }
            Ok(Value::Object(map))
        };

        let load_audio_waveforms = || -> StoreResult<Value> {
            let mut map = Map::new();
            if let Ok(mut stmt) = conn.prepare_cached(
                "SELECT asset_id, peaks, sample_rate, bitrate_kbps, bpm, updated_at_ms FROM audio_waveforms",
            ) {
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    let peaks: Vec<u8> = r.get(1)?;
                    map.insert(
                        r.get::<_, String>(0)?,
                        json!({
                            "peaks": peaks,
                            "sampleRate": r.get::<_, Option<i64>>(2)?,
                            "bitrateKbps": r.get::<_, Option<i64>>(3)?,
                            "bpm": r.get::<_, Option<f64>>(4)?,
                            "updatedAtMs": r.get::<_, i64>(5)?,
                        }),
                    );
                }
            }
            Ok(Value::Object(map))
        };

        let load_font_families = || -> StoreResult<Value> {
            let activated_set = self.load_activated_font_id_set();
            let mut activated_all: Vec<String> = activated_set.iter().cloned().collect();
            activated_all.sort();

            #[derive(Default)]
            struct FamilyAgg {
                display_name: String,
                primary_asset_id: String,
                primary_score: i64,
                asset_ids: Vec<String>,
                member_count: i64,
                subfamilies: BTreeSet<String>,
                style_class: Option<String>,
                license: Option<String>,
                commercial_ok: Option<bool>,
                cjk_mask: u8,
                has_cjk: bool,
                is_variable: bool,
                axes: BTreeSet<String>,
                activated_asset_ids: Vec<String>,
            }

            let mut compound_font_ids: Vec<String> = Vec::new();
            let mut families: BTreeMap<String, FamilyAgg> = BTreeMap::new();
            let mut total_font_assets: i64 = 0;

            if let Ok(mut stmt) = conn.prepare_cached(
                "SELECT a.id, a.compound_kind, a.compound_count, a.traits,
                        dm.font_family, dm.font_subfamily, dm.font_style_cls, dm.font_license,
                        dm.font_cjk_mask, dm.font_axes_json
                 FROM asset_domain_meta dm
                 JOIN assets a ON a.id = dm.asset_id
                 WHERE a.is_deleted = 0
                   AND dm.font_family IS NOT NULL
                   AND length(trim(dm.font_family)) > 0
                 ORDER BY lower(dm.font_family) ASC, a.id ASC",
            ) {
                if let Ok(mut rows) = stmt.query([]) {
                    while let Ok(Some(r)) = rows.next() {
                        let aid: String = r.get(0).unwrap_or_default();
                        if aid.is_empty() {
                            continue;
                        }
                        let ckind: i64 = r.get(1).unwrap_or(0);
                        let ccount: i64 = r.get(2).unwrap_or(0);
                        let traits: u64 = r.get::<_, i64>(3).unwrap_or(0) as u64;
                        let fam_raw: String = r.get(4).unwrap_or_default();
                        let fam_trim = fam_raw.trim();
                        if fam_trim.is_empty() {
                            continue;
                        }
                        let subfam: Option<String> = r.get(5).ok().flatten();
                        let style_cls: Option<String> = r.get(6).ok().flatten();
                        let license: Option<String> = r.get(7).ok().flatten();
                        let cjk_mask: u8 = r.get::<_, i64>(8).unwrap_or(0).clamp(0, 255) as u8;
                        let axes_json: Option<String> = r.get(9).ok().flatten();

                        total_font_assets += 1;
                        let fam_key = fam_trim.to_lowercase();
                        let agg = families.entry(fam_key).or_insert_with(|| FamilyAgg {
                            display_name: fam_trim.to_string(),
                            ..Default::default()
                        });
                        let score = if ckind == (trove_types::CompoundKind::FontFamily as i64) {
                            1_000_000 + ccount.max(1)
                        } else {
                            ccount.max(1)
                        };
                        if agg.primary_asset_id.is_empty() || score > agg.primary_score {
                            agg.primary_asset_id = aid.clone();
                            agg.primary_score = score;
                        }
                        if ckind == (trove_types::CompoundKind::FontFamily as i64) && ccount > 0 {
                            compound_font_ids.push(aid.clone());
                        }
                        agg.asset_ids.push(aid.clone());
                        agg.member_count += ccount.max(1);
                        if let Some(sf) = subfam.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                            agg.subfamilies.insert(sf.to_string());
                        }
                        if agg.style_class.is_none() {
                            agg.style_class = style_cls
                                .as_deref()
                                .map(str::trim)
                                .filter(|s| !s.is_empty())
                                .map(str::to_string);
                        }
                        if agg.license.is_none() {
                            if let Some(lic) = license.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                                agg.license = Some(lic.to_string());
                                agg.commercial_ok = infer_font_commercial_ok(Some(lic));
                            }
                        } else if agg.commercial_ok.is_none() {
                            agg.commercial_ok = infer_font_commercial_ok(license.as_deref());
                        }
                        agg.cjk_mask |= cjk_mask;
                        if cjk_mask != 0 || (traits & trove_types::trait_bits::FONT_CJK) != 0 {
                            agg.has_cjk = true;
                        }
                        if (traits & trove_types::trait_bits::VARIABLE_FONT) != 0 {
                            agg.is_variable = true;
                        }
                        for tag in parse_font_axis_tags(axes_json.as_deref()) {
                            agg.is_variable = true;
                            agg.axes.insert(tag);
                        }
                        if activated_set.contains(&aid) {
                            agg.activated_asset_ids.push(aid);
                        }
                    }
                }
            }

            // Enrich compound font families with member sub_label styles when available
            if !compound_font_ids.is_empty() {
                let mut parent_to_key: HashMap<String, String> = HashMap::new();
                for (k, agg) in &families {
                    for aid in &agg.asset_ids {
                        parent_to_key.insert(aid.clone(), k.clone());
                    }
                }
                for chunk in compound_font_ids.chunks(500) {
                    let ph: String = (1..=chunk.len())
                        .map(|i| format!("?{i}"))
                        .collect::<Vec<_>>()
                        .join(",");
                    let sql = format!(
                        "SELECT parent_asset_id, sub_label FROM asset_members WHERE parent_asset_id IN ({ph}) ORDER BY sort_order ASC, id ASC"
                    );
                    let params_vec: Vec<&dyn rusqlite::ToSql> =
                        chunk.iter().map(|s| s as &dyn rusqlite::ToSql).collect();
                    if let Ok(mut stmt) = conn.prepare(&sql) {
                        if let Ok(mut rows) = stmt.query(params_vec.as_slice()) {
                            while let Ok(Some(r)) = rows.next() {
                                if let (Ok(pid), Ok(sub_lbl)) =
                                    (r.get::<_, String>(0), r.get::<_, String>(1))
                                {
                                    let sl = sub_lbl.trim();
                                    if !sl.is_empty() {
                                        if let Some(fk) = parent_to_key.get(&pid) {
                                            if let Some(agg) = families.get_mut(fk) {
                                                agg.subfamilies.insert(sl.to_string());
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            let mut arr = Vec::with_capacity(families.len());
            for (_k, agg) in families {
                let asset_count = agg.asset_ids.len() as i64;
                let activated_count = agg.activated_asset_ids.len() as i64;
                let axes_vec: Vec<String> = agg.axes.into_iter().collect();
                let subfams: Vec<String> = agg.subfamilies.into_iter().collect();
                arr.push(json!({
                    "family": agg.display_name,
                    "primaryAssetId": agg.primary_asset_id,
                    "assetIds": agg.asset_ids,
                    "assetCount": asset_count,
                    "memberCount": agg.member_count,
                    "styleCount": agg.member_count,
                    "subfamilies": subfams,
                    "styleClass": agg.style_class,
                    "license": agg.license,
                    "commercialOk": agg.commercial_ok,
                    "cjkMask": agg.cjk_mask,
                    "hasCjk": agg.has_cjk,
                    "isVariable": agg.is_variable,
                    "axes": axes_vec,
                    "activatedCount": activated_count,
                    "activatedAssetIds": agg.activated_asset_ids,
                    "isActivated": activated_count > 0,
                    "allActivated": activated_count > 0 && activated_count == asset_count,
                }));
            }

            Ok(json!({
                "fontFamilies": arr,
                "totalFamilies": arr.len(),
                "totalFontAssets": total_font_assets,
                "activatedAssetIds": activated_all,
                "activatedCount": activated_set.len(),
            }))
        };

        conn.execute_batch("BEGIN DEFERRED;")?;
        let res = (|| -> StoreResult<Value> {
            match key {
                "all" => {
                    let (people, asset_people) = load_people()?;
                    let (ocr, ocr_empty) = load_ocr()?;
                    let updated_ms: i64 = conn
                        .query_row::<String, _, _>(
                            "SELECT value FROM library_meta WHERE key = 'updated_at_ms'",
                            [],
                            |r| r.get(0),
                        )
                        .optional()?
                        .and_then(|s| s.parse::<i64>().ok())
                        .unwrap_or_else(crate::now_ms);
                    Ok(json!({
                        "version": 7,
                        "schemaVersion": crate::SCHEMA_VERSION,
                        "triageFlags": load_triage()?,
                        "stacks": load_stacks()?,
                        "tagSynonyms": load_tag_synonyms()?,
                        "tagParents": load_tag_parents()?,
                        "shadowTags": load_shadow_tags()?,
                        "exclusiveFolderGroups": load_exclusive_groups()?,
                        "folderBlueprints": load_folder_blueprints()?,
                        "autoTriageRules": load_auto_triage_rules()?,
                        "moodboards": load_moodboards()?,
                        "people": people,
                        "assetPeople": asset_people,
                        "ocr": ocr,
                        "ocrEmpty": ocr_empty,
                        "shelf": load_kv_section("shelf")?,
                        "videoBookmarks": load_kv_section("video_bookmarks")?,
                        "watchStats": load_kv_section("watch_stats")?,
                        "vaultFolders": self.load_vault_folders()?,
                        "fontActivated": load_kv_section("font_activated")?,
                        "dupIgnorePairs": load_dup_ignore_pairs()?,
                        "assetRotations": load_asset_rotations()?,
                        "assetFocals": load_asset_focals()?,
                        "updatedAt": (updated_ms as f64) / 1000.0,
                    }))
                }
                "triage" | "triageflags" | "triage_flags" => {
                    Ok(json!({ "triageFlags": load_triage()? }))
                }
                "stacks" => Ok(json!({ "stacks": load_stacks()? })),
                "tag_synonyms" | "tagsynonyms" => {
                    Ok(json!({ "tagSynonyms": load_tag_synonyms()? }))
                }
                "tag_parents" | "tagparents" => {
                    Ok(json!({ "tagParents": load_tag_parents()? }))
                }
                "shadow_tags" | "shadowtags" => {
                    Ok(json!({ "shadowTags": load_shadow_tags()? }))
                }
                "exclusive_folder_groups" | "exclusivefoldergroups" => {
                    Ok(json!({ "exclusiveFolderGroups": load_exclusive_groups()? }))
                }
                "folder_blueprints" | "folderblueprints" => {
                    Ok(json!({ "folderBlueprints": load_folder_blueprints()? }))
                }
                "auto_triage_rules" | "autotriaegrules" | "autotriage_rules" | "autotriagerules" => {
                    Ok(json!({ "autoTriageRules": load_auto_triage_rules()? }))
                }
                "moodboards" => Ok(json!({ "moodboards": load_moodboards()? })),
                "people" => {
                    let (people, asset_people) = load_people()?;
                    Ok(json!({ "people": people, "assetPeople": asset_people }))
                }
                "ocr" => {
                    let (ocr, ocr_empty) = load_ocr()?;
                    Ok(json!({ "ocr": ocr, "ocrEmpty": ocr_empty }))
                }
                "shelf" => Ok(json!({ "shelf": load_kv_section("shelf")? })),
                "video_bookmarks" | "videobookmarks" => {
                    Ok(json!({ "videoBookmarks": load_kv_section("video_bookmarks")? }))
                }
                "watch_stats" | "watchstats" => {
                    let stats = self.load_all_watch_stats()?;
                    let mut map = Map::with_capacity(stats.len());
                    for (k, st) in stats {
                        map.insert(k, json!({ "pc": st.pc, "lv": st.lv, "ws": st.ws }));
                    }
                    Ok(json!({ "ok": true, "stats": Value::Object(map) }))
                }
                "vault_folders" | "vaultfolders" => {
                    let folder_ids = self.load_vault_folders()?;
                    Ok(json!({ "ok": true, "folderIds": folder_ids }))
                }
                "dup_ignore_pairs" | "dupignorepairs" => {
                    Ok(json!({ "dupIgnorePairs": load_dup_ignore_pairs()? }))
                }
                "asset_rotation" | "asset_rotations" | "rotations" => {
                    Ok(json!({ "assetRotations": load_asset_rotations()? }))
                }
                "asset_focal" | "asset_focals" | "focals" => {
                    Ok(json!({ "assetFocals": load_asset_focals()? }))
                }
                "asset_quality" | "quality" => {
                    Ok(json!({ "assetQuality": load_asset_quality()? }))
                }
                "asset_ai_enrichment" | "ai_enrichment" => {
                    Ok(json!({ "assetAiEnrichment": load_asset_ai_enrichment()? }))
                }
                "video_keyframes" | "keyframes" => {
                    Ok(json!({ "videoKeyframes": load_video_keyframes()? }))
                }
                "audio_waveforms" | "waveforms" => {
                    Ok(json!({ "audioWaveforms": load_audio_waveforms()? }))
                }
                "taxonomy" => Ok(trove_types::taxonomy_manifest_json()),
                "font_families" | "fontfamilies" => load_font_families(),
                "font_activated" | "fontactivated" => {
                    let mut ids: Vec<String> = self.load_activated_font_id_set().into_iter().collect();
                    ids.sort();
                    Ok(json!({
                        "fontActivated": load_kv_section("font_activated")?,
                        "activatedAssetIds": ids,
                    }))
                }
                "apple_photos_state" | "applephotosstate" => self.apple_photos_state_json(),
                "apple_photos_missing_palettes" | "applephotosmissingpalettes" => {
                    self.apple_photos_missing_palettes_json(500)
                }
                other
                    if other.starts_with("apple_photos_missing_palettes:")
                        || other.starts_with("applephotosmissingpalettes:") =>
                {
                    let lim = other
                        .split_once(':')
                        .and_then(|(_, r)| r.trim().parse::<usize>().ok())
                        .unwrap_or(500);
                    self.apple_photos_missing_palettes_json(lim)
                }
                other
                    if other.starts_with("apple_photos_missing_palettes?")
                        || other.starts_with("applephotosmissingpalettes?") =>
                {
                    let lim = other
                        .split_once('?')
                        .and_then(|(_, q)| {
                            q.split('&').find_map(|pair| {
                                pair.strip_prefix("limit=")
                                    .and_then(|v| v.trim().parse::<usize>().ok())
                            })
                        })
                        .unwrap_or(500);
                    self.apple_photos_missing_palettes_json(lim)
                }
                "virtual_assets" | "payloads" => {
                    let mut arr = Vec::new();
                    if let Ok(mut stmt) = conn.prepare_cached(
                        "SELECT asset_id, payload_kind, schema_version, mime, preview_text, updated_at_ms
                         FROM asset_payloads ORDER BY updated_at_ms DESC",
                    ) {
                        if let Ok(mut rows) = stmt.query([]) {
                            while let Ok(Some(r)) = rows.next() {
                                arr.push(json!({
                                    "assetId": r.get::<_, String>(0).unwrap_or_default(),
                                    "payloadKind": r.get::<_, String>(1).unwrap_or_default(),
                                    "schemaVersion": r.get::<_, i64>(2).unwrap_or(1),
                                    "mime": r.get::<_, String>(3).unwrap_or_default(),
                                    "previewText": r.get::<_, String>(4).unwrap_or_default(),
                                    "updatedAtMs": r.get::<_, i64>(5).unwrap_or(0),
                                }));
                            }
                        }
                    }
                    Ok(json!({ "virtualAssets": arr }))
                }
                "bundle_suppressions" => {
                    let mut arr = Vec::new();
                    if let Ok(mut stmt) = conn.prepare_cached(
                        "SELECT root_id, dir_rel, group_key, created_at_ms FROM bundle_suppressions ORDER BY created_at_ms DESC",
                    ) {
                        if let Ok(mut rows) = stmt.query([]) {
                            while let Ok(Some(r)) = rows.next() {
                                arr.push(json!({
                                    "rootId": r.get::<_, String>(0).unwrap_or_default(),
                                    "dirRel": r.get::<_, String>(1).unwrap_or_default(),
                                    "groupKey": r.get::<_, String>(2).unwrap_or_default(),
                                    "createdAtMs": r.get::<_, i64>(3).unwrap_or(0),
                                }));
                            }
                        }
                    }
                    Ok(json!({ "bundleSuppressions": arr }))
                }
                other if other.starts_with("asset_members:") => {
                    let aid = &section.trim()["asset_members:".len()..];
                    Ok(json!({ "assetId": aid, "members": self.load_asset_members(aid)? }))
                }
                other if other.starts_with("asset_payload:") => {
                    let aid = &section.trim()["asset_payload:".len()..];
                    Ok(json!({ "assetId": aid, "payload": self.load_asset_payload(aid)? }))
                }
                other if other.starts_with("asset_domain_meta:") => {
                    let aid = &section.trim()["asset_domain_meta:".len()..];
                    Ok(json!({ "assetId": aid, "domainMeta": self.load_asset_domain_meta(aid)? }))
                }
                other if other.starts_with("asset_text:") => {
                    let aid = &section.trim()["asset_text:".len()..];
                    Ok(json!({ "assetId": aid, "chunks": self.load_asset_text_chunks(aid, None)? }))
                }
                other if other.starts_with("asset_links:") => {
                    let aid = &section.trim()["asset_links:".len()..];
                    Ok(json!({ "assetId": aid, "links": self.load_asset_links(aid)? }))
                }
                other if other.starts_with("video_keyframes:") => {
                    let aid = &section.trim()["video_keyframes:".len()..];
                    Ok(json!({
                        "assetId": aid,
                        "frames": self.load_video_keyframes_for_asset(aid)?,
                    }))
                }
                other if other.starts_with("c2pa:") => {
                    let aid = &section.trim()["c2pa:".len()..];
                    self.load_c2pa_for_asset(aid)
                }
                other if other.starts_with("archive_entries:") => {
                    let aid = &section.trim()["archive_entries:".len()..];
                    let dm = self.load_asset_domain_meta(aid)?;
                    let meta_obj = dm
                        .as_ref()
                        .and_then(|d| d.meta_json.as_deref())
                        .and_then(|s| serde_json::from_str::<Value>(s).ok())
                        .and_then(|v| match v {
                            Value::Object(m) => Some(m),
                            _ => None,
                        });
                    let entries = meta_obj
                        .as_ref()
                        .and_then(|m| {
                            m.get("treeEntries")
                                .or_else(|| m.get("archiveEntries"))
                                .or_else(|| m.get("entries"))
                                .cloned()
                        })
                        .unwrap_or_else(|| json!([]));
                    let entry_count = meta_obj
                        .as_ref()
                        .and_then(|m| m.get("entryCount").and_then(|v| v.as_u64()))
                        .unwrap_or_else(|| entries.as_array().map(|a| a.len() as u64).unwrap_or(0));
                    let file_count = meta_obj
                        .as_ref()
                        .and_then(|m| m.get("fileCount").and_then(|v| v.as_u64()))
                        .unwrap_or(entry_count);
                    let ext_counts = meta_obj
                        .as_ref()
                        .and_then(|m| m.get("extCounts").cloned())
                        .unwrap_or_else(|| json!({}));
                    Ok(json!({
                        "assetId": aid,
                        "entries": entries,
                        "entryCount": entry_count,
                        "fileCount": file_count,
                        "extCounts": ext_counts,
                    }))
                }
                other if other.starts_with("kv:") => {
                    let sec = &other[3..];
                    Ok(json!({ "section": sec, "entries": load_kv_section(sec)? }))
                }
                // Graph / trails / refs / preservation sections are handled at function entry
                // via `self.graph_workflow_get_json(section)` (single schema SSoT in `tx/graph.rs`).
                other => Err(StoreError::InvalidArgument(format!(
                    "unknown workflow section: {other}"
                ))),
            }
        })();
        if res.is_ok() {
            let _ = conn.execute_batch("COMMIT;");
        } else {
            let _ = conn.execute_batch("ROLLBACK;");
        }
        res
    }
}
