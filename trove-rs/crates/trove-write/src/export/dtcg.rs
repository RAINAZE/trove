//! Design token export and validation.

use super::*;

// ============================================================================
// W3C Design Tokens Community Group (DTCG `.tokens.json`) Export — Zero CORS
// Palettes (sRGB / Display P3 / OKLCH) + Typography + Gradients + CubicBezier
// ============================================================================

/// Encoding format for W3C DTCG `$type: "color"` `$value` payloads.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum DtcgColorFormat {
    /// CSS `#RRGGBB` string (broadest compatibility: Figma Tokens Studio, Style Dictionary,
    /// Tailwind CSS, and Trove's own `.tokens.json` sniffer); full `srgb` / `displayP3` / `oklch`
    /// coordinates are always included under `$extensions["com.trove"]`.
    #[default]
    Hex,
    /// W3C DTCG 2025.10 structured color object `{colorSpace, components, alpha, hex}`.
    ColorObject,
}

/// Options for exporting palettes, typography, and design tokens to a W3C DTCG `.tokens.json` file.
#[derive(Debug, Clone)]
pub struct DtcgExportOptions {
    pub out_dir: PathBuf,
    pub ids: Vec<String>,
    /// Optional output filename stem (`.tokens.json` is appended automatically if absent).
    pub filename: Option<String>,
    pub include_palettes: bool,
    pub include_typography: bool,
    pub include_virtual_tokens: bool,
    pub color_format: DtcgColorFormat,
    /// `"preserve"` | `"srgb"` | `"p3"` (controls preferred `colorSpace` in `ColorObject` mode).
    pub color_profile: String,
    pub force: bool,
}

impl DtcgExportOptions {
    pub fn from_export_options(opts: &ExportOptions) -> Self {
        Self {
            out_dir: opts.out_dir.clone(),
            ids: opts.ids.clone(),
            filename: opts.filename_template.clone(),
            include_palettes: true,
            include_typography: true,
            include_virtual_tokens: true,
            color_format: DtcgColorFormat::Hex,
            color_profile: opts.color_profile.clone(),
            force: opts.force,
        }
    }
}

/// In-memory result of building a W3C DTCG `.tokens.json` document.
#[derive(Debug, Clone)]
pub struct DtcgBuildResult {
    pub document: Value,
    pub color_tokens: usize,
    pub typography_tokens: usize,
    pub gradient_tokens: usize,
    pub cubic_bezier_tokens: usize,
    pub other_tokens: usize,
    pub source_items: usize,
    pub skipped: usize,
}

/// Summary extracted by validating and parsing a W3C DTCG `.tokens.json` document.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct DtcgParsedSummary {
    pub total_tokens: usize,
    pub color_tokens: usize,
    pub typography_tokens: usize,
    pub font_family_tokens: usize,
    pub font_weight_tokens: usize,
    pub gradient_tokens: usize,
    pub cubic_bezier_tokens: usize,
    pub color_hexes: Vec<String>,
    pub font_families: Vec<String>,
}

/// Sanitize a token or group name per W3C DTCG Section 5.1:
/// MUST NOT begin with `$` and MUST NOT contain `{`, `}`, or `.`.
pub fn sanitize_dtcg_key(raw: &str, fallback: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut prev_dash = false;
    for ch in raw.trim().chars() {
        let forbidden = matches!(
            ch,
            '.' | '{' | '}' | '$' | '/' | '\\' | ':' | '"' | '\'' | '<' | '>' | '|' | '?' | '*'
        );
        if ch.is_whitespace() || forbidden || ch.is_control() {
            if !prev_dash && !out.is_empty() {
                out.push('-');
                prev_dash = true;
            }
        } else {
            for lc in ch.to_lowercase() {
                out.push(lc);
            }
            prev_dash = ch == '-';
        }
    }
    let trimmed = out.trim_matches('-').to_string();
    if trimmed.is_empty() {
        fallback.to_string()
    } else {
        trimmed
    }
}

fn alloc_unique_dtcg_key(map: &serde_json::Map<String, Value>, base: &str) -> String {
    if !map.contains_key(base) {
        return base.to_string();
    }
    for n in 2..=10_000 {
        let cand = format!("{base}-{n}");
        if !map.contains_key(&cand) {
            return cand;
        }
    }
    format!("{base}-{}", crate::atomic::now_ms())
}

#[inline]
fn round4(v: f64) -> f64 {
    (v * 10_000.0).round() / 10_000.0
}

#[inline]
fn round2(v: f64) -> f64 {
    (v * 100.0).round() / 100.0
}

#[inline]
fn srgb_u8_to_linear(c: u8) -> f64 {
    let v = (c as f64) / 255.0;
    if v <= 0.04045 {
        v / 12.92
    } else {
        ((v + 0.055) / 1.055).powf(2.4)
    }
}

#[inline]
fn linear_to_srgb_transfer(lin: f64) -> f64 {
    let c = lin.clamp(0.0, 1.0);
    if c <= 0.0031308 {
        12.92 * c
    } else {
        1.055 * c.powf(1.0 / 2.4) - 0.055
    }
}

