//! Phase 4 Tasks #10 & #11 — Dynamic Metadata Schema Engine & Preset Templates.
//!
//! Replaces hardcoded vertical partitions (e.g. adult/cinema multi-axis rating or e-commerce
//! product categories) with a generic JSON-Schema-backed SQLite engine:
//! - `metadata_schemas`: library/folder-scoped dynamic field definitions & weighted score formulas.
//! - `asset_schema_values`: validated structured values, pre-computed indexed `computed_score`,
//!   AI confidence, `needs_review` queue flag, and human correction provenance (`source = 'manual'`).

use crate::{StoreError, StoreResult};
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::HashMap;
use std::time::{SystemTime, UNIX_EPOCH};

/// SQLite DDL for the Dynamic Metadata Schema Engine (compatible with Schema v3+ libraries).
pub const DYNAMIC_SCHEMA_DDL: &str = "
CREATE TABLE IF NOT EXISTS metadata_schemas (
    schema_id       TEXT PRIMARY KEY,
    name            TEXT NOT NULL,
    target_scope    TEXT NOT NULL DEFAULT 'library',
    version         INTEGER NOT NULL DEFAULT 1,
    definition_json TEXT NOT NULL,
    created_at_ms   INTEGER NOT NULL,
    updated_at_ms   INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS asset_schema_values (
    asset_id        TEXT NOT NULL,
    schema_id       TEXT NOT NULL REFERENCES metadata_schemas(schema_id) ON DELETE CASCADE,
    values_json     TEXT NOT NULL,
    computed_score  REAL,
    confidence      REAL,
    needs_review    INTEGER NOT NULL DEFAULT 0,
    source          TEXT NOT NULL DEFAULT 'manual',
    updated_at_ms   INTEGER NOT NULL,
    PRIMARY KEY (asset_id, schema_id)
) STRICT;

CREATE INDEX IF NOT EXISTS idx_schema_values_score
    ON asset_schema_values(schema_id, computed_score DESC);
CREATE INDEX IF NOT EXISTS idx_schema_values_review
    ON asset_schema_values(schema_id, needs_review) WHERE needs_review = 1;
";

/// Dynamic field type definition.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum SchemaFieldKind {
    Number { min: f64, max: f64 },
    Slider { min: f64, max: f64 },
    Enum { values: Vec<String> },
    MultiTag {
        #[serde(default)]
        values: Vec<String>,
        #[serde(default)]
        closed_set: bool,
    },
    Boolean,
    Text,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SchemaFieldDef {
    pub key: String,
    pub label: String,
    #[serde(flatten)]
    pub kind: SchemaFieldKind,
    #[serde(default)]
    pub required: bool,
    /// Optional weight for linear weighted-score computation (when `score_formula` is omitted
    /// or used as a normalized contribution).
    #[serde(default)]
    pub weight: Option<f64>,
    /// Optional divisor to normalize slider ranges (e.g. `10.0` converts 0..100 into 0..10).
    #[serde(default)]
    pub score_divisor: Option<f64>,
}

/// Complete dynamic schema definition stored inside `metadata_schemas.definition_json`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MetadataSchemaDef {
    pub schema_id: String,
    pub name: String,
    #[serde(default = "default_scope")]
    pub target_scope: String,
    #[serde(default = "default_version")]
    pub version: i32,
    pub fields: Vec<SchemaFieldDef>,
    /// Optional arithmetic expression referencing numeric/slider field keys (e.g.
    /// `"0.35 * story + 0.40 * visual + 0.25 * (foreplay_ratio / 10.0)"`).
    #[serde(default)]
    pub score_formula: Option<String>,
}

fn default_scope() -> String {
    "library".to_string()
}

fn default_version() -> i32 {
    1
}

