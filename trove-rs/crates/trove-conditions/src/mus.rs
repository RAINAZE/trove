//! Pure-Rust Neuro-Symbolic Static Contradiction Detector + `<1 ms` Leave-One-Out
//! Minimal Unsatisfiable Subset (MUS) Counterfactual Relaxation Engine.
//!
//! Zero external SMT dependencies:
//! 1. Static interval intersection (unit-normalized), enum/set domain conflict detection,
//!    and deterministic cross-property domain axioms (`sharpScore`/`blurScore`, `domain` vs
//!    visual/audio/3D properties, `resolutionTier` vs pixel bounds, `shape` vs `aspectRatio`).
//! 2. Deletion-based MUS extraction + leave-one-out recovery + exact quantile/binary numeric
//!    threshold counterfactual relaxation backed by `count_only` fast path (`< 1 ms`).

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::time::Instant;

use crate::schema::{method_label_en, prop_label_en};
use crate::spec::{canon_prop, method_label, prop_def, PropKind};
use crate::validate::{conditions_roots, describe_conditions};

/// A deterministic statically proven contradiction between 1 or 2 conjunctive rules.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StaticConflict {
    pub kind: String,
    pub rule_indices: Vec<usize>,
    pub properties: Vec<String>,
    pub message_zh: String,
    pub message_en: String,
}

/// An actionable counterfactual relaxation suggestion with exact recovered item count.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RelaxationSuggestion {
    /// `"relax_threshold"` | `"drop_rule"` | `"drop_pair"`
    pub kind: String,
    pub rule_indices: Vec<usize>,
    pub property: String,
    pub in_mus: bool,
    pub recovered_count: usize,
    pub original_rule: Value,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub suggested_rule: Option<Value>,
    pub relaxed_conditions: Value,
    pub label_zh: String,
    pub label_en: String,
}

/// Complete neuro-symbolic diagnosis & counterfactual relaxation report.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MusDiagnosis {
    pub total_matched: usize,
    pub is_zero_hit: bool,
    pub rule_count: usize,
    pub static_conflicts: Vec<StaticConflict>,
    pub mus_rule_indices: Vec<usize>,
    pub suggestions: Vec<RelaxationSuggestion>,
    pub elapsed_us: u64,
}

#[derive(Debug, Clone)]
struct AtomicRuleRef {
    flat_idx: usize,
    group_idx: usize,
    rule_idx: usize,
    property: String,
    method: String,
    rule: Value,
}

/// Extract top-level conjunctive atomic rules (`group.match == "AND"` and `group.boolean != "FALSE"`).
fn extract_conjunctive_rules(conditions: &Value) -> Vec<AtomicRuleRef> {
    let mut out = Vec::new();
    for (g_idx, grp) in conditions_roots(conditions).iter().enumerate() {
        let Some(obj) = grp.as_object() else {
            continue;
        };
        if obj.get("boolean").and_then(|v| v.as_str()) == Some("FALSE") {
            continue;
        }
        let Some(rules) = obj.get("rules").and_then(|v| v.as_array()) else {
            continue;
        };
        let is_and = obj.get("match").and_then(|v| v.as_str()) != Some("OR") || rules.len() == 1;
        if !is_and {
            continue;
        }
        for (r_idx, r) in rules.iter().enumerate() {
            if r.get("rules").is_some() {
                continue; // skip nested compound group for atomic extraction
            }
            let Some(raw_prop) = r.get("property").and_then(|v| v.as_str()) else {
                continue;
            };
            let prop = canon_prop(raw_prop).to_string();
            let method = r
                .get("method")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let flat_idx = out.len();
            out.push(AtomicRuleRef {
                flat_idx,
                group_idx: g_idx,
                rule_idx: r_idx,
                property: prop,
                method,
                rule: r.clone(),
            });
        }
    }
    out
}

/// Convert a rule's numeric value(s) into canonical base units (bytes for `fileSize`, seconds for
/// `duration`, kbps for `videoBitrate`, raw float otherwise).
pub fn rule_numeric_unit_scale(prop: &str, unit: Option<&str>) -> f64 {
    let u = unit.unwrap_or("").trim().to_ascii_lowercase();
    match prop {
        "fileSize" => match u.as_str() {
            "kb" => 1024.0,
            "gb" => 1024.0 * 1024.0 * 1024.0,
            "" | "mb" => 1024.0 * 1024.0,
            _ => 1.0,
        },
        "duration" => match u.as_str() {
            "m" => 60.0,
            "h" => 3600.0,
            _ => 1.0,
        },
        "videoBitrate" => match u.as_str() {
            "kbps" => 1.0,
            "" | "mbps" => 1000.0,
            _ => 1.0,
        },
        _ => 1.0,
    }
}

fn extract_rule_numbers(rule: &Value) -> Option<(f64, Option<f64>)> {
    let v = rule.get("value")?;
    if let Some(n) = v.as_f64() {
        return n.is_finite().then_some((n, None));
    }
    let arr = v.as_array()?;
    let n0 = arr.first()?.as_f64()?;
    if !n0.is_finite() {
        return None;
    }
    let n1 = arr.get(1).and_then(|x| x.as_f64()).filter(|x| x.is_finite());
    Some((n0, n1))
}

#[derive(Debug, Clone, Copy)]
struct IntervalState {
    lo: f64,
    lo_inc: bool,
    lo_src: Option<usize>,
    hi: f64,
    hi_inc: bool,
    hi_src: Option<usize>,
}

impl Default for IntervalState {
    fn default() -> Self {
        Self {
            lo: f64::NEG_INFINITY,
            lo_inc: true,
            lo_src: None,
            hi: f64::INFINITY,
            hi_inc: true,
            hi_src: None,
        }
    }
}

impl IntervalState {
    fn intersect_lo(&mut self, val: f64, inc: bool, src: usize) {
        if val > self.lo || ((val - self.lo).abs() <= 1e-12 && !inc && self.lo_inc) {
            self.lo = val;
            self.lo_inc = inc;
            self.lo_src = Some(src);
        }
    }

    fn intersect_hi(&mut self, val: f64, inc: bool, src: usize) {
        if val < self.hi || ((val - self.hi).abs() <= 1e-12 && !inc && self.hi_inc) {
            self.hi = val;
            self.hi_inc = inc;
            self.hi_src = Some(src);
        }
    }