/// Convert sRGB `[u8; 3]` to gamma-encoded Display P3 `[r, g, b]` in `[0.0, 1.0]`
/// using the exact D65 sRGB -> Display P3 primaries matrix and sRGB/P3 transfer curve.
pub fn srgb_to_display_p3(rgb: [u8; 3]) -> [f64; 3] {
    let rl = srgb_u8_to_linear(rgb[0]);
    let gl = srgb_u8_to_linear(rgb[1]);
    let bl = srgb_u8_to_linear(rgb[2]);
    let p3_r = 0.8224621 * rl + 0.1775380 * gl;
    let p3_g = 0.0331941 * rl + 0.9668058 * gl;
    let p3_b = 0.0170827 * rl + 0.0723974 * gl + 0.9105199 * bl;
    [
        round4(linear_to_srgb_transfer(p3_r)),
        round4(linear_to_srgb_transfer(p3_g)),
        round4(linear_to_srgb_transfer(p3_b)),
    ]
}

#[inline]
fn rgb_to_hex_upper(rgb: [u8; 3]) -> String {
    format!("#{:02X}{:02X}{:02X}", rgb[0], rgb[1], rgb[2])
}

fn parse_hex_color(raw: &str) -> Option<([u8; 3], f64)> {
    let s = raw.trim().strip_prefix('#').unwrap_or(raw.trim());
    match s.len() {
        3 => {
            let r = u8::from_str_radix(&s[0..1], 16).ok()? * 17;
            let g = u8::from_str_radix(&s[1..2], 16).ok()? * 17;
            let b = u8::from_str_radix(&s[2..3], 16).ok()? * 17;
            Some(([r, g, b], 1.0))
        }
        6 => {
            let r = u8::from_str_radix(&s[0..2], 16).ok()?;
            let g = u8::from_str_radix(&s[2..4], 16).ok()?;
            let b = u8::from_str_radix(&s[4..6], 16).ok()?;
            Some(([r, g, b], 1.0))
        }
        8 => {
            let r = u8::from_str_radix(&s[0..2], 16).ok()?;
            let g = u8::from_str_radix(&s[2..4], 16).ok()?;
            let b = u8::from_str_radix(&s[4..6], 16).ok()?;
            let a = u8::from_str_radix(&s[6..8], 16).ok()?;
            Some(([r, g, b], round4((a as f64) / 255.0)))
        }
        _ => None,
    }
}

fn build_dtcg_color_token(
    rgb: [u8; 3],
    alpha: f64,
    ratio: Option<f64>,
    description: Option<String>,
    asset_id: &str,
    opts: &DtcgExportOptions,
) -> Value {
    let hex = rgb_to_hex_upper(rgb);
    let srgb = [
        round4((rgb[0] as f64) / 255.0),
        round4((rgb[1] as f64) / 255.0),
        round4((rgb[2] as f64) / 255.0),
    ];
    let p3 = srgb_to_display_p3(rgb);
    let lch_f32 = trove_types::oklab_to_oklch(trove_types::rgb_to_oklab(rgb));
    let oklch = [
        round4(lch_f32[0] as f64),
        round4(lch_f32[1] as f64),
        round2(lch_f32[2] as f64),
    ];

    let value_node = match opts.color_format {
        DtcgColorFormat::Hex => {
            if alpha < 0.9999 {
                let a_byte = (alpha.clamp(0.0, 1.0) * 255.0).round() as u8;
                json!(format!("{hex}{a_byte:02X}"))
            } else {
                json!(hex)
            }
        }
        DtcgColorFormat::ColorObject => {
            let (space, comps) = if opts.color_profile == "p3" {
                ("display-p3", p3)
            } else {
                ("srgb", srgb)
            };
            json!({
                "colorSpace": space,
                "components": comps,
                "alpha": round4(alpha.clamp(0.0, 1.0)),
                "hex": hex,
            })
        }
    };

    let mut ext_trove = serde_json::Map::new();
    ext_trove.insert("assetId".into(), json!(asset_id));
    if let Some(r) = ratio.filter(|v| v.is_finite() && *v > 0.0) {
        ext_trove.insert("ratio".into(), json!(round4(r)));
    }
    ext_trove.insert("srgb".into(), json!(srgb));
    ext_trove.insert("displayP3".into(), json!(p3));
    ext_trove.insert("oklch".into(), json!(oklch));

    let mut tok = serde_json::Map::new();
    tok.insert("$type".into(), json!("color"));
    tok.insert("$value".into(), value_node);
    if let Some(desc) = description.filter(|d| !d.trim().is_empty()) {
        tok.insert("$description".into(), json!(desc));
    }
    tok.insert(
        "$extensions".into(),
        json!({ "com.trove": Value::Object(ext_trove) }),
    );
    Value::Object(tok)
}

fn infer_css_font_weight(subfamily: Option<&str>, explicit_weight: Option<i64>) -> u16 {
    if let Some(w) = explicit_weight {
        if (100..=1000).contains(&w) {
            return w.clamp(100, 900) as u16;
        }
    }
    let low = subfamily.unwrap_or("").to_ascii_lowercase();
    if low.contains("thin") || low.contains("hairline") {
        100
    } else if low.contains("extralight")
        || low.contains("extra light")
        || low.contains("ultralight")
        || low.contains("ultra light")
    {
        200
    } else if low.contains("light") {
        300
    } else if low.contains("medium") {
        500
    } else if low.contains("semibold")
        || low.contains("semi bold")
        || low.contains("demibold")
        || low.contains("demi bold")
    {
        600
    } else if low.contains("extrabold")
        || low.contains("extra bold")
        || low.contains("ultrabold")
        || low.contains("ultra bold")
    {
        800
    } else if low.contains("black") || low.contains("heavy") {
        900
    } else if low.contains("bold") {
        700
    } else {
        400
    }
}

