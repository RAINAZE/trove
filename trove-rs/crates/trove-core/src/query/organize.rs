//! The trigger and the interactive preview both use this read-only planner.
//! Resolve mutually exclusive actions against one snapshot, before writing anything.
use super::{compile_conditions, CompiledConditions, EvalContext, ItemWithSparse, Library};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Rule {
    extensions: Vec<String>,
    min_width: u32,
    min_star: u8,
    max_size: f64,
    conditions: Option<String>,
    folder: Option<String>,
    removals: Vec<String>,
    tags: Vec<String>,
    star: Option<u8>,
    flag: Option<u8>,
    blocked: bool,
}

impl Rule {
    fn compile(&self, ctx: &EvalContext<'_>) -> Result<CompiledConditions, String> {
        let mut groups: Vec<Value> = match &self.conditions {
            None => Vec::new(),
            Some(raw) => {
                let parsed: Value = serde_json::from_str(raw).map_err(|e| e.to_string())?;
                trove_conditions::validate_conditions(&parsed)?;
                parsed.as_array().ok_or("invalid conditions")?.clone()
            }
        };
        let mut filters = Vec::new();
        if self.min_width > 0 {
            filters.push(json!({"property":"width","method":">=","value":[self.min_width,0]}));
        }
        if self.min_star > 0 {
            filters.push(json!({"property":"rating","method":"contain","value":self.min_star.to_string()}));
        }
        if self.max_size > 0.0 {
            filters.push(json!({"property":"fileSize","method":"<=","value":[self.max_size,0],"unit":"mb"}));
        }
        if !filters.is_empty() {
            groups.push(json!({"match":"AND","rules":filters}));
        }
        if !self.extensions.is_empty() {
            let types: Vec<_> = self.extensions.iter().map(|ext| {
                json!({"property":"type","method":"equal","value":ext})
            }).collect();
            groups.push(json!({"match":"OR","rules":types}));
        }
        Ok(compile_conditions(&Value::Array(groups), ctx))
    }

    fn conflicts(&self, other: &Self) -> bool {
        !other.blocked && (
            matches!((self.star, other.star), (Some(a), Some(b)) if a != b)
            || matches!((self.flag, other.flag), (Some(a), Some(b)) if a != b)
            || self.folder.as_ref().is_some_and(|f| other.removals.contains(f))
            || other.folder.as_ref().is_some_and(|f| self.removals.contains(f))
        )
    }
}

#[derive(Deserialize)]
struct Request {
    revision: u64,
    rules: Vec<Rule>,
    ids: Option<Vec<String>>,
    indices: Option<Vec<usize>>,
    hidden: HashSet<String>,
    flags: Option<HashMap<String, u8>>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Diff<'a> {
    id: &'a str,
    name: &'a str,
    tags: Vec<&'a str>,
    folder: Option<&'a str>,
    removals: Vec<&'a str>,
    old_star: Option<u8>,
    old_flag: Option<u8>,
    conflict: bool,
    blocked: bool,
    risky: bool,
    changed: bool,
}

impl Library {
    pub fn plan_rules_json(&self, raw: &str) -> Result<String, String> {
        let request: Request = serde_json::from_str(raw).map_err(|e| e.to_string())?;
        if request.revision != self.rev {
            return Err("selection_changed".into());
        }
        let ctx = EvalContext {
            folder_names: &self.folder_names,
            tag_synonyms: Some(&self.tag_synonyms),
            tag_parents: Some(&self.tag_parents),
        };
        let predicates = request.rules.iter().map(|rule| rule.compile(&ctx))
            .collect::<Result<Vec<_>, _>>()?;
        let indices = match (request.indices, request.ids) {
            (Some(indices), None) => indices,
            (None, Some(ids)) => ids.iter().filter_map(|id| self.id_to_idx.get(id).copied()).collect(),
            _ => return Err("invalid rule scope".into()),
        };
        let mut plans: Vec<Vec<Diff<'_>>> = request.rules.iter().map(|_| Vec::new()).collect();
        let mut matches = Vec::new();
        for index in indices {
            let rec = self.records.get(index).ok_or("selection_changed")?;
            if rec.folders.iter().any(|id| request.hidden.contains(id)) {
                continue;
            }
            let wrapped = ItemWithSparse { rec, lib: self };
            matches.clear();
            for (i, pred) in predicates.iter().enumerate() {
                if pred.matches_ref(&wrapped) {
                    matches.push(i);
                }
            }
            for &i in &matches {
                let rule = &request.rules[i];
                let tags: Vec<&str> = rule.tags.iter().filter(|tag| {
                    let key = tag.to_lowercase();
                    !rec.tags.iter().any(|v| v.trim().to_lowercase() == key)
                }).map(String::as_str).collect();
                let folder = rule.folder.as_ref().filter(|f| !rec.folders.contains(f)).map(String::as_str);
                let removals: Vec<&str> = rule.removals.iter().filter(|f| rec.folders.contains(f))
                    .map(String::as_str).collect();
                let star = rec.star.unwrap_or(0) as u8;
                let flag = request.flags.as_ref().map_or(rec.triage, |m| *m.get(&rec.id).unwrap_or(&0));
                let old_star = rule.star.filter(|&v| v != star).map(|_| star);
                let old_flag = rule.flag.filter(|&v| v != flag).map(|_| flag);
                let conflict = matches.iter().any(|&j| i != j && rule.conflicts(&request.rules[j]));
                let changed = !tags.is_empty() || folder.is_some() || !removals.is_empty()
                    || old_star.is_some() || old_flag.is_some();
                let risky = conflict || !removals.is_empty()
                    || old_star.is_some_and(|v| v != 0) || old_flag.is_some_and(|v| v != 0);
                plans[i].push(Diff {
                    id: &rec.id, name: &rec.name, tags, folder, removals, old_star, old_flag,
                    conflict, blocked: rule.blocked || rec.is_deleted, risky, changed,
                });
            }
        }
        serde_json::to_string(&plans).map_err(|e| e.to_string())
    }
}
