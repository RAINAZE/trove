//! Local, per-library work records. The asset catalog is never opened by this module.
mod rebind;

use crate::schema::apply_connection_pragmas;
use rusqlite::{params, Connection, OpenFlags, OptionalExtension, TransactionBehavior};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{collections::HashSet, path::Path};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

#[derive(Deserialize)]
struct Request {
    library: String,
    #[serde(default)]
    kind: String,
    id: Option<String>,
    #[serde(default)]
    offset: usize,
    limit: Option<usize>,
    #[serde(default)]
    member_offset: usize,
    member_limit: Option<usize>,
    #[serde(default)]
    changes: Vec<Change>,
    rebind: Option<rebind::Request>,
    #[serde(default)]
    migrate: bool,
    #[serde(default)]
    summary: bool,
}

#[derive(Deserialize)]
struct Change {
    kind: String,
    id: String,
    record: Option<Value>,
    expected: Option<String>,
}

pub fn records(
    root: &Path,
    key: &str,
    raw: &str,
    write: bool,
) -> std::result::Result<Value, String> {
    access(root, key, raw, write).map_err(|e| e.to_string())
}

fn revision(c: &Connection, kind: &str, id: &str) -> rusqlite::Result<Option<String>> {
    c.query_row(
        "SELECT coalesce(json_extract(doc,'$.revision'),'') FROM work WHERE kind=? AND id=?",
        params![kind, id],
        |row| row.get(0),
    )
    .optional()
}