    fn is_empty(&self) -> bool {
        if self.lo > self.hi + 1e-12 {
            return true;
        }
        if (self.lo - self.hi).abs() <= 1e-12 && (!self.lo_inc || !self.hi_inc) {
            return true;
        }
        false
    }
}

/// Detect deterministic static contradictions across conjunctive condition rules (`< 0.02 ms`).
pub fn detect_static_contradictions(conditions: &Value) -> Vec<StaticConflict> {
    let rules = extract_conjunctive_rules(conditions);
    if rules.is_empty() {
        return Vec::new();
    }
    let mut conflicts: Vec<StaticConflict> = Vec::new();
    let mut intervals: HashMap<String, IntervalState> = HashMap::new();

    // Per-property equality / inequality / empty tracking
    let mut eq_vals: HashMap<String, Vec<(String, usize)>> = HashMap::new();
    let mut neq_vals: HashMap<String, Vec<(String, usize)>> = HashMap::new();
    let mut empty_rule: HashMap<String, usize> = HashMap::new();
    let mut non_empty_rule: HashMap<String, usize> = HashMap::new();
    let mut contain_vals: HashMap<String, Vec<(String, usize)>> = HashMap::new();
    let mut uncontain_vals: HashMap<String, Vec<(String, usize)>> = HashMap::new();
    let mut set_req_vals: HashMap<String, Vec<(String, usize)>> = HashMap::new();
    let mut set_forbid_vals: HashMap<String, Vec<(String, usize)>> = HashMap::new();
    let mut font_act: Option<usize> = None;
    let mut font_deact: Option<usize> = None;

    for r in &rules {
        let Some(def) = prop_def(&r.property) else {
            continue;
        };
        let prop = &r.property;
        let m = r.method.as_str();

        // 1. Numeric / Date interval tracking
        if matches!(def.kind, PropKind::Number | PropKind::Date) {
            if let Some((v0, v1)) = extract_rule_numbers(&r.rule) {
                let scale = rule_numeric_unit_scale(
                    prop,
                    r.rule.get("unit").and_then(|u| u.as_str()),
                );
                let a = v0 * scale;
                let st = intervals.entry(prop.clone()).or_default();
                match m {
                    "=" | "on" => {
                        st.intersect_lo(a, true, r.flat_idx);
                        st.intersect_hi(a, true, r.flat_idx);
                    }
                    ">=" | "after" => st.intersect_lo(a, true, r.flat_idx),
                    ">" => st.intersect_lo(a, false, r.flat_idx),
                    "<=" | "before" => st.intersect_hi(a, true, r.flat_idx),
                    "<" => st.intersect_hi(a, false, r.flat_idx),
                    "between" => {
                        if let Some(b_raw) = v1 {
                            let b = b_raw * scale;
                            let (lo, hi) = if a <= b { (a, b) } else { (b, a) };
                            st.intersect_lo(lo, true, r.flat_idx);
                            st.intersect_hi(hi, true, r.flat_idx);
                        }
                    }
                    _ => {}
                }
            }
        }

        // 2. Enum / String / Set logical tracking
        match m {
            "equal" => {
                if let Some(s) = r.rule.get("value").and_then(|v| v.as_str()) {
                    let norm = s.trim().to_ascii_lowercase();
                    eq_vals
                        .entry(prop.clone())
                        .or_default()
                        .push((norm.clone(), r.flat_idx));
                    if !norm.is_empty() {
                        non_empty_rule.entry(prop.clone()).or_insert(r.flat_idx);
                    }
                }
            }
            "unequal" => {
                if let Some(s) = r.rule.get("value").and_then(|v| v.as_str()) {
                    neq_vals
                        .entry(prop.clone())
                        .or_default()
                        .push((s.trim().to_ascii_lowercase(), r.flat_idx));
                }
            }
            "empty" => {
                empty_rule.entry(prop.clone()).or_insert(r.flat_idx);
            }
            "not-empty" => {
                non_empty_rule.entry(prop.clone()).or_insert(r.flat_idx);
            }
            "contain" | "startWith" | "endWith" => {
                if let Some(s) = r.rule.get("value").and_then(|v| v.as_str()) {
                    let norm = s.trim().to_ascii_lowercase();
                    if !norm.is_empty() {
                        non_empty_rule.entry(prop.clone()).or_insert(r.flat_idx);
                        if m == "contain" {
                            contain_vals
                                .entry(prop.clone())
                                .or_default()
                                .push((norm, r.flat_idx));
                        }
                    }
                }
            }
            "uncontain" => {
                if let Some(s) = r.rule.get("value").and_then(|v| v.as_str()) {
                    let norm = s.trim().to_ascii_lowercase();
                    if !norm.is_empty() {
                        uncontain_vals
                            .entry(prop.clone())
                            .or_default()
                            .push((norm, r.flat_idx));
                    }
                }
            }
            "intersection" | "union" => {
                if let Some(arr) = r.rule.get("value").and_then(|v| v.as_array()) {
                    let items: Vec<String> = arr
                        .iter()
                        .filter_map(|x| x.as_str())
                        .map(|s| s.trim().to_ascii_lowercase())
                        .filter(|s| !s.is_empty())
                        .collect();
                    if !items.is_empty() {
                        non_empty_rule.entry(prop.clone()).or_insert(r.flat_idx);
                        if m == "intersection" {
                            for it in items {
                                set_req_vals
                                    .entry(prop.clone())
                                    .or_default()
                                    .push((it, r.flat_idx));
                            }
                        }
                    }
                }
            }
            "identity" => {
                if let Some(arr) = r.rule.get("value").and_then(|v| v.as_array()) {
                    for x in arr.iter().filter_map(|x| x.as_str()) {
                        let norm = x.trim().to_ascii_lowercase();
                        if !norm.is_empty() {
                            set_forbid_vals
                                .entry(prop.clone())
                                .or_default()
                                .push((norm, r.flat_idx));
                        }
                    }
                }
            }
            "activate" if prop == "fontActivated" => font_act = Some(r.flat_idx),
            "deactivate" if prop == "fontActivated" => font_deact = Some(r.flat_idx),
            _ => {}
        }
    }

    // Emit numeric interval contradictions
    let mut int_props: Vec<&String> = intervals.keys().collect();
    int_props.sort();
    for prop in int_props {
        let st = intervals[prop];
        if st.is_empty() {
            let mut idxs = Vec::new();
            if let Some(a) = st.lo_src {
                idxs.push(a);
            }
            if let Some(b) = st.hi_src {
                if !idxs.contains(&b) {
                    idxs.push(b);
                }
            }
            idxs.sort_unstable();
            let zh_lbl = prop_def(prop).map_or(prop.as_str(), |d| d.label);
            let en_lbl = prop_label_en(prop);
            conflicts.push(StaticConflict {
                kind: "numeric_interval_empty".to_string(),
                rule_indices: idxs,
                properties: vec![prop.clone()],
                message_zh: format!("{zh_lbl} 的数值区间互相矛盾（下界高于上界）"),
                message_en: format!("Contradictory numeric interval on {en_lbl} ({prop})"),
            });
        }
    }

    // Emit equal vs equal / equal vs unequal contradictions
    let mut eq_props: Vec<&String> = eq_vals.keys().collect();
    eq_props.sort();
    for prop in eq_props {
        let list = &eq_vals[prop];
        let zh_lbl = prop_def(prop).map_or(prop.as_str(), |d| d.label);
        let en_lbl = prop_label_en(prop);
        for i in 0..list.len() {
            for j in (i + 1)..list.len() {
                if list[i].0 != list[j].0 {
                    conflicts.push(StaticConflict {
                        kind: "enum_conflict".to_string(),
                        rule_indices: vec![list[i].1, list[j].1],
                        properties: vec![prop.clone()],
                        message_zh: format!(
                            "{zh_lbl} 不能同时等于「{}」与「{}」",
                            list[i].0, list[j].0
                        ),
                        message_en: format!(
                            "{en_lbl} cannot equal both '{}' and '{}'",
                            list[i].0, list[j].0
                        ),
                    });
                }
            }
        }
        if let Some(nlist) = neq_vals.get(prop) {
            for (ev, ei) in list {
                for (nv, ni) in nlist {
                    if ev == nv {
                        conflicts.push(StaticConflict {
                            kind: "equal_unequal_conflict".to_string(),
                            rule_indices: vec![*ei, *ni],
                            properties: vec![prop.clone()],
                            message_zh: format!("{zh_lbl} 不能同时等于且不等于「{ev}」"),
                            message_en: format!("{en_lbl} cannot both equal and not equal '{ev}'"),
                        });
                    }
                }
            }
        }
    }

    // Empty vs non-empty contradictions
    let mut emp_props: Vec<&String> = empty_rule.keys().collect();
    emp_props.sort();
    for prop in emp_props {
        if let Some(&ne_idx) = non_empty_rule.get(prop) {
            let e_idx = empty_rule[prop];
            let zh_lbl = prop_def(prop).map_or(prop.as_str(), |d| d.label);
            let en_lbl = prop_label_en(prop);
            conflicts.push(StaticConflict {
                kind: "empty_conflict".to_string(),
                rule_indices: vec![e_idx.min(ne_idx), e_idx.max(ne_idx)],
                properties: vec![prop.clone()],
                message_zh: format!("{zh_lbl} 不能同时要求「为空」与「有内容」"),
                message_en: format!("{en_lbl} cannot be both empty and non-empty"),
            });
        }
    }

    // Contain vs uncontain & set intersection vs identity
    for (prop, clist) in &contain_vals {
        if let Some(ulist) = uncontain_vals.get(prop) {
            for (cv, ci) in clist {
                for (uv, ui) in ulist {
                    if cv == uv {
                        let zh_lbl = prop_def(prop).map_or(prop.as_str(), |d| d.label);
                        conflicts.push(StaticConflict {
                            kind: "contain_conflict".to_string(),
                            rule_indices: vec![(*ci).min(*ui), (*ci).max(*ui)],
                            properties: vec![prop.clone()],
                            message_zh: format!("{zh_lbl} 不能同时包含且不包含「{cv}」"),
                            message_en: format!("{prop} cannot both contain and exclude '{cv}'"),
                        });
                    }
                }
            }
        }
    }
    for (prop, rlist) in &set_req_vals {
        if let Some(flist) = set_forbid_vals.get(prop) {
            for (rv, ri) in rlist {
                for (fv, fi) in flist {
                    if rv == fv {
                        let zh_lbl = prop_def(prop).map_or(prop.as_str(), |d| d.label);
                        conflicts.push(StaticConflict {
                            kind: "set_conflict".to_string(),
                            rule_indices: vec![(*ri).min(*fi), (*ri).max(*fi)],
                            properties: vec![prop.clone()],
                            message_zh: format!("{zh_lbl} 不能同时要求包含与完全不含「{rv}」"),
                            message_en: format!("{prop} cannot both require and forbid '{rv}'"),
                        });
                    }
                }
            }
        }
    }
    if let (Some(a), Some(d)) = (font_act, font_deact) {
        conflicts.push(StaticConflict {
            kind: "enum_conflict".to_string(),
            rule_indices: vec![a.min(d), a.max(d)],
            properties: vec!["fontActivated".to_string()],
            message_zh: "字体不能同时处于已激活和未激活状态".to_string(),
            message_en: "Font cannot be both activated and deactivated".to_string(),
        });
    }

    // 3. Cross-Property Domain Axioms
    // 3a. sharpScore + blurScore ≈ 1.0 complementarity
    if let (Some(s_int), Some(b_int)) = (intervals.get("sharpScore"), intervals.get("blurScore")) {
        if s_int.lo.is_finite() && b_int.lo.is_finite() && s_int.lo + b_int.lo > 1.05 {
            let mut idxs = Vec::new();
            if let Some(a) = s_int.lo_src {
                idxs.push(a);
            }
            if let Some(b) = b_int.lo_src {
                idxs.push(b);
            }
            idxs.sort_unstable();
            conflicts.push(StaticConflict {
                kind: "axiom_sharp_blur".to_string(),
                rule_indices: idxs,
                properties: vec!["sharpScore".into(), "blurScore".into()],
                message_zh: "清晰度与模糊度互补（之和约为 1），无法同时满足过高的下限".to_string(),
                message_en: "sharpScore and blurScore are complementary (~1.0 sum) and cannot both exceed their lower bounds".to_string(),
            });
        }
        if s_int.hi.is_finite() && b_int.hi.is_finite() && s_int.hi + b_int.hi < 0.95 {
            let mut idxs = Vec::new();
            if let Some(a) = s_int.hi_src {
                idxs.push(a);
            }
            if let Some(b) = b_int.hi_src {
                idxs.push(b);
            }
            idxs.sort_unstable();
            conflicts.push(StaticConflict {
                kind: "axiom_sharp_blur".to_string(),
                rule_indices: idxs,
                properties: vec!["sharpScore".into(), "blurScore".into()],
                message_zh: "清晰度与模糊度互补（之和约为 1），无法同时低于过低上限".to_string(),
                message_en: "sharpScore and blurScore are complementary (~1.0 sum) and cannot both fall below their upper bounds".to_string(),
            });
        }
    }

    // 3b. domain == audio_sound (or type == audio) vs visual/spatial/font constraints
    let audio_idx = eq_vals
        .get("domain")
        .and_then(|v| v.iter().find(|(s, _)| s == "audio_sound").map(|(_, i)| *i))
        .or_else(|| {
            eq_vals
                .get("type")
                .and_then(|v| v.iter().find(|(s, _)| s == "audio").map(|(_, i)| *i))
        });
    if let Some(ai) = audio_idx {
        for r in &rules {
            let visual_clash = matches!(
                r.property.as_str(),
                "resolutionTier" | "fps" | "aspectRatio" | "meshTriangles"
            ) || (matches!(r.property.as_str(), "width" | "height")
                && intervals
                    .get(&r.property)
                    .is_some_and(|st| st.lo > 0.0 || (st.lo == 0.0 && !st.lo_inc)))
                || (r.property == "eyesClosed"
                    && r.method == "equal"
                    && r.rule.get("value").and_then(|v| v.as_str()) == Some("true"));
            if visual_clash {
                let zh_lbl = prop_def(&r.property).map_or(r.property.as_str(), |d| d.label);
                conflicts.push(StaticConflict {
                    kind: "axiom_domain_mismatch".to_string(),
                    rule_indices: vec![ai.min(r.flat_idx), ai.max(r.flat_idx)],
                    properties: vec!["domain".into(), r.property.clone()],
                    message_zh: format!("音频资产不具备视觉/3D 属性「{zh_lbl}」"),
                    message_en: format!("Audio assets cannot satisfy visual/3D constraint '{}'", r.property),
                });
            }
        }
    }

    // 3c. resolutionTier vs width & height pixel upper bounds
    if let Some(res_eqs) = eq_vals.get("resolutionTier") {
        for (tier, r_idx) in res_eqs {
            let min_long: Option<f64> = match tier.as_str() {
                "8k" => Some(7200.0),
                "6k" => Some(5400.0),
                "4k" => Some(3600.0),
                "2k" => Some(2400.0),
                "1080p" => Some(1800.0),
                "720p" => Some(1200.0),
                _ => None,
            };
            if let Some(req_long) = min_long {
                if let (Some(wi), Some(hi)) = (intervals.get("width"), intervals.get("height")) {
                    if wi.hi < req_long && hi.hi < req_long {
                        let mut idxs = vec![*r_idx];
                        if let Some(s) = wi.hi_src {
                            idxs.push(s);
                        }
                        if let Some(s) = hi.hi_src {
                            idxs.push(s);
                        }
                        idxs.sort_unstable();
                        idxs.dedup();
                        conflicts.push(StaticConflict {
                            kind: "axiom_resolution_bounds".to_string(),
                            rule_indices: idxs,
                            properties: vec!["resolutionTier".into(), "width".into(), "height".into()],
                            message_zh: format!(
                                "分辨率档位 {tier} 需要长边 ≥ {req_long:.0}px，与当前宽高上限冲突"
                            ),
                            message_en: format!(
                                "resolutionTier '{tier}' requires max(width, height) >= {req_long:.0}px"
                            ),
                        });
                    }
                }
            } else if tier == "sd" {
                for dim_prop in ["width", "height"] {
                    if let Some(di) = intervals.get(dim_prop) {
                        if di.lo >= 1200.0 {
                            let mut idxs = vec![*r_idx];
                            if let Some(s) = di.lo_src {
                                idxs.push(s);
                            }
                            idxs.sort_unstable();
                            conflicts.push(StaticConflict {
                                kind: "axiom_resolution_bounds".to_string(),
                                rule_indices: idxs,
                                properties: vec!["resolutionTier".into(), dim_prop.into()],
                                message_zh: format!(
                                    "标清 SD 档位长边 < 1200px，与 {dim_prop} 下限冲突"
                                ),
                                message_en: format!(
                                    "resolutionTier 'sd' requires max dimension < 1200px, conflicting with {dim_prop}"
                                ),
                            });
                        }
                    }
                }
            }
        }
    }

    // 3d. shape vs aspectRatio contradiction
    if let (Some(shapes), Some(ratios)) = (eq_vals.get("shape"), eq_vals.get("aspectRatio")) {
        for (sh, si) in shapes {
            for (ar, ai) in ratios {
                let clash = match sh.as_str() {
                    "square" => matches!(ar.as_str(), "16:9" | "9:16" | "2.39:1" | "21:9"),
                    "landscape" | "panoramic-landscape" => {
                        matches!(ar.as_str(), "9:16" | "3:4" | "4:5" | "1:1")
                    }
                    "portrait" | "panoramic-portrait" => {
                        matches!(ar.as_str(), "16:9" | "2.39:1" | "21:9" | "4:3" | "1:1")
                    }
                    _ => false,
                };
                if clash {
                    conflicts.push(StaticConflict {
                        kind: "axiom_shape_ratio".to_string(),
                        rule_indices: vec![(*si).min(*ai), (*si).max(*ai)],
                        properties: vec!["shape".into(), "aspectRatio".into()],
                        message_zh: format!("画面形状「{sh}」与画面比例「{ar}」互相矛盾"),
                        message_en: format!("shape '{sh}' contradicts aspectRatio '{ar}'"),
                    });
                }
            }
        }
    }

    conflicts
}

