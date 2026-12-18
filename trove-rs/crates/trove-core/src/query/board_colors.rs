//! One read of the indexed palette for a board, section or selection.
use super::{HashMap, HashSet, Library};
use serde::{Deserialize, Serialize};

#[derive(Deserialize)]
struct ColorRequest {
    revision: u64,
    ids: Vec<String>,
    hidden: HashSet<String>,
}

#[derive(Serialize)]
struct Colors {
    palette: Vec<String>,
    primary: HashMap<String, String>,
}

fn hex([r, g, b]: [u8; 3]) -> String {
    format!("#{r:02X}{g:02X}{b:02X}")
}

impl Library {
    pub fn board_colors_json(&self, raw: &str) -> Result<String, String> {
        let req: ColorRequest = serde_json::from_str(raw).map_err(|e| e.to_string())?;
        if self.rev != req.revision {
            return Err("stale board selection".into());
        }
        let mut primary = HashMap::new();
        let mut scores = HashMap::<[u8; 3], u64>::new();
        for id in req.ids {
            if primary.contains_key(&id) {
                continue;
            }
            let Some(&idx) = self.id_to_idx.get(&id) else {
                continue;
            };
            let rec = &self.records[idx];
            if rec.is_deleted || rec.folders.iter().any(|f| req.hidden.contains(f)) {
                continue;
            }
            let Some(rgb) = rec
                .first_palette_color
                .or_else(|| rec.palettes.first().map(|v| v.0))
            else {
                continue;
            };
            primary.insert(id, hex(rgb));
            if rec.palettes.is_empty() {
                *scores.entry(rgb).or_default() += u16::MAX as u64;
            }
            for &(color, weight) in rec.palettes.iter() {
                *scores.entry(color).or_default() += weight.max(1) as u64;
            }
        }
        let mut ranked: Vec<_> = scores.into_iter().collect();
        ranked.sort_unstable_by_key(|&(rgb, n)| (std::cmp::Reverse(n), rgb));
        let palette = ranked
            .into_iter()
            .take(12)
            .map(|(rgb, _)| hex(rgb))
            .collect();
        serde_json::to_string(&Colors { palette, primary }).map_err(|e| e.to_string())
    }
}
