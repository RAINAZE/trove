//! Turn editable search chips into persistable Smart Folder conditions.
//! The UI resolves folder names using the current library and reports skipped terms.

use super::{append_and, filter_groups, group, rating, rule, text, values};
use serde_json::{json, Value};

fn chip_rule(t: &Value) -> Option<(Value, bool)> {
    let field = t["field"].as_str()?;
    let value = text(&t["value"])?;
    let op = match t["op"].as_str()? {
        ":" | "!=" => "=",
        other => other,
    };
    let mut negate = t["negative"] == true;
    let lower = value.to_lowercase();
    let r = match field {
        "#" | "tag" => rule("tags", "union", [value]),
        "@" | "person" => rule("person", "union", [value]),
        "folder" => rule("folders", "union", [text(&t["folderId"])?]),
        "ext" | "type" => rule("type", "equal", lower),
        "cam" | "camera" => rule("camera", "contain", value),
        "lens" => rule("lens", "contain", value),
        "star" | "rating" => {
            let n: i64 = value.parse().ok()?;
            if !(0..=5).contains(&n) {
                return None;
            }
            // Rating is an enum. "contain" is >=, and "none" is exactly zero.
            match op {
                "=" => rating("equal", n),
                ">" | ">=" | "<" | "<=" => {
                    negate ^= matches!(op, "<" | "<=");
                    let minimum = n + i64::from(matches!(op, ">" | "<="));
                    rule("rating", "contain", minimum.to_string())
                }
                _ => return None,
            }
        }
        "iso" | "revs" | "rev" | "revisions" | "sharp" | "sharpness" | "aesthetic" | "blur" => {
            let property = match field {
                "iso" => "iso",
                "sharp" | "sharpness" => "sharpScore",
                "aesthetic" => "aestheticScore",
                "blur" => "blurScore",
                _ => "revisionCount",
            };
            let n: f64 = value.parse().ok()?;
            if !n.is_finite() {
                return None;
            }
            rule(property, op, [n, 0.0])
        }
        "c2pa" => rule("c2paSource", "equal", lower),
        "link" => rule("linkKind", "union", [lower]),
        "has" => match lower.as_str() {
            "prompt" => rule("prompt", "not-empty", Value::Null),
            "audio" => rule("hasAudio", "equal", "true"),
            "gps" => rule("hasGps", "equal", "true"),
            "links" => rule("linkKind", "not-empty", Value::Null),
            "revisions" => rule("revisionCount", ">=", [1, 0]),
            "c2pa" => rule("c2paSource", "unequal", "none"),
            _ => return None,
        },
        "is" => match lower.as_str() {
            "hdr" => rule("traits", "intersection", ["hdr"]),
            "raw" => rule("traits", "intersection", ["camera_raw"]),
            "blur" => rule("blurScore", ">=", [0.5, 0.0]),
            _ => return None,
        },
        "btime" | "created" | "date" | "mtime" | "modified" => {
            let property = if matches!(field, "mtime" | "modified") { "mtime" } else { "btime" };
            let days = match lower.as_str() {
                "today" | "今天" => 1,
                "yesterday" | "昨天" => 2,
                "thisweek" | "本周" | "last7d" | "最近7天" => 7,
                "thismonth" | "本月" | "last30d" | "最近30天" => 30,
                "thisyear" | "今年" => 365,
                _ => return None,
            };
            rule(property, "within", [days])
        }
        "style" => rule("vlmStyle", "contain", value),
        "lighting" => rule("vlmLighting", "contain", value),
        "mood" => rule("vlmMood", "contain", value),
        "caption" => rule("vlmCaption", "contain", value),
        "" if negate => rule("name", "contain", value),
        _ => return None,
    };
    Some((r, negate))
}

pub fn smart_folder(fields: &Value) -> Value {
    let mut groups = filter_groups(fields);
    let mut required = Vec::new();
    let mut excluded = Vec::new();
    let mut skipped = Vec::new();
    for chip in values(&fields["tokens"]) {
        if chip["field"] == "vlm" {
            if let Some(value) = text(&chip["value"]) {
                let rules = ["vlmCaption", "vlmStyle", "vlmLighting", "vlmMood"]
                    .into_iter().map(|p| rule(p, "contain", value)).collect();
                group(&mut groups, "OR", rules, chip["negative"] == true);
                continue;
            }
        }
        match chip_rule(chip) {
            Some((r, neg)) if crate::validate_rule(&r).is_ok() => {
                if neg { excluded.push(r) } else { required.push(r) }
            }
            _ => skipped.push(&chip["raw"]),
        }
    }
    append_and(&mut groups, required);
    // NOT (a OR b) preserves independent negations, including numeric predicates.
    for chunk in excluded.chunks(crate::MAX_RULES) {
        group(&mut groups, "OR", chunk.to_vec(), true);
    }
    json!({"groups":groups, "skipped":skipped})
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn search_chips_use_the_condition_schema_and_report_unrepresentable_values() {
        let result = smart_folder(&json!({"tokens":[
            {"field":"star","op":">=","value":"4"},
            {"field":"sharp","op":">","value":"0.7"},
            {"field":"has","op":":","value":"links"},
            {"field":"style","op":":","value":"Bauhaus"},
            {"field":"folder","op":":","value":"旅行","folderId":"F0"},
            {"field":"tag","op":"!=","value":"draft","negative":true},
            {"field":"iso","op":">=","value":"800","negative":true},
            {"field":"star","op":"<","value":"5"},
            {"field":"star","op":":","value":"bad","raw":"star:bad"},
            {"field":"folder","op":":","value":"gone","raw":"folder:gone"},
            {"field":"","op":"","value":"hello","raw":"hello"}
        ]}));
        let groups = &result["groups"];
        crate::validate_conditions(groups).unwrap();
        assert_eq!(groups[0]["rules"][0], rating("contain", 4));
        assert_eq!(groups[0]["rules"][1]["property"], "sharpScore");
        assert_eq!(groups[0]["rules"][4]["value"], json!(["F0"]));
        assert_eq!(groups[1]["boolean"], "FALSE");
        assert_eq!(groups[1]["match"], "OR");
        assert_eq!(groups[1]["rules"][2], rating("contain",5));
        assert_eq!(result["skipped"], json!(["star:bad","folder:gone","hello"]));
    }
}
