//! Read-only duplicate recommendations. Pair candidates never count as reclaimable bytes.
use super::*;
use trove_store::compound::{
    capture_times_match, is_camera_preview_ext, is_camera_raw_ext, is_design_preview_ext,
    is_design_source_ext,
};

#[derive(Deserialize)]
struct Request {
    revision: u64,
    hidden: HashSet<String>,
    protected: HashSet<String>,
    mode: String,
    groups: Vec<Group>,
}

#[derive(Deserialize)]
struct Group {
    id: String,
    ids: Vec<String>,
    recommended: String,
}

#[derive(Serialize)]
struct Advice<'a> {
    keep: HashMap<&'static str, &'a str>,
    relations: Vec<&'static str>,
    protected: HashMap<&'a str, Vec<&'static str>>,
    sharpness: HashMap<&'a str, f32>,
    items: Vec<DupItemEntry>,
}

fn taken(r: &ItemRecord) -> Option<i64> {
    r.exif.as_deref()?.taken_at_ms
}

fn companion(a: &ItemRecord, b: &ItemRecord) -> Option<&'static str> {
    let src = a.ext_lower.as_str();
    let out = b.ext_lower.as_str();
    if is_camera_raw_ext(src)
        && is_camera_preview_ext(out)
        && capture_times_match(taken(a), taken(b))
    {
        Some("raw")
    } else if is_design_source_ext(src) && is_design_preview_ext(out) {
        Some("design")
    } else {
        None
    }
}

fn relationships(items: &[&ItemRecord], mode: &str) -> Vec<&'static str> {
    if mode == "exact" {
        return vec!["exact"];
    }
    if mode == "companions" {
        return companion(items[0], items[1]).into_iter().collect();
    }
    let first = items[0];
    let mut kinds = Vec::new();
    if items.iter().any(|r| r.px != first.px) {
        kinds.push("resolution");
    }
    if items
        .iter()
        .any(|r| r.ext_lower != first.ext_lower || r.size != first.size)
    {
        kinds.push("encoding");
    }
    if mode == "video_quality" {
        kinds.push("video");
        return kinds;
    }
    if items.iter().any(|r| {
        r.width
            .zip(r.height)
            .zip(first.width.zip(first.height))
            .is_some_and(|((w, h), (fw, fh))| h > 0. && fh > 0. && (w / h - fw / fh).abs() > 0.025)
    }) {
        kinds.push("crop");
    }
    if items.iter().any(|r| {
        r.first_palette_color
            .zip(first.first_palette_color)
            .is_some_and(|(a, b)| {
                a.iter()
                    .zip(b)
                    .map(|(x, y)| x.abs_diff(y) as u32)
                    .sum::<u32>()
                    > 60
            })
    }) {
        kinds.push("tone");
    }
    let mut times: Vec<_> = items.iter().filter_map(|r| taken(r)).collect();
    times.sort_unstable();
    if times
        .windows(2)
        .any(|pair| (1..=2000).contains(&pair[0].abs_diff(pair[1])))
    {
        kinds.push("burst");
    }
    for test in [is_camera_raw_ext, is_design_source_ext] {
        if let Some(src) = items.iter().find(|r| test(r.ext_lower.as_str())) {
            if let Some(kind) = items.iter().find_map(|r| companion(src, r)) {
                kinds.push(kind);
            }
        }
    }
    if kinds.is_empty() {
        kinds.push("similar");
    }
    kinds
}

impl Library {
    /// Skip ambiguous sets and previously split or locked compounds. Managed copies
    /// live in hash shards, so compare their catalog folders instead of media paths.
    fn companion_groups(&self, hidden: &HashSet<String>) -> Vec<Group> {
        let mut by_stem = HashMap::new();
        let ignored = load_ignored_pairs(self);
        for rec in &self.records {
            if rec.is_deleted
                || rec.folders.iter().any(|f| hidden.contains(f))
                || rec.compound_count > 1
                || rec.bundle_policy != 0
            {
                continue;
            }
            let ext = rec.ext_lower.as_str();
            if !(is_camera_raw_ext(ext)
                || is_design_source_ext(ext)
                || is_camera_preview_ext(ext)
                || is_design_preview_ext(ext))
            {
                continue;
            }
            let (dir, folders) = if self.mode == crate::LibraryMode::InPlace {
                let Some(dir) = rec.original.as_deref().and_then(Path::parent) else {
                    continue;
                };
                (Some(dir), None)
            } else {
                (None, Some(&rec.folders))
            };
            let name = rec
                .name
                .rsplit_once('.')
                .filter(|(_, suffix)| suffix.eq_ignore_ascii_case(ext))
                .map_or(&rec.name[..], |(stem, _)| stem);
            if name.trim().is_empty() {
                continue;
            }
            by_stem
                .entry((dir, folders, name.to_lowercase()))
                .or_insert_with(Vec::new)
                .push(rec);
        }
        let mut result = Vec::new();
        for items in by_stem.into_values() {
            let [a, b] = items[..] else {
                continue;
            };
            let (src, out) = if companion(a, b).is_some() {
                (a, b)
            } else if companion(b, a).is_some() {
                (b, a)
            } else {
                continue;
            };
            if is_pair_ignored(&ignored, &src.id, &out.id) {
                continue;
            }
            result.push(Group {
                id: format!("pair:{}", src.id),
                ids: vec![src.id.clone(), out.id.clone()],
                recommended: src.id.clone(),
            });
        }
        result.sort_unstable_by(|a, b| a.id.cmp(&b.id));
        result
    }

