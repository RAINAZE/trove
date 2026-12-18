//! Visual trails, branching steps and cycle validation.

use super::*;

fn refresh_visual_trail_trait_in_tx(tx: &Transaction<'_>, asset_id: &str) -> StoreResult<()> {
    if asset_id.trim().is_empty() {
        return Ok(());
    }
    let has_any: bool = tx
        .prepare_cached("SELECT 1 FROM trail_steps WHERE asset_id = ?1 LIMIT 1")?
        .query_row(params![asset_id], |_| Ok(true))
        .optional()?
        .unwrap_or(false);
    set_asset_trait_ext_bit_in_tx(
        tx,
        asset_id,
        trove_types::trait_ext_bits::HAS_VISUAL_TRAIL,
        has_any,
    )
}

fn build_trail_step_tree(steps: &[TrailStepRow]) -> Vec<TrailStepTreeNode> {
    let mut by_parent: HashMap<Option<String>, Vec<TrailStepRow>> = HashMap::new();
    let valid_ids: HashSet<&str> = steps.iter().map(|s| s.id.as_str()).collect();
    for s in steps {
        let parent_key = s
            .parent_step_id
            .as_deref()
            .filter(|pid| valid_ids.contains(*pid) && *pid != s.id.as_str())
            .map(str::to_string);
        by_parent.entry(parent_key).or_default().push(s.clone());
    }
    fn build_level(
        parent_id: Option<String>,
        by_parent: &mut HashMap<Option<String>, Vec<TrailStepRow>>,
        depth: usize,
    ) -> Vec<TrailStepTreeNode> {
        if depth > 256 {
            return Vec::new();
        }
        let Some(children) = by_parent.remove(&parent_id) else {
            return Vec::new();
        };
        children
            .into_iter()
            .map(|step| {
                let sid = step.id.clone();
                let sub = build_level(Some(sid), by_parent, depth + 1);
                TrailStepTreeNode {
                    step,
                    children: sub,
                }
            })
            .collect()
    }
    build_level(None, &mut by_parent, 0)
}

fn count_trail_branches(steps: &[TrailStepRow]) -> usize {
    if steps.is_empty() {
        return 0;
    }
    let parent_set: HashSet<&str> = steps
        .iter()
        .filter_map(|s| s.parent_step_id.as_deref())
        .collect();
    let leaves = steps
        .iter()
        .filter(|s| !parent_set.contains(s.id.as_str()))
        .count();
    leaves.max(1)
}

