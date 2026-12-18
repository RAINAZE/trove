//! Dynamic Draft-2020-12 JSON Schema & bilingual property catalog generator derived
//! strictly from `spec::PROPERTY_ORDER` (Single Source of Truth) for local VLM constrained
//! decoding (Ollama `format`, LM Studio `response_format.json_schema`, llama.cpp GBNF).

use serde_json::{json, Map, Value};
use std::sync::OnceLock;

use crate::spec::{
    default_rule, is_no_value_method, method_label, option_label, PropDef, PropKind,
    PROPERTY_ORDER,
};

pub const SCHEMA_VERSION: &str = "1.0.0";

/// English display label for each canonical property in `PROPERTY_ORDER`.
pub fn prop_label_en(name: &str) -> &'static str {
    match name {
        "name" => "Title / Filename",
        "url" => "Source URL",
        "annotation" => "Annotation / Notes",
        "folderName" => "Folder Name",
        "comments" => "Comments & Video Bookmarks",
        "camera" => "Camera Model",
        "lens" => "Lens Model",
        "colorSpace" => "Color Space",
        "prompt" => "AI Prompt",
        "model" => "AI Model",
        "generator" => "AI Generator",
        "sampler" => "AI Sampler",
        "seed" => "AI Seed",
        "lora" => "LoRA Adapters",
        "width" => "Width (px)",
        "height" => "Height (px)",
        "fileSize" => "File Size",
        "duration" => "Duration",
        "bpm" => "Tempo (BPM)",
        "iso" => "ISO Sensitivity",
        "aperture" => "Aperture (f-number)",
        "focalLength" => "Focal Length (mm)",
        "shutter" => "Shutter Speed (s)",
        "steps" => "AI Sampling Steps",
        "cfgScale" => "AI CFG Scale",
        "createTime" => "Created Time",
        "btime" => "Added Time",
        "mtime" => "Modified Time",
        "timestamp" => "Timestamp",
        "takenAt" => "EXIF Taken Date",
        "tags" => "Tags",
        "folders" => "Folders",
        "person" => "Recognized People",
        "type" => "File Type / Extension",
        "triage" => "Culling Triage Status",
        "hasGps" => "Has GPS Coordinates",
        "isMissing" => "File Missing",
        "aiPrivacy" => "AI Indexing Permission",
        "rating" => "Star Rating",
        "shape" => "Orientation / Shape",
        "color" => "Dominant Color",
        "fontActivated" => "Font Activated",
        "domain" => "Asset Domain",
        "representation" => "Asset Representation",
        "subtype" => "Asset Subtype",
        "traits" => "Capability Traits",
        "compoundKind" => "Compound Bundle Kind",
        "memberCount" => "Compound Member Count",
        "fontFamily" => "Font Family",
        "fontStyle" => "Font Style",
        "fontLicense" => "Font License",
        "fontCjk" => "CJK Coverage",
        "audioKey" => "Musical Key (Camelot/Standard)",
        "audioLufs" => "Integrated Loudness (LUFS)",
        "audioUcs" => "Audio UCS Category",
        "meshTriangles" => "3D Mesh Triangle Count",
        "pbrSlots" => "PBR Material Channels",
        "aigcArch" => "AI Model Architecture",
        "codeLang" => "Programming Language",
        "pageCount" => "Document Page Count",
        "fps" => "Video Frame Rate (FPS)",
        "videoCodec" => "Video Codec",
        "aspectRatio" => "Aspect Ratio",
        "resolutionTier" => "Resolution Tier",
        "videoBitrate" => "Video Bitrate",
        "hasAudio" => "Has Audio Track",
        "logProfile" => "Log Color Profile",
        "videoBookmarks" => "Video Bookmark Count",
        "playCount" => "Play Count",
        "lastViewedDays" => "Days Since Last Viewed",
        "aestheticScore" => "Aesthetic Quality Score (0..1)",
        "sharpScore" => "Sharpness Score (0..1)",
        "blurScore" => "Blur Score (0..1)",
        "eyesClosed" => "Eyes Closed Detected",
        "isUtility" => "Utility / Screenshot Flag",
        "vlmCaption" => "VLM Visual Caption",
        "vlmStyle" => "VLM Visual Style",
        "vlmLighting" => "VLM Lighting Description",
        "vlmMood" => "VLM Mood / Atmosphere",
        "linkKind" => "Asset Lineage Link Kind",
        "revisionCount" => "Version Revision Count",
        "c2paSource" => "C2PA Provenance Source",
        "toneClass" => "Photographic Tone Class",
        "toneKey" => "Luminance Key (0..100%)",
        "toneContrast" => "Dynamic Contrast Span (0..100%)",
        "colorHue" => "OKLCH Hue Angle (0..360 deg)",
        "colorChroma" => "OKLCH Chroma (0..100%)",
        "colorTemp" => "Color Temperature Bias (-100..100)",
        "splitTone" => "Split-Toning Style",
        "blackLifted" => "Matte Lifted Blacks",
        _ => "Asset Attribute",
    }
}