fn infer_generic_font_family(style_cls: Option<&str>, family: &str) -> &'static str {
    let combined = format!(
        "{} {}",
        style_cls.unwrap_or("").to_ascii_lowercase(),
        family.to_ascii_lowercase()
    );
    if combined.contains("mono")
        || combined.contains("code")
        || combined.contains("fixed")
        || combined.contains("console")
    {
        "monospace"
    } else if combined.contains("sans")
        || combined.contains("grotesk")
        || combined.contains("grotesque")
        || combined.contains("gothic")
        || combined.contains("hei")
    {
        "sans-serif"
    } else if combined.contains("serif")
        || combined.contains("slab")
        || combined.contains("song")
        || combined.contains("ming")
        || combined.contains("garamond")
        || combined.contains("times")
    {
        "serif"
    } else if combined.contains("script")
        || combined.contains("hand")
        || combined.contains("brush")
        || combined.contains("cursive")
        || combined.contains("calligraph")
    {
        "cursive"
    } else {
        "sans-serif"
    }
}

fn is_font_record(rec: &ItemRecord) -> bool {
    if rec.effective_domain() == trove_types::AssetDomain::Typography {
        return true;
    }
    if rec
        .domain_meta
        .as_deref()
        .and_then(|d| d.font_family.as_deref())
        .is_some_and(|s| !s.trim().is_empty())
    {
        return true;
    }
    matches!(
        rec.ext_lower.as_str(),
        "ttf" | "otf" | "ttc" | "woff" | "woff2" | "eot"
    )
}

fn extract_palette_swatches_from_payload(
    payload: &trove_store::AssetPayloadRow,
) -> Vec<(Option<String>, [u8; 3], f64, Option<f64>)> {
    let mut out = Vec::new();
    let json_text = payload
        .body_json
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or(payload.body_text.as_str());
    if let Ok(val) = serde_json::from_str::<Value>(json_text) {
        let mut collect_entry = |name_hint: Option<String>, item: &Value| {
            if let Some(s) = item.as_str() {
                if let Some((rgb, a)) = parse_hex_color(s) {
                    out.push((name_hint, rgb, a, None));
                }
            } else if let Some(obj) = item.as_object() {
                let hex_str = obj
                    .get("hex")
                    .or_else(|| obj.get("color"))
                    .or_else(|| obj.get("value"))
                    .or_else(|| obj.get("$value"))
                    .and_then(|v| v.as_str());
                let name = obj
                    .get("name")
                    .or_else(|| obj.get("label"))
                    .and_then(|v| v.as_str())
                    .map(str::to_string)
                    .or(name_hint);
                let ratio = obj.get("ratio").and_then(|v| v.as_f64());
                if let Some(hs) = hex_str {
                    if let Some((rgb, a)) = parse_hex_color(hs) {
                        out.push((name, rgb, a, ratio));
                    }
                } else if let Some(arr) = obj
                    .get("rgb")
                    .or_else(|| obj.get("color"))
                    .and_then(|v| v.as_array())
                {
                    if arr.len() >= 3 {
                        let r = arr[0].as_u64().unwrap_or(0).min(255) as u8;
                        let g = arr[1].as_u64().unwrap_or(0).min(255) as u8;
                        let b = arr[2].as_u64().unwrap_or(0).min(255) as u8;
                        out.push((name, [r, g, b], 1.0, ratio));
                    }
                }
            }
        };

        if let Some(arr) = val.as_array() {
            for item in arr {
                collect_entry(None, item);
            }
        } else if let Some(obj) = val.as_object() {
            if let Some(arr) = obj
                .get("colors")
                .or_else(|| obj.get("swatches"))
                .or_else(|| obj.get("palette"))
                .and_then(|v| v.as_array())
            {
                for item in arr {
                    collect_entry(None, item);
                }
            } else {
                for (k, v) in obj {
                    if k.starts_with('$') {
                        continue;
                    }
                    collect_entry(Some(k.clone()), v);
                }
            }
        }
    }
    // Fallback: scan plain text `#RRGGBB` literals if JSON had none.
    if out.is_empty() {
        for word in payload
            .body_text
            .split(|c: char| !c.is_ascii_hexdigit() && c != '#')
        {
            if word.starts_with('#') {
                if let Some((rgb, a)) = parse_hex_color(word) {
                    out.push((None, rgb, a, None));
                }
            }
        }
    }
    out
}

