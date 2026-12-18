//! In-memory AI overlays (OCR text, recognized people tags) and perceptual OKLab color similarity.

use std::collections::{HashMap, HashSet};
use std::sync::OnceLock;

use crate::color_ot::{
    palette_from_compact, palette_from_rgb_weights, rank_palettes_two_stage, sliced_w2_signature,
    wasserstein_barycenter, ColorBarycenterSwatch, ColorWeight, OkLabMass, COLOR_OT_DIM,
};
use crate::library::Library;

/// Snapshot of runtime-injected overlays preserved across full `Library` reloads.
#[derive(Debug, Default, Clone)]
pub struct LibraryOverlays {
    pub ocr_by_id: HashMap<String, String>,
    pub people_by_id: HashMap<String, Vec<String>>,
}

impl LibraryOverlays {
    pub fn is_empty(&self) -> bool {
        self.ocr_by_id.is_empty() && self.people_by_id.is_empty()
    }
}

fn clean_people_names(names: Vec<String>) -> Vec<String> {
    let mut clean: Vec<String> = Vec::new();
    for n in names {
        let s = n.trim();
        if !s.is_empty() && !clean.iter().any(|x| x.eq_ignore_ascii_case(s)) {
            clean.push(s.to_string());
        }
    }
    clean
}

impl Library {
    /// Snapshot current OCR and people overlays so a reload can re-attach them without data loss.
    pub fn extract_overlays(&self) -> LibraryOverlays {
        let mut people_by_id = HashMap::new();
        for rec in &self.records {
            if !rec.people.is_empty() {
                people_by_id.insert(rec.id.clone(), rec.people.clone());
            }
        }
        let mut ocr_by_id = HashMap::with_capacity(self.ocr_by_idx.len());
        for (aid, txt) in self.iter_ocr() {
            ocr_by_id.insert(aid.to_string(), txt.to_string());
        }
        LibraryOverlays {
            ocr_by_id,
            people_by_id,
        }
    }

    /// Re-apply previously extracted overlays onto a freshly loaded `Library`.
    pub fn restore_overlays(&mut self, overlays: LibraryOverlays) {
        if !overlays.ocr_by_id.is_empty() {
            let _ = self.set_ocr_map(overlays.ocr_by_id);
        }
        if !overlays.people_by_id.is_empty() {
            let _ = self.replace_people_map(overlays.people_by_id);
        }
    }

    /// Inject/merge OCR text map (`item_id -> recognized text`) in compact `u32`-indexed `ocr_by_idx`.
    pub fn set_ocr_map(&mut self, map: HashMap<String, String>) -> usize {
        let mut updated = 0usize;
        let mut pairs = Vec::new();
        for (iid, text) in map {
            let trimmed = text.trim();
            if let Some(&pos) = self.id_to_idx.get(&iid) {
                pairs.push((self.records[pos].item_uid, pos as u32));
                updated += 1;
                if trimmed.is_empty() {
                    self.ocr_by_idx.remove_idx(pos);
                } else {
                    self.ocr_by_idx.insert_idx(pos, trimmed.to_string());
                }
            }
        }
        if updated > 0 {
            self.ocr_overlay_dirty = true;
            self.rev += 1;
            self.record_rev_delta(pairs, false);
        }
        updated
    }

    /// Inject/merge recognized people tags (`item_id -> [person_name]`).
    pub fn set_people_map(&mut self, map: HashMap<String, Vec<String>>) -> usize {
        let mut updated = 0usize;
        let mut pairs = Vec::new();
        for (iid, names) in map {
            if let Some(&pos) = self.id_to_idx.get(&iid) {
                self.records[pos].people = clean_people_names(names);
                self.records[pos].brief_json_cache = OnceLock::new();
                pairs.push((self.records[pos].item_uid, pos as u32));
                updated += 1;
            }
        }
        if updated > 0 {
            self.rev += 1;
            self.record_rev_delta(pairs, false);
        }
        updated
    }

