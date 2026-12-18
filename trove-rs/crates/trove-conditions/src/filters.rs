//! Convert the sparse values selected in the filter bar into ordinary condition
//! groups. Saved folders, interactive queries and count probes share these rules.

mod search;
pub use search::smart_folder;

use serde_json::{json, Value};

fn values(v: &Value) -> &[Value] {
    v.as_array().map_or(&[], Vec::as_slice)
}

fn text(v: &Value) -> Option<&str> {
    v.as_str().map(str::trim).filter(|s| !s.is_empty())
}

fn strings(v: &Value) -> Vec<&str> {
    values(v).iter().filter_map(text).collect()
}

fn rule(property: &str, method: &str, value: impl Into<Value>) -> Value {
    let mut r = json!({"property": property, "method": method});
    let value = value.into();
    if !value.is_null() {
        r["value"] = value;
    }
    r
}

fn group(groups: &mut Vec<Value>, op: &str, rules: Vec<Value>, negative: bool) {
    if rules.is_empty() {
        return;
    }
    let mut g = json!({"match": op});
    g["rules"] = Value::Array(rules);
    if negative {
        g["boolean"] = "FALSE".into();
    }
    groups.push(g);
}

fn rating(method: &str, n: i64) -> Value {
    rule("rating", method, if n == 0 { "none".into() } else { n.to_string() })
}

fn color(hex: &str) -> Value {
    if hex == "grayscale" {
        rule("color", "grayscale", Value::Null)
    } else {
        rule("color", "similar", hex)
    }
}

fn resolution(groups: &mut Vec<Value>, tier: &str, negative: bool) {
    if tier == "small" {
        group(groups, "AND", vec![
            rule("width", ">", [0, 0]),
            rule("width", "<", [1280, 0]),
            rule("height", "<", [1280, 0]),
        ], negative);
    } else {
        let (w, h) = match tier {
            "uhd" => (3840, 2160),
            "hd" => (1920, 1080),
            _ => return,
        };
        group(groups, "OR", vec![
            rule("width", ">=", [w, 0]), rule("height", ">=", [h, 0]),
        ], negative);
    }
}

fn bounds(property: &str, lo: Option<f64>, hi: Option<f64>) -> Option<Value> {
    let mut r = match (lo, hi) {
        (Some(a), Some(b)) => rule(property, "between", [a.min(b), a.max(b)]),
        (Some(a), None) => rule(property, ">=", [a, 0.0]),
        (None, Some(b)) => rule(property, "<=", [b, 0.0]),
        _ => return None,
    };
    if property == "duration" {
        r["unit"] = "s".into();
    }
    Some(r)
}

fn video_rules(v: &Value, rules: &mut Vec<Value>, traits: &mut Vec<String>) {
    if let Some(aspect) = text(&v["aspect"]) {
        rules.push(rule("aspectRatio", "equal", aspect));
    }
    let duration = match text(&v["duration"]) {
        Some("lt5s") => Some(rule("duration", "<", [5, 0])),
        Some("5_15s") => Some(rule("duration", "between", [5, 15])),
        Some("15_60s") => Some(rule("duration", "between", [15, 60])),
        Some("1_5m") => Some(rule("duration", "between", [60, 300])),
        Some("gt5m") => Some(rule("duration", ">=", [300, 0])),
        _ => None,
    };
    if let Some(mut r) = duration {
        r["unit"] = "s".into();
        rules.push(r);
    }
    rules.extend(match text(&v["fps"]) {
        Some("24") => Some(rule("fps", "between", [23.5, 24.5])),
        Some("25") => Some(rule("fps", "between", [24.5, 25.5])),
        Some("30") => Some(rule("fps", "between", [29.5, 30.5])),
        Some("50_60") => Some(rule("fps", "between", [49.5, 60.5])),
        Some("120+") => Some(rule("fps", ">=", [119, 0])),
        _ => None,
    });
    if let Some(tier) = text(&v["resolution"]) {
        rules.push(if tier == "le720p" { rule("height", "<=", [720, 0]) }
                   else { rule("resolutionTier", "equal", tier) });
    }
    if let Some(codec) = text(&v["codec"]) {
        rules.push(rule("videoCodec", "contain", codec));
    }
    if let Some(audio) = text(&v["audio"]) {
        rules.push(rule("hasAudio", "equal", (audio == "with_audio").to_string()));
    }
    rules.extend(match text(&v["watch"]) {
        Some("unwatched") => Some(rule("playCount", "=", [0, 0])),
        Some("watched") => Some(rule("playCount", ">=", [1, 0])),
        Some("frequent") => Some(rule("playCount", ">=", [3, 0])),
        Some("stale30d") => Some(rule("lastViewedDays", ">=", [30, 0])),
        _ => None,
    });
    for name in ["hdr", "has_alpha", "has_transcript"] {
        if v[name] == true && !traits.iter().any(|t| t == name) {
            traits.push(name.to_owned());
        }
    }
    if v["log"] == true {
        rules.push(rule("logProfile", "not-empty", Value::Null));
    }
    if v["bookmarks"] == true {
        rules.push(rule("videoBookmarks", ">=", [1, 0]));
    }
}