/// Rebuild `conditions` omitting the specified atomic rule indices (or replacing one rule).
fn rewrite_conditions(
    conditions: &Value,
    atomic_rules: &[AtomicRuleRef],
    drop_set: &HashSet<usize>,
    replace_one: Option<(usize, &Value)>,
) -> Value {
    let is_single_obj = conditions.is_object();
    let roots = conditions_roots(conditions);
    let mut new_groups: Vec<Value> = Vec::with_capacity(roots.len());

    // Map `(group_idx, rule_idx) -> flat_idx`
    let mut coord_to_flat: HashMap<(usize, usize), usize> = HashMap::with_capacity(atomic_rules.len());
    for ar in atomic_rules {
        coord_to_flat.insert((ar.group_idx, ar.rule_idx), ar.flat_idx);
    }

    for (g_idx, grp) in roots.iter().enumerate() {
        let Some(obj) = grp.as_object() else {
            continue;
        };
        let Some(rules) = obj.get("rules").and_then(|v| v.as_array()) else {
            continue;
        };
        let mut kept: Vec<Value> = Vec::with_capacity(rules.len());
        for (r_idx, r) in rules.iter().enumerate() {
            if let Some(&fi) = coord_to_flat.get(&(g_idx, r_idx)) {
                if drop_set.contains(&fi) {
                    continue;
                }
                if let Some((rep_fi, rep_val)) = replace_one {
                    if rep_fi == fi {
                        kept.push(rep_val.clone());
                        continue;
                    }
                }
            }
            kept.push(r.clone());
        }
        if !kept.is_empty() {
            let mut new_obj = obj.clone();
            new_obj.insert("rules".to_string(), Value::Array(kept));
            new_groups.push(Value::Object(new_obj));
        }
    }

    if is_single_obj && new_groups.len() == 1 {
        new_groups.into_iter().next().unwrap()
    } else {
        Value::Array(new_groups)
    }
}