fn sanitize_dtcg_tree(val: &Value, depth: usize, token_count: &mut usize) -> Value {
    if depth > 12 {
        return val.clone();
    }
    let Some(obj) = val.as_object() else {
        return val.clone();
    };
    if obj.contains_key("$value") {
        *token_count += 1;
        return val.clone();
    }
    let mut out = serde_json::Map::new();
    for (k, v) in obj {
        if k.starts_with('$') {
            out.insert(k.clone(), v.clone());
        } else {
            let safe_k = sanitize_dtcg_key(k, "token");
            let uniq_k = alloc_unique_dtcg_key(&out, &safe_k);
            out.insert(uniq_k, sanitize_dtcg_tree(v, depth + 1, token_count));
        }
    }
    Value::Object(out)
}

/// Build a W3C Design Tokens Community Group (DTCG `.tokens.json`) JSON document from selected
/// library assets: extracts dominant color palettes, virtual design palettes/gradients/easing
/// curves/token trees, and font/typography tokens (including compound font family weights and
/// OpenType variable axes when available).
///
/// Respects `mcp_context` (`NO_MCP` / Private Vault fail-closed isolation). Zero network / zero CORS.
pub fn build_dtcg_tokens_document(
    l: &Library,
    ids: &[String],
    opts: &DtcgExportOptions,
    mcp_context: bool,
) -> DtcgBuildResult {
    let mut color_group = serde_json::Map::new();
    let mut typo_families = serde_json::Map::new();
    let mut typo_weights = serde_json::Map::new();
    let mut typo_styles = serde_json::Map::new();
    let mut gradient_group = serde_json::Map::new();
    let mut bezier_group = serde_json::Map::new();
    let mut extra_tokens_group = serde_json::Map::new();

    let mut color_tokens = 0usize;
    let mut typography_tokens = 0usize;
    let mut gradient_tokens = 0usize;
    let mut cubic_bezier_tokens = 0usize;
    let mut other_tokens = 0usize;
    let mut source_items = 0usize;
    let mut skipped = 0usize;
    let mut seen_ids: HashSet<&str> = HashSet::new();

    for iid in ids {
        if !seen_ids.insert(iid.as_str()) {
            continue;
        }
        let Some(rec) = resolve_visible_record(l, iid, mcp_context) else {
            skipped += 1;
            continue;
        };
        source_items += 1;
        let item_slug = sanitize_dtcg_key(&rec.name, &sanitize_dtcg_key(&rec.id, "asset"));

        // 1. Virtual design payloads (`palette`, `gradient`, `easing_curve`, `design_tokens`)
        let mut virtual_handled_palette = false;
        if opts.include_virtual_tokens && rec.is_virtual() {
            let payload_opt = l.store.as_ref().and_then(|mtx| {
                let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
                guard.load_asset_payload(&rec.id).ok().flatten()
            });
            if let Some(payload) = payload_opt {
                match payload.payload_kind.as_str() {
                    "palette" if opts.include_palettes => {
                        let swatches = extract_palette_swatches_from_payload(&payload);
                        if !swatches.is_empty() {
                            virtual_handled_palette = true;
                            let mut sub = serde_json::Map::new();
                            sub.insert("$type".into(), json!("color"));
                            if !rec.annotation.is_empty() {
                                sub.insert("$description".into(), json!(rec.annotation.as_str()));
                            }
                            for (idx, (name_opt, rgb, alpha, ratio)) in
                                swatches.into_iter().enumerate()
                            {
                                let fallback = format!("swatch-{}", idx + 1);
                                let raw_k = name_opt.as_deref().unwrap_or(&fallback);
                                let k = alloc_unique_dtcg_key(
                                    &sub,
                                    &sanitize_dtcg_key(raw_k, &fallback),
                                );
                                let desc = Some(format!(
                                    "{} ({})",
                                    name_opt.as_deref().unwrap_or(&fallback),
                                    rec.name
                                ));
                                sub.insert(
                                    k,
                                    build_dtcg_color_token(rgb, alpha, ratio, desc, &rec.id, opts),
                                );
                                color_tokens += 1;
                            }
                            let gk = alloc_unique_dtcg_key(&color_group, &item_slug);
                            color_group.insert(gk, Value::Object(sub));
                        }
                    }
                    "gradient" => {
                        let raw_json = payload
                            .body_json
                            .as_deref()
                            .filter(|s| !s.trim().is_empty())
                            .unwrap_or(payload.body_text.as_str());
                        if let Ok(val) = serde_json::from_str::<Value>(raw_json) {
                            let stops_arr = val
                                .get("stops")
                                .or_else(|| val.get("$value"))
                                .and_then(|v| v.as_array())
                                .or_else(|| val.as_array());
                            if let Some(stops) = stops_arr {
                                let mut dtcg_stops = Vec::new();
                                let n = stops.len().max(1);
                                for (si, st) in stops.iter().enumerate() {
                                    let col = st
                                        .get("color")
                                        .or_else(|| st.get("hex"))
                                        .and_then(|v| v.as_str())
                                        .or_else(|| st.as_str())
                                        .and_then(parse_hex_color);
                                    if let Some((rgb, _)) = col {
                                        let pos = st
                                            .get("position")
                                            .or_else(|| st.get("offset"))
                                            .and_then(|v| v.as_f64())
                                            .unwrap_or_else(|| {
                                                if n > 1 {
                                                    si as f64 / (n - 1) as f64
                                                } else {
                                                    0.0
                                                }
                                            })
                                            .clamp(0.0, 1.0);
                                        dtcg_stops.push(json!({
                                            "color": rgb_to_hex_upper(rgb),
                                            "position": round4(pos),
                                        }));
                                    }
                                }
                                if !dtcg_stops.is_empty() {
                                    let gk = alloc_unique_dtcg_key(&gradient_group, &item_slug);
                                    gradient_group.insert(
                                        gk,
                                        json!({
                                            "$type": "gradient",
                                            "$value": dtcg_stops,
                                            "$description": rec.name,
                                            "$extensions": { "com.trove": { "assetId": rec.id } },
                                        }),
                                    );
                                    gradient_tokens += 1;
                                }
                            }
                        }
                    }
                    "easing_curve" => {
                        let raw_json = payload
                            .body_json
                            .as_deref()
                            .filter(|s| !s.trim().is_empty())
                            .unwrap_or(payload.body_text.as_str());
                        if let Ok(val) = serde_json::from_str::<Value>(raw_json) {
                            let arr_opt = val
                                .get("points")
                                .or_else(|| val.get("cubicBezier"))
                                .or_else(|| val.get("$value"))
                                .and_then(|v| v.as_array())
                                .or_else(|| val.as_array());
                            if let Some(arr) = arr_opt {
                                let nums: Vec<f64> =
                                    arr.iter().filter_map(|v| v.as_f64()).collect();
                                if nums.len() == 4 && nums.iter().all(|v| v.is_finite()) {
                                    let gk = alloc_unique_dtcg_key(&bezier_group, &item_slug);
                                    bezier_group.insert(
                                        gk,
                                        json!({
                                            "$type": "cubicBezier",
                                            "$value": [round4(nums[0]), round4(nums[1]), round4(nums[2]), round4(nums[3])],
                                            "$description": rec.name,
                                            "$extensions": { "com.trove": { "assetId": rec.id } },
                                        }),
                                    );
                                    cubic_bezier_tokens += 1;
                                }
                            }
                        }
                    }
                    "design_tokens" => {
                        let raw_json = payload
                            .body_json
                            .as_deref()
                            .filter(|s| !s.trim().is_empty())
                            .unwrap_or(payload.body_text.as_str());
                        if let Ok(val) = serde_json::from_str::<Value>(raw_json) {
                            let mut sub_count = 0usize;
                            let sanitized = sanitize_dtcg_tree(&val, 0, &mut sub_count);
                            if sub_count > 0 {
                                let gk = alloc_unique_dtcg_key(&extra_tokens_group, &item_slug);
                                extra_tokens_group.insert(gk, sanitized);
                                other_tokens += sub_count;
                            }
                        }
                    }
                    _ => {}
                }
            }
        }

        // 2. Dominant color palette swatches extracted on any asset (`rec.palettes` / `first_palette_color`)
        if opts.include_palettes && !virtual_handled_palette {
            let mut swatches: Vec<([u8; 3], Option<f64>)> = rec
                .palettes
                .iter()
                .map(|&(rgb, ratio_x100)| {
                    let ratio = if ratio_x100 > 0 {
                        Some((ratio_x100 as f64) / 10_000.0)
                    } else {
                        None
                    };
                    (rgb, ratio)
                })
                .collect();
            if swatches.is_empty() {
                if let Some(rgb) = rec.first_palette_color {
                    swatches.push((rgb, Some(1.0)));
                }
            }
            if !swatches.is_empty() {
                let mut sub = serde_json::Map::new();
                sub.insert("$type".into(), json!("color"));
                sub.insert(
                    "$description".into(),
                    json!(format!("Palette extracted from {}", rec.name)),
                );
                for (idx, (rgb, ratio)) in swatches.into_iter().enumerate() {
                    let role = match idx {
                        0 => "primary".to_string(),
                        1 => "secondary".to_string(),
                        2 => "accent".to_string(),
                        _ => format!("swatch-{}", idx + 1),
                    };
                    let pct_desc = ratio
                        .map(|r| format!(" ({:.1}%)", r * 100.0))
                        .unwrap_or_default();
                    let desc = Some(format!("Swatch {}{} from {}", idx + 1, pct_desc, rec.name));
                    sub.insert(
                        role,
                        build_dtcg_color_token(rgb, 1.0, ratio, desc, &rec.id, opts),
                    );
                    color_tokens += 1;
                }
                let gk = alloc_unique_dtcg_key(&color_group, &item_slug);
                color_group.insert(gk, Value::Object(sub));
            }
        }

        // 3. Typography & Font tokens (`fontFamily`, `fontWeight`, composite `typography`)
        if opts.include_typography && is_font_record(rec) {
            let store_dm = l.store.as_ref().and_then(|mtx| {
                let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
                guard.load_asset_domain_meta(&rec.id).ok().flatten()
            });
            let font_family = store_dm
                .as_ref()
                .and_then(|d| d.font_family.as_deref())
                .or_else(|| {
                    rec.domain_meta
                        .as_deref()
                        .and_then(|d| d.font_family.as_deref())
                })
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or(rec.name.as_str())
                .to_string();
            let font_subfamily = store_dm
                .as_ref()
                .and_then(|d| d.font_subfamily.as_deref())
                .or_else(|| {
                    rec.domain_meta
                        .as_deref()
                        .and_then(|d| d.font_subfamily.as_deref())
                })
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string);
            let font_style_cls = store_dm
                .as_ref()
                .and_then(|d| d.font_style_cls.as_deref())
                .or_else(|| {
                    rec.domain_meta
                        .as_deref()
                        .and_then(|d| d.font_style_cls.as_deref())
                })
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string);
            let font_license = store_dm
                .as_ref()
                .and_then(|d| d.font_license.as_deref())
                .or_else(|| {
                    rec.domain_meta
                        .as_deref()
                        .and_then(|d| d.font_license.as_deref())
                })
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string);
            let variable_axes: Option<Value> = store_dm
                .as_ref()
                .and_then(|d| d.font_axes_json.as_deref())
                .and_then(|raw| serde_json::from_str::<Value>(raw).ok());

            let generic_fallback =
                infer_generic_font_family(font_style_cls.as_deref(), &font_family);
            let family_stack = json!([font_family, generic_fallback]);
            let family_slug = sanitize_dtcg_key(&font_family, &item_slug);

            if !typo_families.contains_key(&family_slug) {
                let mut f_ext = serde_json::Map::new();
                f_ext.insert("assetId".into(), json!(rec.id));
                if let Some(ref cls) = font_style_cls {
                    f_ext.insert("styleClass".into(), json!(cls));
                }
                if let Some(ref lic) = font_license {
                    f_ext.insert("license".into(), json!(lic));
                }
                if let Some(ref axes) = variable_axes {
                    f_ext.insert("variableAxes".into(), axes.clone());
                }
                typo_families.insert(
                    family_slug.clone(),
                    json!({
                        "$type": "fontFamily",
                        "$value": family_stack,
                        "$description": format!("Font family {}", font_family),
                        "$extensions": { "com.trove": Value::Object(f_ext) },
                    }),
                );
                typography_tokens += 1;
            }

            // Collect weights from compound font family members if present, otherwise single asset.
            let mut style_variants: Vec<(String, u16, bool)> = Vec::new();
            if rec.effective_representation() == trove_types::AssetRepresentation::Compound {
                if let Some(ref mtx) = l.store {
                    let members = {
                        let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
                        guard.load_asset_members(&rec.id).unwrap_or_default()
                    };
                    for mem in members {
                        if mem.is_missing {
                            continue;
                        }
                        let sub = if !mem.sub_label.trim().is_empty() {
                            mem.sub_label.trim().to_string()
                        } else {
                            "Regular".to_string()
                        };
                        let w = infer_css_font_weight(Some(&sub), mem.weight_value);
                        let is_italic = sub.to_ascii_lowercase().contains("italic")
                            || sub.to_ascii_lowercase().contains("oblique");
                        style_variants.push((sub, w, is_italic));
                    }
                }
            }
            if style_variants.is_empty() {
                let sub = font_subfamily
                    .clone()
                    .unwrap_or_else(|| "Regular".to_string());
                let w = infer_css_font_weight(Some(&sub), None);
                let is_italic = sub.to_ascii_lowercase().contains("italic")
                    || sub.to_ascii_lowercase().contains("oblique");
                style_variants.push((sub, w, is_italic));
            }

            let is_display = font_style_cls
                .as_deref()
                .is_some_and(|c| c.to_ascii_lowercase().contains("display"));
            let is_mono = generic_fallback == "monospace";

            for (sub_label, weight, is_italic) in style_variants {
                let variant_slug = sanitize_dtcg_key(
                    &format!("{family_slug}-{sub_label}"),
                    &format!("{family_slug}-{weight}"),
                );
                let wk = alloc_unique_dtcg_key(&typo_weights, &variant_slug);
                typo_weights.insert(
                    wk,
                    json!({
                        "$type": "fontWeight",
                        "$value": weight,
                        "$description": format!("{} {}", font_family, sub_label),
                    }),
                );
                typography_tokens += 1;

                let (font_size_px, line_height, letter_spacing_px) = if is_display || weight >= 700
                {
                    (32.0, 1.2, -0.32)
                } else if is_mono {
                    (14.0, 1.5, 0.0)
                } else {
                    (16.0, 1.5, 0.0)
                };

                let mut s_ext = serde_json::Map::new();
                s_ext.insert("assetId".into(), json!(rec.id));
                s_ext.insert("subfamily".into(), json!(sub_label));
                s_ext.insert(
                    "fontStyle".into(),
                    json!(if is_italic { "italic" } else { "normal" }),
                );
                if let Some(ref cls) = font_style_cls {
                    s_ext.insert("styleClass".into(), json!(cls));
                }
                if let Some(ref lic) = font_license {
                    s_ext.insert("license".into(), json!(lic));
                }
                if let Some(ref axes) = variable_axes {
                    s_ext.insert("variableAxes".into(), axes.clone());
                }

                let sk = alloc_unique_dtcg_key(&typo_styles, &variant_slug);
                typo_styles.insert(
                    sk,
                    json!({
                        "$type": "typography",
                        "$description": format!("{} {}", font_family, sub_label),
                        "$value": {
                            "fontFamily": family_stack,
                            "fontSize": { "value": font_size_px, "unit": "px" },
                            "fontWeight": weight,
                            "letterSpacing": { "value": letter_spacing_px, "unit": "px" },
                            "lineHeight": line_height,
                        },
                        "$extensions": { "com.trove": Value::Object(s_ext) },
                    }),
                );
                typography_tokens += 1;
            }
        }
    }

    let mut root = serde_json::Map::new();
    root.insert(
        "$description".into(),
        json!(format!(
            "W3C Design Tokens exported from Trove library '{}'",
            l.name
        )),
    );
    let mut meta_ext = serde_json::Map::new();
    meta_ext.insert("format".into(), json!("w3c-dtcg"));
    meta_ext.insert("specVersion".into(), json!("2025.10"));
    meta_ext.insert("libraryName".into(), json!(l.name));
    if let Some(ref lid) = l.library_id {
        meta_ext.insert("libraryId".into(), json!(lid));
    }
    meta_ext.insert("colorProfile".into(), json!(opts.color_profile));
    meta_ext.insert("sourceItemCount".into(), json!(source_items));
    root.insert(
        "$extensions".into(),
        json!({ "com.trove": Value::Object(meta_ext) }),
    );

    if !color_group.is_empty() {
        let mut color_obj = serde_json::Map::new();
        color_obj.insert("$type".into(), json!("color"));
        for (k, v) in color_group {
            color_obj.insert(k, v);
        }
        root.insert("color".into(), Value::Object(color_obj));
    }
    if !typo_families.is_empty() || !typo_weights.is_empty() || !typo_styles.is_empty() {
        let mut typo_obj = serde_json::Map::new();
        if !typo_families.is_empty() {
            let mut fm = serde_json::Map::new();
            fm.insert("$type".into(), json!("fontFamily"));
            for (k, v) in typo_families {
                fm.insert(k, v);
            }
            typo_obj.insert("family".into(), Value::Object(fm));
        }
        if !typo_weights.is_empty() {
            let mut wm = serde_json::Map::new();
            wm.insert("$type".into(), json!("fontWeight"));
            for (k, v) in typo_weights {
                wm.insert(k, v);
            }
            typo_obj.insert("weight".into(), Value::Object(wm));
        }
        if !typo_styles.is_empty() {
            let mut sm = serde_json::Map::new();
            sm.insert("$type".into(), json!("typography"));
            for (k, v) in typo_styles {
                sm.insert(k, v);
            }
            typo_obj.insert("style".into(), Value::Object(sm));
        }
        root.insert("typography".into(), Value::Object(typo_obj));
    }
    if !gradient_group.is_empty() {
        let mut gm = serde_json::Map::new();
        gm.insert("$type".into(), json!("gradient"));
        for (k, v) in gradient_group {
            gm.insert(k, v);
        }
        root.insert("gradient".into(), Value::Object(gm));
    }
    if !bezier_group.is_empty() {
        let mut bm = serde_json::Map::new();
        bm.insert("$type".into(), json!("cubicBezier"));
        for (k, v) in bezier_group {
            bm.insert(k, v);
        }
        root.insert("cubicBezier".into(), Value::Object(bm));
    }
    if !extra_tokens_group.is_empty() {
        root.insert("tokens".into(), Value::Object(extra_tokens_group));
    }

    DtcgBuildResult {
        document: Value::Object(root),
        color_tokens,
        typography_tokens,
        gradient_tokens,
        cubic_bezier_tokens,
        other_tokens,
        source_items,
        skipped,
    }
}

