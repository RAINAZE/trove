use super::*;

fn parse_num_range_opt(raw: &str, op: &str, min_v: f64, max_v: f64) -> Option<(f64, f64)> {
    let s = raw.trim().trim_end_matches('%').trim_end_matches('°');
    if let Some((a, b)) = s.split_once("..") {
        let lo = a.trim().trim_end_matches('%').trim_end_matches('°').parse::<f64>().ok()?;
        let hi = b.trim().trim_end_matches('%').trim_end_matches('°').parse::<f64>().ok()?;
        return Some((lo.clamp(min_v, max_v), hi.clamp(min_v, max_v)));
    }
    let v = s.parse::<f64>().ok()?.clamp(min_v, max_v);
    Some(match op {
        ">=" => (v, max_v),
        ">" => (v + 0.0001, max_v),
        "<=" => (min_v, v),
        "<" => (min_v, v - 0.0001),
        _ => ((v - 3.0).max(min_v), (v + 3.0).min(max_v)),
    })
}

pub(super) fn compile_token_filter(
    lead_neg: bool,
    f: &str,
    op: &str,
    raw: &str,
    lib: &Library,
    mcp_context: bool,
) -> Option<TokenFilter> {
    let cmp_op = CmpOp::parse(op);
    let neg = lead_neg ^ (cmp_op == CmpOp::Ne);
    match f {
        "tag" => {
            let expanded: Vec<String> = expand_tag_ontology_term(
                &raw.to_lowercase(),
                Some(&lib.tag_synonyms),
                Some(&lib.tag_parents),
            )
            .into_iter()
            .collect();
            let matcher = TagMatcher::from_expanded(expanded.clone());
            Some(TokenFilter::Tag { expanded, matcher, neg })
        }
        "name" | "url" | "annotation" | "prompt" | "model" | "generator" | "lora" | "seed"
        | "sampler" | "camera" | "lens" | "font" | "license" | "fontstyle" | "arch" => {
            let field = match f {
                "name" => StrField::Name,
                "url" => StrField::Url,
                "annotation" => StrField::Annotation,
                "prompt" => StrField::Prompt,
                "model" => StrField::Model,
                "generator" => StrField::Generator,
                "lora" => StrField::Lora,
                "seed" => StrField::Seed,
                "sampler" => StrField::Sampler,
                "camera" => StrField::Camera,
                "lens" => StrField::Lens,
                "font" => StrField::FontFamily,
                "license" => StrField::FontLicense,
                "fontstyle" => StrField::FontStyle,
                _ => StrField::AigcArch,
            };
            Some(TokenFilter::StrContains { field, val: raw.to_lowercase(), neg })
        }
        "person" => Some(TokenFilter::Person { val: raw.to_lowercase(), neg }),
        "triage" => parse_triage_val(raw).map(|val| TokenFilter::U8Eq { field: U8Field::Triage, val, neg }),
        "color" => {
            let target = if let Some(rgb) = hex_to_rgb(raw) {
                ColorTarget::HexLab(rgb_to_oklab(rgb))
            } else {
                ColorTarget::Bucket(raw.trim().to_ascii_lowercase())
            };
            Some(TokenFilter::Color { target, neg })
        }
        "tone" => {
            let norm = raw.trim().to_ascii_lowercase().replace('_', "-");
            let mapped = match norm.as_str() {
                "高短" | "高短调" => "high-short".to_string(),
                "高中" | "高中调" => "high-mid".to_string(),
                "高长" | "高长调" => "high-long".to_string(),
                "中短" | "中短调" => "mid-short".to_string(),
                "中中" | "中中调" => "mid-mid".to_string(),
                "中长" | "中长调" => "mid-long".to_string(),
                "低短" | "低短调" => "low-short".to_string(),
                "低中" | "低中调" => "low-mid".to_string(),
                "低长" | "低长调" => "low-long".to_string(),
                "全长" | "全长调" | "双峰" | "剪影" | "bimodal" | "full" => "full-bimodal".to_string(),
                _ => norm,
            };
            Some(TokenFilter::ToneOptics {
                filter: ToneOpticsToken::ToneClass(mapped),
                neg,
            })
        }
        "tonekey" => parse_num_range_opt(raw, op, 0.0, 100.0).map(|(lo, hi)| {
            TokenFilter::ToneOptics {
                filter: ToneOpticsToken::KeyRange(lo, hi),
                neg,
            }
        }),
        "contrast" => {
            let norm = raw.trim().to_ascii_lowercase();
            let range = match norm.as_str() {
                "short" | "soft" | "low" | "短" | "短调" | "柔" => Some((0.0, 38.0)),
                "mid" | "medium" | "中" | "中调" => Some((38.0, 68.0)),
                "long" | "hard" | "high" | "长" | "长调" | "硬" => Some((68.0, 100.0)),
                _ => parse_num_range_opt(raw, op, 0.0, 100.0),
            };
            range.map(|(lo, hi)| TokenFilter::ToneOptics {
                filter: ToneOpticsToken::ContrastRange(lo, hi),
                neg,
            })
        }
        "hue" => parse_num_range_opt(raw, op, 0.0, 360.0).map(|(lo, hi)| {
            TokenFilter::ToneOptics {
                filter: ToneOpticsToken::HueRange(lo, hi),
                neg,
            }
        }),
        "chroma" => {
            let norm = raw.trim().to_ascii_lowercase();
            let range = match norm.as_str() {
                "bw" | "gray" | "grayscale" | "achromatic" | "黑白" | "无彩" => Some((0.0, 7.0)),
                "muted" | "soft" | "淡雅" | "莫兰迪" | "低饱和" => Some((7.0, 24.0)),
                "natural" | "mid" | "自然" => Some((24.0, 48.0)),
                "vivid" | "rich" | "浓郁" | "高饱和" => Some((48.0, 100.0)),
                _ => parse_num_range_opt(raw, op, 0.0, 100.0),
            };
            range.map(|(lo, hi)| TokenFilter::ToneOptics {
                filter: ToneOpticsToken::ChromaRange(lo, hi),
                neg,
            })
        }
        "temp" => {
            let norm = raw.trim().to_ascii_lowercase();
            let range = match norm.as_str() {
                "cool" | "cold" | "冷" | "冷调" => Some((-100.0, -15.0)),
                "neutral" | "中性" => Some((-15.0, 15.0)),
                "warm" | "暖" | "暖调" => Some((15.0, 100.0)),
                _ => parse_num_range_opt(raw, op, -100.0, 100.0),
            };
            range.map(|(lo, hi)| TokenFilter::ToneOptics {
                filter: ToneOpticsToken::TempRange(lo, hi),
                neg,
            })
        }
        "split" => {
            let norm = raw.trim().to_ascii_lowercase().replace('_', "-");
            let mapped = match norm.as_str() {
                "青橙" | "tealorange" => "teal-orange".to_string(),
                "冷暗" | "冷暗部" => "cool-shadow".to_string(),
                "暖高光" | "暖亮" => "warm-highlight".to_string(),
                "双色" | "双色调" => "duotone".to_string(),
                _ => norm,
            };
            Some(TokenFilter::ToneOptics {
                filter: ToneOpticsToken::SplitTone(mapped),
                neg,
            })
        }
        "black" => {
            let norm = raw.trim().to_ascii_lowercase();
            let want = matches!(norm.as_str(), "lifted" | "matte" | "fade" | "true" | "1" | "抬黑");
            Some(TokenFilter::ToneOptics {
                filter: ToneOpticsToken::BlackLifted(want),
                neg,
            })
        }
        "type" => Some(TokenFilter::TypeGroup { group: raw.trim().to_ascii_lowercase(), neg }),
        "ext" => Some(TokenFilter::Ext { val: raw.to_lowercase(), neg }),
        "folder" => {
            let mut sc = lib.folder_scope(raw);
            if mcp_context {
                sc.retain(|fid| lib.is_folder_mcp_visible(fid));
            }
            Some(TokenFilter::Folder {
                raw: raw.to_string(),
                raw_low: raw.to_lowercase(),
                scope: if sc.is_empty() { None } else { Some(sc) },
                neg,
            })
        }
        "btime" | "mtime" | "createtime" | "timestamp" | "taken" | "shot" => {
            let dates = if f == "shot" { people::shot_range(raw).or_else(|| parse_date_value(raw)) } else { parse_date_value(raw) };
            dates.map(|(lo, hi)| {
                let field = match f {
                    "btime" | "createtime" => DateField::Btime,
                    "taken" => DateField::TakenAt,
                    "shot" => DateField::Shot,
                    _ => DateField::Mtime,
                };
                TokenFilter::Date { field, op: cmp_op, lo: lo as f64, hi: hi as f64, neg }
            })
        }
        "domain" => AssetDomain::from_key(raw).map(|d| TokenFilter::U8Eq { field: U8Field::Domain, val: d as u8, neg }),
        "rep" | "representation" => {
            AssetRepresentation::from_key(raw).map(|r| TokenFilter::U8Eq { field: U8Field::Representation, val: r as u8, neg })
        }
        "subtype" => AssetSubtype::from_key(raw).map(|s| TokenFilter::U8Eq { field: U8Field::Subtype, val: s as u8, neg }),
        "compound" => CompoundKind::from_key(raw).map(|c| TokenFilter::U8Eq { field: U8Field::CompoundKind, val: c as u8, neg }),
        "trait" | "has" => {
            let rlow = raw.trim().to_ascii_lowercase();
            if matches!(rlow.as_str(), "markers" | "bookmarks" | "marker") {
                Some(TokenFilter::Num {
                    field: NumField::VideoBookmarks,
                    op: CmpOp::Gt,
                    target: 0.0,
                    neg,
                })
            } else if rlow == "log" {
                Some(TokenFilter::LogProfile {
                    val: String::new(),
                    norm_val: String::new(),
                    any: true,
                    neg,
                })
            } else if matches!(rlow.as_str(), "audio" | "sound") {
                Some(TokenFilter::HasAudio { want: true, neg })
            } else if matches!(rlow.as_str(), "transcript" | "subtitles" | "subtitle") {
                Some(TokenFilter::Trait {
                    bit: trait_bits::HAS_TRANSCRIPT | trait_bits::TIMED_SUBTITLE,
                    neg,
                })
            } else if matches!(rlow.as_str(), "links" | "link") {
                Some(TokenFilter::HasSparse {
                    kind: SparsePresenceKind::Links,
                    neg,
                })
            } else if matches!(rlow.as_str(), "revisions" | "revision" | "revs") {
                Some(TokenFilter::HasSparse {
                    kind: SparsePresenceKind::Revisions,
                    neg,
                })
            } else if rlow == "c2pa" {
                Some(TokenFilter::HasSparse {
                    kind: SparsePresenceKind::C2pa,
                    neg,
                })
            } else if matches!(rlow.as_str(), "vlm" | "ai_enrichment") {
                Some(TokenFilter::HasSparse {
                    kind: SparsePresenceKind::Vlm,
                    neg,
                })
            } else if rlow == "quality" {
                Some(TokenFilter::HasSparse {
                    kind: SparsePresenceKind::Quality,
                    neg,
                })
            } else {
                trait_bit_from_name(raw).map(|bit| TokenFilter::Trait { bit, neg })
            }
        }
        "codec" => Some(TokenFilter::VideoCodec {
            val: raw.trim().to_ascii_lowercase(),
            neg,
        }),
        "ratio" => Some(TokenFilter::AspectRatio {
            target: compile_aspect_ratio(raw),
            neg,
        }),
        "res" => resolution_tier_name_to_rank(raw).map(|rank| TokenFilter::ResolutionTier {
            rank,
            op: cmp_op,
            neg: lead_neg,
        }),
        "hasaudio" => parse_bool_flag(raw).map(|want| TokenFilter::HasAudio { want, neg }),
        "silent" | "mute" => parse_bool_flag(raw).map(|s| TokenFilter::HasAudio { want: !s, neg }),
        "log" => {
            let rlow = raw.trim().to_ascii_lowercase();
            if matches!(rlow.as_str(), "any" | "1" | "true" | "yes") {
                Some(TokenFilter::LogProfile {
                    val: String::new(),
                    norm_val: String::new(),
                    any: true,
                    neg,
                })
            } else if matches!(rlow.as_str(), "0" | "false" | "no" | "none") {
                Some(TokenFilter::LogProfile {
                    val: String::new(),
                    norm_val: String::new(),
                    any: true,
                    neg: !neg,
                })
            } else {
                let norm_val: String = rlow.chars().filter(|c| c.is_alphanumeric()).collect();
                Some(TokenFilter::LogProfile {
                    val: rlow,
                    norm_val,
                    any: false,
                    neg,
                })
            }
        }
        "bitrate" => {
            let parse_br = |part: &str| -> Option<f64> {
                let s = part.trim().to_ascii_lowercase();
                if let Some(p) = s.strip_suffix("mbps").or_else(|| s.strip_suffix('m')) {
                    return p.trim().parse::<f64>().ok().map(|v| v * 1000.0);
                }
                if let Some(p) = s.strip_suffix("kbps").or_else(|| s.strip_suffix('k')) {
                    return p.trim().parse::<f64>().ok();
                }
                s.parse::<f64>().ok().map(|v| v * 1000.0)
            };
            if matches!(cmp_op, CmpOp::Eq | CmpOp::Ne) {
                if let Some((a, b)) = raw.trim().split_once("..") {
                    if let (Some(lo), Some(hi)) = (parse_br(a), parse_br(b)) {
                        return Some(TokenFilter::NumRange {
                            field: NumField::VideoBitrateKbps,
                            lo: lo.min(hi),
                            hi: lo.max(hi),
                            neg,
                        });
                    }
                }
            }
            parse_br(raw).map(|target| TokenFilter::Num {
                field: NumField::VideoBitrateKbps,
                op: cmp_op,
                target,
                neg: lead_neg,
            })
        }
        "lang" => Some(TokenFilter::CodeLang { val: raw.to_lowercase(), neg }),
        "key" => Some(TokenFilter::AudioKey {
            val: raw.to_lowercase(),
            camelot: normalize_key_to_camelot(raw),
            neg,
        }),
        "ucs" => Some(TokenFilter::AudioUcs { val: raw.to_lowercase(), neg }),
        "site" => {
            let h = extract_url_host_raw(raw)
                .map(str::to_ascii_lowercase)
                .unwrap_or_else(|| raw.trim().trim_start_matches('.').to_ascii_lowercase());
            if h.is_empty() {
                None
            } else {
                let dot_host = format!(".{h}");
                Some(TokenFilter::Site { host: h, dot_host, neg })
            }
        }
        "pbr" => {
            let rlow = raw.trim().to_ascii_lowercase();
            if matches!(rlow.as_str(), "any" | "1" | "true" | "yes") {
                Some(TokenFilter::PbrSlot { mask: 0, any: true, neg })
            } else {
                let mut mask = 0u16;
                for part in rlow.split([',', '+', '|']) {
                    let p = part.trim();
                    if p.is_empty() {
                        continue;
                    }
                    if let Some(b) = pbr_slot_name_to_mask(p) {
                        mask |= b;
                    } else {
                        return None;
                    }
                }
                (mask != 0).then_some(TokenFilter::PbrSlot { mask, any: false, neg })
            }
        }
        "cjk" => {
            let mask = match raw.trim().to_ascii_lowercase().as_str() {
                "sc" | "zh-hans" | "cn" => 1 << 0,
                "tc" | "zh-hant" | "tw" | "hk" => 1 << 1,
                "jp" | "ja" => 1 << 2,
                "kr" | "ko" => 1 << 3,
                "1" | "true" | "yes" | "any" => 0xFF,
                _ => return None,
            };
            Some(TokenFilter::FontCjk { mask, neg })
        }
        "duration" => {
            if matches!(cmp_op, CmpOp::Eq | CmpOp::Ne) {
                if let Some((lo, hi)) = parse_num_range(raw, true) {
                    return Some(TokenFilter::NumRange {
                        field: NumField::Duration,
                        lo,
                        hi,
                        neg,
                    });
                }
            }
            parse_duration_filter(raw).map(|target| TokenFilter::Num {
                field: NumField::Duration,
                op: cmp_op,
                target,
                neg: lead_neg,
            })
        }
        "unwatched" => parse_bool_flag(raw).map(|u| TokenFilter::Watched { want: !u, neg }),
        "watched" => parse_bool_flag(raw).map(|want| TokenFilter::Watched { want, neg }),
        "playcount" => {
            if matches!(cmp_op, CmpOp::Eq | CmpOp::Ne) {
                if let Some((lo, hi)) = parse_num_range(raw, false) {
                    return Some(TokenFilter::PlayCountRange { lo, hi, neg });
                }
            }
            parse_num_filter(raw).map(|target| TokenFilter::PlayCount {
                op: cmp_op,
                target,
                neg: lead_neg,
            })
        }
        "lastviewed" => {
            let parse_days = |part: &str| -> Option<f64> {
                let s = part.trim().to_ascii_lowercase();
                let num = s
                    .strip_suffix("days")
                    .or_else(|| s.strip_suffix("day"))
                    .or_else(|| s.strip_suffix('d'))
                    .unwrap_or(&s)
                    .trim();
                num.parse::<f64>().ok().filter(|v| v.is_finite() && *v >= 0.0)
            };
            if matches!(cmp_op, CmpOp::Eq | CmpOp::Ne) {
                if let Some((a, b)) = raw.trim().split_once("..") {
                    if let (Some(lo), Some(hi)) = (parse_days(a), parse_days(b)) {
                        return Some(TokenFilter::LastViewedDaysRange {
                            lo: lo.min(hi),
                            hi: lo.max(hi),
                            neg,
                        });
                    }
                }
            }
            parse_days(raw).map(|target_days| TokenFilter::LastViewedDays {
                op: cmp_op,
                target_days,
                neg: lead_neg,
            })
        }
        "aesthetic" | "sharp" | "sharpness" | "blur" => {
            let qf = match f {
                "aesthetic" => QualNumField::Aesthetic,
                "blur" => QualNumField::Blur,
                _ => QualNumField::Sharp,
            };
            if matches!(cmp_op, CmpOp::Eq | CmpOp::Ne) {
                if let Some((lo, hi)) = parse_num_range(raw, false) {
                    return Some(TokenFilter::QualNumRange {
                        field: qf,
                        lo,
                        hi,
                        neg,
                    });
                }
            }
            parse_num_filter(raw).map(|target| TokenFilter::QualNum {
                field: qf,
                op: cmp_op,
                target,
                neg: lead_neg,
            })
        }
        "is" => {
            let rlow = raw.trim().to_ascii_lowercase();
            match rlow.as_str() {
                "blur" | "blurry" => Some(TokenFilter::QualFlag {
                    flag: QualFlagKind::Blur,
                    neg,
                }),
                "eyesclosed" | "eyes_closed" | "eyes-closed" | "blink" => {
                    Some(TokenFilter::QualFlag {
                        flag: QualFlagKind::EyesClosed,
                        neg,
                    })
                }
                "utility" | "junk" => Some(TokenFilter::QualFlag {
                    flag: QualFlagKind::Utility,
                    neg,
                }),
                "missing" => Some(TokenFilter::QualFlag {
                    flag: QualFlagKind::Missing,
                    neg,
                }),
                "c2pa" => Some(TokenFilter::HasSparse {
                    kind: SparsePresenceKind::C2pa,
                    neg,
                }),
                "watched" => Some(TokenFilter::Watched { want: true, neg }),
                "unwatched" => Some(TokenFilter::Watched { want: false, neg }),
                _ => None,
            }
        }
        "vlm" | "caption" | "style" | "lighting" | "mood" => {
            let field = match f {
                "caption" => VlmTextField::Caption,
                "style" => VlmTextField::Style,
                "lighting" => VlmTextField::Lighting,
                "mood" => VlmTextField::Mood,
                _ => VlmTextField::Any,
            };
            Some(TokenFilter::VlmText {
                field,
                val: raw.to_lowercase(),
                neg,
            })
        }
        "link" => {
            let rlow = raw.trim().to_ascii_lowercase();
            if matches!(rlow.as_str(), "any" | "1" | "true" | "yes") {
                Some(TokenFilter::LinkKind {
                    mask: 0,
                    any: true,
                    none: false,
                    neg,
                })
            } else if matches!(rlow.as_str(), "none" | "0" | "false" | "no") {
                Some(TokenFilter::LinkKind {
                    mask: 0,
                    any: false,
                    none: true,
                    neg,
                })
            } else {
                let mut mask = 0u8;
                for part in rlow.split([',', '+', '|']) {
                    let p = part.trim();
                    if p.is_empty() {
                        continue;
                    }
                    if let Some(b) = link_kind_bit(p) {
                        mask |= b;
                    } else {
                        return None;
                    }
                }
                (mask != 0).then_some(TokenFilter::LinkKind {
                    mask,
                    any: false,
                    none: false,
                    neg,
                })
            }
        }
        "revs" | "revisions" => {
            if matches!(cmp_op, CmpOp::Eq | CmpOp::Ne) {
                if let Some((lo, hi)) = parse_num_range(raw, false) {
                    return Some(TokenFilter::RevCountRange { lo, hi, neg });
                }
            }
            parse_num_filter(raw).map(|target| TokenFilter::RevCount {
                op: cmp_op,
                target,
                neg: lead_neg,
            })
        }
        "c2pa" => {
            let rlow = raw.trim().to_ascii_lowercase();
            if matches!(rlow.as_str(), "any" | "1" | "true" | "yes") {
                Some(TokenFilter::C2pa {
                    mode: C2paFilterMode::Any,
                    neg,
                })
            } else if rlow == "no" {
                Some(TokenFilter::C2pa {
                    mode: C2paFilterMode::Source("none"),
                    neg,
                })
            } else if let Some(src) = normalize_c2pa_source(&rlow) {
                Some(TokenFilter::C2pa {
                    mode: C2paFilterMode::Source(src),
                    neg,
                })
            } else {
                Some(TokenFilter::C2pa {
                    mode: C2paFilterMode::Issuer(raw.to_lowercase()),
                    neg,
                })
            }
        }
        "comments" => Some(TokenFilter::Comments {
            val: raw.to_lowercase(),
            neg,
        }),
        _ => {
            let nf = match f {
                "star" => NumField::Star,
                "w" => NumField::Width,
                "h" => NumField::Height,
                "px" => NumField::Px,
                "steps" => NumField::Steps,
                "cfg" => NumField::Cfg,
                "iso" => NumField::Iso,
                "aperture" => NumField::Aperture,
                "shutter" => NumField::Shutter,
                "focal" | "focallength" => NumField::FocalLength,
                "members" => NumField::Members,
                "peoplecount" => NumField::PeopleCount,
                "bpm" => NumField::Bpm,
                "lufs" => NumField::Lufs,
                "tris" | "triangles" => NumField::MeshTriangles,
                "pages" => NumField::PageCount,
                "fps" => NumField::VideoFps,
                "markers" | "bookmarks" => NumField::VideoBookmarks,
                _ => NumField::Size,
            };
            if matches!(cmp_op, CmpOp::Eq | CmpOp::Ne) {
                if let Some((lo, hi)) = parse_num_range(raw, false) {
                    return Some(TokenFilter::NumRange {
                        field: nf,
                        lo,
                        hi,
                        neg,
                    });
                }
            }
            parse_num_filter(raw).map(|target| TokenFilter::Num {
                field: nf,
                op: cmp_op,
                target,
                neg: lead_neg,
            })
        }
    }
}