/// English operator display label matching `spec::method_label`.
pub fn method_label_en(method: &str) -> &'static str {
    match method {
        "equal" => "equals",
        "unequal" => "not equals",
        "startWith" => "starts with",
        "endWith" => "ends with",
        "contain" => "contains",
        "uncontain" => "does not contain",
        "empty" => "is empty",
        "not-empty" => "is not empty",
        "regex" => "matches regex",
        "=" => "=",
        ">=" => ">=",
        "<=" => "<=",
        ">" => ">",
        "<" => "<",
        "between" => "between",
        "on" => "on date",
        "before" => "before date",
        "after" => "after date",
        "within" => "within last N days",
        "union" => "matches any",
        "intersection" => "matches all",
        "identity" => "excludes all",
        "similar" => "perceptually similar",
        "accuracy" => "closely matches",
        "grayscale" => "is grayscale",
        "activate" => "is activated",
        "deactivate" => "is deactivated",
        _ => "matches",
    }
}

fn describe_prop_bilingual(d: &PropDef) -> (String, String) {
    let en_lbl = prop_label_en(d.name);
    let mut zh = format!("{}（{}）", d.label, d.kind.as_str());
    let mut en = format!("{en_lbl} ({})", d.kind.as_str());
    if !d.options.is_empty() {
        let preview = d.options.join("|");
        zh.push_str(&format!("，可选值：{preview}"));
        en.push_str(&format!("; options: {preview}"));
    }
    if !d.unit.is_empty() {
        let units = d.unit.join("/");
        let def = d.unit_default.unwrap_or(d.unit[0]);
        zh.push_str(&format!("，单位：{units}（默认 {def}）"));
        en.push_str(&format!("; units: {units} (default {def})"));
    }
    (zh, en)
}