    /// Atomically replace the entire library people map so renamed, merged,
    /// ignored, or cleared faces never leave stale person entries behind.
    pub fn replace_people_map(&mut self, map: HashMap<String, Vec<String>>) -> usize {
        let mut changed = 0usize;
        let mut pairs = Vec::new();
        for (idx, rec) in self.records.iter_mut().enumerate() {
            if let Some(names) = map.get(&rec.id) {
                let clean = clean_people_names(names.clone());
                if rec.people != clean {
                    rec.people = clean;
                    rec.brief_json_cache = OnceLock::new();
                    pairs.push((rec.item_uid, idx as u32));
                    changed += 1;
                }
            } else if !rec.people.is_empty() {
                rec.people.clear();
                rec.brief_json_cache = OnceLock::new();
                pairs.push((rec.item_uid, idx as u32));
                changed += 1;
            }
        }
        if changed > 0 {
            self.rev += 1;
            self.record_rev_delta(pairs, false);
        }
        changed
    }

    /// Find top `limit` alive items closest in perceptual OKLab space to `target_idx`.
    /// Returns `(item_idx, oklab_dist_sq)` sorted ascending by perceptual color distance.
    pub fn oklab_similar(&self, target_idx: usize, limit: usize) -> Vec<(usize, f32)> {
        if target_idx >= self.records.len() || limit == 0 {
            return Vec::new();
        }
        let target = &self.records[target_idx];
        let Some(target_rgb) = target.first_palette_color.or_else(|| target.palettes.first().map(|p| p.0)) else {
            return Vec::new();
        };
        let target_lab = trove_types::rgb_to_oklab(target_rgb);
        let mut hits: Vec<(usize, f32)> = Vec::new();
        for (idx, m) in self.records.iter().enumerate() {
            if idx == target_idx || m.is_deleted {
                continue;
            }
            let Some(rgb) = m.first_palette_color.or_else(|| m.palettes.first().map(|p| p.0)) else {
                continue;
            };
            let lab = trove_types::rgb_to_oklab(rgb);
            let mut d = trove_types::oklab_dist_sq(lab, target_lab);
            if m.palettes.len() > 1 {
                let d2 = trove_types::oklab_dist_sq(trove_types::rgb_to_oklab(m.palettes[1].0), target_lab);
                d = d.min(d * 0.85 + d2 * 0.15);
            }
            hits.push((idx, d));
        }
        if hits.len() > limit {
            hits.select_nth_unstable_by(limit, |a, b| a.1.total_cmp(&b.1));
            hits.truncate(limit);
        }
        hits.sort_by(|a, b| a.1.total_cmp(&b.1).then_with(|| a.0.cmp(&b.0)));
        hits
    }

    /// Compute the isometric `128d` Sliced 2-Wasserstein OKLab signature for an item's full multi-color
    /// weighted palette (`ItemRecord.palettes`, falling back to `first_palette_color`).
    pub fn oklab_ot_signature(&self, item_idx: usize) -> Option<[f32; COLOR_OT_DIM]> {
        let rec = self.records.get(item_idx)?;
        let masses = palette_from_compact(&rec.palettes, rec.first_palette_color);
        sliced_w2_signature(&masses)
    }

    /// Two-stage multi-color Optimal Transport similarity search (`128d` Sliced-W2 coarse top-256 ->
    /// exact OKLab 2-Wasserstein EMD rerank) honoring optional `allowed_indices` scope.
    /// Returns `(item_idx, w2_dist_sq)` sorted ascending by perceptual transport cost.
    pub fn oklab_ot_similar(
        &self,
        target_idx: usize,
        limit: usize,
        allowed_indices: Option<&HashSet<usize>>,
    ) -> Vec<(usize, f32)> {
        if target_idx >= self.records.len() || limit == 0 {
            return Vec::new();
        }
        let target = &self.records[target_idx];
        let query = palette_from_compact(&target.palettes, target.first_palette_color);
        if query.is_empty() {
            return Vec::new();
        }
        let mut cands: Vec<(usize, Vec<OkLabMass>)> = Vec::new();
        for (idx, m) in self.records.iter().enumerate() {
            if idx == target_idx || m.is_deleted {
                continue;
            }
            if let Some(allowed) = allowed_indices {
                if !allowed.contains(&idx) {
                    continue;
                }
            }
            let pal = palette_from_compact(&m.palettes, m.first_palette_color);
            if !pal.is_empty() {
                cands.push((idx, pal));
            }
        }
        rank_palettes_two_stage(&query, &cands, limit, false, 256)
    }