/// Input only includes active fields. Existing folder groups stay independent
/// so dropping a filter can never drop a rule inherited from the sidebar.
pub fn filter_groups(f: &Value) -> Vec<Value> {
    let mut groups = values(&f["groups"]).to_vec();
    let mut rules = Vec::new();
    if let Some(n) = f["exactRating"].as_i64() {
        rules.push(rating("equal", n));
    } else if let Some(n) = f["minRating"].as_i64() {
        rules.push(rating(if n == 0 { "equal" } else { "contain" }, n));
    }
    for n in values(&f["excludedRatings"]).iter().filter_map(Value::as_i64) {
        rules.push(rating("unequal", n));
    }
    for (key, prop) in [("format", "type"), ("representation", "representation"),
                        ("shape", "shape"), ("triage", "triage")] {
        if let Some(s) = text(&f[key]) {
            rules.push(rule(prop, "equal", if prop == "type" && s == "doc" { "office" } else { s }));
        }
    }
    for (key, prop) in [("excludedFormats", "type"), ("excludedDomains", "domain"),
                        ("excludedRepresentations", "representation"), ("excludedShapes", "shape"),
                        ("excludedTriage", "triage")] {
        for s in strings(&f[key]) {
            rules.push(rule(prop, "unequal", if prop == "type" && s == "doc" { "office" } else { s }));
        }
    }
    for ext in strings(&f["excludedExts"]) {
        rules.push(rule("type", "unequal", ext.to_lowercase()));
    }
    if let Some(hex) = text(&f["color"]) {
        rules.push(color(hex));
    }
    rules.extend(strings(&f["harmony"]).into_iter().map(color));
    rules.extend_from_slice(values(&f["tone"]));
    group(&mut groups, "OR", strings(&f["excludedColors"]).into_iter().map(color).collect(), true);
    if let Some(tier) = text(&f["resolution"]) {
        resolution(&mut groups, tier, false);
    }
    for tier in strings(&f["excludedResolutions"]) {
        resolution(&mut groups, tier, true);
    }
    let date_rule = |key: &str| {
        let days = match key {
            "today" => 1,
            "week7" => 7,
            "month30" => 30,
            "year" => f["yearDays"].as_i64()?,
            _ => return None,
        };
        Some(rule("btime", "within", [days]))
    };
    rules.extend(text(&f["date"]).and_then(date_rule));
    group(&mut groups, "OR", strings(&f["excludedDates"]).into_iter().filter_map(date_rule).collect(), true);
    const END_OF_DAY: i64 = 86_399_000;
    rules.extend(match (f["fromMs"].as_i64(), f["toMs"].as_i64()) {
        (Some(a), Some(b)) => Some(rule("btime", "between", [a.min(b), a.max(b) + END_OF_DAY])),
        (Some(a), None) => Some(rule("btime", "after", [a, 0])),
        (None, Some(b)) => Some(rule("btime", "before", [b + END_OF_DAY, 0])),
        _ => None,
    });
    rules.extend(bounds("iso", f["minISO"].as_f64(), f["maxISO"].as_f64()));
    rules.extend(bounds("aperture", None, f["maxAperture"].as_f64().filter(|v| *v > 0.0)));
    let (lo, hi) = (f["minDuration"].as_f64(), f["maxDuration"].as_f64());
    if lo.zip(hi).is_some() || lo.or(hi).is_some_and(|s| s > 0.0) {
        rules.extend(bounds("duration", lo, hi));
    }
    for (key, prop, method) in [
        ("tags", "tags", if f["anyTag"] == true { "union" } else { "intersection" }),
        ("excludedTags", "tags", "identity"), ("excludedTraits", "traits", "identity"),
    ] {
        let list = strings(&f[key]);
        if !list.is_empty() {
            rules.push(rule(prop, method, list));
        }
    }
    for generator in strings(&f["excludedGenerators"]) {
        rules.push(rule("generator", "uncontain", generator));
    }
    for (key, method) in [("excludePrompt", "empty"), ("hasPrompt", "not-empty")] {
        if f[key] == true {
            rules.push(rule("prompt", method, Value::Null));
        }
    }
    let mut traits: Vec<String> = strings(&f["traits"]).into_iter().map(str::to_owned).collect();
    let mut domain = text(&f["domain"]);
    if let Some(v) = f.get("video") {
        domain.get_or_insert("motion_video");
        video_rules(v, &mut rules, &mut traits);
    }
    if let Some(font) = f.get("font") {
        domain.get_or_insert("typography");
        if let Some(cjk) = text(&font["cjk"]) {
            rules.push(rule("fontCjk", "equal", cjk));
        }
        if font["commercial"] == true {
            rules.push(rule("fontLicense", "contain", "commercial"));
        }
        if let Some(style) = text(&font["style"]) {
            rules.push(rule("fontStyle", "equal", style));
        }
    }
    if let Some(d) = domain {
        rules.push(rule("domain", "equal", d));
    }
    if !traits.is_empty() {
        rules.push(rule("traits", "intersection", traits));
    }
    if let Some(p) = text(&f["person"]) {
        rules.push(rule("person", "union", [p]));
    }
    for prop in ["camera", "lens", "generator", "model"] {
        if let Some(s) = text(&f[prop]) {
            rules.push(rule(prop, "contain", s));
        }
    }
    if let Some(lora) = text(&f["lora"]) {
        group(&mut groups, "OR", vec![rule("lora", "union", [lora]), rule("prompt", "contain", lora)], false);
    }
    append_and(&mut groups, rules);
    groups
}