/// Build the typed JSON Schema branch for a single `PropDef`.
fn build_single_prop_rule_schema(d: &PropDef) -> Value {
    let mut props = Map::new();
    props.insert("property".to_string(), json!({ "const": d.name }));
    props.insert("method".to_string(), json!({ "type": "string", "enum": d.methods }));

    let has_no_value = d.methods.iter().any(|m| is_no_value_method(m));
    let mut required = vec!["property", "method"];

    match d.kind {
        PropKind::String => {
            props.insert("value".to_string(), json!({ "type": "string" }));
            if !has_no_value {
                required.push("value");
            }
        }
        PropKind::Number => {
            props.insert(
                "value".to_string(),
                json!({
                    "oneOf": [
                        { "type": "number" },
                        {
                            "type": "array",
                            "items": { "type": "number" },
                            "minItems": 1,
                            "maxItems": 2
                        }
                    ]
                }),
            );
            required.push("value");
            if !d.unit.is_empty() {
                props.insert("unit".to_string(), json!({ "type": "string", "enum": d.unit }));
            }
        }
        PropKind::Date => {
            props.insert(
                "value".to_string(),
                json!({
                    "oneOf": [
                        { "type": "number" },
                        {
                            "type": "array",
                            "items": { "type": "number" },
                            "minItems": 1,
                            "maxItems": 2
                        }
                    ]
                }),
            );
            required.push("value");
        }
        PropKind::Set => {
            let item_schema = if !d.options.is_empty() {
                json!({ "type": "string", "enum": d.options })
            } else {
                json!({ "type": "string" })
            };
            props.insert(
                "value".to_string(),
                json!({
                    "type": "array",
                    "items": item_schema
                }),
            );
            if !has_no_value {
                required.push("value");
            }
        }
        PropKind::Enum => {
            if d.value_type.is_some() {
                let val_schema = if !d.options.is_empty() {
                    json!({ "type": "string", "enum": d.options })
                } else {
                    json!({ "type": "string" })
                };
                props.insert("value".to_string(), val_schema);
                if !has_no_value {
                    required.push("value");
                }
            }
            if d.has_custom_extra {
                props.insert("width".to_string(), json!({ "type": "number" }));
                props.insert("height".to_string(), json!({ "type": "number" }));
            }
        }
        PropKind::Color => {
            props.insert(
                "value".to_string(),
                json!({
                    "type": "string",
                    "pattern": "^#?[0-9A-Fa-f]{6}$"
                }),
            );
        }
    }

    let (desc_zh, desc_en) = describe_prop_bilingual(d);
    json!({
        "type": "object",
        "description": format!("{desc_en} | {desc_zh}"),
        "additionalProperties": false,
        "required": required,
        "properties": Value::Object(props)
    })
}

