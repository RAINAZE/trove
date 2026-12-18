//! Preservation evidence, integrity scrubs and archive health summaries.

use super::*;

impl Store {
    pub fn upsert_asset_preservation(&mut self, row: &AssetPreservationRow) -> StoreResult<()> {
        if row.asset_id.trim().is_empty()
            || row.last_scrub_status.trim().is_empty()
            || row.c2pa_trust_status.trim().is_empty()
        {
            return Err(StoreError::InvalidArgument(
                "asset_preservation asset_id, last_scrub_status, and c2pa_trust_status cannot be empty".into(),
            ));
        }
        self.run_tx(|tx, _now| {
            tx.prepare_cached(
                "INSERT INTO asset_preservation (
                    asset_id, member_id, preservation_tier, last_scrub_at_ms, last_scrub_status,
                    parity_rel_path, parity_redundancy, c2pa_trust_status, c2pa_verified_at_ms
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
                 ON CONFLICT(asset_id, member_id) DO UPDATE SET
                    preservation_tier = excluded.preservation_tier,
                    last_scrub_at_ms = excluded.last_scrub_at_ms,
                    last_scrub_status = excluded.last_scrub_status,
                    parity_rel_path = excluded.parity_rel_path,
                    parity_redundancy = excluded.parity_redundancy,
                    c2pa_trust_status = excluded.c2pa_trust_status,
                    c2pa_verified_at_ms = excluded.c2pa_verified_at_ms",
            )?
            .execute(params![
                &row.asset_id,
                &row.member_id,
                row.preservation_tier,
                row.last_scrub_at_ms,
                &row.last_scrub_status,
                &row.parity_rel_path,
                row.parity_redundancy,
                &row.c2pa_trust_status,
                row.c2pa_verified_at_ms,
            ])?;
            set_asset_trait_ext_bit_in_tx(
                tx,
                &row.asset_id,
                trove_types::trait_ext_bits::HAS_PRESERVATION_RECORD,
                true,
            )?;
            let c2pa_low = row.c2pa_trust_status.trim().to_ascii_lowercase();
            if c2pa_low == "tampered" {
                set_asset_trait_ext_bit_in_tx(
                    tx,
                    &row.asset_id,
                    trove_types::trait_ext_bits::C2PA_TAMPERED,
                    true,
                )?;
                set_asset_trait_ext_bit_in_tx(
                    tx,
                    &row.asset_id,
                    trove_types::trait_ext_bits::C2PA_HARD_BINDING_OK,
                    false,
                )?;
            } else if matches!(c2pa_low.as_str(), "verified" | "valid_untrusted_root") {
                set_asset_trait_ext_bit_in_tx(
                    tx,
                    &row.asset_id,
                    trove_types::trait_ext_bits::C2PA_HARD_BINDING_OK,
                    true,
                )?;
                set_asset_trait_ext_bit_in_tx(
                    tx,
                    &row.asset_id,
                    trove_types::trait_ext_bits::C2PA_TAMPERED,
                    false,
                )?;
            }
            Ok(())
        })
    }