impl Store {
    pub fn create_visual_trail(
        &mut self,
        id: Option<&str>,
        name: &str,
        description: &str,
    ) -> StoreResult<VisualTrailRow> {
        let clean_name = name.trim();
        if clean_name.is_empty() {
            return Err(StoreError::InvalidArgument(
                "visual_trail name cannot be empty".into(),
            ));
        }
        let tid = id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| gen_prefixed_id("tr"));
        let desc = description.to_string();
        self.run_tx(|tx, now| {
            let exists: bool = tx
                .prepare_cached("SELECT 1 FROM visual_trails WHERE id = ?1")?
                .query_row(params![&tid], |_| Ok(true))
                .optional()?
                .unwrap_or(false);
            if exists {
                return Err(StoreError::Conflict(format!(
                    "visual_trail already exists: {tid}"
                )));
            }
            let row = VisualTrailRow {
                id: tid.clone(),
                name: clean_name.to_string(),
                description: desc,
                created_at_ms: now,
                updated_at_ms: now,
            };
            tx.prepare_cached(
                "INSERT INTO visual_trails (id, name, description, created_at_ms, updated_at_ms)
                 VALUES (?1, ?2, ?3, ?4, ?5)",
            )?
            .execute(params![
                &row.id,
                &row.name,
                &row.description,
                row.created_at_ms,
                row.updated_at_ms
            ])?;
            sync::clear_tombstone_in_tx(tx, "visual_trail", &row.id, "")?;
            Ok(row)
        })
    }

    pub fn update_visual_trail(
        &mut self,
        trail_id: &str,
        name: Option<&str>,
        description: Option<&str>,
    ) -> StoreResult<VisualTrailRow> {
        let tid = trail_id.trim();
        if tid.is_empty() {
            return Err(StoreError::InvalidArgument(
                "visual_trail id cannot be empty".into(),
            ));
        }
        self.run_tx(|tx, now| {
            let existing: Option<VisualTrailRow> = tx
                .prepare_cached(
                    "SELECT id, name, description, created_at_ms, updated_at_ms
                     FROM visual_trails WHERE id = ?1",
                )?
                .query_row(params![tid], |r| {
                    Ok(VisualTrailRow {
                        id: r.get(0)?,
                        name: r.get(1)?,
                        description: r.get(2)?,
                        created_at_ms: r.get(3)?,
                        updated_at_ms: r.get(4)?,
                    })
                })
                .optional()?;
            let mut row = existing
                .ok_or_else(|| StoreError::NotFound(format!("visual_trail not found: {tid}")))?;
            if let Some(n) = name {
                let clean = n.trim();
                if clean.is_empty() {
                    return Err(StoreError::InvalidArgument(
                        "visual_trail name cannot be empty".into(),
                    ));
                }
                row.name = clean.to_string();
            }
            if let Some(d) = description {
                row.description = d.to_string();
            }
            row.updated_at_ms = now;
            tx.prepare_cached(
                "UPDATE visual_trails SET name = ?1, description = ?2, updated_at_ms = ?3 WHERE id = ?4",
            )?
            .execute(params![&row.name, &row.description, row.updated_at_ms, &row.id])?;
            Ok(row)
        })
    }

    pub fn upsert_visual_trail(&mut self, trail: &VisualTrailRow) -> StoreResult<()> {
        if trail.id.trim().is_empty() {
            return Err(StoreError::InvalidArgument(
                "visual_trail id cannot be empty".into(),
            ));
        }
        self.run_tx(|tx, now| {
            let created = if trail.created_at_ms > 0 {
                trail.created_at_ms
            } else {
                now
            };
            let updated = if trail.updated_at_ms > 0 {
                trail.updated_at_ms
            } else {
                now
            };
            tx.prepare_cached(
                "INSERT INTO visual_trails (id, name, description, created_at_ms, updated_at_ms)
                 VALUES (?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT(id) DO UPDATE SET
                    name = excluded.name,
                    description = excluded.description,
                    updated_at_ms = excluded.updated_at_ms",
            )?
            .execute(params![
                &trail.id,
                &trail.name,
                &trail.description,
                created,
                updated
            ])?;
            sync::clear_tombstone_in_tx(tx, "visual_trail", &trail.id, "")?;
            Ok(())
        })
    }

    pub fn delete_visual_trail_ex(&mut self, trail_id: &str) -> StoreResult<(bool, Vec<String>)> {
        self.run_tx(|tx, now| {
            let mut step_ids: Vec<String> = Vec::new();
            let mut asset_ids: BTreeSet<String> = BTreeSet::new();
            {
                let mut stmt = tx.prepare_cached(
                    "SELECT id, asset_id FROM trail_steps WHERE trail_id = ?1",
                )?;
                let mut rows = stmt.query(params![trail_id])?;
                while let Some(r) = rows.next()? {
                    step_ids.push(r.get(0)?);
                    if let Some(aid) = r.get::<_, Option<String>>(1)? {
                        if !aid.is_empty() {
                            asset_ids.insert(aid);
                        }
                    }
                }
            }
            let n = tx
                .prepare_cached("DELETE FROM visual_trails WHERE id = ?1")?
                .execute(params![trail_id])?;
            if n > 0 {
                for sid in &step_ids {
                    sync::record_tombstone_in_tx(tx, "trail_step", sid, "", now)?;
                }
                sync::record_tombstone_in_tx(tx, "visual_trail", trail_id, "", now)?;
                for aid in &asset_ids {
                    refresh_visual_trail_trait_in_tx(tx, aid)?;
                }
            }
            Ok((n > 0, asset_ids.into_iter().collect()))
        })
    }

    pub fn delete_visual_trail(&mut self, trail_id: &str) -> StoreResult<bool> {
        self.delete_visual_trail_ex(trail_id).map(|(deleted, _)| deleted)
    }

    pub fn load_visual_trails(&self) -> StoreResult<Vec<VisualTrailRow>> {
        let mut stmt = self.conn.prepare(
            "SELECT id, name, description, created_at_ms, updated_at_ms
             FROM visual_trails ORDER BY updated_at_ms DESC, id ASC",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok(VisualTrailRow {
                id: r.get(0)?,
                name: r.get(1)?,
                description: r.get(2)?,
                created_at_ms: r.get(3)?,
                updated_at_ms: r.get(4)?,
            })
        })?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    pub fn load_visual_trail_summaries(&self) -> StoreResult<Vec<VisualTrailSummary>> {
        let trails = self.load_visual_trails()?;
        let mut out = Vec::with_capacity(trails.len());
        for t in trails {
            let steps = self.load_trail_steps(&t.id)?;
            let step_count = steps.len();
            let branch_count = count_trail_branches(&steps);
            out.push(VisualTrailSummary {
                id: t.id,
                name: t.name,
                description: t.description,
                created_at_ms: t.created_at_ms,
                updated_at_ms: t.updated_at_ms,
                step_count,
                branch_count,
            });
        }
        Ok(out)
    }

    pub fn load_visual_trail_detail(&self, trail_id: &str) -> StoreResult<VisualTrailDetail> {
        let trail: VisualTrailRow = self
            .conn
            .prepare_cached(
                "SELECT id, name, description, created_at_ms, updated_at_ms
                 FROM visual_trails WHERE id = ?1",
            )?
            .query_row(params![trail_id], |r| {
                Ok(VisualTrailRow {
                    id: r.get(0)?,
                    name: r.get(1)?,
                    description: r.get(2)?,
                    created_at_ms: r.get(3)?,
                    updated_at_ms: r.get(4)?,
                })
            })
            .optional()?
            .ok_or_else(|| StoreError::NotFound(format!("visual_trail not found: {trail_id}")))?;
        let steps = self.load_trail_steps(trail_id)?;
        let tree = build_trail_step_tree(&steps);
        Ok(VisualTrailDetail { trail, steps, tree })
    }

    fn validate_trail_parent_in_tx(
        tx: &Transaction<'_>,
        step_id: &str,
        trail_id: &str,
        parent_step_id: Option<&str>,
    ) -> StoreResult<()> {
        let Some(pid) = parent_step_id else {
            return Ok(());
        };
        if pid == step_id {
            return Err(StoreError::InvalidArgument(
                "trail_step cannot be its own parent".into(),
            ));
        }
        let parent_trail: Option<String> = tx
            .prepare_cached("SELECT trail_id FROM trail_steps WHERE id = ?1")?
            .query_row(params![pid], |r| r.get(0))
            .optional()?;
        match parent_trail {
            None => {
                return Err(StoreError::NotFound(format!(
                    "parent trail_step not found: {pid}"
                )));
            }
            Some(pt) if pt != trail_id => {
                return Err(StoreError::InvalidArgument(format!(
                    "parent trail_step {pid} belongs to different trail {pt} (expected {trail_id})"
                )));
            }
            Some(_) => {}
        }
        // Walk ancestors up to root to guard against cycles.
        let mut cursor = Some(pid.to_string());
        let mut depth = 0usize;
        while let Some(cur) = cursor {
            if cur == step_id {
                return Err(StoreError::InvalidArgument(
                    "cycle detected in trail_steps parent_step_id chain".into(),
                ));
            }
            depth += 1;
            if depth > 512 {
                return Err(StoreError::InvalidArgument(
                    "trail_steps hierarchy exceeds max depth (512)".into(),
                ));
            }
            cursor = tx
                .prepare_cached("SELECT parent_step_id FROM trail_steps WHERE id = ?1")?
                .query_row(params![cur], |r| r.get::<_, Option<String>>(0))
                .optional()?
                .flatten();
        }
        Ok(())
    }

    pub fn add_trail_step(
        &mut self,
        id: Option<&str>,
        trail_id: &str,
        parent_step_id: Option<String>,
        asset_id: Option<String>,
        ref_id: Option<String>,
        anchor_uri: String,
        note: String,
        sort_order: Option<i64>,
    ) -> StoreResult<TrailStepRow> {
        let tid = trail_id.trim();
        if tid.is_empty() {
            return Err(StoreError::InvalidArgument(
                "trail_step trail_id cannot be empty".into(),
            ));
        }
        let sid = id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| gen_prefixed_id("ts"));
        let parent_clean = parent_step_id
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let asset_clean = asset_id
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let ref_clean = ref_id
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());

        self.run_tx(|tx, now| {
            let trail_exists: bool = tx
                .prepare_cached("SELECT 1 FROM visual_trails WHERE id = ?1")?
                .query_row(params![tid], |_| Ok(true))
                .optional()?
                .unwrap_or(false);
            if !trail_exists {
                return Err(StoreError::NotFound(format!("visual_trail not found: {tid}")));
            }
            Self::validate_trail_parent_in_tx(tx, &sid, tid, parent_clean.as_deref())?;
            let order_val = match sort_order {
                Some(v) => v,
                None => {
                    let max_ord: Option<i64> = tx
                        .prepare_cached(
                            "SELECT MAX(sort_order) FROM trail_steps WHERE trail_id = ?1",
                        )?
                        .query_row(params![tid], |r| r.get(0))?;
                    max_ord.map(|m| m + 1).unwrap_or(0)
                }
            };
            let step = TrailStepRow {
                id: sid.clone(),
                trail_id: tid.to_string(),
                parent_step_id: parent_clean,
                asset_id: asset_clean,
                ref_id: ref_clean,
                anchor_uri,
                note,
                sort_order: order_val,
                created_at_ms: now,
            };
            tx.prepare_cached(
                "INSERT INTO trail_steps (
                    id, trail_id, parent_step_id, asset_id, ref_id,
                    anchor_uri, note, sort_order, created_at_ms
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
            )?
            .execute(params![
                &step.id,
                &step.trail_id,
                &step.parent_step_id,
                &step.asset_id,
                &step.ref_id,
                &step.anchor_uri,
                &step.note,
                step.sort_order,
                step.created_at_ms,
            ])?;
            tx.prepare_cached("UPDATE visual_trails SET updated_at_ms = ?1 WHERE id = ?2")?
                .execute(params![now, &step.trail_id])?;
            sync::clear_tombstone_in_tx(tx, "trail_step", &step.id, "")?;
            if let Some(ref aid) = step.asset_id {
                refresh_visual_trail_trait_in_tx(tx, aid)?;
            }
            Ok(step)
        })
    }

    pub fn update_trail_step(
        &mut self,
        step_id: &str,
        patch: TrailStepPatch,
    ) -> StoreResult<(TrailStepRow, Vec<String>)> {
        let sid = step_id.trim();
        if sid.is_empty() {
            return Err(StoreError::InvalidArgument(
                "trail_step id cannot be empty".into(),
            ));
        }
        self.run_tx(|tx, now| {
            let existing: Option<TrailStepRow> = tx
                .prepare_cached(
                    "SELECT id, trail_id, parent_step_id, asset_id, ref_id,
                            anchor_uri, note, sort_order, created_at_ms
                     FROM trail_steps WHERE id = ?1",
                )?
                .query_row(params![sid], |r| {
                    Ok(TrailStepRow {
                        id: r.get(0)?,
                        trail_id: r.get(1)?,
                        parent_step_id: r.get(2)?,
                        asset_id: r.get(3)?,
                        ref_id: r.get(4)?,
                        anchor_uri: r.get(5)?,
                        note: r.get(6)?,
                        sort_order: r.get(7)?,
                        created_at_ms: r.get(8)?,
                    })
                })
                .optional()?;
            let mut step = existing
                .ok_or_else(|| StoreError::NotFound(format!("trail_step not found: {sid}")))?;
            let old_asset_id = step.asset_id.clone();

            if let Some(p_opt) = patch.parent_step_id {
                step.parent_step_id = p_opt
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty());
            }
            if let Some(a_opt) = patch.asset_id {
                step.asset_id = a_opt
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty());
            }
            if let Some(r_opt) = patch.ref_id {
                step.ref_id = r_opt
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty());
            }
            if let Some(uri) = patch.anchor_uri {
                step.anchor_uri = uri;
            }
            if let Some(n) = patch.note {
                step.note = n;
            }
            if let Some(ord) = patch.sort_order {
                step.sort_order = ord;
            }

            Self::validate_trail_parent_in_tx(
                tx,
                &step.id,
                &step.trail_id,
                step.parent_step_id.as_deref(),
            )?;

            tx.prepare_cached(
                "UPDATE trail_steps
                 SET parent_step_id = ?1, asset_id = ?2, ref_id = ?3,
                     anchor_uri = ?4, note = ?5, sort_order = ?6
                 WHERE id = ?7",
            )?
            .execute(params![
                &step.parent_step_id,
                &step.asset_id,
                &step.ref_id,
                &step.anchor_uri,
                &step.note,
                step.sort_order,
                &step.id,
            ])?;
            tx.prepare_cached("UPDATE visual_trails SET updated_at_ms = ?1 WHERE id = ?2")?
                .execute(params![now, &step.trail_id])?;

            let mut touched: BTreeSet<String> = BTreeSet::new();
            if let Some(ref old_a) = old_asset_id {
                refresh_visual_trail_trait_in_tx(tx, old_a)?;
                touched.insert(old_a.clone());
            }
            if let Some(ref new_a) = step.asset_id {
                refresh_visual_trail_trait_in_tx(tx, new_a)?;
                touched.insert(new_a.clone());
            }
            Ok((step, touched.into_iter().collect()))
        })
    }

    pub fn upsert_trail_step(&mut self, step: &TrailStepRow) -> StoreResult<()> {
        if step.id.trim().is_empty() || step.trail_id.trim().is_empty() {
            return Err(StoreError::InvalidArgument(
                "trail_step id and trail_id cannot be empty".into(),
            ));
        }
        self.run_tx(|tx, now| {
            Self::validate_trail_parent_in_tx(
                tx,
                &step.id,
                &step.trail_id,
                step.parent_step_id.as_deref(),
            )?;
            let created = if step.created_at_ms > 0 {
                step.created_at_ms
            } else {
                now
            };
            tx.prepare_cached(
                "INSERT INTO trail_steps (
                    id, trail_id, parent_step_id, asset_id, ref_id,
                    anchor_uri, note, sort_order, created_at_ms
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
                 ON CONFLICT(id) DO UPDATE SET
                    trail_id = excluded.trail_id,
                    parent_step_id = excluded.parent_step_id,
                    asset_id = excluded.asset_id,
                    ref_id = excluded.ref_id,
                    anchor_uri = excluded.anchor_uri,
                    note = excluded.note,
                    sort_order = excluded.sort_order",
            )?
            .execute(params![
                &step.id,
                &step.trail_id,
                &step.parent_step_id,
                &step.asset_id,
                &step.ref_id,
                &step.anchor_uri,
                &step.note,
                step.sort_order,
                created,
            ])?;
            tx.prepare_cached("UPDATE visual_trails SET updated_at_ms = ?1 WHERE id = ?2")?
                .execute(params![now, &step.trail_id])?;
            sync::clear_tombstone_in_tx(tx, "trail_step", &step.id, "")?;
            if let Some(ref aid) = step.asset_id {
                refresh_visual_trail_trait_in_tx(tx, aid)?;
            }
            Ok(())
        })
    }

    pub fn delete_trail_step_ex(&mut self, step_id: &str) -> StoreResult<(bool, Option<String>)> {
        self.run_tx(|tx, now| {
            let meta: Option<(String, Option<String>)> = tx
                .prepare_cached("SELECT trail_id, asset_id FROM trail_steps WHERE id = ?1")?
                .query_row(params![step_id], |r| Ok((r.get(0)?, r.get(1)?)))
                .optional()?;
            let n = tx
                .prepare_cached("DELETE FROM trail_steps WHERE id = ?1")?
                .execute(params![step_id])?;
            if n > 0 {
                sync::record_tombstone_in_tx(tx, "trail_step", step_id, "", now)?;
                if let Some((tid, aid_opt)) = &meta {
                    tx.prepare_cached("UPDATE visual_trails SET updated_at_ms = ?1 WHERE id = ?2")?
                        .execute(params![now, tid])?;
                    if let Some(aid) = aid_opt {
                        refresh_visual_trail_trait_in_tx(tx, aid)?;
                    }
                }
            }
            Ok((n > 0, meta.and_then(|(_, a)| a)))
        })
    }

    pub fn delete_trail_step(&mut self, step_id: &str) -> StoreResult<bool> {
        self.delete_trail_step_ex(step_id).map(|(deleted, _)| deleted)
    }

    pub fn load_trail_steps(&self, trail_id: &str) -> StoreResult<Vec<TrailStepRow>> {
        let mut stmt = self.conn.prepare(
            "SELECT id, trail_id, parent_step_id, asset_id, ref_id,
                    anchor_uri, note, sort_order, created_at_ms
             FROM trail_steps WHERE trail_id = ?1 ORDER BY sort_order ASC, created_at_ms ASC, id ASC",
        )?;
        let rows = stmt.query_map(params![trail_id], |r| {
            Ok(TrailStepRow {
                id: r.get(0)?,
                trail_id: r.get(1)?,
                parent_step_id: r.get(2)?,
                asset_id: r.get(3)?,
                ref_id: r.get(4)?,
                anchor_uri: r.get(5)?,
                note: r.get(6)?,
                sort_order: r.get(7)?,
                created_at_ms: r.get(8)?,
            })
        })?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }
}