/// Stored structured metadata row for `(asset_id, schema_id)`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetSchemaValueRow {
    pub asset_id: String,
    pub schema_id: String,
    pub values: Map<String, Value>,
    pub computed_score: Option<f64>,
    pub confidence: Option<f64>,
    pub needs_review: bool,
    pub source: String,
    pub updated_at_ms: i64,
}

/// Query filter over dynamic schema values.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SchemaQueryFilter {
    pub schema_id: String,
    #[serde(default)]
    pub equals: HashMap<String, String>,
    #[serde(default)]
    pub min_score: Option<f64>,
    #[serde(default)]
    pub only_needs_review: bool,
    #[serde(default)]
    pub limit: Option<usize>,
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// Ensure the dynamic schema tables and indexes exist on `conn`.
pub fn ensure_dynamic_schema_tables(conn: &Connection) -> StoreResult<()> {
    conn.execute_batch(DYNAMIC_SCHEMA_DDL)?;
    Ok(())
}

/// Create or update a dynamic metadata schema definition.
pub fn upsert_metadata_schema(conn: &Connection, def: &MetadataSchemaDef) -> StoreResult<()> {
    if def.schema_id.trim().is_empty() || def.name.trim().is_empty() {
        return Err(StoreError::InvalidArgument(
            "schema_id and name must not be empty".to_string(),
        ));
    }
    if let Some(ref expr) = def.score_formula {
        // Validate syntax upfront against zeros for all numeric/slider keys.
        let mut zeros = HashMap::new();
        for f in &def.fields {
            if matches!(f.kind, SchemaFieldKind::Number { .. } | SchemaFieldKind::Slider { .. }) {
                zeros.insert(f.key.clone(), 0.0);
            }
        }
        eval_formula(expr, &zeros)?;
    }
    ensure_dynamic_schema_tables(conn)?;
    let now = now_ms();
    let def_json = serde_json::to_string(def)?;
    conn.execute(
        "INSERT INTO metadata_schemas (schema_id, name, target_scope, version, definition_json, created_at_ms, updated_at_ms)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?6)
         ON CONFLICT(schema_id) DO UPDATE SET
           name = excluded.name,
           target_scope = excluded.target_scope,
           version = excluded.version,
           definition_json = excluded.definition_json,
           updated_at_ms = excluded.updated_at_ms",
        params![def.schema_id, def.name, def.target_scope, def.version, def_json, now],
    )?;
    Ok(())
}

pub fn load_metadata_schema(
    conn: &Connection,
    schema_id: &str,
) -> StoreResult<Option<MetadataSchemaDef>> {
    ensure_dynamic_schema_tables(conn)?;
    let raw: Option<String> = conn
        .query_row(
            "SELECT definition_json FROM metadata_schemas WHERE schema_id = ?1",
            params![schema_id],
            |r| r.get(0),
        )
        .optional()?;
    match raw {
        Some(s) => Ok(Some(serde_json::from_str(&s)?)),
        None => Ok(None),
    }
}

pub fn list_metadata_schemas(conn: &Connection) -> StoreResult<Vec<MetadataSchemaDef>> {
    ensure_dynamic_schema_tables(conn)?;
    let mut stmt = conn.prepare(
        "SELECT definition_json FROM metadata_schemas ORDER BY created_at_ms ASC, schema_id ASC",
    )?;
    let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
    let mut out = Vec::new();
    for r in rows {
        out.push(serde_json::from_str(&r?)?);
    }
    Ok(out)
}