fn dtcg_output_filename(l: &Library, opts: &DtcgExportOptions) -> String {
    let raw = opts
        .filename
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| {
            if l.name.trim().is_empty() {
                "design"
            } else {
                l.name.as_str()
            }
        });
    let stripped = raw
        .strip_suffix(".tokens.json")
        .or_else(|| raw.strip_suffix(".json"))
        .unwrap_or(raw);
    let safe_stem = sanitize_path_segment(stripped, "design");
    format!("{safe_stem}.tokens.json")
}

/// Build dry-run preview lines for W3C DTCG `.tokens.json` export.
pub fn preview_export_dtcg(
    lib_path: &Path,
    loaded_lib: Option<&Library>,
    opts: &DtcgExportOptions,
    mcp_context: bool,
) -> WResult<Vec<String>> {
    let owned;
    let l = match loaded_lib {
        Some(existing) => existing,
        None => {
            owned = Library::open_auto(lib_path, None, None).map_err(WriteError::Io)?;
            &owned
        }
    };
    let built = build_dtcg_tokens_document(l, &opts.ids, opts, mcp_context);
    let fname = dtcg_output_filename(l, opts);
    Ok(vec![
        format!(
            "导出 W3C DTCG Design Tokens 到 {}/{}（来源 {} 条，色板 {} 项，排版 {} 项，渐变 {} 项，缓动 {} 项）",
            opts.out_dir.display(),
            fname,
            built.source_items,
            built.color_tokens,
            built.typography_tokens,
            built.gradient_tokens,
            built.cubic_bezier_tokens,
        ),
    ])
}