/// Generate a complete, strictly typed Draft-2020-12 JSON Schema directly from `spec::PROPERTY_ORDER`
/// (all properties, zero hand-copied duplicates) for local VLM constrained decoding.
///
/// Groups homogeneous free-form properties (`string`, unitless `number`, `date`, free-form `set`)
/// to keep GBNF grammar size compact for 3B–8B local VLMs while keeping exact per-property
/// branches for every enum, unit-bearing numeric, color, shape, and font-activation property!
pub fn conditions_json_schema() -> Value {
    let mut free_strings: Vec<&'static str> = Vec::new();
    let mut unitless_numbers: Vec<&'static str> = Vec::new();
    let mut dates: Vec<&'static str> = Vec::new();
    let mut free_sets: Vec<&'static str> = Vec::new();
    let mut specialized: Vec<Value> = Vec::new();

    for d in PROPERTY_ORDER {
        let is_plain_string = d.kind == PropKind::String
            && d.options.is_empty()
            && d.unit.is_empty()
            && d.methods == crate::spec::STRING_METHODS;
        let is_plain_number = d.kind == PropKind::Number
            && d.options.is_empty()
            && d.unit.is_empty()
            && d.methods == crate::spec::NUMERIC_METHODS;
        let is_plain_date = d.kind == PropKind::Date
            && d.options.is_empty()
            && d.unit.is_empty()
            && d.methods == crate::spec::DATE_METHODS;
        let is_plain_set = d.kind == PropKind::Set
            && d.options.is_empty()
            && d.unit.is_empty()
            && d.methods == crate::spec::SET_METHODS;

        if is_plain_string {
            free_strings.push(d.name);
        } else if is_plain_number {
            unitless_numbers.push(d.name);
        } else if is_plain_date {
            dates.push(d.name);
        } else if is_plain_set {
            free_sets.push(d.name);
        } else {
            specialized.push(build_single_prop_rule_schema(d));
        }
    }

    let mut rule_branches: Vec<Value> = Vec::with_capacity(4 + specialized.len());
    if !free_strings.is_empty() {
        rule_branches.push(json!({
            "type": "object",
            "description": "String property condition rule (exact, prefix, suffix, substring, regex, or empty/not-empty).",
            "additionalProperties": false,
            "required": ["property", "method"],
            "properties": {
                "property": { "type": "string", "enum": free_strings },
                "method": { "type": "string", "enum": crate::spec::STRING_METHODS },
                "value": { "type": "string" }
            }
        }));
    }
    if !unitless_numbers.is_empty() {
        rule_branches.push(json!({
            "type": "object",
            "description": "Numeric property condition rule (value is a number or [min, max] pair for 'between').",
            "additionalProperties": false,
            "required": ["property", "method", "value"],
            "properties": {
                "property": { "type": "string", "enum": unitless_numbers },
                "method": { "type": "string", "enum": crate::spec::NUMERIC_METHODS },
                "value": {
                    "oneOf": [
                        { "type": "number" },
                        { "type": "array", "items": { "type": "number" }, "minItems": 1, "maxItems": 2 }
                    ]
                }
            }
        }));
    }
    if !dates.is_empty() {
        rule_branches.push(json!({
            "type": "object",
            "description": "Date property condition rule (epoch ms or [days] for 'within').",
            "additionalProperties": false,
            "required": ["property", "method", "value"],
            "properties": {
                "property": { "type": "string", "enum": dates },
                "method": { "type": "string", "enum": crate::spec::DATE_METHODS },
                "value": {
                    "oneOf": [
                        { "type": "number" },
                        { "type": "array", "items": { "type": "number" }, "minItems": 1, "maxItems": 2 }
                    ]
                }
            }
        }));
    }
    if !free_sets.is_empty() {
        rule_branches.push(json!({
            "type": "object",
            "description": "Set property condition rule (tags, folders, person, lora, traits).",
            "additionalProperties": false,
            "required": ["property", "method"],
            "properties": {
                "property": { "type": "string", "enum": free_sets },
                "method": { "type": "string", "enum": crate::spec::SET_METHODS },
                "value": { "type": "array", "items": { "type": "string" } }
            }
        }));
    }
    rule_branches.extend(specialized);

    json!({
        "$schema": "https://json-schema.org/draft/2020-12/schema",
        "title": "TroveNeuroSymbolicQueryPlan",
        "description": "Trove v1.0.0 constrained decoding schema for smart folders and hybrid natural-language queries.",
        "type": "object",
        "additionalProperties": false,
        "required": ["match", "rules"],
        "properties": {
            "match": {
                "type": "string",
                "enum": ["AND", "OR"],
                "description": "Logical combinator across rules."
            },
            "boolean": {
                "type": "string",
                "enum": ["TRUE", "FALSE"],
                "description": "Optional group polarity (TRUE = include, FALSE = negate group)."
            },
            "rules": {
                "type": "array",
                "minItems": 0,
                "maxItems": crate::spec::MAX_RULES,
                "items": {
                    "anyOf": [
                        { "$ref": "#/$defs/rule" },
                        { "$ref": "#/$defs/nestedGroup" }
                    ]
                }
            },
            "semanticQuery": {
                "type": "string",
                "description": "Optional residual visual/semantic description stripped from symbolic filters."
            },
            "negativeQuery": {
                "type": "string",
                "description": "Optional visual concept to exclude via orthogonal subspace erasure."
            },
            "explanation": {
                "type": "string",
                "description": "Concise explanation of the compiled filter rules."
            }
        },
        "$defs": {
            "rule": {
                "anyOf": rule_branches
            },
            "nestedGroup": {
                "type": "object",
                "additionalProperties": false,
                "required": ["match", "rules"],
                "properties": {
                    "match": { "type": "string", "enum": ["AND", "OR"] },
                    "boolean": { "type": "string", "enum": ["TRUE", "FALSE"] },
                    "rules": {
                        "type": "array",
                        "minItems": 1,
                        "maxItems": crate::spec::MAX_RULES,
                        "items": { "$ref": "#/$defs/rule" }
                    }
                }
            }
        }
    })
}