/// Validate `values` against `schema` and compute `computed_score` (if numeric weights or
/// `score_formula` are configured).
pub fn validate_and_score(
    schema: &MetadataSchemaDef,
    values: &Map<String, Value>,
) -> StoreResult<Option<f64>> {
    let mut numeric_vars: HashMap<String, f64> = HashMap::new();
    let mut weighted_sum = 0.0;
    let mut has_weights = false;

    for field in &schema.fields {
        let Some(val) = values.get(&field.key) else {
            if field.required {
                return Err(StoreError::InvalidArgument(format!(
                    "missing required schema field '{}'",
                    field.key
                )));
            }
            continue;
        };
        if val.is_null() {
            if field.required {
                return Err(StoreError::InvalidArgument(format!(
                    "required schema field '{}' cannot be null",
                    field.key
                )));
            }
            continue;
        }

        match &field.kind {
            SchemaFieldKind::Number { min, max } | SchemaFieldKind::Slider { min, max } => {
                let Some(num) = val.as_f64() else {
                    return Err(StoreError::InvalidArgument(format!(
                        "field '{}' expects a number",
                        field.key
                    )));
                };
                if !num.is_finite() || num < *min || num > *max {
                    return Err(StoreError::InvalidArgument(format!(
                        "field '{}' value {num} out of range [{min}, {max}]",
                        field.key
                    )));
                }
                numeric_vars.insert(field.key.clone(), num);
                if let Some(w) = field.weight {
                    has_weights = true;
                    let div = field.score_divisor.unwrap_or(1.0).max(1e-9);
                    weighted_sum += w * (num / div);
                }
            }
            SchemaFieldKind::Enum { values: allowed } => {
                let Some(s) = val.as_str() else {
                    return Err(StoreError::InvalidArgument(format!(
                        "enum field '{}' expects a string",
                        field.key
                    )));
                };
                if !allowed.iter().any(|a| a == s) {
                    return Err(StoreError::InvalidArgument(format!(
                        "enum field '{}' value '{s}' not in allowed closed set {:?}",
                        field.key, allowed
                    )));
                }
            }
            SchemaFieldKind::MultiTag {
                values: allowed,
                closed_set,
            } => {
                let Some(arr) = val.as_array() else {
                    return Err(StoreError::InvalidArgument(format!(
                        "multi_tag field '{}' expects an array of strings",
                        field.key
                    )));
                };
                for item in arr {
                    let Some(tag) = item.as_str() else {
                        return Err(StoreError::InvalidArgument(format!(
                            "multi_tag field '{}' elements must be strings",
                            field.key
                        )));
                    };
                    if *closed_set && !allowed.iter().any(|a| a == tag) {
                        return Err(StoreError::InvalidArgument(format!(
                            "multi_tag field '{}' tag '{tag}' violates closed-set taxonomy",
                            field.key
                        )));
                    }
                }
            }
            SchemaFieldKind::Boolean => {
                if !val.is_boolean() {
                    return Err(StoreError::InvalidArgument(format!(
                        "boolean field '{}' expects true/false",
                        field.key
                    )));
                }
            }
            SchemaFieldKind::Text => {
                if !val.is_string() {
                    return Err(StoreError::InvalidArgument(format!(
                        "text field '{}' expects a string",
                        field.key
                    )));
                }
            }
        }
    }

    if let Some(ref expr) = schema.score_formula {
        // Fill omitted numeric fields with 0.0 so partial ratings still compute cleanly.
        for f in &schema.fields {
            if matches!(f.kind, SchemaFieldKind::Number { .. } | SchemaFieldKind::Slider { .. }) {
                numeric_vars.entry(f.key.clone()).or_insert(0.0);
            }
        }
        let score = eval_formula(expr, &numeric_vars)?;
        return Ok(Some((score * 1000.0).round() / 1000.0));
    }

    if has_weights {
        return Ok(Some((weighted_sum * 1000.0).round() / 1000.0));
    }
    Ok(None)
}