fn access(root: &Path, key: &str, raw: &str, write: bool) -> Result<Value> {
    let q: Request = serde_json::from_str(raw)?;
    if key != q.library
        || key.is_empty()
        || !key
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
    {
        return Err("Invalid workspace identity".into());
    }
    let base = root.join("workspaces");
    let dir = base.join(key);
    let file = dir.join("records.sqlite");
    if base.is_symlink() || dir.is_symlink() || file.is_symlink() {
        return Err("Workspace path cannot be a symbolic link".into());
    }
    if !write && !file.try_exists()? {
        return Ok(json!([]));
    }
    if write {
        std::fs::create_dir_all(&dir)?;
    }
    let mut flags = OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NOFOLLOW;
    if write {
        flags |= OpenFlags::SQLITE_OPEN_CREATE;
    }
    let canonical = dir.canonicalize()?;
    if canonical != root.canonicalize()?.join("workspaces").join(key) {
        return Err("Workspace path escaped the state directory".into());
    }
    let mut c = Connection::open_with_flags(canonical.join("records.sqlite"), flags)?;
    apply_connection_pragmas(&c)?;
    if write {
        let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
        tx.execute_batch(
            "CREATE TABLE IF NOT EXISTS work (
           kind TEXT NOT NULL, id TEXT NOT NULL, doc TEXT NOT NULL, updated INTEGER NOT NULL,
           PRIMARY KEY(kind,id)
        ) STRICT;
        CREATE INDEX IF NOT EXISTS recent_work ON work(kind,updated DESC);
        CREATE TABLE IF NOT EXISTS members(
           kind TEXT NOT NULL, id TEXT NOT NULL, pos INTEGER NOT NULL, item TEXT NOT NULL,
           PRIMARY KEY(kind,id,pos), FOREIGN KEY(kind,id) REFERENCES work(kind,id) ON DELETE CASCADE
        ) STRICT;
        CREATE TABLE IF NOT EXISTS review_flags(
           kind TEXT NOT NULL CHECK(kind='review'), id TEXT NOT NULL, asset TEXT NOT NULL,
           flag INTEGER NOT NULL CHECK(flag BETWEEN 0 AND 2),
           PRIMARY KEY(id,asset), FOREIGN KEY(kind,id) REFERENCES work(kind,id) ON DELETE CASCADE
        ) STRICT;",
        )?;
        if q.migrate
            && tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM work WHERE kind='_schema')",
                [],
                |r| r.get::<_, bool>(0),
            )?
        {
            return Ok(json!(true));
        }
        let now = crate::now_ms();
        if let Some(command) = q.rebind {
            rebind::apply(&tx, command, now)?;
            tx.commit()?;
            return Ok(json!(true));
        }
        let mut migrated = HashSet::new();
        for change in q.changes {
            let Change {
                kind,
                id,
                record,
                expected,
            } = change;
            if id.is_empty() || kind.is_empty() || kind.starts_with('_') {
                return Err("Invalid work record".into());
            }
            if q.migrate && (record.is_none() || !migrated.insert((kind.clone(), id.clone()))) {
                return Err("Invalid or duplicate legacy work record".into());
            }
            // An unversioned review in an existing workspace has the empty
            // revision. Absence of a row is distinct and permits only creation.
            if matches!(kind.as_str(), "project" | "review") {
                let current = revision(&tx, &kind, &id)?;
                if current != expected {
                    return Err(format!("{kind}_conflict").into());
                }
                if let Some(doc) = &record {
                    let next = doc["revision"].as_str().ok_or("Missing work revision")?;
                    if next.is_empty() || Some(next) == current.as_deref() {
                        return Err("Invalid work revision".into());
                    }
                }
            }
            let Some(mut doc) = record else {
                tx.execute("DELETE FROM work WHERE kind=? AND id=?", params![kind, id])?;
                continue;
            };
            if !doc.is_object() || doc.get("libraryID").is_some_and(|v| v != key) {
                return Err("Work record belongs to another library".into());
            }
            let array = match kind.as_str() {
                "list" => doc.pointer_mut("/assets/ids"),
                "query" => doc.get_mut("original"),
                "task" => doc.get_mut("entries"),
                "project" => doc.get_mut("members"),
                _ => None,
            };
            let items = array
                .and_then(Value::as_array_mut)
                .map(std::mem::take)
                .unwrap_or_default();
            if kind == "task" {
                doc["entryCount"] = json!(items.len());
                doc["attention"] = json!(items.iter().any(|e| matches!(
                    e["status"].as_str(),
                    Some("failed" | "missing" | "cancelled" | "needsReview" | "interrupted")
                )));
                doc["running"] = json!(items
                    .iter()
                    .any(|e| matches!(e["status"].as_str(), Some("pending" | "running"))));
            }
            let flags = if kind == "review" {
                doc.get_mut("decisions")
                    .and_then(Value::as_object_mut)
                    .map(std::mem::take)
            } else {
                None
            };
            let data = doc.to_string();
            tx.execute(
                "INSERT INTO work VALUES(?,?,?,?) ON CONFLICT(kind,id)
                DO UPDATE SET doc=excluded.doc,updated=excluded.updated",
                params![kind, id, data, now],
            )?;
            if let Some(flags) = &flags {
                let mut remove =
                    tx.prepare_cached("DELETE FROM review_flags WHERE id=? AND asset=?")?;
                let mut update = tx.prepare_cached(
                    "INSERT INTO review_flags(kind,id,asset,flag) VALUES('review',?,?,?)
                     ON CONFLICT(id,asset) DO UPDATE SET flag=excluded.flag WHERE flag<>excluded.flag"
                )?;
                let mut old = tx.prepare_cached("SELECT asset FROM review_flags WHERE id=?")?;
                let stale = old
                    .query_map([&id], |row| row.get::<_, String>(0))?
                    .collect::<std::result::Result<Vec<_>, _>>()?;
                for key in stale {
                    if !flags.contains_key(&key) {
                        remove.execute(params![id, key])?;
                    }
                }
                for (key, value) in flags {
                    update.execute(params![
                        id,
                        key,
                        value.as_i64().ok_or("Invalid review decision")?
                    ])?;
                }
            }
            let mut insert = tx.prepare_cached(
                "INSERT INTO members VALUES(?,?,?,?) ON CONFLICT(kind,id,pos)
                 DO UPDATE SET item=excluded.item WHERE item!=excluded.item",
            )?;
            let mut seen = HashSet::new();
            let mut n = 0i64;
            for item in &items {
                if kind != "task" && !seen.insert(item.as_str().ok_or("Invalid asset ID")?) {
                    continue;
                }
                insert.execute(params![kind, id, n, item.to_string()])?;
                n += 1;
            }
            tx.execute(
                "DELETE FROM members WHERE kind=? AND id=? AND pos>=?",
                params![kind, id, n],
            )?;
            if q.migrate {
                verify_migration(&tx, &kind, &id, &data, &items, flags.as_ref())?;
            }
        }
        if q.migrate {
            tx.execute(
                "INSERT INTO work VALUES('_schema','v1','{\"version\":1}',?)",
                [now],
            )?;
        }
        tx.commit()?;
        return Ok(json!(true));
    }
    let tx = c.transaction()?;
    if !tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='work')",
        [],
        |r| r.get::<_, bool>(0),
    )? {
        return Ok(json!([]));
    }
    // Library-wide application only needs the current revision, not all rounds and flags.
    if q.kind == "review" && q.summary {
        if let Some(id) = &q.id {
            return Ok(match revision(&tx, &q.kind, id)? {
                Some(revision) => json!([{"revision": revision}]),
                None => json!([]),
            });
        }
    }
    let mut stmt=tx.prepare("SELECT id,doc FROM work WHERE kind=?1 AND (?2 IS NULL OR id=?2) ORDER BY updated DESC,rowid DESC LIMIT ?3 OFFSET ?4")?;
    let mut rows = stmt.query(params![
        q.kind,
        q.id,
        q.limit.unwrap_or(4096).min(4096) as i64,
        i64::try_from(q.offset)?
    ])?;
    let mut result = Vec::new();
    let mut members = tx.prepare(
        "SELECT item FROM members WHERE kind=? AND id=? AND pos>=? ORDER BY pos LIMIT ?",
    )?;
    while let Some(row) = rows.next()? {
        let id: String = row.get(0)?;
        let mut doc: Value = serde_json::from_str(&row.get::<_, String>(1)?)?;
        if q.kind == "review" && doc["revision"].is_null() {
            doc["revision"] = json!("");
        }
        if !q.summary {
            let array = match q.kind.as_str() {
                "list" => doc.pointer_mut("/assets/ids"),
                "query" => doc.get_mut("original"),
                "task" => doc.get_mut("entries"),
                "project" => doc.get_mut("members"),
                _ => None,
            };
            if let Some(items) = array.and_then(Value::as_array_mut) {
                let mut m = members.query(params![
                    q.kind,
                    id,
                    i64::try_from(q.member_offset)?,
                    q.member_limit.map(|n| n.min(4096) as i64).unwrap_or(-1)
                ])?;
                while let Some(e) = m.next()? {
                    items.push(serde_json::from_str(&e.get::<_, String>(0)?)?);
                }
            }
            if q.kind == "review" && doc["decisions"].is_object() {
                let mut flags =
                    tx.prepare_cached("SELECT asset,flag FROM review_flags WHERE id=?")?;
                let mut f = flags.query([&id])?;
                while let Some(entry) = f.next()? {
                    doc["decisions"][entry.get::<_, String>(0)?] = json!(entry.get::<_, u8>(1)?);
                }
            }
        } else if q.kind == "task" {
            doc.as_object_mut().unwrap().remove("context");
        }
        result.push(doc);
    }
    Ok(Value::Array(result))
}