    /// Record one or more bit-rot scrub / C2PA verification observations into `asset_preservation`,
    /// merging omitted fields with any existing preservation row so metadata is never clobbered.
    pub fn record_preservation_scrub(
        &mut self,
        inputs: &[PreservationScrubInput],
    ) -> StoreResult<PreservationScrubReport> {
        self.run_tx(|tx, now| {
            let mut entries = Vec::with_capacity(inputs.len());
            let mut touched: BTreeSet<String> = BTreeSet::new();
            let mut ok_count = 0usize;
            let mut corrupted_count = 0usize;
            let mut repaired_count = 0usize;
            let mut evicted_count = 0usize;

            for inp in inputs {
                let aid = inp.asset_id.trim();
                let status = inp.last_scrub_status.trim();
                if aid.is_empty() || status.is_empty() {
                    return Err(StoreError::InvalidArgument(
                        "preservation.record_scrub requires non-empty assetId and lastScrubStatus".into(),
                    ));
                }
                let mid = inp.member_id.trim().to_string();
                let existing: Option<AssetPreservationRow> = tx
                    .prepare_cached(
                        "SELECT asset_id, member_id, preservation_tier, last_scrub_at_ms, last_scrub_status,
                                parity_rel_path, parity_redundancy, c2pa_trust_status, c2pa_verified_at_ms
                         FROM asset_preservation WHERE asset_id = ?1 AND member_id = ?2",
                    )?
                    .query_row(params![aid, &mid], |r| {
                        Ok(AssetPreservationRow {
                            asset_id: r.get(0)?,
                            member_id: r.get(1)?,
                            preservation_tier: r.get(2)?,
                            last_scrub_at_ms: r.get(3)?,
                            last_scrub_status: r.get(4)?,
                            parity_rel_path: r.get(5)?,
                            parity_redundancy: r.get(6)?,
                            c2pa_trust_status: r.get(7)?,
                            c2pa_verified_at_ms: r.get(8)?,
                        })
                    })
                    .optional()?;

                let base = existing.unwrap_or_else(|| AssetPreservationRow {
                    asset_id: aid.to_string(),
                    member_id: mid.clone(),
                    preservation_tier: 0,
                    last_scrub_at_ms: 0,
                    last_scrub_status: "pending".to_string(),
                    parity_rel_path: None,
                    parity_redundancy: 0,
                    c2pa_trust_status: "none".to_string(),
                    c2pa_verified_at_ms: 0,
                });

                let scrub_ts = inp
                    .last_scrub_at_ms
                    .filter(|&t| t > 0)
                    .unwrap_or(now);
                let c2pa_status = inp
                    .c2pa_trust_status
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .unwrap_or(base.c2pa_trust_status);
                let c2pa_ts = inp
                    .c2pa_verified_at_ms
                    .filter(|&t| t > 0)
                    .unwrap_or_else(|| {
                        if inp.c2pa_trust_status.is_some() && c2pa_status != "none" {
                            now
                        } else {
                            base.c2pa_verified_at_ms
                        }
                    });
                let merged = AssetPreservationRow {
                    asset_id: aid.to_string(),
                    member_id: mid,
                    preservation_tier: inp.preservation_tier.unwrap_or(base.preservation_tier),
                    last_scrub_at_ms: scrub_ts,
                    last_scrub_status: status.to_string(),
                    parity_rel_path: match &inp.parity_rel_path {
                        Some(v) => v.clone(),
                        None => base.parity_rel_path,
                    },
                    parity_redundancy: inp.parity_redundancy.unwrap_or(base.parity_redundancy),
                    c2pa_trust_status: c2pa_status,
                    c2pa_verified_at_ms: c2pa_ts,
                };

                tx.prepare_cached(
                    "INSERT INTO asset_preservation (
                        asset_id, member_id, preservation_tier, last_scrub_at_ms, last_scrub_status,
                        parity_rel_path, parity_redundancy, c2pa_trust_status, c2pa_verified_at_ms
                     ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
                     ON CONFLICT(asset_id, member_id) DO UPDATE SET
                        preservation_tier = excluded.preservation_tier,
                        last_scrub_at_ms = excluded.last_scrub_at_ms,
                        last_scrub_status = excluded.last_scrub_status,
                        parity_rel_path = excluded.parity_rel_path,
                        parity_redundancy = excluded.parity_redundancy,
                        c2pa_trust_status = excluded.c2pa_trust_status,
                        c2pa_verified_at_ms = excluded.c2pa_verified_at_ms",
                )?
                .execute(params![
                    &merged.asset_id,
                    &merged.member_id,
                    merged.preservation_tier,
                    merged.last_scrub_at_ms,
                    &merged.last_scrub_status,
                    &merged.parity_rel_path,
                    merged.parity_redundancy,
                    &merged.c2pa_trust_status,
                    merged.c2pa_verified_at_ms,
                ])?;

                set_asset_trait_ext_bit_in_tx(
                    tx,
                    &merged.asset_id,
                    trove_types::trait_ext_bits::HAS_PRESERVATION_RECORD,
                    true,
                )?;
                let c2pa_low = merged.c2pa_trust_status.trim().to_ascii_lowercase();
                if c2pa_low == "tampered" {
                    set_asset_trait_ext_bit_in_tx(
                        tx,
                        &merged.asset_id,
                        trove_types::trait_ext_bits::C2PA_TAMPERED,
                        true,
                    )?;
                    set_asset_trait_ext_bit_in_tx(
                        tx,
                        &merged.asset_id,
                        trove_types::trait_ext_bits::C2PA_HARD_BINDING_OK,
                        false,
                    )?;
                } else if matches!(c2pa_low.as_str(), "verified" | "valid_untrusted_root") {
                    set_asset_trait_ext_bit_in_tx(
                        tx,
                        &merged.asset_id,
                        trove_types::trait_ext_bits::C2PA_HARD_BINDING_OK,
                        true,
                    )?;
                    set_asset_trait_ext_bit_in_tx(
                        tx,
                        &merged.asset_id,
                        trove_types::trait_ext_bits::C2PA_TAMPERED,
                        false,
                    )?;
                }

                match merged.last_scrub_status.to_ascii_lowercase().as_str() {
                    "ok" => ok_count += 1,
                    "corrupted" => corrupted_count += 1,
                    "repaired" => repaired_count += 1,
                    "evicted" => evicted_count += 1,
                    _ => {}
                }
                touched.insert(merged.asset_id.clone());
                entries.push(merged);
            }

            Ok(PreservationScrubReport {
                recorded: entries.len(),
                ok_count,
                corrupted_count,
                repaired_count,
                evicted_count,
                entries,
                touched_asset_ids: touched.into_iter().collect(),
            })
        })
    }