/// Complete SSoT bundle combining the Draft-2020-12 JSON Schema and full bilingual property catalog.
pub fn conditions_schema_bundle() -> Value {
    let property_names: Vec<&'static str> = PROPERTY_ORDER.iter().map(|d| d.name).collect();
    let catalog: Vec<Value> = PROPERTY_ORDER
        .iter()
        .map(|d| {
            let (desc_zh, desc_en) = describe_prop_bilingual(d);
            let no_val: Vec<&str> = d
                .methods
                .iter()
                .copied()
                .filter(|m| is_no_value_method(m))
                .collect();
            let opt_labels_zh: Map<String, Value> = d
                .options
                .iter()
                .map(|&o| (o.to_string(), Value::String(option_label(d.name, o))))
                .collect();
            let method_labels_zh: Map<String, Value> = d
                .methods
                .iter()
                .map(|&m| {
                    let lbl = method_label(m);
                    (
                        m.to_string(),
                        Value::String(if lbl.is_empty() { m } else { lbl }.to_string()),
                    )
                })
                .collect();
            let method_labels_en: Map<String, Value> = d
                .methods
                .iter()
                .map(|&m| (m.to_string(), Value::String(method_label_en(m).to_string())))
                .collect();
            json!({
                "property": d.name,
                "kind": d.kind.as_str(),
                "label": d.label,
                "labelZh": d.label,
                "labelEn": prop_label_en(d.name),
                "descriptionZh": desc_zh,
                "descriptionEn": desc_en,
                "methods": d.methods,
                "methodLabelsZh": method_labels_zh,
                "methodLabelsEn": method_labels_en,
                "valueType": d.value_type,
                "options": d.options,
                "optionLabelsZh": opt_labels_zh,
                "units": d.unit,
                "unitDefault": d.unit_default,
                "noValueMethods": no_val,
                "defaultRule": default_rule(d.name),
            })
        })
        .collect();

    json!({
        "schemaVersion": SCHEMA_VERSION,
        "propertyCount": PROPERTY_ORDER.len(),
        "propertyNames": property_names,
        "schema": conditions_json_schema(),
        "catalog": catalog,
    })
}

static CACHED_SCHEMA_BUNDLE_JSON: OnceLock<String> = OnceLock::new();

/// Cached JSON serialization of [`conditions_schema_bundle`] (`< 1 μs` after first init).
pub fn conditions_schema_bundle_json() -> &'static str {
    CACHED_SCHEMA_BUNDLE_JSON.get_or_init(|| conditions_schema_bundle().to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;

    #[test]
    fn dynamic_schema_covers_all_properties_with_bilingual_metadata() {
        let bundle = conditions_schema_bundle();
        assert_eq!(bundle["propertyCount"].as_u64(), Some(PROPERTY_ORDER.len() as u64));

        let catalog = bundle["catalog"].as_array().unwrap();
        assert_eq!(catalog.len(), PROPERTY_ORDER.len());
        for (idx, entry) in catalog.iter().enumerate() {
            let expected = &PROPERTY_ORDER[idx];
            assert_eq!(entry["property"].as_str(), Some(expected.name));
            assert!(!entry["labelZh"].as_str().unwrap().is_empty());
            assert!(!entry["labelEn"].as_str().unwrap().is_empty());
            assert_ne!(
                entry["labelEn"].as_str().unwrap(),
                "Asset Attribute",
                "missing dedicated English label for {}",
                expected.name
            );
            assert!(!entry["descriptionZh"].as_str().unwrap().is_empty());
            assert!(!entry["descriptionEn"].as_str().unwrap().is_empty());
            assert_eq!(
                entry["methods"],
                json!(expected.methods),
                "methods for {}", expected.name
            );
        }

        // Verify every single property in PROPERTY_ORDER is reachable in `$defs.rule.anyOf`
        let schema = &bundle["schema"];
        assert_eq!(
            schema["$schema"].as_str(),
            Some("https://json-schema.org/draft/2020-12/schema")
        );
        let branches = schema["$defs"]["rule"]["anyOf"].as_array().unwrap();
        let mut covered: HashSet<String> = HashSet::new();
        for br in branches {
            let prop_spec = &br["properties"]["property"];
            if let Some(c) = prop_spec.get("const").and_then(|v| v.as_str()) {
                covered.insert(c.to_string());
            }
            if let Some(en) = prop_spec.get("enum").and_then(|v| v.as_array()) {
                for v in en {
                    covered.insert(v.as_str().unwrap().to_string());
                }
            }
        }
        assert_eq!(covered.len(), PROPERTY_ORDER.len());
        for d in PROPERTY_ORDER {
            assert!(covered.contains(d.name), "missing property {} in JSON Schema", d.name);
        }
    }
}