/// Export selected library items as a standards-compliant W3C DTCG `.tokens.json` file
/// strictly outside the library directory (zero overwrite, zero network, zero CORS).
pub fn execute_export_dtcg(
    lib_path: &Path,
    loaded_lib: Option<&Library>,
    opts: &DtcgExportOptions,
    mcp_context: bool,
) -> WResult<Value> {
    if !opts.force {
        return Err(WriteError::BadRequest(
            "export.dtcg：真跑需要显式 force=True".into(),
        ));
    }
    let out_dir = validate_out_dir(lib_path, &opts.out_dir.to_string_lossy())?;
    let owned;
    let l = match loaded_lib {
        Some(existing) => existing,
        None => {
            owned = Library::open_auto(lib_path, None, None).map_err(WriteError::Io)?;
            &owned
        }
    };

    let built = build_dtcg_tokens_document(l, &opts.ids, opts, mcp_context);
    let fname = dtcg_output_filename(l, opts);
    let payload = serde_json::to_vec_pretty(&built.document)
        .map_err(|e| WriteError::Io(format!("serialize DTCG JSON failed: {e}")))?;

    let (mut f, dst) = create_unique_file(&out_dir, &out_dir, &fname)?;
    if let Err(e) = f.write_all(&payload).and_then(|_| f.write_all(b"\n")) {
        let _ = fs::remove_file(&dst);
        return Err(WriteError::Io(e.to_string()));
    }
    let sz = (payload.len() + 1) as u64;
    let dst_str = dst.to_string_lossy().into_owned();

    let mut notes = Vec::new();
    if built.skipped > 0 {
        notes.push(format!("{} 条条目不可见或不存在，已跳过", built.skipped));
    }

    Ok(json!({
        "exported": 1,
        "failed": 0,
        "skipped": built.skipped,
        "bytes": sz,
        "out_dir": out_dir.to_string_lossy().into_owned(),
        "files": [dst_str.clone()],
        "items": [{
            "id": "dtcg",
            "name": fname,
            "target": dst_str,
            "bytes": sz,
            "mode": "dtcg",
            "src_w": 0,
            "src_h": 0,
            "dst_w": 0,
            "dst_h": 0,
        }],
        "errors": [],
        "notes": notes,
        "warnings": [],
        "datalessItems": [],
        "datalessBytes": 0,
        "tokenStats": {
            "sourceItems": built.source_items,
            "colorTokens": built.color_tokens,
            "typographyTokens": built.typography_tokens,
            "gradientTokens": built.gradient_tokens,
            "cubicBezierTokens": built.cubic_bezier_tokens,
            "otherTokens": built.other_tokens,
        }
    }))
}