    /// Multi-color ratio recipe search using exact OKLab EMD (`partial = false`) or
    /// Partial Optimal Transport (`partial = true`, unconstrained remaining background mass).
    pub fn oklab_ot_recipe_search(
        &self,
        recipe: &[ColorWeight],
        limit: usize,
        partial: bool,
        allowed_indices: Option<&HashSet<usize>>,
    ) -> Vec<(usize, f32)> {
        if recipe.is_empty() || limit == 0 {
            return Vec::new();
        }
        let query = palette_from_rgb_weights(recipe, !partial);
        if query.is_empty() {
            return Vec::new();
        }
        let mut cands: Vec<(usize, Vec<OkLabMass>)> = Vec::new();
        for (idx, m) in self.records.iter().enumerate() {
            if m.is_deleted {
                continue;
            }
            if let Some(allowed) = allowed_indices {
                if !allowed.contains(&idx) {
                    continue;
                }
            }
            let pal = palette_from_compact(&m.palettes, m.first_palette_color);
            if !pal.is_empty() {
                cands.push((idx, pal));
            }
        }
        rank_palettes_two_stage(&query, &cands, limit, partial, 256)
    }

    /// Compute the Free-Support 2-Wasserstein Barycenter harmonious palette for a set of moodboard items.
    pub fn oklab_ot_barycenter(
        &self,
        item_indices: &[usize],
        weights: Option<&[f32]>,
        k: usize,
    ) -> Vec<ColorBarycenterSwatch> {
        let mut pals: Vec<Vec<OkLabMass>> = Vec::with_capacity(item_indices.len());
        let mut eff_weights: Vec<f32> = Vec::with_capacity(item_indices.len());
        for (pos, &idx) in item_indices.iter().enumerate() {
            let Some(rec) = self.records.get(idx) else {
                continue;
            };
            if rec.is_deleted {
                continue;
            }
            let pal = palette_from_compact(&rec.palettes, rec.first_palette_color);
            if !pal.is_empty() {
                pals.push(pal);
                let w = weights
                    .and_then(|ws| ws.get(pos).copied())
                    .filter(|v| v.is_finite() && *v > 0.0)
                    .unwrap_or(1.0);
                eff_weights.push(w);
            }
        }
        wasserstein_barycenter(&pals, Some(&eff_weights), k)
    }
}

