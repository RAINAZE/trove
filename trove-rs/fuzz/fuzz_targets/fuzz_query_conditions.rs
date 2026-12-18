#![no_main]

use libfuzzer_sys::fuzz_target;
use std::collections::HashMap;
use trove_conditions::{
    compile_aspect_ratio, compile_conditions, describe_conditions, detect_static_contradictions,
    diagnose_and_relax, validate_conditions, EvalContext, JsonEvalItem,
};
use trove_core::query::{parse_date_value, parse_random_seed, parse_sort, split_query};

fuzz_target!(|data: &[u8]| {
    let text = String::from_utf8_lossy(data);

    // 1. Query DSL tokenizer, date parser, sort parser, aspect ratio parser (must NEVER panic).
    let _ = split_query(&text);
    let _ = parse_date_value(&text);
    let _ = parse_sort(&text);
    let _ = parse_random_seed(&text);
    let _ = compile_aspect_ratio(&text);

    // 2. JSON conditions validator, compiler, evaluator, describer & MUS conflict solver.
    if let Ok(val) = serde_json::from_str::<serde_json::Value>(&text) {
        let _ = validate_conditions(&val);
        let _ = describe_conditions(&val);
        let _ = detect_static_contradictions(&val);
        let folders: HashMap<String, String> = HashMap::new();
        let ctx = EvalContext::simple(&folders);
        let compiled = compile_conditions(&val, &ctx);
        let sample_val = serde_json::json!({
            "id": "FUZZ000000001",
            "name": "sample_design",
            "ext": "png",
            "size": 102400,
            "width": 1920,
            "height": 1080,
            "star": 4,
            "tags": ["ui", "design"],
            "folders": ["F1"],
            "btime": 1700000000000i64,
            "mtime": 1700000000000i64,
        });
        let sample_item = JsonEvalItem::wrap(&sample_val);
        let _ = compiled.matches(&sample_item);
        let _ = diagnose_and_relax(
            &val,
            0,
            |cand| {
                let c = compile_conditions(cand, &ctx);
                usize::from(c.matches(&sample_item))
            },
            None::<fn(&str, &serde_json::Value) -> Vec<f64>>,
            4,
        );
    }
});
