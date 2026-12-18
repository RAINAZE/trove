//! Local, immutable delivery snapshots and the anonymous customer review protocol.
//! The browser sees a random package identifier and one-based positions only.

use super::*;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

/// Fingerprint output-affecting catalog data and the current filesystem revision.
/// This is a change detector, not a content-integrity hash. Never hydrate cloud files.
pub(super) fn source_signature(
    lib: &Library,
    rec: &ItemRecord,
    recipe: &str,
    folder: Option<&Path>,
) -> Result<String, String> {
    let stat = rec.original.as_deref().and_then(|path| {
        if !path.is_absolute() {
            return None;
        }
        let meta = fs::metadata(path).ok()?;
        Some((meta.len(), trove_core::cache::stat_mtime_ns(&meta)))
    });
    let mut hash = Sha256::new();
    let camera = rec.exif.as_deref().and_then(|v| v.camera.as_deref());
    hash.update(serde_json::to_vec(&(
        recipe, &rec.name, &*rec.ext, rec.size, rec.btime, rec.mtime_opt(), rec.width,
        rec.height, camera, rec.exif.as_deref().and_then(|v| v.taken_at_ms), folder, stat,
    )).map_err(|e| e.to_string())?);
    if rec.is_virtual() || rec.compound_count > 1
        || rec.effective_representation() == trove_types::AssetRepresentation::Compound
    {
        if let Some(store) = &lib.store {
            let guard = store.lock().unwrap_or_else(|e| e.into_inner());
            if rec.is_virtual() {
                let payload = guard.load_asset_payload(&rec.id).map_err(|e| e.to_string())?;
                hash.update(serde_json::to_vec(&payload).map_err(|e| e.to_string())?);
            } else {
                let members = guard.load_asset_members(&rec.id).map_err(|e| e.to_string())?;
                hash.update(serde_json::to_vec(&members).map_err(|e| e.to_string())?);
            }
        }
    }
    Ok(format!("{:x}", hash.finalize()))
}

#[derive(Deserialize, Serialize)]
struct Stamp {
    id: String,
    sequence: usize,
    signature: String,
}

#[derive(Deserialize)]
struct Failure {
    id: String,
    sequence: usize,
    reason: FailureReason,
}

// Keep arbitrary diagnostics, filenames and paths out of long-lived manifests.
#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
enum FailureReason {
    Missing,
    Cloud,
    Blocked,
    Cancelled,
    Output,
}

#[derive(Deserialize)]
struct Candidate {
    id: String,
    name: Option<String>,
    signature: Option<String>,
    #[serde(default)]
    mark: u8,
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum Request {
    Compare {
        previous: Vec<Stamp>,
        #[serde(default)]
        failures: Vec<Failure>,
        current: Vec<Candidate>,
    },
    Page { package: String, count: usize },
    Response { package: String, raw: String, sent: Vec<Candidate>, current: Vec<Candidate> },
}

/// The customer's file is untrusted. Never take an asset ID, path, or command from it.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Response {
    schema: String,
    package: String,
    choices: Vec<Choice>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Choice {
    number: usize,
    mark: u8,
    note: String,
}

fn compare(previous: Vec<Stamp>, failures: Vec<Failure>, current: Vec<Candidate>) -> Result<Value, String> {
    // Reserve every attempted number, including holes left by failed exports.
    let mut last = 0;
    let mut numbers = HashSet::new();
    let mut by_id = HashMap::new();
    let entries = previous.iter().map(|e| (&e.id, e.sequence, Some(&e.signature), None))
        .chain(failures.iter().map(|e| (&e.id, e.sequence, None, Some(&e.reason))));
    for (id, sequence, signature, reason) in entries.clone() {
        if sequence == 0 || !numbers.insert(sequence) || by_id.insert(id, (sequence, signature, reason)).is_some() {
            return Err("delivery_sequence".into());
        }
        last = last.max(sequence);
    }
    let mut seen = HashSet::new();
    let mut rows = Vec::with_capacity(current.len());
    for item in current {
        if !seen.insert(item.id.clone()) {
            return Err("delivery_duplicates".into());
        }
        let old = by_id.get(&item.id).copied();
        let sequence = if let Some((number, _, _)) = old {
            number
        } else {
            last = last.checked_add(1).ok_or("delivery_sequence")?;
            last
        };
        let state = match (&item.signature, old) {
            (None, _) => "unavailable",
            (Some(_), None) => "added",
            (Some(_), Some((_, _, Some(_)))) => "failed",
            (Some(signature), Some((_, Some(original), _))) if original == signature => "unchanged",
            _ => "modified",
        };
        let mut row = json!({"id": item.id, "sequence": sequence, "state": state,
            "signature": item.signature, "name": item.name});
        if state == "failed" {
            row["reason"] = json!(old.and_then(|(_, _, reason)| reason));
        }
        rows.push(row);
    }
    for (id, sequence, _, _) in entries {
        if !seen.contains(id) {
            rows.push(json!({"id": id, "sequence": sequence, "state": "removed"}));
        }
    }
    Ok(Value::Array(rows))
}

fn response(package: String, raw: &str, sent: Vec<Candidate>, current: Vec<Candidate>) -> Result<Value, String> {
    let invalid = "invalid_customer_review";
    let data: Response = serde_json::from_str(raw).map_err(|_| invalid)?;
    if data.schema != "trove-review-1" || data.package != package || data.choices.len() > sent.len() {
        return Err(invalid.into());
    }
    let now: HashMap<_, _> = current.iter().map(|item| (&item.id, item)).collect();
    let mut seen = HashSet::new();
    let mut rows = Vec::with_capacity(data.choices.len());
    for choice in data.choices {
        let number = choice.number;
        if number == 0 || !seen.insert(number) || choice.mark > 2 || choice.note.chars().count() > 1000
            || choice.note.chars().any(|c| c.is_control() && !matches!(c, '\n' | '\t' | '\r'))
        {
            return Err(invalid.into());
        }
        let original = sent.get(number - 1).ok_or(invalid)?;
        let note = choice.note.trim();
        if choice.mark == 0 && note.is_empty() {
            continue;
        }
        let local = now.get(&original.id).filter(|e| e.signature.is_some());
        let state = match local {
            None => "unavailable",
            Some(e) if e.signature != original.signature || (choice.mark != 0 && e.mark != original.mark && e.mark != choice.mark) => "conflict",
            Some(e) if choice.mark == e.mark && note.is_empty() => "unchanged",
            _ => "ready",
        };
        rows.push(json!({"number": number, "id": original.id, "mark":choice.mark, "note":note,
            "local": local.map(|e| e.mark), "name": local.and_then(|e| e.name.as_ref()), "state":state}));
    }
    rows.sort_unstable_by_key(|e| e["number"].as_u64());
    Ok(Value::Array(rows))
}

pub fn customer_delivery_json(raw: &str) -> Result<String, String> {
    let request: Request = serde_json::from_str(raw).map_err(|e| e.to_string())?;
    let result = match request {
        Request::Compare { previous, failures, current } => compare(previous, failures, current)?,
        Request::Page { package, count } => {
            if package.len() != 36 || !package.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-')
                || count == 0 || count > 500_000
            {
                return Err("invalid_customer_package".into());
            }
            Value::String(include_str!("review.html")
                .replace("__PACKAGE__", &package)
                .replace("__COUNT__", &count.to_string()))
        }
        Request::Response { package, raw, sent, current } => response(package, &raw, sent, current)?,
    };
    serde_json::to_string(&result).map_err(|e| e.to_string())
}
