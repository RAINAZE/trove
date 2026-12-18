//! AI overlay (OCR, people), OKLab color similarity, and Gemma BPE tokenizer C-ABI exports.

use serde_json::{json, Value};
use std::collections::HashMap;
use std::ffi::CStr;
use std::os::raw::c_char;
use std::path::Path;

use crate::tokenizer::GemmaTokenizer;
use crate::{cstr_opt, ffi_guard, into_c_string, TroveLib};

pub struct TroveGemmaTok {
    inner: GemmaTokenizer,
}

#[no_mangle]
pub extern "C" fn trove_lib_set_ocr_json(lib: *mut TroveLib, json_utf8: *const c_char) -> i32 {
    ffi_guard(-1, || {
        if lib.is_null() || json_utf8.is_null() {
            return -1;
        }
        let Some(s) = cstr_opt(json_utf8) else {
            return 0;
        };
        let Ok(map) = serde_json::from_str::<HashMap<String, String>>(s) else {
            return -1;
        };
        let handle = unsafe { &*lib };
        let _wguard = handle.lock_write();
        let mut l = handle.write_lib();
        l.set_ocr_map(map) as i32
    })
}

#[derive(serde::Deserialize)]
#[serde(untagged, deny_unknown_fields)]
enum PeopleUpdate {
    Items { changes: HashMap<String, Vec<String>> },
    All(HashMap<String, Vec<String>>),
}

#[test]
fn people_update_distinguishes_deltas_from_an_item_named_changes() {
    let parse = serde_json::from_str::<PeopleUpdate>;
    assert!(matches!(parse(r#"{"changes":["Alice"]}"#), Ok(PeopleUpdate::All(_))));
    assert!(matches!(parse(r#"{"changes":{"photo":[]}}"#), Ok(PeopleUpdate::Items { .. })));
    assert!(matches!(parse("{}"), Ok(PeopleUpdate::All(_))));
    assert!(parse(r#"{"changes":{"photo":[]},"other":["Bob"]}"#).is_err());
}

#[no_mangle]
pub extern "C" fn trove_lib_replace_people_json(lib: *mut TroveLib, json_utf8: *const c_char) -> i32 {
    ffi_guard(-1, || {
        if lib.is_null() || json_utf8.is_null() {
            return -1;
        }
        let Ok(s) = (unsafe { CStr::from_ptr(json_utf8).to_str() }) else {
            return -1;
        };
        let update = if s.trim().is_empty() {
            PeopleUpdate::All(HashMap::new())
        } else {
            let Ok(m) = serde_json::from_str::<PeopleUpdate>(s) else {
                return -1;
            };
            m
        };
        let handle = unsafe { &*lib };
        let _wguard = handle.lock_write();
        let mut l = handle.write_lib();
        match update {
            PeopleUpdate::Items { changes } => l.set_people_map(changes) as i32,
            PeopleUpdate::All(map) => l.replace_people_map(map) as i32,
        }
    })
}

#[no_mangle]
pub extern "C" fn trove_lib_oklab_similar_json(
    lib: *const TroveLib,
    item_idx: u32,
    limit: u32,
) -> *mut c_char {
    ffi_guard(std::ptr::null_mut(), || {
        if lib.is_null() || limit == 0 {
            return std::ptr::null_mut();
        }
        let handle = unsafe { &*lib };
        let l = handle.read_lib();
        let hits = l.oklab_similar(item_idx as usize, limit as usize);
        let arr: Vec<Value> = hits
            .into_iter()
            .filter_map(|(idx, dist_sq)| {
                let rec = l.records.get(idx)?;
                Some(json!({
                    "idx": idx,
                    "id": rec.id,
                    "distSq": dist_sq,
                }))
            })
            .collect();
        into_c_string(Value::Array(arr).to_string())
    })
}

#[no_mangle]
pub extern "C" fn trove_gemma_tok_load(json_path_utf8: *const c_char) -> *mut TroveGemmaTok {
    ffi_guard(std::ptr::null_mut(), || {
        let Some(p) = cstr_opt(json_path_utf8) else {
            return std::ptr::null_mut();
        };
        match GemmaTokenizer::load(Path::new(p)) {
            Ok(inner) => Box::into_raw(Box::new(TroveGemmaTok { inner })),
            Err(_) => std::ptr::null_mut(),
        }
    })
}

#[no_mangle]
pub extern "C" fn trove_gemma_tok_free(tok: *mut TroveGemmaTok) {
    ffi_guard((), || {
        if !tok.is_null() {
            unsafe {
                drop(Box::from_raw(tok));
            }
        }
    });
}

#[no_mangle]
pub extern "C" fn trove_gemma_tok_encode(
    tok: *const TroveGemmaTok,
    text_utf8: *const c_char,
    lowercase: bool,
    max_len: usize,
    out_ids: *mut i32,
) -> usize {
    ffi_guard(0, || {
        if tok.is_null() || out_ids.is_null() || max_len == 0 {
            return 0;
        }
        let text = if text_utf8.is_null() {
            ""
        } else {
            unsafe { CStr::from_ptr(text_utf8).to_str().unwrap_or("") }
        };
        let t = unsafe { &*tok };
        let ids = t.inner.encode(text, lowercase, max_len);
        let n = ids.len().min(max_len);
        unsafe {
            std::ptr::copy_nonoverlapping(ids.as_ptr(), out_ids, n);
        }
        n
    })
}