    /// Execute an incremental on-disk streaming SHA-256 bit-rot scrub and persist every verified
    /// asset & member observation directly into `asset_preservation`.
    pub fn run_and_record_preservation_scrub(
        &mut self,
        sample_limit: Option<usize>,
        max_bytes: Option<u64>,
        after_asset_id: Option<&str>,
    ) -> StoreResult<PreservationScrubReport> {
        let limit = sample_limit.filter(|&n| n > 0);
        let budget = max_bytes.filter(|&n| n > 0);
        let cursor = after_asset_id.map(str::trim).filter(|s| !s.is_empty());

        let mut primary_rows: Vec<(String, String, String, Option<Vec<u8>>)> = Vec::new();
        {
            if let Some(after) = cursor {
                let mut stmt = self.conn.prepare(
                    "SELECT id, root_id, rel_path, content_sha256
                     FROM assets
                     WHERE is_deleted = 0 AND is_missing = 0 AND root_id != 'virtual' AND id > ?1
                     ORDER BY id ASC",
                )?;
                let mut rows = stmt.query(params![after])?;
                while let Some(r) = rows.next()? {
                    primary_rows.push((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?));
                }
            } else {
                let mut stmt = self.conn.prepare(
                    "SELECT id, root_id, rel_path, content_sha256
                     FROM assets
                     WHERE is_deleted = 0 AND is_missing = 0 AND root_id != 'virtual'
                     ORDER BY id ASC",
                )?;
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    primary_rows.push((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?));
                }
            }
        }

        let now = now_ms();
        let mut inputs: Vec<PreservationScrubInput> = Vec::new();
        let mut checked = 0usize;
        let mut bytes_verified = 0u64;

        for (aid, root_id, rel_path, expected_opt) in primary_rows {
            let Some(expected_sha) = expected_opt.filter(|b| b.len() == 32) else {
                continue;
            };
            if let Some(lim) = limit {
                if checked >= lim {
                    break;
                }
            }
            if let Some(b) = budget {
                if checked > 0 && bytes_verified >= b {
                    break;
                }
            }
            let Ok(abs_path) = self.resolve_asset_abs_path(&root_id, &rel_path) else {
                continue;
            };
            if crate::is_cloud_evicted_path(&abs_path) {
                inputs.push(PreservationScrubInput {
                    asset_id: aid,
                    member_id: String::new(),
                    last_scrub_status: "evicted".to_string(),
                    last_scrub_at_ms: Some(now),
                    ..Default::default()
                });
                continue;
            }
            let Ok(meta) = fs::metadata(&abs_path) else {
                continue;
            };
            if !meta.is_file() {
                continue;
            }
            if let Ok(actual_sha) = crate::sha256_file_streaming(&abs_path) {
                checked += 1;
                bytes_verified = bytes_verified.saturating_add(meta.len());
                let status = if actual_sha.as_slice() == expected_sha.as_slice() {
                    "ok"
                } else {
                    "corrupted"
                };
                inputs.push(PreservationScrubInput {
                    asset_id: aid,
                    member_id: String::new(),
                    last_scrub_status: status.to_string(),
                    last_scrub_at_ms: Some(now),
                    ..Default::default()
                });
            }
        }