/// Validate and persist structured metadata values for an asset.
pub fn upsert_asset_schema_values(
    conn: &Connection,
    asset_id: &str,
    schema_id: &str,
    values: &Map<String, Value>,
    confidence: Option<f64>,
    needs_review: bool,
    source: &str,
) -> StoreResult<AssetSchemaValueRow> {
    let schema = load_metadata_schema(conn, schema_id)?.ok_or_else(|| {
        StoreError::NotFound(format!("metadata schema not found: {schema_id}"))
    })?;
    let computed_score = validate_and_score(&schema, values)?;
    let now = now_ms();
    let values_json = serde_json::to_string(values)?;
    conn.execute(
        "INSERT INTO asset_schema_values (asset_id, schema_id, values_json, computed_score, confidence, needs_review, source, updated_at_ms)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
         ON CONFLICT(asset_id, schema_id) DO UPDATE SET
           values_json = excluded.values_json,
           computed_score = excluded.computed_score,
           confidence = excluded.confidence,
           needs_review = excluded.needs_review,
           source = excluded.source,
           updated_at_ms = excluded.updated_at_ms",
        params![
            asset_id,
            schema_id,
            values_json,
            computed_score,
            confidence,
            if needs_review { 1 } else { 0 },
            source,
            now
        ],
    )?;
    Ok(AssetSchemaValueRow {
        asset_id: asset_id.to_string(),
        schema_id: schema_id.to_string(),
        values: values.clone(),
        computed_score,
        confidence,
        needs_review,
        source: source.to_string(),
        updated_at_ms: now,
    })
}

/// Record a human correction for an asset's schema values (locks `source = "manual"`,
/// `confidence = 1.0`, `needs_review = false`).
pub fn apply_human_schema_correction(
    conn: &Connection,
    asset_id: &str,
    schema_id: &str,
    corrected_values: &Map<String, Value>,
) -> StoreResult<AssetSchemaValueRow> {
    upsert_asset_schema_values(
        conn,
        asset_id,
        schema_id,
        corrected_values,
        Some(1.0),
        false,
        "manual",
    )
}

/// Query assets under a schema sorted by `computed_score DESC`, with dynamic field filtering.
pub fn query_asset_schema_values(
    conn: &Connection,
    filter: &SchemaQueryFilter,
) -> StoreResult<Vec<AssetSchemaValueRow>> {
    ensure_dynamic_schema_tables(conn)?;
    let mut sql = String::from(
        "SELECT asset_id, schema_id, values_json, computed_score, confidence, needs_review, source, updated_at_ms
         FROM asset_schema_values
         WHERE schema_id = ?1",
    );
    if filter.only_needs_review {
        sql.push_str(" AND needs_review = 1");
    }
    if filter.min_score.is_some() {
        sql.push_str(" AND computed_score >= ?2");
    }
    sql.push_str(" ORDER BY computed_score DESC NULLS LAST, updated_at_ms DESC");

    let mut stmt = conn.prepare(&sql)?;
    let map_row = |r: &rusqlite::Row<'_>| -> rusqlite::Result<(String, String, String, Option<f64>, Option<f64>, i64, String, i64)> {
        Ok((
            r.get(0)?,
            r.get(1)?,
            r.get(2)?,
            r.get(3)?,
            r.get(4)?,
            r.get(5)?,
            r.get(6)?,
            r.get(7)?,
        ))
    };

    let raw_rows: Vec<_> = if let Some(ms) = filter.min_score {
        stmt.query_map(params![filter.schema_id, ms], map_row)?
            .collect::<Result<Vec<_>, _>>()?
    } else {
        stmt.query_map(params![filter.schema_id], map_row)?
            .collect::<Result<Vec<_>, _>>()?
    };

    let mut out = Vec::new();
    for (asset_id, schema_id, vjson, computed_score, confidence, nr, source, updated_at_ms) in raw_rows {
        let values: Map<String, Value> = serde_json::from_str(&vjson)?;
        let mut matched = true;
        for (k, expected) in &filter.equals {
            match values.get(k) {
                Some(Value::String(s)) if s == expected => {}
                Some(Value::Array(arr)) if arr.iter().any(|v| v.as_str() == Some(expected.as_str())) => {}
                _ => {
                    matched = false;
                    break;
                }
            }
        }
        if !matched {
            continue;
        }
        out.push(AssetSchemaValueRow {
            asset_id,
            schema_id,
            values,
            computed_score,
            confidence,
            needs_review: nr != 0,
            source,
            updated_at_ms,
        });
        if let Some(lim) = filter.limit {
            if out.len() >= lim {
                break;
            }
        }
    }
    Ok(out)
}