/// Format a relaxed numeric value cleanly (2 decimals for `[0, 1]` scores, integer when large).
fn round_clean_number(prop: &str, v: f64) -> f64 {
    if matches!(prop, "aestheticScore" | "sharpScore" | "blurScore" | "aperture" | "cfgScale")
        || v.abs() < 10.0
    {
        (v * 100.0).round() / 100.0
    } else if v.abs() < 100.0 {
        (v * 10.0).round() / 10.0
    } else {
        v.round()
    }
}

fn format_num_short(v: f64) -> String {
    if (v - v.round()).abs() < 1e-6 {
        format!("{}", v.round() as i64)
    } else {
        let s = format!("{v:.2}");
        s.trim_end_matches('0').trim_end_matches('.').to_string()
    }
}

fn build_relaxed_numeric_rule(orig: &Value, new_v0: f64, new_v1: Option<f64>) -> Value {
    let mut obj = orig.as_object().cloned().unwrap_or_default();
    let val = match new_v1 {
        Some(v1) => json!([new_v0, v1]),
        None => {
            if orig.get("value").is_some_and(Value::is_array) {
                json!([new_v0, 0])
            } else {
                json!(new_v0)
            }
        }
    };
    obj.insert("value".to_string(), val);
    Value::Object(obj)
}

