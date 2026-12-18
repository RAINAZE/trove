//! Read-only inbox planner. Use real import receipts when present. No inference
//! about hidden folders and no implicit assignment when prior filings tie.
use super::{color_bucket_of_rgb, extract_url_host_raw, HashMap, HashSet, ItemRecord, Library};
mod evidence;
use chrono::{Local, TimeZone};
use evidence::{Observations, Suggestion};
use serde::{Deserialize, Serialize};

#[derive(Deserialize)]
struct Request {
    revision: u64,
    hidden: HashSet<String>,
    excluded: HashSet<String>,
    batches: Vec<Batch>,
    mode: Mode,
    page: usize,
    #[serde(default)]
    untagged: bool,
    #[serde(default)]
    people: HashSet<String>,
    #[serde(default)]
    blocked: HashSet<String>,
    #[serde(default)]
    confirmed: HashMap<String, String>,
    #[serde(default)]
    ignored: HashMap<String, String>,
}

#[derive(Deserialize)]
struct Batch {
    id: String,
    ids: Vec<String>,
}

#[derive(Deserialize, Copy, Clone, PartialEq)]
#[serde(rename_all = "lowercase")]
enum Mode {
    Batch,
    Source,
    Similar,
    Time,
}

#[derive(Serialize)]
struct Plan<'a> {
    total: usize,
    suggested: usize,
    pages: usize,
    groups: Vec<Card<'a>>,
}

#[derive(Serialize)]
struct Card<'a> {
    ids: Vec<&'a str>,
    batch: Option<&'a str>,
    source: &'a str,
    date: Option<i64>,
    color: Option<&'static str>,
    aspect: &'static str,
    folder: Option<&'a str>,
    reason: &'static str,
    evidence: &'a str,
    evidence_shape: &'static str,
    confirmations: usize,
    ignored: bool,
    examples: usize,
    matches: usize,
    tags: Vec<&'a str>,
}

fn source(item: &ItemRecord) -> &str {
    extract_url_host_raw(item.url.as_str())
        .filter(|s| !s.is_empty())
        .or_else(|| item.exif.as_deref()?.camera.as_deref())
        .unwrap_or("")
}

fn aspect(item: &ItemRecord) -> &'static str {
    match item.width.zip(item.height) {
        Some((w, h)) if w > 0. && h > 0. => {
            if w > h * 1.1 {
                "landscape"
            } else if h > w * 1.1 {
                "portrait"
            } else {
                "square"
            }
        }
        _ => "other",
    }
}

fn time(item: &ItemRecord, mode: Mode) -> Option<i64> {
    if mode == Mode::Time {
        super::people::shot_time(item)
    } else {
        item.btime.filter(|ms| *ms > 0)
    }
}

fn allow_suggestions(item: &ItemRecord, req: &Request) -> bool {
    !item.no_ai_index() && !item.folders.iter().any(|id| req.blocked.contains(id))
}