// ---------------------------------------------------------------------------
// Built-in Preset Schema Templates (Phase 4 Task #11 & Phase 5 Tasks #13/#14)
// ---------------------------------------------------------------------------

/// Preset 1: Cinema / Story-Driven Multi-Axis Rating & Dynamic Partition Template.
pub fn preset_media_rating_schema() -> MetadataSchemaDef {
    MetadataSchemaDef {
        schema_id: "preset_media_rating_v1".to_string(),
        name: "剧情向影音多维评分模板".to_string(),
        target_scope: "library".to_string(),
        version: 1,
        fields: vec![
            SchemaFieldDef {
                key: "story".into(),
                label: "剧情".into(),
                kind: SchemaFieldKind::Number { min: 0.0, max: 10.0 },
                required: false,
                weight: Some(0.35),
                score_divisor: None,
            },
            SchemaFieldDef {
                key: "visual".into(),
                label: "颜值".into(),
                kind: SchemaFieldKind::Number { min: 0.0, max: 10.0 },
                required: false,
                weight: Some(0.40),
                score_divisor: None,
            },
            SchemaFieldDef {
                key: "foreplay_ratio".into(),
                label: "前戏/正戏比例".into(),
                kind: SchemaFieldKind::Slider { min: 0.0, max: 100.0 },
                required: false,
                weight: Some(0.25),
                score_divisor: Some(10.0),
            },
            SchemaFieldDef {
                key: "medium_style".into(),
                label: "画风次元".into(),
                kind: SchemaFieldKind::Enum {
                    values: vec!["二次元".into(), "三次元".into(), "3D/CG".into()],
                },
                required: false,
                weight: None,
                score_divisor: None,
            },
            SchemaFieldDef {
                key: "length_tier".into(),
                label: "篇幅".into(),
                kind: SchemaFieldKind::Enum {
                    values: vec!["短篇".into(), "中篇".into(), "长篇".into()],
                },
                required: false,
                weight: None,
                score_divisor: None,
            },
            SchemaFieldDef {
                key: "orientation".into(),
                label: "题材取向".into(),
                kind: SchemaFieldKind::MultiTag {
                    values: vec!["BG".into(), "GL".into(), "BL".into(), "单人".into(), "群像".into()],
                    closed_set: false,
                },
                required: false,
                weight: None,
                score_divisor: None,
            },
        ],
        score_formula: Some(
            "0.35 * story + 0.40 * visual + 0.25 * (foreplay_ratio / 10.0)".to_string(),
        ),
    }
}

