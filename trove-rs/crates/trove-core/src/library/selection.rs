//! Revision-bound membership pages for the multi-selection inspector.
//! Each membership contains library indices, so inspecting a subset never re-queries each item.

use crate::Library;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};

#[derive(Deserialize)]
struct SelectionRequest {
    revision: u64,
    indices: Vec<u32>,
    hidden: HashSet<String>,
    #[serde(default)]
    ids_only: bool,
    /// Additional user-defined AI restrictions, including *unlocked* vault folders.
    ai_scope: Option<HashSet<String>>,
    /// A checkpoint page contains stable IDs, never positions from an older catalog.
    ai_ids: Option<Vec<String>>,
    #[serde(default)]
    ai_sources: bool,
    explain: Option<String>,
}

#[derive(Serialize)]
struct SemanticCandidate<'a> {
    index: u32,
    id: &'a str,
    size: i64,
    mtime: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    source: Option<SemanticSource<'a>>,
}

#[derive(Serialize)]
struct SemanticSource<'a> {
    ext: &'a str,
    original: Option<std::borrow::Cow<'a, str>>,
    thumb: Option<std::borrow::Cow<'a, str>>,
}

#[derive(Serialize, Default)]
struct TagMembership<'a> {
    display: &'a str,
    members: Vec<u32>,
}

#[derive(Serialize, Default)]
struct SelectionPage<'a> {
    ids: Vec<&'a str>,
    bytes: i64,
    unknown_sizes: usize,
    stars: [Vec<u32>; 6],
    tags: HashMap<String, TagMembership<'a>>,
    folders: HashMap<&'a str, Vec<u32>>,
}

fn include_once(indices: &mut Vec<u32>, idx: u32) {
    if indices.last() != Some(&idx) {
        indices.push(idx);
    }
}