impl Library {
    pub fn filing_suggestions_json(&self, raw: &str) -> Result<String, String> {
        let req: Request = serde_json::from_str(raw).map_err(|e| e.to_string())?;
        if req.revision != self.rev {
            return Err("inbox changed".into());
        }
        let mut receipts = HashMap::new();
        for batch in &req.batches {
            for id in &batch.ids {
                receipts.entry(id.as_str()).or_insert(batch.id.as_str());
            }
        }
        let allowed: HashSet<_> = self
            .flat_folders
            .iter()
            .filter(|f| f.source != "fs" && !req.hidden.contains(&f.id))
            .map(|f| f.id.as_str())
            .collect();
        let mut observations = Observations::default();
        let mut folder_tags = HashMap::new();
        let mut pending = Vec::new();
        for r in &self.records {
            if r.is_deleted || r.folders.iter().any(|f| req.hidden.contains(f)) {
                continue;
            }
            let needs_attention = if req.untagged {
                r.tags.iter().all(|tag| tag.trim().is_empty())
            } else {
                r.folders.is_empty()
                    && r.triage == 0
                    && r.star.unwrap_or(0) == 0
                    && !req.excluded.contains(&r.id)
            };
            if needs_attention {
                pending.push(r);
            } else if !r.folders.is_empty() && allow_suggestions(r, &req) {
                for folder in r
                    .folders
                    .iter()
                    .map(String::as_str)
                    .filter(|id| allowed.contains(*id))
                {
                    for tag in &r.tags {
                        *folder_tags.entry((folder, tag.as_str())).or_insert(0usize) += 1;
                    }
                    observations.add(r, folder, &req);
                }
            }
        }
        let recommendations = observations.finish();
        let mut common_tags: HashMap<&str, Vec<(usize, &str)>> = HashMap::new();
        for ((folder, tag), count) in folder_tags {
            if count < 2 {
                continue;
            }
            let common = common_tags.entry(folder).or_default();
            common.push((count, tag));
            common.sort_unstable_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(b.1)));
            common.truncate(4);
        }

        pending.sort_unstable_by(|a, b| {
            time(b, req.mode)
                .cmp(&time(a, req.mode))
                .then_with(|| a.id.cmp(&b.id))
        });
        let mut cards: Vec<Card> = Vec::new();
        let mut positions = HashMap::new();
        let mut suggested = 0;
        let total = pending.len();
        for r in pending {
            let source = if matches!(req.mode, Mode::Similar | Mode::Time) {
                ""
            } else {
                source(r)
            };
            let batch = if req.mode == Mode::Batch {
                receipts.get(r.id.as_str()).copied()
            } else {
                None
            };
            let date = if batch.is_none() && matches!(req.mode, Mode::Batch | Mode::Time) {
                time(r, req.mode)
            } else {
                None
            };
            let day = date
                .and_then(|ms| Local.timestamp_millis_opt(ms).single())
                .map(|d| d.date_naive());
            let (color, shape) = if req.mode == Mode::Similar {
                (
                    r.first_palette_color
                        .map(|rgb| color_bucket_of_rgb(Some(rgb))),
                    aspect(r),
                )
            } else {
                (None, "")
            };
            let mut own = r
                .folders
                .iter()
                .filter(|id| common_tags.contains_key(id.as_str()));
            let mut best = if !allow_suggestions(r, &req) {
                Suggestion::default()
            } else if let Some(folder) = own.next() {
                if own.next().is_none() {
                    Suggestion {
                        folder: Some(folder.as_str()),
                        reason: "own",
                        ..Default::default()
                    }
                } else {
                    Suggestion::default()
                }
            } else {
                recommendations.for_item(r, &req)
            };
            let ignored = !req.untagged
                && best.folder.is_some_and(|folder| {
                    req.ignored
                        .get(&r.id)
                        .is_some_and(|ignored| ignored == folder)
                });
            if ignored {
                best = Suggestion::default();
            }
            if best
                .folder
                .is_some_and(|id| !req.untagged || common_tags.contains_key(id))
            {
                suggested += 1;
            }
            let format =
                if source.is_empty() && batch.is_none() && color.is_none() && date.is_none() {
                    r.ext_lower.as_str()
                } else {
                    ""
                };
            let key = (batch, day, source, color, shape, format, best, ignored);
            let slot = positions.entry(key).or_insert(usize::MAX);
            if *slot == usize::MAX || cards[*slot].ids.len() >= 128 {
                *slot = cards.len();
                cards.push(Card {
                    ids: vec![],
                    batch,
                    source: if source.is_empty() { format } else { source },
                    date,
                    color,
                    aspect: shape,
                    folder: best.folder,
                    reason: best.reason,
                    evidence: best.value,
                    evidence_shape: best.shape,
                    confirmations: best.confirmed,
                    ignored,
                    examples: best.count,
                    matches: best.matches,
                    tags: best
                        .folder
                        .and_then(|id| common_tags.get(id))
                        .into_iter()
                        .flatten()
                        .filter_map(|(_, tag)| {
                            (best.reason != "tag" || *tag != best.value).then_some(*tag)
                        })
                        .collect(),
                });
            }
            cards[*slot].ids.push(&r.id);
        }
        let pages = cards.len().div_ceil(32);
        let page = req.page.min(pages.saturating_sub(1));
        let groups = cards.into_iter().skip(page * 32).take(32).collect();
        serde_json::to_string(&Plan {
            total,
            suggested,
            pages,
            groups,
        })
        .map_err(|e| e.to_string())
    }
}

#[cfg(test)]
mod tests;