/// Preset 2: Commercial Jewelry Closed-Set Product Taxonomy Template (tailored to jewelry DAM).
pub fn preset_jewelry_taxonomy_schema() -> MetadataSchemaDef {
    MetadataSchemaDef {
        schema_id: "preset_jewelry_taxonomy_v1".to_string(),
        name: "商用珠宝受控词表分类模板".to_string(),
        target_scope: "library".to_string(),
        version: 1,
        fields: vec![
            SchemaFieldDef {
                key: "category".into(),
                label: "主类目".into(),
                kind: SchemaFieldKind::Enum {
                    values: vec![
                        "Anel/Inox".into(),
                        "Anel/Luxo".into(),
                        "Anel/Prata".into(),
                        "Brinco/Normal".into(),
                        "Brinco/Inox".into(),
                        "Brinco/Luxo".into(),
                        "Brinco/Prata".into(),
                        "Colar/18K".into(),
                        "Colar/Banhado".into(),
                        "Colar/Inox".into(),
                        "Colar/Luxo".into(),
                        "Colar/Prata".into(),
                        "Pulseira/Banhado".into(),
                        "Pulseira/Inox".into(),
                        "Pulseira/Luxo".into(),
                        "Pulseira/Prata".into(),
                        "Ouro".into(),
                        "Relogio".into(),
                        "Bolsa".into(),
                    ],
                },
                required: true,
                weight: None,
                score_divisor: None,
            },
            SchemaFieldDef {
                key: "material".into(),
                label: "材质".into(),
                kind: SchemaFieldKind::Enum {
                    values: vec![
                        "18K".into(),
                        "Prata".into(),
                        "Inox".into(),
                        "Banhado".into(),
                        "Luxo".into(),
                        "Ouro".into(),
                        "Other".into(),
                    ],
                },
                required: false,
                weight: None,
                score_divisor: None,
            },
            SchemaFieldDef {
                key: "shot_type".into(),
                label: "拍摄构图".into(),
                kind: SchemaFieldKind::Enum {
                    values: vec!["白底棚拍".into(), "模特佩戴".into(), "场景氛围".into(), "局部特写".into()],
                },
                required: false,
                weight: None,
                score_divisor: None,
            },
        ],
        score_formula: None,
    }
}

/// Preset 3: Portrait Outfit & Body Attribute Tagging Template (Phase 5 Task #14).
pub fn preset_portrait_style_schema() -> MetadataSchemaDef {
    MetadataSchemaDef {
        schema_id: "preset_portrait_style_v1".to_string(),
        name: "人物穿搭与视觉属性模板".to_string(),
        target_scope: "library".to_string(),
        version: 1,
        fields: vec![
            SchemaFieldDef {
                key: "outfit_style".into(),
                label: "穿搭风格".into(),
                kind: SchemaFieldKind::MultiTag {
                    values: vec![
                        "礼服".into(),
                        "通勤".into(),
                        "休闲".into(),
                        "泳装/度假".into(),
                        "运动".into(),
                        "街头".into(),
                        "居家".into(),
                    ],
                    closed_set: true,
                },
                required: false,
                weight: None,
                score_divisor: None,
            },
            SchemaFieldDef {
                key: "framing".into(),
                label: "景别".into(),
                kind: SchemaFieldKind::Enum {
                    values: vec!["全身".into(), "半身".into(), "近景特写".into(), "局部细节".into()],
                },
                required: false,
                weight: None,
                score_divisor: None,
            },
            SchemaFieldDef {
                key: "scene".into(),
                label: "场景环境".into(),
                kind: SchemaFieldKind::Enum {
                    values: vec!["酒店/室内".into(), "海边/户外".into(), "街拍".into(), "影棚".into(), "居家".into()],
                },
                required: false,
                weight: None,
                score_divisor: None,
            },
        ],
        score_formula: None,
    }
}

// ---------------------------------------------------------------------------
// Safe Zero-Eval Arithmetic Formula Parser (`+`, `-`, `*`, `/`, `(`, `)`, numbers, identifiers)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
enum Tok {
    Num(f64),
    Ident(String),
    Plus,
    Minus,
    Star,
    Slash,
    LParen,
    RParen,
}