impl Library {
    pub fn selection_page_json(&self, request: &str) -> Result<String, String> {
        let request: SelectionRequest = serde_json::from_str(request).map_err(|e| e.to_string())?;
        if request.revision != self.rev {
            return Err("selection_changed".into());
        }
        if request.ai_ids.is_some()
            && (!request.indices.is_empty()
                || request.ai_scope.is_none()
                || request.explain.is_some())
        {
            return Err("selection_changed".into());
        }
        if let Some(query) = request.explain {
            let [index] = request.indices.as_slice() else {
                return Err("selection_changed".into());
            };
            let item = self
                .records
                .get(*index as usize)
                .ok_or("selection_changed")?;
            if item.is_deleted || item.folders.iter().any(|id| request.hidden.contains(id)) {
                return Err("selection_hidden".into());
            }
            return serde_json::to_string(&crate::query::explanation::fields(self, item, &query))
                .map_err(|e| e.to_string());
        }
        if let Some(blocked) = request.ai_scope {
            let indices = if let Some(ids) = request.ai_ids {
                let mut seen = HashSet::with_capacity(ids.len());
                let mut resolved = Vec::with_capacity(ids.len());
                for id in ids {
                    let Some(&idx) = self.id_to_idx.get(&id) else {
                        continue;
                    };
                    if !seen.insert(idx) {
                        continue;
                    }
                    let item = self.records.get(idx).ok_or("selection_changed")?;
                    if item.id != id {
                        return Err("selection_changed".into());
                    }
                    if !item.is_missing() {
                        resolved.push(u32::try_from(idx).map_err(|_| "selection_changed")?);
                    }
                }
                resolved
            } else {
                request.indices
            };
            let mut candidates = Vec::with_capacity(indices.len());
            for index in indices {
                let item = self
                    .records
                    .get(index as usize)
                    .ok_or("selection_changed")?;
                if item.is_deleted
                    || item.no_ai_index()
                    || item
                        .folders
                        .iter()
                        .any(|id| blocked.contains(id) || request.hidden.contains(id))
                {
                    continue;
                }
                candidates.push(SemanticCandidate {
                    index,
                    id: &item.id,
                    size: item.size.unwrap_or(0),
                    mtime: item.thumb_mtime_ns,
                    source: request.ai_sources.then(|| SemanticSource {
                        ext: item.ext.as_str(),
                        original: item.original.as_deref().map(|p| p.to_string_lossy()),
                        thumb: item.thumb.as_deref().map(|p| p.to_string_lossy()),
                    }),
                });
            }
            return serde_json::to_string(&candidates).map_err(|e| e.to_string());
        }
        let mut page = SelectionPage {
            ids: Vec::with_capacity(request.indices.len()),
            ..SelectionPage::default()
        };
        for idx in request.indices {
            let item = self.records.get(idx as usize).ok_or("selection_changed")?;
            if item.folders.iter().any(|id| request.hidden.contains(id)) {
                return Err("selection_hidden".into());
            }
            page.ids.push(&item.id);
            if request.ids_only {
                continue;
            }
            if let Some(bytes) = item.size {
                page.bytes += bytes;
            } else {
                page.unknown_sizes += 1;
            }
            page.stars[item.star.unwrap_or(0) as usize].push(idx);
            for tag in &item.tags {
                let tag = tag.trim();
                if !tag.is_empty() {
                    let entry =
                        page.tags
                            .entry(tag.to_lowercase())
                            .or_insert_with(|| TagMembership {
                                display: tag,
                                members: Vec::new(),
                            });
                    include_once(&mut entry.members, idx);
                }
            }
            for folder in &item.folders {
                include_once(page.folders.entry(folder).or_default(), idx);
            }
        }
        serde_json::to_string(&page).map_err(|e| e.to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{ItemRecord, LibraryMode};
    use serde_json::{json, Value};

    #[test]
    fn checkpoint_ids_resolve_in_request_order_without_exposing_restricted_sources() {
        let mut lib =
            Library::empty_shell("/tmp/semantic-resume".into(), LibraryMode::ManagedV1, None);
        for id in [
            "first", "vault", "hidden", "blocked", "deleted", "missing", "last",
        ] {
            let mut item = ItemRecord::placeholder();
            item.id = id.into();
            item.ext = crate::record::InternedStr::intern("png");
            item.ext_lower = crate::record::InternedStr::intern_lower("png");
            if id != "missing" {
                item.original = Some(format!("/tmp/{id}.png").into());
            }
            if id == "blocked" {
                item.privacy_flags = crate::record::PRIVACY_NO_AI_INDEX;
            }
            item.folders = vec![id.into()];
            item.is_deleted = id == "deleted";
            item.size = Some(42);
            item.thumb_mtime_ns = 101;
            lib.id_to_idx.insert(item.id.clone(), lib.records.len());
            lib.records.push(item);
        }
        let mut request = json!({
            "revision": lib.rev, "indices": [], "hidden": ["hidden"], "ai_scope": ["vault"],
            "ai_ids": ["last", "unknown", "deleted", "hidden", "vault", "missing", "blocked", "first", "last"]
        });
        let read = |input: &Value| {
            lib.selection_page_json(&input.to_string())
                .map(|s| serde_json::from_str::<Value>(&s).unwrap())
        };
        assert_eq!(
            read(&request).unwrap(),
            json!([
                {"index":6,"id":"last","size":42,"mtime":101},
                {"index":0,"id":"first","size":42,"mtime":101}
            ])
        );
        request["ai_sources"] = json!(true);
        let jobs = read(&request).unwrap();
        assert_eq!(jobs.as_array().unwrap().len(), 2);
        assert_eq!(jobs[0]["source"]["original"], "/tmp/last.png");
        assert_eq!(jobs[1]["source"]["original"], "/tmp/first.png");
        request["indices"] = json!([0]);
        assert_eq!(read(&request).unwrap_err(), "selection_changed");
        request["indices"] = json!([]);
        request["ai_ids"] = json!([]);
        assert_eq!(read(&request).unwrap(), json!([]));
        request["revision"] = json!(lib.rev + 1);
        assert_eq!(read(&request).unwrap_err(), "selection_changed");
        request["revision"] = json!(lib.rev);
        request["ai_scope"] = Value::Null;
        assert_eq!(read(&request).unwrap_err(), "selection_changed");
    }

    #[test]
    fn semantic_selection_skips_restricted_items_and_uses_search_fields() {
        let mut lib = Library::empty_shell(
            "/tmp/semantic-selection".into(),
            LibraryMode::ManagedV1,
            None,
        );
        for id in ["visible", "vault", "private", "hidden", "deleted"] {
            let mut item = ItemRecord::placeholder();
            item.id = id.into();
            item.name = "Sky".into();
            item.people = vec!["Alice".into()];
            item.tags = vec!["Red".into()];
            item.folders = vec![id.into()];
            item.privacy_flags = if id == "private" {
                crate::record::PRIVACY_NO_AI_INDEX
            } else {
                0
            };
            item.is_deleted = id == "deleted";
            item.size = Some(25);
            item.thumb_mtime_ns = 99;
            item.original = Some(format!("/tmp/{id}").into());
            item.order_pos = lib.records.len();
            lib.records.push(item);
        }
        lib.ocr_by_idx.insert_idx(0, "海边".to_string());
        let mut input = json!({"revision":lib.rev, "indices":[4,3,2,1,0], "hidden":["hidden"], "ai_scope":["vault"]});
        let page: Value =
            serde_json::from_str(&lib.selection_page_json(&input.to_string()).unwrap()).unwrap();
        assert_eq!(
            page,
            json!([{"index":0,"id":"visible","size":25,"mtime":99}])
        );
        input["ai_sources"] = json!(true);
        let jobs: Value =
            serde_json::from_str(&lib.selection_page_json(&input.to_string()).unwrap()).unwrap();
        assert_eq!(jobs[0]["source"]["original"], "/tmp/visible");
        assert_eq!(jobs.as_array().unwrap().len(), 1);
        input = json!({"revision":lib.rev, "indices":[0], "hidden":["hidden"], "explain":"sky 海边 tag:red person:Alice -tag:blue"});
        let fields: Value =
            serde_json::from_str(&lib.selection_page_json(&input.to_string()).unwrap()).unwrap();
        assert_eq!(fields, json!(["name", "ocr", "tag", "person"]));
        input["explain"] = json!("red -person:Bob");
        let positive: Value =
            serde_json::from_str(&lib.selection_page_json(&input.to_string()).unwrap()).unwrap();
        assert_eq!(positive, json!(["tag"]));
        input["indices"] = json!([3]);
        assert_eq!(
            lib.selection_page_json(&input.to_string()).unwrap_err(),
            "selection_hidden"
        );
    }

    #[test]
    fn selection_page_includes_rare_values_and_refuses_stale_or_hidden_items() {
        let mut lib =
            Library::empty_shell("/tmp/selection-test".into(), LibraryMode::ManagedV1, None);
        for idx in 0..420 {
            let mut rec = ItemRecord::placeholder();
            rec.id = idx.to_string();
            rec.size = Some(100);
            rec.tags = vec!["All".into(), "all".into(), format!("tag{}", idx % 47)];
            if idx == 419 {
                rec.star = Some(5).into();
                rec.folders = vec!["A".into(), "A".into()];
            }
            lib.records.push(rec);
        }
        let mut input =
            json!({"revision":lib.rev, "indices":(0..420).collect::<Vec<_>>(), "hidden":[]});
        let data = lib.selection_page_json(&input.to_string()).unwrap();
        let page: Value = serde_json::from_str(&data).unwrap();
        assert_eq!(page["stars"][5], json!([419]));
        assert_eq!(page["stars"][0].as_array().unwrap().len(), 419);
        assert_eq!(page["folders"]["A"], json!([419]));
        assert_eq!(page["tags"].as_object().unwrap().len(), 48);
        assert_eq!(
            page["tags"]["all"]["members"].as_array().unwrap().len(),
            420
        );
        assert_eq!(page["bytes"], 42_000);
        input["indices"] = json!([419, 7, 2, 111]);
        input["ids_only"] = json!(true);
        let data = lib.selection_page_json(&input.to_string()).unwrap();
        let ids: Value = serde_json::from_str(&data).unwrap();
        assert_eq!(ids["ids"], json!(["419", "7", "2", "111"]));
        assert_eq!(ids["tags"], json!({}));
        assert_eq!(ids["folders"], json!({}));
        for ids_only in [false, true] {
            input["ids_only"] = json!(ids_only);
            input["hidden"] = json!(["A"]);
            assert_eq!(
                lib.selection_page_json(&input.to_string()).unwrap_err(),
                "selection_hidden"
            );
            input["hidden"] = json!([]);
            input["revision"] = json!(lib.rev + 1);
            assert_eq!(
                lib.selection_page_json(&input.to_string()).unwrap_err(),
                "selection_changed"
            );
            input["revision"] = json!(lib.rev);
        }
    }
    #[test]
    fn rule_diff_matches_manual_and_auto_with_exclusions_and_conflicts() {
        let mut lib = Library::empty_shell("/tmp/rule-test".into(), LibraryMode::ManagedV1, None);
        for idx in 0..5 {
            let mut rec = ItemRecord::placeholder();
            rec.id = idx.to_string();
            rec.set_name_and_lower(format!("sample {idx}"));
            rec.star = Some(idx + 1).into();
            rec.tags = if idx == 3 {
                vec!["Seen".into()]
            } else {
                vec![]
            };
            rec.triage = if idx == 4 { 2 } else { 0 };
            lib.id_to_idx.insert(rec.id.clone(), idx as usize);
            lib.records.push(rec);
        }
        let conditions = json!([{"match":"OR","boolean":"FALSE","rules":[
            {"property":"name","method":"contain","value":"2"},
            {"property":"name","method":"contain","value":"absent"}
        ]}]);
        let mut rule = json!({"minWidth":0,"minStar":2,"maxSize":0.0,"extensions":[],
            "conditions":conditions.to_string(), "tags":["seen"],"removals":[],"flag":1,"blocked":false});
        let mut input =
            json!({"revision":lib.rev,"indices":[0,1,2,3,4],"rules":[rule],"hidden":[]});
        let manual = lib.plan_rules_json(&input.to_string()).unwrap();
        input["indices"] = Value::Null;
        input["ids"] = json!(["0", "1", "2", "3", "4"]);
        assert_eq!(lib.plan_rules_json(&input.to_string()).unwrap(), manual);
        let result: Value = serde_json::from_str(&manual).unwrap();
        let rows = result[0].as_array().unwrap();
        assert_eq!(rows.len(), 3);
        assert_eq!(rows[0]["id"], "1");
        assert_eq!(rows[0]["risky"], false);
        assert_eq!(rows[1]["id"], "3");
        assert_eq!(rows[1]["tags"], json!([]));
        assert_eq!(rows[2]["oldFlag"], 2);
        assert_eq!(rows[2]["risky"], true);
        rule["flag"] = json!(2);
        input["rules"].as_array_mut().unwrap().push(rule);
        let result: Value =
            serde_json::from_str(&lib.plan_rules_json(&input.to_string()).unwrap()).unwrap();
        assert_eq!(result[0][0]["conflict"], true);
        assert_eq!(result[1][0]["conflict"], true);
    }
}