fn append_and(groups: &mut Vec<Value>, mut rules: Vec<Value>) {
    while rules.len() > crate::MAX_RULES {
        let rest = rules.split_off(crate::MAX_RULES);
        group(groups, "AND", rules, false);
        rules = rest;
    }
    group(groups, "AND", rules, false);
}

const DROP_FIELDS: &[(&str, &[&str])] = &[
    ("res", &["resolution"]),
    ("date", &["date"]),
    ("color", &["color", "harmony"]),
    ("shape", &["shape"]),
    ("format", &["format", "domain", "representation"]),
    ("triage", &["triage"]),
    ("camera", &["camera"]),
    ("lens", &["lens"]),
    ("iso", &["minISO", "maxISO"]),
    ("aperture", &["maxAperture"]),
    ("ai", &["generator", "model", "lora", "hasPrompt"]),
    ("duration", &["minDuration", "maxDuration"]),
    ("excl_colors", &["excludedColors"]),
    ("excl_ratings", &["excludedRatings"]),
    ("excl_shapes", &["excludedShapes"]),
    ("excl_formats", &["excludedDomains", "excludedRepresentations", "excludedFormats", "excludedExts"]),
    ("excl_resolutions", &["excludedResolutions"]),
    ("excl_dates", &["excludedDates"]),
    ("excl_triage", &["excludedTriage"]),
];