fn tokenize(expr: &str) -> StoreResult<Vec<Tok>> {
    let mut out = Vec::new();
    let bytes = expr.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        let ch = bytes[i] as char;
        if ch.is_ascii_whitespace() {
            i += 1;
            continue;
        }
        match ch {
            '+' => { out.push(Tok::Plus); i += 1; }
            '-' => { out.push(Tok::Minus); i += 1; }
            '*' => { out.push(Tok::Star); i += 1; }
            '/' => { out.push(Tok::Slash); i += 1; }
            '(' => { out.push(Tok::LParen); i += 1; }
            ')' => { out.push(Tok::RParen); i += 1; }
            '0'..='9' | '.' => {
                let start = i;
                while i < bytes.len() && ((bytes[i] as char).is_ascii_digit() || bytes[i] == b'.') {
                    i += 1;
                }
                let n: f64 = expr[start..i].parse().map_err(|_| {
                    StoreError::InvalidArgument(format!("invalid number in formula: {}", &expr[start..i]))
                })?;
                out.push(Tok::Num(n));
            }
            'a'..='z' | 'A'..='Z' | '_' => {
                let start = i;
                while i < bytes.len()
                    && ((bytes[i] as char).is_ascii_alphanumeric() || bytes[i] == b'_')
                {
                    i += 1;
                }
                out.push(Tok::Ident(expr[start..i].to_string()));
            }
            other => {
                return Err(StoreError::InvalidArgument(format!(
                    "unsupported character '{other}' in score formula"
                )));
            }
        }
    }
    Ok(out)
}

struct Parser<'a> {
    toks: &'a [Tok],
    pos: usize,
    vars: &'a HashMap<String, f64>,
}

impl<'a> Parser<'a> {
    fn parse_expr(&mut self) -> StoreResult<f64> {
        let mut lhs = self.parse_term()?;
        while let Some(tok) = self.toks.get(self.pos) {
            match tok {
                Tok::Plus => {
                    self.pos += 1;
                    lhs += self.parse_term()?;
                }
                Tok::Minus => {
                    self.pos += 1;
                    lhs -= self.parse_term()?;
                }
                _ => break,
            }
        }
        Ok(lhs)
    }

    fn parse_term(&mut self) -> StoreResult<f64> {
        let mut lhs = self.parse_factor()?;
        while let Some(tok) = self.toks.get(self.pos) {
            match tok {
                Tok::Star => {
                    self.pos += 1;
                    lhs *= self.parse_factor()?;
                }
                Tok::Slash => {
                    self.pos += 1;
                    let rhs = self.parse_factor()?;
                    if rhs.abs() < 1e-12 {
                        return Err(StoreError::InvalidArgument(
                            "division by zero in score formula".to_string(),
                        ));
                    }
                    lhs /= rhs;
                }
                _ => break,
            }
        }
        Ok(lhs)
    }

    fn parse_factor(&mut self) -> StoreResult<f64> {
        match self.toks.get(self.pos) {
            Some(Tok::Minus) => {
                self.pos += 1;
                Ok(-self.parse_factor()?)
            }
            Some(Tok::Num(n)) => {
                self.pos += 1;
                Ok(*n)
            }
            Some(Tok::Ident(name)) => {
                self.pos += 1;
                self.vars.get(name).copied().ok_or_else(|| {
                    StoreError::InvalidArgument(format!(
                        "unknown variable '{name}' in score formula"
                    ))
                })
            }
            Some(Tok::LParen) => {
                self.pos += 1;
                let inner = self.parse_expr()?;
                if self.toks.get(self.pos) != Some(&Tok::RParen) {
                    return Err(StoreError::InvalidArgument(
                        "unclosed '(' in score formula".to_string(),
                    ));
                }
                self.pos += 1;
                Ok(inner)
            }
            _ => Err(StoreError::InvalidArgument(
                "unexpected end or token in score formula".to_string(),
            )),
        }
    }
}