/// Read the stored values inside the migration transaction. A row count alone
/// cannot detect a changed baseline order or a lost review decision.
fn verify_migration(
    tx: &Connection,
    kind: &str,
    id: &str,
    doc: &str,
    expected: &[Value],
    flags: Option<&serde_json::Map<String, Value>>,
) -> Result<()> {
    let stored: String = tx.query_row(
        "SELECT doc FROM work WHERE kind=? AND id=?",
        params![kind, id],
        |row| row.get(0),
    )?;
    if stored != doc {
        return Err("Workspace record verification failed".into());
    }
    let mut members =
        tx.prepare_cached("SELECT item FROM members WHERE kind=? AND id=? ORDER BY pos")?;
    let mut rows = members.query(params![kind, id])?;
    for item in expected {
        let row = rows.next()?.ok_or("Missing workspace member")?;
        if row.get::<_, String>(0)? != item.to_string() {
            return Err("Workspace member order verification failed".into());
        }
    }
    if rows.next()?.is_some() {
        return Err("Unexpected workspace member".into());
    }
    if let Some(flags) = flags {
        let mut query = tx.prepare_cached("SELECT asset,flag FROM review_flags WHERE id=?")?;
        let mut stored = query.query([id])?;
        let mut checked = 0;
        while let Some(row) = stored.next()? {
            let key: String = row.get(0)?;
            if flags.get(&key).and_then(Value::as_i64) != Some(row.get(1)?) {
                return Err("Workspace decision verification failed".into());
            }
            checked += 1;
        }
        if checked != flags.len() {
            return Err("Missing workspace decision".into());
        }
    }
    Ok(())
}

pub fn ordered_delta(raw: &str) -> std::result::Result<Value, String> {
    #[derive(Deserialize)]
    struct Diff {
        before: Vec<String>,
        after: Vec<String>,
    }
    let d: Diff = serde_json::from_str(raw).map_err(|e| e.to_string())?;
    let mut old: HashSet<_> = d.before.iter().collect();
    let mut current = HashSet::new();
    let added: Vec<_> = d
        .after
        .iter()
        .filter(|id| current.insert(*id) && !old.contains(*id))
        .collect();
    let removed: Vec<_> = d
        .before
        .iter()
        .filter(|id| old.remove(*id) && !current.contains(*id))
        .collect();
    Ok(json!({"added":added,"removed":removed}))
}

#[cfg(test)]
mod tests;