/// Try to find a minimal counterfactual numeric threshold relaxation for `ar` that recovers items.
fn try_relax_numeric_rule<FCount, FSample>(
    conditions: &Value,
    atomic_rules: &[AtomicRuleRef],
    ar: &AtomicRuleRef,
    without_ast: &Value,
    drop_recovered: usize,
    in_mus: bool,
    count_fn: &FCount,
    sample_numeric_fn: Option<&FSample>,
) -> Option<RelaxationSuggestion>
where
    FCount: Fn(&Value) -> usize,
    FSample: Fn(&str, &Value) -> Vec<f64>,
{
    let def = prop_def(&ar.property)?;
    if def.kind != PropKind::Number {
        return None;
    }
    let m = ar.method.as_str();
    if !matches!(m, ">=" | ">" | "<=" | "<" | "between") {
        return None;
    }
    let (v0_user, v1_user) = extract_rule_numbers(&ar.rule)?;
    let unit_str = ar.rule.get("unit").and_then(|u| u.as_str());
    let unit_scale = rule_numeric_unit_scale(&ar.property, unit_str);
    let empty_drop = HashSet::new();

    // Pick sweet-spot recovery count: close to user's original intent while restoring meaningful hits
    let target_hits = if drop_recovered <= 5 {
        drop_recovered
    } else {
        (drop_recovered / 2).clamp(5, 50).min(drop_recovered)
    };

    // Strategy 1: Exact distribution quantile extraction when caller provides `sample_numeric_fn`
    if let Some(sampler) = sample_numeric_fn {
        let raw_base_vals = sampler(&ar.property, without_ast);
        let mut vals: Vec<f64> = raw_base_vals
            .into_iter()
            .filter(|v| v.is_finite())
            .map(|v| v / unit_scale)
            .collect();
        if !vals.is_empty() {
            match m {
                ">=" | ">" => {
                    vals.sort_by(|a, b| b.total_cmp(a));
                    let idx = target_hits.saturating_sub(1).min(vals.len() - 1);
                    let mut cand = round_clean_number(&ar.property, vals[idx]);
                    // For strict `>`, nudge slightly below `vals[idx]` so `vals[idx]` is included
                    if m == ">" {
                        let eps = if cand.abs() < 10.0 { 0.01 } else { 1.0 };
                        cand = round_clean_number(&ar.property, cand - eps);
                    } else if cand > vals[idx] {
                        let eps = if cand.abs() < 10.0 { 0.01 } else { 1.0 };
                        cand = round_clean_number(&ar.property, cand - eps);
                    }
                    if cand < v0_user - 1e-9 {
                        let sug_rule = build_relaxed_numeric_rule(&ar.rule, cand, None);
                        let rel_ast = rewrite_conditions(
                            conditions,
                            atomic_rules,
                            &empty_drop,
                            Some((ar.flat_idx, &sug_rule)),
                        );
                        let actual = count_fn(&rel_ast);
                        if actual > 0 {
                            let u = unit_str.unwrap_or("");
                            let m_zh = method_label(m);
                            let m_en = method_label_en(m);
                            return Some(RelaxationSuggestion {
                                kind: "relax_threshold".to_string(),
                                rule_indices: vec![ar.flat_idx],
                                property: ar.property.clone(),
                                in_mus,
                                recovered_count: actual,
                                original_rule: ar.rule.clone(),
                                suggested_rule: Some(sug_rule),
                                relaxed_conditions: rel_ast,
                                label_zh: format!(
                                    "将「{} {m_zh} {}{u}」放宽至 {m_zh} {}{u}（恢复 {actual} 条）",
                                    def.label,
                                    format_num_short(v0_user),
                                    format_num_short(cand)
                                ),
                                label_en: format!(
                                    "Relax {} {m_en} {}{u} to {m_en} {}{u} ({actual} items)",
                                    prop_label_en(&ar.property),
                                    format_num_short(v0_user),
                                    format_num_short(cand)
                                ),
                            });
                        }
                    }
                }
                "<=" | "<" => {
                    vals.sort_by(|a, b| a.total_cmp(b));
                    let idx = target_hits.saturating_sub(1).min(vals.len() - 1);
                    let mut cand = round_clean_number(&ar.property, vals[idx]);
                    if m == "<" || cand < vals[idx] {
                        let eps = if cand.abs() < 10.0 { 0.01 } else { 1.0 };
                        cand = round_clean_number(&ar.property, cand + eps);
                    }
                    if cand > v0_user + 1e-9 {
                        let sug_rule = build_relaxed_numeric_rule(&ar.rule, cand, None);
                        let rel_ast = rewrite_conditions(
                            conditions,
                            atomic_rules,
                            &empty_drop,
                            Some((ar.flat_idx, &sug_rule)),
                        );
                        let actual = count_fn(&rel_ast);
                        if actual > 0 {
                            let u = unit_str.unwrap_or("");
                            let m_zh = method_label(m);
                            let m_en = method_label_en(m);
                            return Some(RelaxationSuggestion {
                                kind: "relax_threshold".to_string(),
                                rule_indices: vec![ar.flat_idx],
                                property: ar.property.clone(),
                                in_mus,
                                recovered_count: actual,
                                original_rule: ar.rule.clone(),
                                suggested_rule: Some(sug_rule),
                                relaxed_conditions: rel_ast,
                                label_zh: format!(
                                    "将「{} {m_zh} {}{u}」放宽至 {m_zh} {}{u}（恢复 {actual} 条）",
                                    def.label,
                                    format_num_short(v0_user),
                                    format_num_short(cand)
                                ),
                                label_en: format!(
                                    "Relax {} {m_en} {}{u} to {m_en} {}{u} ({actual} items)",
                                    prop_label_en(&ar.property),
                                    format_num_short(v0_user),
                                    format_num_short(cand)
                                ),
                            });
                        }
                    }
                }
                "between" => {
                    if let Some(v1_u) = v1_user {
                        let (lo_u, hi_u) = if v0_user <= v1_u {
                            (v0_user, v1_u)
                        } else {
                            (v1_u, v0_user)
                        };
                        let mid = 0.5 * (lo_u + hi_u);
                        vals.sort_by(|a, b| (a - mid).abs().total_cmp(&(b - mid).abs()));
                        let take_n = target_hits.min(vals.len());
                        let mut new_lo = lo_u;
                        let mut new_hi = hi_u;
                        for &v in &vals[..take_n] {
                            if v < new_lo {
                                new_lo = v;
                            }
                            if v > new_hi {
                                new_hi = v;
                            }
                        }
                        new_lo = round_clean_number(&ar.property, new_lo);
                        new_hi = round_clean_number(&ar.property, new_hi);
                        if new_lo < lo_u - 1e-9 || new_hi > hi_u + 1e-9 {
                            let sug_rule = build_relaxed_numeric_rule(&ar.rule, new_lo, Some(new_hi));
                            let rel_ast = rewrite_conditions(
                                conditions,
                                atomic_rules,
                                &empty_drop,
                                Some((ar.flat_idx, &sug_rule)),
                            );
                            let actual = count_fn(&rel_ast);
                            if actual > 0 {
                                let u = unit_str.unwrap_or("");
                                return Some(RelaxationSuggestion {
                                    kind: "relax_threshold".to_string(),
                                    rule_indices: vec![ar.flat_idx],
                                    property: ar.property.clone(),
                                    in_mus,
                                    recovered_count: actual,
                                    original_rule: ar.rule.clone(),
                                    suggested_rule: Some(sug_rule),
                                    relaxed_conditions: rel_ast,
                                    label_zh: format!(
                                        "将「{} 介于 {}~{}{u}」放宽至 {}~{}{u}（恢复 {actual} 条）",
                                        def.label,
                                        format_num_short(lo_u),
                                        format_num_short(hi_u),
                                        format_num_short(new_lo),
                                        format_num_short(new_hi)
                                    ),
                                    label_en: format!(
                                        "Widen {} between {}..{}{u} to {}..{}{u} ({actual} items)",
                                        prop_label_en(&ar.property),
                                        format_num_short(lo_u),
                                        format_num_short(hi_u),
                                        format_num_short(new_lo),
                                        format_num_short(new_hi)
                                    ),
                                });
                            }
                        }
                    }
                }
                _ => {}
            }
        }
    }

    // Strategy 2: Callback-only multiplicative step relaxation (<= 5 fast `count_only` probes)
    let factors: &[f64] = match m {
        ">=" | ">" => &[0.85, 0.70, 0.50, 0.25, 0.0],
        "<=" | "<" => &[1.20, 1.50, 2.00, 4.00],
        _ => &[],
    };
    for &fac in factors {
        let cand = if v0_user.abs() < 1e-6 {
            if matches!(m, "<=" | "<") {
                fac
            } else {
                -fac
            }
        } else {
            round_clean_number(&ar.property, v0_user * fac)
        };
        let sug_rule = build_relaxed_numeric_rule(&ar.rule, cand, None);
        let rel_ast = rewrite_conditions(
            conditions,
            atomic_rules,
            &empty_drop,
            Some((ar.flat_idx, &sug_rule)),
        );
        let actual = count_fn(&rel_ast);
        if actual > 0 {
            let u = unit_str.unwrap_or("");
            let m_zh = method_label(m);
            let m_en = method_label_en(m);
            return Some(RelaxationSuggestion {
                kind: "relax_threshold".to_string(),
                rule_indices: vec![ar.flat_idx],
                property: ar.property.clone(),
                in_mus,
                recovered_count: actual,
                original_rule: ar.rule.clone(),
                suggested_rule: Some(sug_rule),
                relaxed_conditions: rel_ast,
                label_zh: format!(
                    "将「{} {m_zh} {}{u}」放宽至 {m_zh} {}{u}（恢复 {actual} 条）",
                    def.label,
                    format_num_short(v0_user),
                    format_num_short(cand)
                ),
                label_en: format!(
                    "Relax {} {m_en} {}{u} to {m_en} {}{u} ({actual} items)",
                    prop_label_en(&ar.property),
                    format_num_short(v0_user),
                    format_num_short(cand)
                ),
            });
        }
    }
    None
}