pub fn eval_formula(expr: &str, vars: &HashMap<String, f64>) -> StoreResult<f64> {
    let toks = tokenize(expr)?;
    if toks.is_empty() {
        return Err(StoreError::InvalidArgument("empty score formula".into()));
    }
    let mut p = Parser { toks: &toks, pos: 0, vars };
    let val = p.parse_expr()?;
    if p.pos != toks.len() {
        return Err(StoreError::InvalidArgument(
            "trailing unexpected tokens in score formula".into(),
        ));
    }
    Ok(val)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn media_rating_preset_computes_weighted_scores_and_filters() {
        let conn = Connection::open_in_memory().unwrap();
        let schema = preset_media_rating_schema();
        upsert_metadata_schema(&conn, &schema).unwrap();

        let v1: Map<String, Value> = serde_json::from_value(json!({
            "story": 8.0,
            "visual": 9.0,
            "foreplay_ratio": 60.0,
            "medium_style": "三次元",
            "length_tier": "长篇"
        }))
        .unwrap();
        // 0.35*8 + 0.40*9 + 0.25*(60/10) = 2.8 + 3.6 + 1.5 = 7.9
        let r1 = upsert_asset_schema_values(&conn, "A1", &schema.schema_id, &v1, Some(0.9), false, "worker_vlm").unwrap();
        assert_eq!(r1.computed_score, Some(7.9));

        let v2: Map<String, Value> = serde_json::from_value(json!({
            "story": 9.5,
            "visual": 9.5,
            "foreplay_ratio": 80.0,
            "medium_style": "二次元",
            "length_tier": "短篇"
        }))
        .unwrap();
        // 0.35*9.5 + 0.40*9.5 + 0.25*8 = 3.325 + 3.8 + 2.0 = 9.125
        let r2 = upsert_asset_schema_values(&conn, "A2", &schema.schema_id, &v2, Some(0.95), false, "manual").unwrap();
        assert_eq!(r2.computed_score, Some(9.125));

        // Sorted descending by computed_score
        let all = query_asset_schema_values(
            &conn,
            &SchemaQueryFilter {
                schema_id: schema.schema_id.clone(),
                ..Default::default()
            },
        )
        .unwrap();
        assert_eq!(all[0].asset_id, "A2");
        assert_eq!(all[1].asset_id, "A1");

        // Dynamic filter by enum value
        let mut eq = HashMap::new();
        eq.insert("medium_style".to_string(), "三次元".to_string());
        let filtered = query_asset_schema_values(
            &conn,
            &SchemaQueryFilter {
                schema_id: schema.schema_id.clone(),
                equals: eq,
                ..Default::default()
            },
        )
        .unwrap();
        assert_eq!(filtered.len(), 1);
        assert_eq!(filtered[0].asset_id, "A1");
    }

    #[test]
    fn jewelry_taxonomy_enforces_closed_set_and_human_correction_clears_review() {
        let conn = Connection::open_in_memory().unwrap();
        let schema = preset_jewelry_taxonomy_schema();
        upsert_metadata_schema(&conn, &schema).unwrap();

        // Drift label rejected by closed-set enum
        let bad: Map<String, Value> = serde_json::from_value(json!({
            "category": "RandomNecklaceTag"
        }))
        .unwrap();
        assert!(upsert_asset_schema_values(&conn, "J1", &schema.schema_id, &bad, Some(0.5), true, "worker_vlm").is_err());

        // Low-confidence valid category enters review queue
        let low_conf: Map<String, Value> = serde_json::from_value(json!({
            "category": "Colar/Banhado",
            "material": "Banhado"
        }))
        .unwrap();
        upsert_asset_schema_values(&conn, "J1", &schema.schema_id, &low_conf, Some(0.62), true, "worker_vlm").unwrap();

        let review_q = query_asset_schema_values(
            &conn,
            &SchemaQueryFilter {
                schema_id: schema.schema_id.clone(),
                only_needs_review: true,
                ..Default::default()
            },
        )
        .unwrap();
        assert_eq!(review_q.len(), 1);

        // Human correction upgrades to Colar/18K and clears needs_review
        let fixed: Map<String, Value> = serde_json::from_value(json!({
            "category": "Colar/18K",
            "material": "18K"
        }))
        .unwrap();
        let row = apply_human_schema_correction(&conn, "J1", &schema.schema_id, &fixed).unwrap();
        assert!(!row.needs_review);
        assert_eq!(row.source, "manual");
        assert_eq!(row.confidence, Some(1.0));
    }
}