        // Also scrub `asset_members` (compound companions & revision chains) when budget allows.
        let budget_remaining = limit.map_or(true, |lim| checked < lim)
            && budget.map_or(true, |b| checked == 0 || bytes_verified < b);
        if budget_remaining && cursor.is_none() {
            let mut member_rows: Vec<(String, String, String, String, Option<Vec<u8>>)> = Vec::new();
            if let Ok(mut stmt) = self.conn.prepare(
                "SELECT am.id, am.parent_asset_id, am.root_id, am.rel_path, am.content_sha256
                 FROM asset_members am
                 JOIN assets a ON a.id = am.parent_asset_id
                 WHERE a.is_deleted = 0 AND am.is_missing = 0 AND am.root_id != 'virtual'
                 ORDER BY am.id ASC",
            ) {
                if let Ok(mut rows) = stmt.query([]) {
                    while let Ok(Some(r)) = rows.next() {
                        if let (Ok(mid), Ok(pid), Ok(rid), Ok(rel), Ok(sha)) = (
                            r.get::<_, String>(0),
                            r.get::<_, String>(1),
                            r.get::<_, String>(2),
                            r.get::<_, String>(3),
                            r.get::<_, Option<Vec<u8>>>(4),
                        ) {
                            member_rows.push((mid, pid, rid, rel, sha));
                        }
                    }
                }
            }
            for (member_id, parent_asset_id, root_id, rel_path, expected_opt) in member_rows {
                let Some(expected_sha) = expected_opt.filter(|b| b.len() == 32) else {
                    continue;
                };
                if let Some(lim) = limit {
                    if checked >= lim {
                        break;
                    }
                }
                if let Some(b) = budget {
                    if checked > 0 && bytes_verified >= b {
                        break;
                    }
                }
                let Ok(abs_path) = self.resolve_asset_abs_path(&root_id, &rel_path) else {
                    continue;
                };
                if crate::is_cloud_evicted_path(&abs_path) {
                    inputs.push(PreservationScrubInput {
                        asset_id: parent_asset_id,
                        member_id,
                        last_scrub_status: "evicted".to_string(),
                        last_scrub_at_ms: Some(now),
                        ..Default::default()
                    });
                    continue;
                }
                let Ok(meta) = fs::metadata(&abs_path) else {
                    continue;
                };
                if !meta.is_file() {
                    continue;
                }
                if let Ok(actual_sha) = crate::sha256_file_streaming(&abs_path) {
                    checked += 1;
                    bytes_verified = bytes_verified.saturating_add(meta.len());
                    let status = if actual_sha.as_slice() == expected_sha.as_slice() {
                        "ok"
                    } else {
                        "corrupted"
                    };
                    inputs.push(PreservationScrubInput {
                        asset_id: parent_asset_id,
                        member_id,
                        last_scrub_status: status.to_string(),
                        last_scrub_at_ms: Some(now),
                        ..Default::default()
                    });
                }
            }
        }