fn walk_dtcg_summary(
    node: &Value,
    inherited_type: Option<&str>,
    depth: usize,
    out: &mut DtcgParsedSummary,
) -> Result<(), String> {
    if depth > 16 {
        return Err("DTCG token tree exceeds maximum nesting depth".into());
    }
    let Some(obj) = node.as_object() else {
        return Ok(());
    };
    let cur_type = obj.get("$type").and_then(|v| v.as_str()).or(inherited_type);

    if let Some(val) = obj.get("$value") {
        out.total_tokens += 1;
        match cur_type.unwrap_or("").to_ascii_lowercase().as_str() {
            "color" => {
                out.color_tokens += 1;
                if let Some(hex) = val.as_str() {
                    if hex.starts_with('#') {
                        out.color_hexes.push(hex.to_string());
                    }
                } else if let Some(hex) = val.get("hex").and_then(|v| v.as_str()) {
                    out.color_hexes.push(hex.to_string());
                }
            }
            "typography" => {
                out.typography_tokens += 1;
                if let Some(ff) = val.get("fontFamily") {
                    if let Some(s) = ff.as_str() {
                        out.font_families.push(s.to_string());
                    } else if let Some(first) = ff
                        .as_array()
                        .and_then(|a| a.first())
                        .and_then(|v| v.as_str())
                    {
                        out.font_families.push(first.to_string());
                    }
                }
            }
            "fontfamily" => {
                out.font_family_tokens += 1;
                if let Some(s) = val.as_str() {
                    out.font_families.push(s.to_string());
                } else if let Some(first) = val
                    .as_array()
                    .and_then(|a| a.first())
                    .and_then(|v| v.as_str())
                {
                    out.font_families.push(first.to_string());
                }
            }
            "fontweight" => {
                out.font_weight_tokens += 1;
            }
            "gradient" => {
                out.gradient_tokens += 1;
            }
            "cubicbezier" => {
                out.cubic_bezier_tokens += 1;
            }
            _ => {}
        }
        return Ok(());
    }

    for (k, child) in obj {
        if k.starts_with('$') {
            continue;
        }
        if k.contains('.') || k.contains('{') || k.contains('}') {
            return Err(format!("invalid W3C DTCG token/group key: {k:?}"));
        }
        walk_dtcg_summary(child, cur_type, depth + 1, out)?;
    }
    Ok(())
}

/// Validate a W3C DTCG `.tokens.json` JSON document (checking key rules & inherited `$type`)
/// and return a structured summary of its tokens.
pub fn parse_dtcg_tokens_summary(doc: &Value) -> Result<DtcgParsedSummary, String> {
    if !doc.is_object() {
        return Err("DTCG root must be a JSON object".into());
    }
    let mut out = DtcgParsedSummary::default();
    walk_dtcg_summary(doc, None, 0, &mut out)?;
    Ok(out)
}
