//! Person timelines use the same local capture date as the wall's shot: filter.
use super::{ItemRecord, Library};
use chrono::{DateTime, Local};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap, HashSet};

pub(super) fn shot_time(item: &ItemRecord) -> Option<i64> {
    item.exif
        .as_deref()
        .and_then(|e| e.taken_at_ms)
        .filter(|ms| *ms > 0)
        .or(item.btime)
        .filter(|ms| *ms > 0)
}

pub(super) fn shot_range(raw: &str) -> Option<(i64, i64)> {
    let (start, end) = raw.split_once("..")?;
    let start: i64 = start.parse().ok()?;
    let end: i64 = end.parse().ok()?;
    (start > 0 && start <= end && DateTime::from_timestamp_millis(end).is_some()).then_some((start, end))
}

#[derive(Serialize, Debug)]
struct Shoot {
    start: i64,
    end: i64,
    count: usize,
    total: usize,
    // A cut before one of these timestamps keeps at least one photo of the
    // subject on each side. Equal timestamps cannot be separated by shot:.
    cuts: Vec<i64>,
}

#[derive(Deserialize, Default)]
struct Rules {
    splits: HashSet<i64>,
    joins: Vec<Join>,
}

#[derive(Deserialize)]
struct Join {
    start: i64,
    end: i64,
}

type Coordinates = (f64, f64);

fn location(item: &ItemRecord) -> Option<Coordinates> {
    let exif = item.exif.as_deref()?;
    let lat = exif.gps_lat?;
    let lon = exif.gps_lon?;
    (lat.abs() <= 90.0 && lon.abs() <= 180.0 && (lat != 0.0 || lon != 0.0)).then_some((lat, lon))
}

fn different_place((a, b): Coordinates, (c, d): Coordinates) -> bool {
    let lat = ((c - a).to_radians() / 2.0).sin();
    let lon = ((d - b).to_radians() / 2.0).sin();
    let haversine = lat * lat + a.to_radians().cos() * c.to_radians().cos() * lon * lon;
    // 5 km on a spherical Earth, measured between successive known positions.
    haversine > (5.0_f64 / (2.0 * 6371.0)).sin().powi(2)
}

struct Capture {
    ms: i64,
    present: bool,
    location: Option<Coordinates>,
}

/// Group the visible library first. A gap in the subject's appearances during
/// one shoot must not split the other photographs into unrelated sessions.
fn shoots(mut captures: Vec<Capture>, rules: Option<&Rules>) -> Vec<Shoot> {
    const BREAK_MS: i64 = 90 * 60 * 1000;
    captures.sort_by_key(|row| row.ms);
    let mut sessions: Vec<Shoot> = Vec::new();
    let mut previous = None;
    let mut last_subject = None;
    for Capture { ms, present, location } in captures {
        let split = sessions.last().is_none_or(|s| {
            if ms == s.end { return false; }
            if let Some(rules) = rules {
                if rules.splits.contains(&ms) { return true; }
                if rules.joins.iter().any(|j| j.start <= s.end && ms <= j.end) { return false; }
            }
            ms - s.end > BREAK_MS || previous.zip(location).is_some_and(|(a, b)| different_place(a, b))
        });
        if split {
            previous = None;
            last_subject = None;
            sessions.push(Shoot { start: ms, end: ms, count: 0, total: 0, cuts: Vec::new() });
        }
        if let Some(current) = sessions.last_mut() {
            current.end = ms;
            current.total += 1;
            if present {
                if last_subject.is_some_and(|prior| prior < ms) { current.cuts.push(ms); }
                current.count += 1;
                last_subject = Some(ms);
            }
        }
        previous = location.or(previous);
    }
    sessions.retain(|s| s.count > 0);
    sessions
}

#[derive(Deserialize)]
struct Request {
    revision: u64,
    person: String,
    hidden: HashSet<String>,
    #[serde(default)]
    rules: HashMap<String, Rules>,
}

impl Library {
    /// Count co-occurrences once per asset. A locked or deleted asset contributes
    /// neither a date nor a name, even if the overlay hasn't been refreshed yet.
    pub fn people_insights_json(&self, raw: &str) -> Result<String, String> {
        let request: Request = serde_json::from_str(raw).map_err(|e| e.to_string())?;
        if request.revision != self.rev {
            return Err("selection_changed".into());
        }
        let mut peers: HashMap<&str, usize> = HashMap::new();
        let mut days: BTreeMap<String, usize> = BTreeMap::new();
        let mut captures: BTreeMap<String, Vec<Capture>> = BTreeMap::new();
        for item in &self.records {
            if item.is_deleted
                || item.folders.iter().any(|id| request.hidden.contains(id))
            {
                continue;
            }
            let present = item.people.contains(&request.person);
            if let Some(dt) = shot_time(item).and_then(DateTime::from_timestamp_millis) {
                let day = dt.with_timezone(&Local).date_naive().to_string();
                if present {
                    *days.entry(day.clone()).or_default() += 1;
                }
                captures.entry(day).or_default().push(Capture {
                    ms: dt.timestamp_millis(), present, location: location(item),
                });
            }
            if !present {
                continue;
            }
            for name in &item.people {
                if name != &request.person {
                    *peers.entry(name).or_default() += 1;
                }
            }
        }
        let mut sessions = BTreeMap::new();
        for day in days.keys() {
            if let Some(rows) = captures.remove(day) {
                sessions.insert(day, shoots(rows, request.rules.get(day)));
            }
        }
        Ok(serde_json::json!({"peers":peers,"days":days,"sessions":sessions}).to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn events_count_other_visible_assets_and_break_on_long_gaps() {
        let h = 3_600_000;
        let rows = [(h, true), (2 * h, false), (3 * h, true), (5 * h, true), (8 * h, false)]
            .into_iter().map(|(ms, present)| Capture { ms, present, location: None }).collect();
        let sessions = shoots(rows, None);
        assert_eq!(sessions.len(), 2);
        assert_eq!((sessions[0].start, sessions[0].end, sessions[0].count, sessions[0].total), (h, 3 * h, 2, 3));
        assert_eq!(shot_range("10..10"), Some((10, 10)));
        assert_eq!(shot_range("31..11"), None);
        assert_eq!(shot_range("2026-12-13"), None);
    }

    #[test]
    fn visible_companions_gps_and_manual_boundaries() {
        let rows = || vec![
            Capture { ms: 1, present: true, location: None },
            Capture { ms: 2, present: false, location: Some((31.0, 120.0)) },
            Capture { ms: 3, present: false, location: Some((31.0, 121.0)) },
            Capture { ms: 4, present: true, location: None },
            Capture { ms: 5, present: true, location: None },
        ];
        let automatic = shoots(rows(), None);
        assert_eq!(automatic.len(), 2);
        assert_eq!(automatic[1].cuts, vec![5]);
        let mut rules = Rules { splits: HashSet::new(), joins: vec![Join { start: 1, end: 5 }] };
        let merged = shoots(rows(), Some(&rules));
        assert_eq!(merged.len(), 1);
        assert_eq!(merged[0].cuts, vec![4, 5]);
        rules.splits.insert(4);
        let split = shoots(rows(), Some(&rules));
        assert_eq!(split.len(), 2);
        assert_eq!(split[1].start, 4);
        assert!(!different_place((0.0, 179.99), (0.0, -179.99)));
    }
}