        if inputs.is_empty() {
            return Ok(PreservationScrubReport::default());
        }
        self.record_preservation_scrub(&inputs)
    }

    pub fn load_asset_preservation(&self, asset_id: &str) -> StoreResult<Vec<AssetPreservationRow>> {
        let mut stmt = self.conn.prepare(
            "SELECT asset_id, member_id, preservation_tier, last_scrub_at_ms, last_scrub_status,
                    parity_rel_path, parity_redundancy, c2pa_trust_status, c2pa_verified_at_ms
             FROM asset_preservation WHERE asset_id = ?1 ORDER BY member_id ASC",
        )?;
        let rows = stmt.query_map(params![asset_id], |r| {
            Ok(AssetPreservationRow {
                asset_id: r.get(0)?,
                member_id: r.get(1)?,
                preservation_tier: r.get(2)?,
                last_scrub_at_ms: r.get(3)?,
                last_scrub_status: r.get(4)?,
                parity_rel_path: r.get(5)?,
                parity_redundancy: r.get(6)?,
                c2pa_trust_status: r.get(7)?,
                c2pa_verified_at_ms: r.get(8)?,
            })
        })?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// Detailed archival preservation view for one asset (`workflow_get("preservation:<assetId>")`).
    pub fn load_asset_preservation_detail(&self, asset_id: &str) -> StoreResult<Value> {
        let asset_meta: Option<(String, Option<Vec<u8>>)> = self
            .conn
            .prepare_cached("SELECT ext, content_sha256 FROM assets WHERE id = ?1")?
            .query_row(params![asset_id], |r| Ok((r.get(0)?, r.get(1)?)))
            .optional()?;
        let (ext, sha_opt) = asset_meta
            .ok_or_else(|| StoreError::NotFound(format!("asset not found: {asset_id}")))?;
        let entries = self.load_asset_preservation(asset_id)?;
        let primary = entries.iter().find(|e| e.member_id.is_empty());
        let obs = trove_types::taxonomy::classify_format_obsolescence(&ext);

        let mut c2pa_trust = primary
            .map(|p| p.c2pa_trust_status.clone())
            .filter(|s| !s.is_empty() && s != "none")
            .unwrap_or_else(|| "none".to_string());
        if c2pa_trust == "none" {
            if let Ok(c2pa_val) = self.load_c2pa_for_asset(asset_id) {
                if c2pa_val
                    .get("hasC2pa")
                    .and_then(Value::as_bool)
                    .unwrap_or(false)
                {
                    if let Some(ts) = c2pa_val.get("trustStatus").and_then(Value::as_str) {
                        if !ts.trim().is_empty() {
                            c2pa_trust = ts.to_string();
                        }
                    } else {
                        c2pa_trust = "unverified".to_string();
                    }
                }
            }
        }
        let sha_hex = sha_opt
            .as_ref()
            .filter(|b| b.len() == 32)
            .map(|b| crate::hex_lower(b));
        Ok(json!({
            "assetId": asset_id,
            "entries": entries,
            "ext": ext,
            "hasSha256": sha_hex.is_some(),
            "contentSha256Hex": sha_hex,
            "formatObsolescence": {
                "risk": obs.risk.key(),
                "riskLabelZh": obs.risk.label_zh(),
                "riskLabelEn": obs.risk.label_en(),
                "recommendedTarget": obs.recommended_target,
                "reason": obs.reason,
            },
            "c2paTrustStatus": c2pa_trust,
            "lastScrubStatus": primary.map(|p| p.last_scrub_status.as_str()).unwrap_or("pending"),
            "lastScrubAtMs": primary.map(|p| p.last_scrub_at_ms).unwrap_or(0),
        }))
    }

    /// Aggregate library-wide bit-rot scrub progress, C2PA trust distribution, and static
    /// format obsolescence risk radar across all active non-deleted assets.
    pub fn load_preservation_summary(&self) -> StoreResult<PreservationSummary> {
        let mut sum = PreservationSummary::default();

        // 1. Active asset counts + hash coverage
        {
            let mut stmt = self.conn.prepare(
                "SELECT COUNT(*),
                        SUM(CASE WHEN length(content_sha256) = 32 THEN 1 ELSE 0 END),
                        SUM(CASE WHEN root_id != 'virtual' AND (content_sha256 IS NULL OR length(content_sha256) != 32) THEN 1 ELSE 0 END)
                 FROM assets WHERE is_deleted = 0",
            )?;
            let (total, hashed, unhashed): (i64, Option<i64>, Option<i64>) =
                stmt.query_row([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
            sum.total_assets = total.max(0) as usize;
            sum.hashed_assets = hashed.unwrap_or(0).max(0) as usize;
            sum.unhashed_assets = unhashed.unwrap_or(0).max(0) as usize;
        }

        // 2. Scrub progress & C2PA overrides from `asset_preservation`
        let mut pres_c2pa_by_asset: HashMap<String, String> = HashMap::new();
        {
            let mut stmt = self.conn.prepare(
                "SELECT ap.asset_id, ap.member_id, ap.last_scrub_at_ms, ap.last_scrub_status, ap.c2pa_trust_status
                 FROM asset_preservation ap
                 JOIN assets a ON a.id = ap.asset_id
                 WHERE a.is_deleted = 0",
            )?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                let aid: String = r.get(0)?;
                let mid: String = r.get(1)?;
                let scrub_ts: i64 = r.get(2)?;
                let scrub_st: String = r.get(3)?;
                let c2pa_st: String = r.get(4)?;
                sum.total_preservation_rows += 1;
                if scrub_ts > sum.last_scrub_at_ms {
                    sum.last_scrub_at_ms = scrub_ts;
                }
                if mid.is_empty() {
                    let st_low = scrub_st.trim().to_ascii_lowercase();
                    match st_low.as_str() {
                        "ok" => {
                            sum.ok_count += 1;
                            sum.scrubbed_assets += 1;
                        }
                        "corrupted" => {
                            sum.corrupted_count += 1;
                            sum.scrubbed_assets += 1;
                            if sum.corrupted_asset_ids.len() < 100 {
                                sum.corrupted_asset_ids.push(aid.clone());
                            }
                        }
                        "repaired" => {
                            sum.repaired_count += 1;
                            sum.scrubbed_assets += 1;
                        }
                        "evicted" => {
                            sum.evicted_count += 1;
                        }
                        _ => {}
                    }
                    let c2pa_low = c2pa_st.trim().to_ascii_lowercase();
                    if !c2pa_low.is_empty() && c2pa_low != "none" {
                        pres_c2pa_by_asset.insert(aid, c2pa_low);
                    }
                } else if scrub_st.eq_ignore_ascii_case("corrupted")
                    && sum.corrupted_asset_ids.len() < 100
                    && !sum.corrupted_asset_ids.contains(&aid)
                {
                    sum.corrupted_asset_ids.push(aid);
                }
            }
        }
        sum.pending_count = sum
            .total_assets
            .saturating_sub(sum.scrubbed_assets.saturating_add(sum.evicted_count));
        sum.coverage_ratio = if sum.total_assets == 0 {
            1.0
        } else {
            (sum.scrubbed_assets as f64 / sum.total_assets as f64).clamp(0.0, 1.0)
        };

        // 3. C2PA trust distribution (combining `asset_preservation` + `asset_domain_meta.meta_json["c2pa"]`)
        let mut effective_c2pa: HashMap<String, String> = pres_c2pa_by_asset;
        {
            let mut stmt = self.conn.prepare(
                "SELECT dm.asset_id, dm.meta_json
                 FROM asset_domain_meta dm
                 JOIN assets a ON a.id = dm.asset_id
                 WHERE a.is_deleted = 0 AND dm.meta_json IS NOT NULL AND dm.meta_json LIKE '%c2pa%'",
            )?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                let aid: String = r.get(0)?;
                if effective_c2pa.contains_key(&aid) {
                    continue;
                }
                let raw: String = r.get(1)?;
                if let Ok(Value::Object(map)) = serde_json::from_str::<Value>(&raw) {
                    if let Some(c2pa) = map.get("c2pa").and_then(Value::as_object) {
                        let has = c2pa
                            .get("hasC2pa")
                            .or_else(|| c2pa.get("has_c2pa"))
                            .and_then(Value::as_bool)
                            .unwrap_or(true);
                        if !has {
                            continue;
                        }
                        let st = c2pa
                            .get("trustStatus")
                            .or_else(|| c2pa.get("trust_status"))
                            .and_then(Value::as_str)
                            .map(|s| s.trim().to_ascii_lowercase())
                            .filter(|s| !s.is_empty())
                            .unwrap_or_else(|| {
                                if c2pa
                                    .get("verifiedChain")
                                    .or_else(|| c2pa.get("verified_chain"))
                                    .and_then(Value::as_bool)
                                    .unwrap_or(false)
                                {
                                    "verified".to_string()
                                } else {
                                    "unverified".to_string()
                                }
                            });
                        if st != "none" {
                            effective_c2pa.insert(aid, st);
                        }
                    }
                }
            }
        }
        for st in effective_c2pa.values() {
            match st.as_str() {
                "verified" => sum.c2pa_verified += 1,
                "valid_untrusted_root" => sum.c2pa_valid_untrusted_root += 1,
                "tampered" => sum.c2pa_tampered += 1,
                "none" => {}
                _ => sum.c2pa_unverified += 1,
            }
        }
        sum.c2pa_total_present = sum.c2pa_verified
            + sum.c2pa_valid_untrusted_root
            + sum.c2pa_tampered
            + sum.c2pa_unverified;
        sum.c2pa_none = sum.total_assets.saturating_sub(sum.c2pa_total_present);

        // 4. Format Obsolescence Radar across active assets grouped by lowercase extension
        let mut at_risk: Vec<PreservationFormatRiskEntry> = Vec::new();
        {
            let mut stmt = self.conn.prepare(
                "SELECT lower(ext), COUNT(*), COALESCE(SUM(size_bytes), 0)
                 FROM assets
                 WHERE is_deleted = 0
                 GROUP BY lower(ext)",
            )?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                let ext: String = r.get(0)?;
                let cnt = r.get::<_, i64>(1)?.max(0) as usize;
                let bytes = r.get::<_, i64>(2)?.max(0) as u64;
                if cnt == 0 {
                    continue;
                }
                let obs = trove_types::taxonomy::classify_format_obsolescence(&ext);
                match obs.risk {
                    trove_types::taxonomy::FormatObsolescenceRisk::Low => {
                        sum.format_low.asset_count += cnt;
                        sum.format_low.total_bytes =
                            sum.format_low.total_bytes.saturating_add(bytes);
                    }
                    trove_types::taxonomy::FormatObsolescenceRisk::Moderate => {
                        sum.format_moderate.asset_count += cnt;
                        sum.format_moderate.total_bytes =
                            sum.format_moderate.total_bytes.saturating_add(bytes);
                    }
                    trove_types::taxonomy::FormatObsolescenceRisk::High => {
                        sum.format_high.asset_count += cnt;
                        sum.format_high.total_bytes =
                            sum.format_high.total_bytes.saturating_add(bytes);
                    }
                    trove_types::taxonomy::FormatObsolescenceRisk::Legacy => {
                        sum.format_legacy.asset_count += cnt;
                        sum.format_legacy.total_bytes =
                            sum.format_legacy.total_bytes.saturating_add(bytes);
                    }
                }
                if obs.risk != trove_types::taxonomy::FormatObsolescenceRisk::Low {
                    at_risk.push(PreservationFormatRiskEntry {
                        ext,
                        risk: obs.risk.key().to_string(),
                        risk_label_zh: obs.risk.label_zh().to_string(),
                        risk_label_en: obs.risk.label_en().to_string(),
                        asset_count: cnt,
                        total_bytes: bytes,
                        recommended_target: obs.recommended_target.map(str::to_string),
                        reason: obs.reason.to_string(),
                    });
                }
            }
        }
        at_risk.sort_by(|a, b| {
            let ra = trove_types::taxonomy::FormatObsolescenceRisk::from_key(&a.risk)
                .map(|r| r.as_u8())
                .unwrap_or(1);
            let rb = trove_types::taxonomy::FormatObsolescenceRisk::from_key(&b.risk)
                .map(|r| r.as_u8())
                .unwrap_or(1);
            rb.cmp(&ra)
                .then_with(|| b.asset_count.cmp(&a.asset_count))
                .then_with(|| a.ext.cmp(&b.ext))
        });
        sum.at_risk_formats = at_risk;

        // 5. Composite archival health score (0..=100)
        if sum.total_assets == 0 {
            sum.archival_health_score = 100;
        } else {
            let total = sum.total_assets as f64;
            let format_penalty = (sum.format_legacy.asset_count as f64 * 35.0
                + sum.format_high.asset_count as f64 * 15.0
                + sum.format_moderate.asset_count as f64 * 3.0)
                / total;
            let corrupt_penalty = if sum.corrupted_count > 0 {
                (20.0 + (sum.corrupted_count as f64 / total) * 40.0).min(50.0)
            } else {
                0.0
            };
            let tamper_penalty = if sum.c2pa_tampered > 0 { 15.0 } else { 0.0 };
            let unhashed_penalty = (sum.unhashed_assets as f64 / total) * 15.0;
            let score = (100.0 - format_penalty - corrupt_penalty - tamper_penalty - unhashed_penalty)
                .round()
                .clamp(0.0, 100.0) as u8;
            sum.archival_health_score = score;
        }

        Ok(sum)
    }
}
