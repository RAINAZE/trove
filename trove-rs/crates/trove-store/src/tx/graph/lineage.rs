//! Reconcile model, workflow and prompt lineage for generated assets.

use super::*;

fn normalize_model_stem(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let last_seg = trimmed
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or(trimmed)
        .trim();
    let mut low = last_seg.to_lowercase();
    for suf in [
        ".safetensors",
        ".ckpt",
        ".pt",
        ".pth",
        ".gguf",
        ".bin",
        ".onnx",
    ] {
        if let Some(stripped) = low.strip_suffix(suf) {
            low = stripped.to_string();
            break;
        }
    }
    let clean = low.trim();
    if clean.len() < 2 {
        None
    } else {
        Some(clean.to_string())
    }
}

fn normalize_model_stem_from_rel_path(rel_path: &str, asset_id: &str) -> Option<String> {
    let fname = rel_path.rsplit(['/', '\\']).next().unwrap_or(rel_path);
    let prefix = format!("{asset_id}__");
    let stripped = fname.strip_prefix(&prefix).unwrap_or(fname);
    normalize_model_stem(stripped)
}

fn bytes_to_hex_lower(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0F) as usize] as char);
    }
    out
}

fn canonicalize_json_value(v: &Value, depth: usize) -> Value {
    if depth >= 24 {
        return v.clone();
    }
    match v {
        Value::Object(map) => {
            let mut keys: Vec<&String> = map.keys().collect();
            keys.sort();
            let mut out = serde_json::Map::with_capacity(map.len());
            for k in keys {
                out.insert(k.clone(), canonicalize_json_value(&map[k], depth + 1));
            }
            Value::Object(out)
        }
        Value::Array(arr) => Value::Array(
            arr.iter()
                .map(|x| canonicalize_json_value(x, depth + 1))
                .collect(),
        ),
        _ => v.clone(),
    }
}