    fn external_references(&self) -> Result<HashSet<String>, String> {
        let Some(store) = &self.store else {
            return Ok(HashSet::new());
        };
        let db = store.lock().unwrap_or_else(|e| e.into_inner());
        let mut stmt = db
            .conn()
            .prepare("SELECT DISTINCT asset_id FROM asset_refs")
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map([], |row| row.get(0))
            .map_err(|e| e.to_string())?;
        rows.collect::<Result<_, _>>().map_err(|e| e.to_string())
    }

    pub fn duplicate_advice_json(&self, raw: &str) -> Result<String, String> {
        let req: Request = serde_json::from_str(raw).map_err(|e| e.to_string())?;
        if req.revision != self.rev {
            return Err("stale duplicate scan".into());
        }
        let pairs = req.mode == "companions";
        let groups = if pairs {
            self.companion_groups(&req.hidden)
        } else {
            req.groups
        };
        let external = self.external_references()?;
        let mut output = HashMap::new();
        for group in groups {
            let items: Vec<_> = group
                .ids
                .iter()
                .filter_map(|id| self.id_to_idx.get(id))
                .map(|&idx| &self.records[idx])
                .filter(|r| !r.is_deleted && !r.folders.iter().any(|f| req.hidden.contains(f)))
                .collect();
            if items.len() < 2 || items.len() != group.ids.len() {
                continue;
            }
            let relations = relationships(&items, &req.mode);
            let mut protected = HashMap::new();
            let mut sharpness = HashMap::new();
            for &r in &items {
                let mut reasons = Vec::new();
                if r.compound_count > 1 {
                    reasons.push("compound");
                }
                if let Some(links) = self.get_rev_links(&r.id) {
                    if links.rev_count > 0 {
                        reasons.push("revisions");
                    }
                    if links.link_count > 0 {
                        reasons.push("links");
                    }
                }
                if external.contains(&r.id) {
                    reasons.push("external");
                }
                if req.protected.contains(&r.id) {
                    reasons.push("project");
                }
                if !reasons.is_empty() {
                    protected.insert(r.id.as_str(), reasons);
                }
                if let Some(score) = self.get_quality(&r.id).and_then(|q| q.sharp_score) {
                    sharpness.insert(r.id.as_str(), score);
                }
            }
            let mut keep = HashMap::new();
            for policy in [
                "smart",
                "highestResolution",
                "largestFile",
                "losslessFirst",
                "highestStar",
                "earliest",
                "newest",
            ] {
                let best = items
                    .iter()
                    .copied()
                    .min_by(|a, b| {
                        let score = |r: &ItemRecord| {
                            sharpness.get(r.id.as_str()).copied().unwrap_or_default()
                        };
                        let compare = match policy {
                            "highestResolution" => b.px.total_cmp(&a.px),
                            "largestFile" => b.size.cmp(&a.size),
                            "losslessFirst" => format_quality_tier(b.ext_lower.as_str())
                                .cmp(&format_quality_tier(a.ext_lower.as_str())),
                            "highestStar" => b.star.unwrap_or(0).cmp(&a.star.unwrap_or(0)),
                            "earliest" => a
                                .btime
                                .unwrap_or(i64::MAX)
                                .cmp(&b.btime.unwrap_or(i64::MAX)),
                            "newest" => b.btime.cmp(&a.btime),
                            _ if pairs || req.mode == "video_quality" => {
                                (b.id == group.recommended).cmp(&(a.id == group.recommended))
                            }
                            _ => protected
                                .contains_key(b.id.as_str())
                                .cmp(&protected.contains_key(a.id.as_str()))
                                .then_with(|| score(b).total_cmp(&score(a))),
                        };
                        compare.then_with(|| cmp_smart_keep(a, b))
                    })
                    .unwrap();
                keep.insert(policy, best.id.as_str());
            }
            let rows = if pairs {
                items
                    .iter()
                    .map(|r| {
                        DupItemEntry::from_record(
                            r,
                            r.original
                                .as_ref()
                                .map(|p| p.to_string_lossy().into_owned())
                                .unwrap_or_default(),
                            r.size.unwrap_or(0).max(0) as u64,
                        )
                    })
                    .collect()
            } else {
                vec![]
            };
            output.insert(
                group.id,
                Advice {
                    keep,
                    relations,
                    protected,
                    sharpness,
                    items: rows,
                },
            );
        }
        serde_json::to_string(&output).map_err(|e| e.to_string())
    }
}

#[cfg(test)]
mod tests;