#[cfg(test)]
mod v07_core_tests {
    use super::*;
    use crate::group::group_row_positions;
    use crate::query::{query_v2, query_v2_ranked, QueryParams};
    use std::collections::{HashMap, HashSet};
    use std::fs;
    use std::path::PathBuf;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn make_temp_lib() -> PathBuf {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!("trove_core_v07_{nanos}"));
        let images = dir.join("images");
        fs::create_dir_all(&images).unwrap();
        fs::write(dir.join("metadata.json"), r#"{"folders":[{"id":"f1","name":"UI","children":[]}]}"#).unwrap();

        let items = [
            ("itemA", "Red Hero", "png", 255, 40, 40, r#"["f1"]"#, r#"["hero"]"#, 1000i64, 5),
            ("itemB", "Blue Sky", "jpg", 30, 80, 240, r#"["f1"]"#, r#"["sky"]"#, 2000i64, 3),
            ("itemC", "Crimson Accent", "png", 240, 50, 55, r#"[]"#, r#"[]"#, 3000i64, 0),
        ];
        for (id, name, ext, r, g, b, folders, tags, btime, star) in items {
            let idir = images.join(format!("{id}.info"));
            fs::create_dir_all(&idir).unwrap();
            let meta = format!(
                r#"{{"id":"{id}","name":"{name}","ext":"{ext}","btime":{btime},"star":{star},"folders":{folders},"tags":{tags},"width":800,"height":600,"palettes":[{{"color":[{r},{g},{b}],"ratio":0.8}}]}}"#
            );
            fs::write(idir.join("metadata.json"), meta).unwrap();
        }
        dir
    }

    #[test]
    fn ocr_people_color_sort_and_group_positions() {
        let dir = make_temp_lib();
        let mut lib = Library::open(&dir, None).unwrap();

        let mut ocr = HashMap::new();
        ocr.insert("itemB".to_string(), "Invoice 2026 Total".to_string());
        assert_eq!(lib.set_ocr_map(ocr), 1);

        let qp = QueryParams { q: Some("invoice"), ..Default::default() };
        let (rows, total, _) = query_v2(&lib, &qp, None, 0);
        assert_eq!(total, 1);
        assert_eq!(rows[0].id, "itemB");

        let mut ppl = HashMap::new();
        ppl.insert("itemA".to_string(), vec!["Alice".to_string()]);
        assert_eq!(lib.set_people_map(ppl), 1);
        let qp_p = QueryParams { q: Some("person:alice"), ..Default::default() };
        let (prows, ptotal, _) = query_v2(&lib, &qp_p, None, 0);
        assert_eq!(ptotal, 1);
        assert_eq!(prows[0].id, "itemA");

        let mut ppl_next = HashMap::new();
        ppl_next.insert("itemB".to_string(), vec!["Bob".to_string()]);
        assert_eq!(lib.replace_people_map(ppl_next), 2);
        let (_, alice_after, _) = query_v2(&lib, &qp_p, None, 0);
        assert_eq!(alice_after, 0);
        let qp_bob = QueryParams { q: Some("person:bob"), ..Default::default() };
        let (brows, btotal, _) = query_v2(&lib, &qp_bob, None, 0);
        assert_eq!(btotal, 1);
        assert_eq!(brows[0].id, "itemB");

        // Overlay roundtrip across reload
        let snap = lib.extract_overlays();
        let mut fresh = Library::open(&dir, None).unwrap();
        fresh.restore_overlays(snap);
        assert_eq!(query_v2(&fresh, &qp, None, 0).1, 1);
        assert_eq!(query_v2(&fresh, &qp_bob, None, 0).1, 1);

        let mut wl_rank = HashSet::new();
        wl_rank.insert("itemA".to_string());
        wl_rank.insert("itemC".to_string());
        let mut rank_map = HashMap::new();
        rank_map.insert("itemC".to_string(), 0usize);
        rank_map.insert("itemA".to_string(), 1usize);
        let qp_rel = QueryParams { sort: "relevance_desc", ..Default::default() };
        let (rrows, rtotal, _) = query_v2_ranked(&lib, &qp_rel, Some(&wl_rank), Some(&rank_map), 0);
        assert_eq!(rtotal, 2);
        assert_eq!(rrows[0].id, "itemC");
        assert_eq!(rrows[1].id, "itemA");

        let qp_rel_asc = QueryParams { sort: "relevance_asc", ..Default::default() };
        let (rrows_asc, _, _) = query_v2_ranked(&lib, &qp_rel_asc, Some(&wl_rank), Some(&rank_map), 0);
        assert_eq!(rrows_asc[0].id, "itemA");
        assert_eq!(rrows_asc[1].id, "itemC");

        let idx_a = *lib.id_to_idx.get("itemA").unwrap();
        let sim = lib.oklab_similar(idx_a, 2);
        assert_eq!(sim.len(), 2);
        assert_eq!(lib.records[sim[0].0].id, "itemC");

        let qp_col = QueryParams { sort: "color_asc", ..Default::default() };
        let (crows, ctotal, _) = lib.query_ex(&qp_col);
        assert_eq!(ctotal, 3);
        assert_eq!(crows.len(), 3);

        let mut wl = HashSet::new();
        wl.insert("itemB".to_string());
        wl.insert("itemC".to_string());
        let (wrows, wtotal, _) = query_v2(&lib, &QueryParams::default(), Some(&wl), 0);
        assert_eq!(wtotal, 2);
        assert!(wrows.iter().all(|r| r.id == "itemB" || r.id == "itemC"));

        let grouped = group_row_positions(&crows, "folder", &lib.folder_names).unwrap();
        assert_eq!(grouped.len(), 2);

        // v1.0.0 Sliced-W2 + Exact OKLab EMD / Partial OT / Barycenter on Library
        let sig_a = lib.oklab_ot_signature(idx_a).expect("itemA has palette");
        assert_eq!(sig_a.len(), 128);
        let ot_sim = lib.oklab_ot_similar(idx_a, 2, None);
        assert_eq!(ot_sim.len(), 2);
        assert_eq!(lib.records[ot_sim[0].0].id, "itemC");
        let ot_rec = lib.oklab_ot_recipe_search(
            &[ColorWeight { rgb: [30, 80, 240], weight: 0.5 }],
            1,
            true,
            None,
        );
        assert_eq!(ot_rec.len(), 1);
        assert_eq!(lib.records[ot_rec[0].0].id, "itemB");
        let idx_c = *lib.id_to_idx.get("itemC").unwrap();
        let bary = lib.oklab_ot_barycenter(&[idx_a, idx_c], None, 2);
        assert!(!bary.is_empty());

        let _ = fs::remove_dir_all(&dir);
    }
}
