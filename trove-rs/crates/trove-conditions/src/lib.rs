//! Eagle-compatible condition DSL spec, validator, text describer, and
//! pre-compiled hot-path evaluator (`compile_conditions`).

pub mod eval;
pub mod filters;
pub mod mus;
pub mod schema;
pub mod spec;
pub mod validate;

pub use eval::{
    aspect_ratio_matches, aspect_ratio_matches_compiled, compile_aspect_ratio, compile_conditions,
    expand_tag_ontology_term, link_kind_bit, normalize_c2pa_source, normalize_key_to_camelot,
    pbr_slot_name_to_mask, resolution_tier_name_to_rank, resolution_tier_rank, with_alnum_lower,
    AspectTarget, CompiledConditions, EvalContext, EvalItem, JsonEvalItem,
};
pub use mus::{
    detect_static_contradictions, diagnose_and_relax, rule_numeric_unit_scale, MusDiagnosis,
    RelaxationSuggestion, StaticConflict,
};
pub use schema::{
    conditions_json_schema, conditions_schema_bundle, conditions_schema_bundle_json,
    method_label_en, prop_label_en, SCHEMA_VERSION,
};
pub use spec::{
    canon_prop, default_rule, fields_meta, is_no_value_method, method_label, option_label,
    prop_def, PropDef, PropKind, COLOR_METHODS, DATE_METHODS, ENUM_EQ_METHODS, FONT_METHODS,
    MAX_ABS_NUMBER, MAX_CONDITIONS, MAX_RULES, NUMERIC_METHODS, PROPERTY_ORDER, RATING_METHODS,
    SET_METHODS, STRING_METHODS,
};
pub use validate::{
    count_rules, describe_conditions, unsupported_properties, validate_conditions, validate_rule,
};