fn parse_workflow_signature(raw: &str) -> (Option<String>, Vec<String>) {
    let Ok(val) = serde_json::from_str::<Value>(raw) else {
        return (None, Vec::new());
    };
    let canon = serde_json::to_string(&canonicalize_json_value(&val, 0)).ok();
    let mut classes = Vec::new();
    if let Some(obj) = val.as_object() {
        if let Some(nodes) = obj.get("nodes").and_then(Value::as_array) {
            for n in nodes {
                if let Some(ct) = n
                    .get("type")
                    .or_else(|| n.get("class_type"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    classes.push(ct.to_ascii_lowercase());
                }
            }
        } else {
            for v in obj.values() {
                if let Some(ct) = v
                    .get("class_type")
                    .or_else(|| v.get("type"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    classes.push(ct.to_ascii_lowercase());
                }
            }
        }
    }
    classes.sort();
    (canon, classes)
}

fn normalize_prompt_text(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len().min(4096));
    let mut prev_ws = true;
    for ch in raw.chars() {
        if ch.is_whitespace() {
            if !prev_ws {
                out.push(' ');
                prev_ws = true;
            }
        } else {
            for lc in ch.to_lowercase() {
                out.push(lc);
            }
            prev_ws = false;
        }
    }
    if out.ends_with(' ') {
        out.pop();
    }
    out
}

fn extract_prompt_template_literals(raw: &str) -> Vec<String> {
    if !raw.contains("{{") || !raw.contains("}}") {
        return Vec::new();
    }
    let mut lits = Vec::new();
    let mut rest = raw;
    while let Some(start) = rest.find("{{") {
        let before = normalize_prompt_text(&rest[..start]);
        if before.chars().count() >= 4 {
            lits.push(before);
        }
        let after = &rest[start + 2..];
        let Some(end) = after.find("}}") else {
            rest = "";
            break;
        };
        rest = &after[end + 2..];
    }
    if !rest.is_empty() {
        let tail = normalize_prompt_text(rest);
        if tail.chars().count() >= 4 {
            lits.push(tail);
        }
    }
    let total_chars: usize = lits.iter().map(|s| s.chars().count()).sum();
    if total_chars < 12 {
        Vec::new()
    } else {
        lits
    }
}

fn prompt_matches_template(norm_gen: &str, literals: &[String]) -> bool {
    if literals.is_empty() {
        return false;
    }
    let mut cursor = norm_gen;
    for lit in literals {
        let Some(pos) = cursor.find(lit.as_str()) else {
            return false;
        };
        cursor = &cursor[pos + lit.len()..];
    }
    true
}

impl Store {
    /// Automatically reconcile AIGC lineage links (`model_sample`, `workflow_output`, `prompt_output`)
    /// by matching `asset_ai_meta` against `.safetensors`/model weights, ComfyUI workflows, and
    /// `.prompt`/`prompt_template` assets. Never creates self-links; supports `assetIds` scope and `dryRun`.
    pub fn reconcile_aigc_links(
        &mut self,
        asset_ids: Option<&[String]>,
        dry_run: bool,
        custom_label: Option<&str>,
    ) -> StoreResult<(AigcLinksReconcileReport, MutationReport)> {
        self.ensure_not_conflicted()?;
        let scope_filter: Option<HashSet<&str>> = asset_ids
            .filter(|s| !s.is_empty())
            .map(|s| s.iter().map(String::as_str).collect());

        // 1. Collect candidate model assets (.safetensors/.ckpt/.pt/.pth/.gguf/.bin or AiModelWeight)
        let mut model_by_stem: HashMap<String, Vec<String>> = HashMap::new();
        let mut model_by_hash: HashMap<String, Vec<String>> = HashMap::new();
        {
            let mut stmt = self.conn.prepare(
                "SELECT a.id, a.name, a.rel_path, a.ext, a.content_sha256, dm.meta_json
                 FROM assets a
                 LEFT JOIN asset_domain_meta dm ON dm.asset_id = a.id
                 WHERE a.is_deleted = 0
                   AND (lower(a.ext) IN ('safetensors','ckpt','pt','pth','gguf','bin')
                        OR a.subtype = ?1)",
            )?;
            let mut rows = stmt.query(params![AssetSubtype::AigcModel as i64])?;
            while let Some(r) = rows.next()? {
                let aid: String = r.get(0)?;
                let name: String = r.get(1)?;
                let rel_path: String = r.get(2)?;
                let sha_blob: Option<Vec<u8>> = r.get(4)?;
                let meta_json: Option<String> = r.get(5)?;

                let mut stems = HashSet::new();
                if let Some(st) = normalize_model_stem(&name) {
                    stems.insert(st);
                }
                if let Some(st) = normalize_model_stem_from_rel_path(&rel_path, &aid) {
                    stems.insert(st);
                }
                for st in stems {
                    model_by_stem.entry(st).or_default().push(aid.clone());
                }
                if let Some(blob) = sha_blob {
                    if blob.len() >= 5 {
                        let hex_full = bytes_to_hex_lower(&blob);
                        let prefix10 = &hex_full[..10.min(hex_full.len())];
                        model_by_hash
                            .entry(prefix10.to_string())
                            .or_default()
                            .push(aid.clone());
                        if hex_full.len() >= 8 {
                            model_by_hash
                                .entry(hex_full[..8].to_string())
                                .or_default()
                                .push(aid.clone());
                        }
                    }
                }
                if let Some(mj) = meta_json.as_deref() {
                    if let Ok(Value::Object(map)) = serde_json::from_str::<Value>(mj) {
                        for hk in ["autov2", "autoV2", "sha256", "modelHash", "hash"] {
                            if let Some(h) = map.get(hk).and_then(Value::as_str) {
                                let hl = h.trim().to_ascii_lowercase();
                                if hl.len() >= 8 {
                                    model_by_hash
                                        .entry(hl[..10.min(hl.len())].to_string())
                                        .or_default()
                                        .push(aid.clone());
                                    model_by_hash
                                        .entry(hl[..8].to_string())
                                        .or_default()
                                        .push(aid.clone());
                                }
                            }
                        }
                    }
                }
            }
        }
        for v in model_by_stem.values_mut() {
            v.sort();
            v.dedup();
        }
        for v in model_by_hash.values_mut() {
            v.sort();
            v.dedup();
        }

        // 2. Collect candidate workflow assets (comfy_workflow payloads or ComfyWorkflow subtype)
        struct WorkflowCand {
            id: String,
            canonical_json: Option<String>,
            class_types: Vec<String>,
            name_low: String,
        }
        let mut workflow_cands: Vec<WorkflowCand> = Vec::new();
        {
            let mut stmt = self.conn.prepare(
                "SELECT a.id, a.name, p.body_json, p.body_text,
                        (SELECT group_concat(tc.text, '\n') FROM asset_text_content tc WHERE tc.asset_id = a.id)
                 FROM assets a
                 LEFT JOIN asset_payloads p ON p.asset_id = a.id
                 WHERE a.is_deleted = 0
                   AND (p.payload_kind = 'comfy_workflow' OR a.subtype = ?1)",
            )?;
            let mut rows = stmt.query(params![AssetSubtype::WorkflowGraph as i64])?;
            while let Some(r) = rows.next()? {
                let aid: String = r.get(0)?;
                let name: String = r.get(1)?;
                let body_json: Option<String> = r.get(2)?;
                let body_text: Option<String> = r.get(3)?;
                let text_body: Option<String> = r.get(4)?;
                let raw_wf = body_json
                    .filter(|s| !s.trim().is_empty())
                    .or_else(|| body_text.filter(|s| !s.trim().is_empty()))
                    .or_else(|| text_body.filter(|s| !s.trim().is_empty()));
                let (canon, class_types) = raw_wf
                    .as_deref()
                    .map(parse_workflow_signature)
                    .unwrap_or((None, Vec::new()));
                workflow_cands.push(WorkflowCand {
                    id: aid,
                    canonical_json: canon,
                    class_types,
                    name_low: name.trim().to_lowercase(),
                });
            }
        }

        // 3. Collect candidate prompt assets (.prompt files or prompt_template payloads)
        struct PromptCand {
            id: String,
            norm_body: String,
            template_literals: Vec<String>,
        }
        let mut prompt_cands: Vec<PromptCand> = Vec::new();
        {
            let mut stmt = self.conn.prepare(
                "SELECT a.id, a.ext, a.annotation, p.body_text,
                        (SELECT group_concat(tc.text, ' ') FROM asset_text_content tc WHERE tc.asset_id = a.id)
                 FROM assets a
                 LEFT JOIN asset_payloads p ON p.asset_id = a.id
                 WHERE a.is_deleted = 0
                   AND (lower(a.ext) = 'prompt'
                        OR p.payload_kind = 'prompt_template'
                        OR a.subtype = ?1)",
            )?;
            let mut rows = stmt.query(params![AssetSubtype::PromptTemplate as i64])?;
            while let Some(r) = rows.next()? {
                let aid: String = r.get(0)?;
                let annotation: String = r.get(2)?;
                let body_text: Option<String> = r.get(3)?;
                let text_content: Option<String> = r.get(4)?;
                let raw = body_text
                    .filter(|s| !s.trim().is_empty())
                    .or_else(|| text_content.filter(|s| !s.trim().is_empty()))
                    .unwrap_or(annotation);
                let norm = normalize_prompt_text(&raw);
                if norm.chars().count() < 8 {
                    continue;
                }
                let template_literals = extract_prompt_template_literals(&raw);
                prompt_cands.push(PromptCand {
                    id: aid,
                    norm_body: norm,
                    template_literals,
                });
            }
        }

        // 4. Scan generated assets with `asset_ai_meta` and compute deterministic planned links
        let mut planned: BTreeMap<(String, String, &'static str), String> = BTreeMap::new();
        {
            let mut stmt = self.conn.prepare(
                "SELECT ai.asset_id, ai.prompt, ai.model_name, ai.model_hash, ai.loras_json, ai.workflow_json
                 FROM asset_ai_meta ai
                 JOIN assets a ON a.id = ai.asset_id
                 WHERE a.is_deleted = 0",
            )?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                let gen_id: String = r.get(0)?;
                let prompt: String = r.get(1)?;
                let model_name: Option<String> = r.get(2)?;
                let model_hash: Option<String> = r.get(3)?;
                let loras_json: Option<String> = r.get(4)?;
                let workflow_json: Option<String> = r.get(5)?;

                // 4a. model_sample via model_name
                if let Some(mn) = model_name.as_deref() {
                    if let Some(st) = normalize_model_stem(mn) {
                        if let Some(mids) = model_by_stem.get(&st) {
                            for mid in mids {
                                if mid != &gen_id {
                                    planned
                                        .entry((mid.clone(), gen_id.clone(), "model_sample"))
                                        .or_insert_with(|| {
                                            json!({"auto": true, "matchedBy": "model_name", "token": st}).to_string()
                                        });
                                }
                            }
                        }
                    }
                }
                // 4b. model_sample via model_hash (AutoV2 10-hex or 8-hex prefix)
                if let Some(mh) = model_hash.as_deref() {
                    let hl = mh.trim().to_ascii_lowercase();
                    if hl.len() >= 8 {
                        let key10 = &hl[..10.min(hl.len())];
                        let hit_ids = model_by_hash
                            .get(key10)
                            .or_else(|| model_by_hash.get(&hl[..8]));
                        if let Some(mids) = hit_ids {
                            for mid in mids {
                                if mid != &gen_id {
                                    planned
                                        .entry((mid.clone(), gen_id.clone(), "model_sample"))
                                        .or_insert_with(|| {
                                            json!({"auto": true, "matchedBy": "model_hash", "token": key10}).to_string()
                                        });
                                }
                            }
                        }
                    }
                }
                // 4c. model_sample via LoRA entries
                if let Some(lj) = loras_json.as_deref() {
                    if let Ok(Value::Array(arr)) = serde_json::from_str::<Value>(lj) {
                        for lv in arr {
                            let Some(lstr) = lv.as_str() else { continue };
                            let base = lstr.split(':').next().unwrap_or(lstr);
                            if let Some(st) = normalize_model_stem(base) {
                                if let Some(mids) = model_by_stem.get(&st) {
                                    for mid in mids {
                                        if mid != &gen_id {
                                            planned
                                                .entry((mid.clone(), gen_id.clone(), "model_sample"))
                                                .or_insert_with(|| {
                                                    json!({"auto": true, "matchedBy": "lora", "token": st}).to_string()
                                                });
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                // 4d. workflow_output via workflow_json
                if !workflow_cands.is_empty() {
                    if let Some(wf_raw) = workflow_json.as_deref().filter(|s| !s.trim().is_empty()) {
                        let (gen_canon, gen_classes) = parse_workflow_signature(wf_raw);
                        for wc in &workflow_cands {
                            if wc.id == gen_id {
                                continue;
                            }
                            let exact_match = gen_canon.is_some()
                                && wc.canonical_json.is_some()
                                && gen_canon == wc.canonical_json;
                            let graph_match = !exact_match
                                && gen_classes.len() >= 3
                                && gen_classes == wc.class_types;
                            let name_ref_match = !exact_match
                                && !graph_match
                                && wc.name_low.len() >= 4
                                && wf_raw.to_lowercase().contains(&wc.name_low);
                            if exact_match || graph_match || name_ref_match {
                                let matched_by = if exact_match {
                                    "workflow_exact"
                                } else if graph_match {
                                    "workflow_graph"
                                } else {
                                    "workflow_name"
                                };
                                planned
                                    .entry((wc.id.clone(), gen_id.clone(), "workflow_output"))
                                    .or_insert_with(|| {
                                        json!({"auto": true, "matchedBy": matched_by}).to_string()
                                    });
                            }
                        }
                    }
                }
                // 4e. prompt_output via prompt text / template matching
                if !prompt_cands.is_empty() {
                    let norm_gen = normalize_prompt_text(&prompt);
                    if norm_gen.chars().count() >= 8 {
                        for pc in &prompt_cands {
                            if pc.id == gen_id {
                                continue;
                            }
                            let matched_by = if norm_gen == pc.norm_body {
                                Some("prompt_exact")
                            } else if !pc.template_literals.is_empty()
                                && prompt_matches_template(&norm_gen, &pc.template_literals)
                            {
                                Some("prompt_template")
                            } else if (pc.norm_body.chars().count() >= 16
                                && norm_gen.contains(&pc.norm_body))
                                || (norm_gen.chars().count() >= 16
                                    && pc.norm_body.contains(&norm_gen))
                            {
                                Some("prompt_substring")
                            } else {
                                None
                            };
                            if let Some(mb) = matched_by {
                                planned
                                    .entry((pc.id.clone(), gen_id.clone(), "prompt_output"))
                                    .or_insert_with(|| {
                                        json!({"auto": true, "matchedBy": mb}).to_string()
                                    });
                            }
                        }
                    }
                }
            }
        }

        // Apply optional `assetIds` scope filter
        if let Some(ref scope) = scope_filter {
            planned.retain(|(src, dst, _), _| {
                scope.contains(src.as_str()) || scope.contains(dst.as_str())
            });
        }

        // 5. Diff against existing `asset_links` and insert if !dry_run
        let now = now_ms();
        let mut created = 0usize;
        let mut skipped = 0usize;
        let mut touched_set: BTreeSet<String> = BTreeSet::new();

        if dry_run {
            let mut exists_stmt = self.conn.prepare_cached(
                "SELECT 1 FROM asset_links WHERE src_asset_id = ?1 AND dst_asset_id = ?2 AND link_kind = ?3",
            )?;
            for (src, dst, kind) in planned.keys() {
                let exists: bool = exists_stmt
                    .query_row(params![src, dst, kind], |_| Ok(true))
                    .optional()?
                    .unwrap_or(false);
                if exists {
                    skipped += 1;
                } else {
                    created += 1;
                }
            }
        } else {
            let tx = self
                .conn
                .transaction_with_behavior(TransactionBehavior::Immediate)?;
            {
                let mut exists_stmt = tx.prepare_cached(
                    "SELECT 1 FROM asset_links WHERE src_asset_id = ?1 AND dst_asset_id = ?2 AND link_kind = ?3",
                )?;
                let mut ins_stmt = tx.prepare_cached(
                    "INSERT OR IGNORE INTO asset_links (src_asset_id, dst_asset_id, link_kind, meta_json, created_at_ms)
                     VALUES (?1, ?2, ?3, ?4, ?5)",
                )?;
                for ((src, dst, kind), meta_json) in &planned {
                    let exists: bool = exists_stmt
                        .query_row(params![src, dst, kind], |_| Ok(true))
                        .optional()?
                        .unwrap_or(false);
                    if exists {
                        skipped += 1;
                    } else {
                        let changed = ins_stmt.execute(params![src, dst, kind, meta_json, now])?;
                        if changed > 0 {
                            created += 1;
                            touched_set.insert(src.clone());
                            touched_set.insert(dst.clone());
                        } else {
                            skipped += 1;
                        }
                    }
                }
            }
            tx.commit()?;
            if created > 0 {
                self.note_local_write_committed(now);
            }
        }

        let report = self.no_undo_report(
            "aigc_links.reconcile",
            custom_label.unwrap_or("自动关联 AIGC 资产血缘"),
            touched_set.into_iter().collect(),
            Vec::new(),
        )?;
        Ok((AigcLinksReconcileReport { created, skipped }, report))
    }
}