/// Run static contradiction analysis + `<1 ms` deletion-based MUS & counterfactual relaxation.
pub fn diagnose_and_relax<FCount, FSample>(
    conditions: &Value,
    base_count: usize,
    count_fn: FCount,
    sample_numeric_fn: Option<FSample>,
    max_suggestions: usize,
) -> MusDiagnosis
where
    FCount: Fn(&Value) -> usize,
    FSample: Fn(&str, &Value) -> Vec<f64>,
{
    let t0 = Instant::now();
    let static_conflicts = detect_static_contradictions(conditions);
    let atomic_rules = extract_conjunctive_rules(conditions);
    let rule_count = atomic_rules.len();

    if base_count > 0 || atomic_rules.is_empty() || max_suggestions == 0 {
        return MusDiagnosis {
            total_matched: base_count,
            is_zero_hit: base_count == 0,
            rule_count,
            static_conflicts,
            mus_rule_indices: Vec::new(),
            suggestions: Vec::new(),
            elapsed_us: t0.elapsed().as_micros() as u64,
        };
    }

    let k = atomic_rules.len().min(16);

    // 1. Deletion-based Minimal Unsatisfiable Subset (MUS): O(k) calls to `count_fn`
    let mut dropped_for_mus: HashSet<usize> = HashSet::new();
    for i in 0..k {
        // Never drop the last remaining rule when building a non-empty MUS
        if dropped_for_mus.len() + 1 >= k {
            break;
        }
        dropped_for_mus.insert(i);
        let test_ast = rewrite_conditions(conditions, &atomic_rules, &dropped_for_mus, None);
        let c = count_fn(&test_ast);
        if c > 0 {
            // Removing `i` makes it satisfiable -> `i` is essential to the MUS!
            dropped_for_mus.remove(&i);
        }
    }
    let mut mus_rule_indices: Vec<usize> = (0..k).filter(|i| !dropped_for_mus.contains(i)).collect();
    let mus_set: HashSet<usize> = mus_rule_indices.iter().copied().collect();

    // 2. Leave-one-out recovery + minimal numeric threshold counterfactual relaxation
    let mut suggestions: Vec<RelaxationSuggestion> = Vec::new();
    for i in 0..k {
        let ar = &atomic_rules[i];
        let mut drop_one = HashSet::with_capacity(1);
        drop_one.insert(i);
        let ast_without = rewrite_conditions(conditions, &atomic_rules, &drop_one, None);
        let recovered = count_fn(&ast_without);
        if recovered == 0 {
            continue;
        }
        let in_mus = mus_set.contains(&i);

        // First attempt minimal numeric threshold relaxation (preserves user's filter intent!)
        if let Some(relax_sug) = try_relax_numeric_rule(
            conditions,
            &atomic_rules,
            ar,
            &ast_without,
            recovered,
            in_mus,
            &count_fn,
            sample_numeric_fn.as_ref(),
        ) {
            suggestions.push(relax_sug);
        }

        // Also offer direct drop-rule capsule
        let single_wrap = json!({"match": "AND", "rules": [ar.rule]});
        let desc_zh = describe_conditions(&single_wrap);
        let en_lbl = prop_label_en(&ar.property);
        let m_en = method_label_en(&ar.method);
        suggestions.push(RelaxationSuggestion {
            kind: "drop_rule".to_string(),
            rule_indices: vec![i],
            property: ar.property.clone(),
            in_mus,
            recovered_count: recovered,
            original_rule: ar.rule.clone(),
            suggested_rule: None,
            relaxed_conditions: ast_without,
            label_zh: format!("移除「{desc_zh}」（恢复 {recovered} 条）"),
            label_en: format!("Remove '{en_lbl} {m_en}' ({recovered} items)"),
        });
    }

    // 3. Pairwise drop-two fallback if no single-rule relaxation recovered results
    if suggestions.is_empty() && k >= 2 {
        let pair_k = k.min(8);
        for i in 0..pair_k {
            for j in (i + 1)..pair_k {
                let mut drop_two = HashSet::with_capacity(2);
                drop_two.insert(i);
                drop_two.insert(j);
                let ast_without = rewrite_conditions(conditions, &atomic_rules, &drop_two, None);
                let recovered = count_fn(&ast_without);
                if recovered > 0 {
                    let ar_i = &atomic_rules[i];
                    let ar_j = &atomic_rules[j];
                    let d_i = describe_conditions(&json!({"match": "AND", "rules": [ar_i.rule]}));
                    let d_j = describe_conditions(&json!({"match": "AND", "rules": [ar_j.rule]}));
                    suggestions.push(RelaxationSuggestion {
                        kind: "drop_pair".to_string(),
                        rule_indices: vec![i, j],
                        property: format!("{},{}", ar_i.property, ar_j.property),
                        in_mus: mus_set.contains(&i) || mus_set.contains(&j),
                        recovered_count: recovered,
                        original_rule: json!([ar_i.rule, ar_j.rule]),
                        suggested_rule: None,
                        relaxed_conditions: ast_without,
                        label_zh: format!("同时移除「{d_i}」与「{d_j}」（恢复 {recovered} 条）"),
                        label_en: format!(
                            "Remove '{}' and '{}' ({recovered} items)",
                            prop_label_en(&ar_i.property),
                            prop_label_en(&ar_j.property)
                        ),
                    });
                }
            }
        }
    }

    // If `mus_rule_indices` was trivially all rules when single-drop already succeeded, keep sorted
    mus_rule_indices.sort_unstable();

    // Rank: relax_threshold first (preserves intent!), then MUS drop_rule, then drop_pair
    let kind_rank = |k: &str| -> u8 {
        match k {
            "relax_threshold" => 0,
            "drop_rule" => 1,
            _ => 2,
        }
    };
    suggestions.sort_by(|a, b| {
        kind_rank(&a.kind)
            .cmp(&kind_rank(&b.kind))
            .then_with(|| b.in_mus.cmp(&a.in_mus))
            .then_with(|| b.recovered_count.cmp(&a.recovered_count))
            .then_with(|| a.rule_indices.cmp(&b.rule_indices))
    });
    suggestions.truncate(max_suggestions);

    MusDiagnosis {
        total_matched: 0,
        is_zero_hit: true,
        rule_count,
        static_conflicts,
        mus_rule_indices,
        suggestions,
        elapsed_us: t0.elapsed().as_micros() as u64,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::eval::{compile_conditions, EvalContext, EvalItem, JsonEvalItem};

    #[test]
    fn static_contradiction_detector_catches_intervals_enums_and_domain_axioms() {
        // 1. Numeric interval empty (`width >= 4000` AND `width <= 1920`)
        let cond_num = json!({
            "match": "AND",
            "rules": [
                {"property": "width", "method": ">=", "value": [4000, 0]},
                {"property": "width", "method": "<=", "value": [1920, 0]}
            ]
        });
        let c1 = detect_static_contradictions(&cond_num);
        assert!(c1.iter().any(|c| c.kind == "numeric_interval_empty"));

        // 2. Unit-normalized numeric contradiction (`fileSize >= 10 mb` AND `fileSize <= 512 kb`)
        let cond_unit = json!({
            "match": "AND",
            "rules": [
                {"property": "fileSize", "method": ">=", "value": [10, 0], "unit": "mb"},
                {"property": "fileSize", "method": "<=", "value": [512, 0], "unit": "kb"}
            ]
        });
        let c_unit = detect_static_contradictions(&cond_unit);
        assert!(c_unit.iter().any(|c| c.kind == "numeric_interval_empty"));

        // 3. Enum conflict (`domain == visual_2d` AND `domain == audio_sound`)
        let cond_enum = json!({
            "match": "AND",
            "rules": [
                {"property": "domain", "method": "equal", "value": "visual_2d"},
                {"property": "domain", "method": "equal", "value": "audio_sound"}
            ]
        });
        let c2 = detect_static_contradictions(&cond_enum);
        assert!(c2.iter().any(|c| c.kind == "enum_conflict"));

        // 4. Cross-property axiom: `sharpScore >= 0.85` AND `blurScore >= 0.50`
        let cond_sb = json!({
            "match": "AND",
            "rules": [
                {"property": "sharpScore", "method": ">=", "value": [0.85, 0]},
                {"property": "blurScore", "method": ">=", "value": [0.50, 0]}
            ]
        });
        let c3 = detect_static_contradictions(&cond_sb);
        assert!(c3.iter().any(|c| c.kind == "axiom_sharp_blur"));

        // 5. Cross-property axiom: `domain == audio_sound` AND `eyesClosed == true`
        let cond_audio = json!({
            "match": "AND",
            "rules": [
                {"property": "domain", "method": "equal", "value": "audio_sound"},
                {"property": "eyesClosed", "method": "equal", "value": "true"}
            ]
        });
        let c4 = detect_static_contradictions(&cond_audio);
        assert!(c4.iter().any(|c| c.kind == "axiom_domain_mismatch"));

        // 6. Cross-property axiom: `resolutionTier == 4k` AND `width <= 1280` AND `height <= 720`
        let cond_res = json!({
            "match": "AND",
            "rules": [
                {"property": "resolutionTier", "method": "equal", "value": "4k"},
                {"property": "width", "method": "<=", "value": [1280, 0]},
                {"property": "height", "method": "<=", "value": [720, 0]}
            ]
        });
        let c5 = detect_static_contradictions(&cond_res);
        assert!(c5.iter().any(|c| c.kind == "axiom_resolution_bounds"));

        // 7. Consistent conditions produce 0 conflicts
        let cond_ok = json!({
            "match": "AND",
            "rules": [
                {"property": "width", "method": ">=", "value": [1920, 0]},
                {"property": "width", "method": "<=", "value": [7680, 0]},
                {"property": "sharpScore", "method": ">=", "value": [0.70, 0]}
            ]
        });
        assert!(detect_static_contradictions(&cond_ok).is_empty());
    }

    #[test]
    fn mus_counterfactual_relaxation_finds_sharp_score_relaxation() {
        // Synthetic dataset: 60 images; 37 of them match name="Sony" & c2paSource="camera" with sharpScore in [0.68, 0.82]
        let raw_items: Vec<Value> = (0..60)
            .map(|i| {
                let sharp = if i < 37 {
                    0.68 + (i as f64) * (0.14 / 36.0)
                } else {
                    0.30 + ((i - 37) as f64) * 0.01
                };
                json!({
                    "id": format!("img_{i}"),
                    "name": format!("Sony Shot {i}"),
                    "ext": "png",
                    "width": 3840,
                    "height": 2160,
                    "star": 5,
                    "sharpScore": sharp,
                    "c2paSource": if i < 50 { "camera" } else { "ai_generated" }
                })
            })
            .collect();
        let items: Vec<JsonEvalItem<'_>> = raw_items.iter().map(JsonEvalItem::wrap).collect();
        let folders = HashMap::new();
        let ctx = EvalContext::simple(&folders);

        // Query hits 0 because max sharpScore is 0.82 < 0.85!
        let conds = json!({
            "match": "AND",
            "rules": [
                {"property": "name", "method": "contain", "value": "Sony"},
                {"property": "sharpScore", "method": ">=", "value": [0.85, 0]},
                {"property": "c2paSource", "method": "equal", "value": "camera"}
            ]
        });

        let eval_count = |c: &Value| -> usize {
            if c.as_array().is_some_and(Vec::is_empty) {
                return items.len();
            }
            let compiled = compile_conditions(c, &ctx);
            items.iter().filter(|it| compiled.matches(*it)).count()
        };
        let sample_num = |prop: &str, c: &Value| -> Vec<f64> {
            let compiled = compile_conditions(c, &ctx);
            items
                .iter()
                .filter(|it| compiled.matches(*it))
                .filter_map(|it| match prop {
                    "sharpScore" => it.item_qual_sharp(),
                    _ => None,
                })
                .collect()
        };

        let base = eval_count(&conds);
        assert_eq!(base, 0);

        let diag = diagnose_and_relax(&conds, base, eval_count, Some(sample_num), 6);
        assert!(diag.is_zero_hit);
        assert!(
            diag.mus_rule_indices.contains(&1),
            "sharpScore rule (#1) must be in MUS: {:?}",
            diag.mus_rule_indices
        );
        // Top suggestion must be `relax_threshold` on `sharpScore`!
        let top = &diag.suggestions[0];
        assert_eq!(top.kind, "relax_threshold");
        assert_eq!(top.property, "sharpScore");
        assert!(top.recovered_count > 0);
        // Verify applying `top.relaxed_conditions` yields the exact reported `recovered_count`!
        assert_eq!(eval_count(&top.relaxed_conditions), top.recovered_count);
        eprintln!("MUS diagnosis: {} us", diag.elapsed_us);
    }
}