/// Run the native bar's actionable alternatives against one immutable scope.
/// Unlike an arbitrary MUS clause, each returned key has a matching UI action.
pub fn probe_filters(
    request: &Value,
    mut count: impl FnMut(&str, &Value, bool) -> usize,
) -> Vec<(String, usize)> {
    let f = &request["filters"];
    let q = request["search"].as_str().unwrap_or_default();
    let mut hits = Vec::new();
    if let Some(palette) = request["palette"].as_array() {
        for hex in palette.iter().filter_map(Value::as_str) {
            let mut sample = f.clone();
            sample["color"] = hex.into();
            if let Some(excluded) = sample.get_mut("excludedColors").and_then(Value::as_array_mut) {
                excluded.retain(|v| !v.as_str().is_some_and(|s| s.eq_ignore_ascii_case(hex)));
            }
            hits.push((hex.to_owned(), count(q, &sample, false)));
        }
        return hits;
    }

    let mut probe = |key: String, filters: &Value, search: &str| {
        let n = count(search, filters, key == "drop.sem_excl");
        if n > 0 {
            hits.push((key, n));
        }
    };
    let exact = f["exactRating"].as_i64();
    if let Some(n) = exact.or_else(|| f["minRating"].as_i64()) {
        let suffix = if exact.is_some() { "exact_rating" } else { "rating" };
        let mut sample = f.clone();
        sample["exactRating"] = Value::Null;
        if n >= 2 {
            sample["minRating"] = (n - 1).into();
            probe(format!("relax.{suffix}.{}", n - 1), &sample, q);
        }
        sample["minRating"] = Value::Null;
        probe(format!("drop.{suffix}"), &sample, q);
    }
    if f["resolution"] == "uhd" {
        let mut sample = f.clone();
        sample["resolution"] = "hd".into();
        probe("relax.res.hd".into(), &sample, q);
    }
    // Year-to-date only widens a 30-day window after the first month.
    let wider = match text(&f["date"]) {
        Some("today") => Some("week7"),
        Some("week7") => Some("month30"),
        Some("month30") if f["yearDays"].as_i64().is_some_and(|d| d > 30) => Some("year"),
        _ => None,
    };
    if let Some(wider) = wider {
        let mut sample = f.clone();
        sample["date"] = wider.into();
        probe(format!("relax.date.{wider}"), &sample, q);
    }
    for &(action, keys) in DROP_FIELDS {
        if keys.iter().any(|&key| f.get(key).is_some()) {
            let mut sample = f.clone();
            for &key in keys {
                sample[key] = Value::Null;
            }
            probe(format!("drop.{action}"), &sample, q);
        }
    }
    if !values(&request["semanticIds"]).is_empty() {
        probe("drop.sem_excl".into(), f, q);
    }
    if let Some(fields) = f.as_object() {
        let keys: Vec<_> = fields.keys().filter(|k| k.starts_with("exclude")).collect();
        // Don't offer "clear all" when it is identical to one of the single removals.
        if !keys.is_empty() && !DROP_FIELDS.iter().any(|(_, set)| keys.iter().all(|k| set.contains(&k.as_str()))) {
            let mut sample = f.clone();
            for key in keys {
                sample[key] = Value::Null;
            }
            probe("drop.exclusions".into(), &sample, q);
        }
    }
    if let Some(alternatives) = request["withoutToken"].as_array() {
        for (i, search) in alternatives.iter().filter_map(Value::as_str).enumerate() {
            if search != q {
                probe(format!("drop.tok.{i}"), f, search);
            }
        }
    } else if !q.is_empty() && request["hasFilters"] == true {
        probe("drop.search".into(), f, "");
    }
    hits.sort_by_key(|(key, n)| (!key.starts_with("relax."), std::cmp::Reverse(*n)));
    hits.truncate(5);
    hits
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn expanded_filter_groups_validate_and_keep_group_boundaries() {
        let inherited = json!({"match":"OR","rules":[rule("rating","equal","1")]});
        let groups = filter_groups(&json!({
            "groups":[inherited], "minRating":3, "exactRating":0, "format":"doc",
            "excludedRatings":[0, 4], "excludedResolutions":["uhd","small"],
            "color":"grayscale", "excludedColors":["#112233","grayscale"],
            "date":"year", "yearDays":343, "excludedDates":["today","week7"],
            "fromMs":4000, "toMs":2000, "minISO":800, "maxISO":200, "maxAperture":2.8,
            "minDuration":5, "maxDuration":15, "tags":[" test ",""], "anyTag":true,
            "traits":["hdr"], "excludedTraits":["camera_raw"], "excludedTags":["draft"],
            "triage":"pick", "excludedTriage":["reject"], "person":"Alex", "lens":"35",
            "camera":"Sony", "generator":"local", "model":"a", "lora":"b",
            "video":{"hdr":true,"has_alpha":true,"fps":"24","codec":"hevc","log":true,
                     "duration":"1_5m","watch":"stale30d","resolution":"4k","audio":"silent"}
        }));
        assert_eq!(groups[0], inherited);
        assert_eq!(groups[1]["boolean"], "FALSE");
        assert_eq!(groups[1]["match"], "OR");
        let rows: Vec<_> = groups.iter().flat_map(|g| values(&g["rules"])).cloned().collect();
        assert!(rows.contains(&rating("equal", 0)));
        assert!(!rows.contains(&rating("contain", 3)));
        assert!(rows.contains(&rule("traits","intersection",["hdr","has_alpha"])));
        assert!(rows.contains(&rule("domain","equal","motion_video")));
        assert!(rows.contains(&rule("type","equal","office")));
        assert!(rows.contains(&rule("tags","union",["test"])));
        assert!(rows.contains(&rule("btime","between",[2000,86_403_000])));
        assert!(rows.contains(&rule("iso","between",[200.0,800.0])));
        crate::validate_conditions(&Value::Array(groups)).unwrap();
        let font = filter_groups(&json!({"font":{"cjk":"sc","style":"serif","commercial":true}}));
        assert_eq!(font[0]["rules"][3],rule("domain","equal","typography"));
        crate::validate_conditions(&Value::Array(font)).unwrap();
        assert!(filter_groups(&json!({})).is_empty());
    }

    #[test]
    fn probes_prioritize_thresholds_keep_zero_swatch_counts_and_cap_suggestions() {
        let mut req = json!({"filters":{"exactRating":4,"resolution":"uhd","date":"today",
            "excludedColors":["#AABBCC"], "shape":"square","camera":"cam"},
            "palette":["#aabbcc","grayscale"]});
        let colors = probe_filters(&req, |_, f, _| values(&f["excludedColors"]).len());
        assert_eq!(colors, vec![("#aabbcc".into(),0), ("grayscale".into(),1)]);
        req.as_object_mut().unwrap().remove("palette");
        let hits = probe_filters(&req, |_, f, _| {
            if f["minRating"] == 3 { 2 }
            else if f["resolution"] == "hd" { 5 }
            else if f["date"] == "week7" { 0 }
            else { 10 }
        });
        assert_eq!(hits.len(), 5);
        assert_eq!(hits[0], ("relax.res.hd".to_owned(), 5));
        assert_eq!(hits[1], ("relax.exact_rating.3".to_owned(), 2));
        assert_eq!(hits[2], ("drop.exact_rating".to_owned(), 10));
        assert!(hits.iter().all(|h| h.1 > 0));
        assert_eq!(probe_filters(&json!({"filters":{"excludedColors":["red"]}}), |_,_,_| 1),
                   vec![("drop.excl_colors".to_owned(),1)]);
    }
}
