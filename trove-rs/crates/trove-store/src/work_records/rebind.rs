//! Repoint local working lists and direct project members only. Historical
//! review decisions, query snapshots and delivered files retain their identity.
use super::*;
use rusqlite::Transaction;
use serde::Serialize;

#[derive(Deserialize)]
pub(super) struct Request {
    restore: bool,
    plan: Plan,
}

#[derive(Serialize, Deserialize, PartialEq)]
struct Plan {
    id: String,
    keep: String,
    drops: HashSet<String>,
    targets: Vec<Target>,
}

#[derive(Serialize, Deserialize, PartialEq)]
struct Target {
    kind: String,
    id: String,
    name: String,
    before: Vec<String>,
}

pub(super) fn apply(tx: &Transaction<'_>, request: Request, now: i64) -> Result<()> {
    let Request { restore, plan } = request;
    if plan.id.is_empty()
        || plan.keep.is_empty()
        || plan.drops.contains(&plan.keep)
        || plan.targets.is_empty()
    {
        return Err("Invalid duplicate link change".into());
    }
    if restore {
        let previous: String = tx.query_row(
            "SELECT doc FROM work WHERE kind='duplicate_rebind' AND id=?",
            [&plan.id],
            |r| r.get(0),
        )?;
        if serde_json::from_str::<Plan>(&previous)? != plan {
            return Err("Rebind record changed".into());
        }
    }
    let mut read = tx.prepare("SELECT item FROM members WHERE kind=? AND id=? ORDER BY pos")?;
    let mut write = tx.prepare("INSERT INTO members VALUES(?,?,?,?)")?;
    for target in &plan.targets {
        if !matches!(target.kind.as_str(), "project" | "list")
            || !target.before.iter().any(|id| plan.drops.contains(id))
        {
            return Err("Invalid duplicate link target".into());
        }
        let mut seen = HashSet::new();
        let after: Vec<String> = target
            .before
            .iter()
            .map(|id| {
                if plan.drops.contains(id) {
                    &plan.keep
                } else {
                    id
                }
            })
            .filter(|id| seen.insert(*id))
            .cloned()
            .collect();
        let (expected, next) = if restore {
            (&after, &target.before)
        } else {
            (&target.before, &after)
        };
        let rows = read.query_map(params![target.kind, target.id], |r| r.get::<_, String>(0))?;
        let mut index = 0;
        for row in rows {
            let value: String = serde_json::from_str(&row?)?;
            if expected.get(index) != Some(&value) {
                return Err("Members changed since preview".into());
            }
            index += 1;
        }
        if index != expected.len() {
            return Err("Members changed since preview".into());
        }
        tx.execute(
            "DELETE FROM members WHERE kind=? AND id=?",
            params![target.kind, target.id],
        )?;
        for (pos, item) in next.iter().enumerate() {
            write.execute(params![
                target.kind,
                target.id,
                i64::try_from(pos)?,
                serde_json::to_string(item)?
            ])?;
        }
        tx.execute(
            "UPDATE work SET updated=?,doc=CASE WHEN kind='project'
             THEN json_set(doc,'$.revision',hex(randomblob(16))) ELSE doc END
             WHERE kind=? AND id=?",
            params![now, target.kind, target.id],
        )?;
    }
    if restore {
        tx.execute(
            "DELETE FROM work WHERE kind='duplicate_rebind' AND id=?",
            [&plan.id],
        )?;
    } else {
        tx.execute(
            "INSERT INTO work VALUES('duplicate_rebind',?,?,?)",
            params![plan.id, serde_json::to_string(&plan)?, now],
        )?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rebind_restores_order_and_rejects_conflicts_atomically() {
        let dir = std::env::temp_dir().join(format!(
            "trove-rebind-{}-{}",
            std::process::id(),
            crate::now_ms()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let call = |q: Value, write: bool| access(&dir, "lib_a", &q.to_string(), write);
        let load = || {
            call(json!({"library":"lib_a","kind":"list"}), false).unwrap()[0]["assets"]["ids"]
                .clone()
        };
        let before = json!(["old", "other", "new"]);
        call(json!({"library":"lib_a","changes":[{"kind":"list","id":"L","record":{"assets":{"ids":before}}},
        {"kind":"project","id":"P","record":{"revision":"first","members":["old"]}}]}),true).unwrap();
        let mut request = json!({"library":"lib_a","rebind":{"restore":false,"plan":{"id":"R","keep":"new","drops":["old"],
        "targets":[{"kind":"list","id":"L","name":"List","before":before},{"kind":"project","id":"P","name":"Project","before":["old","unexpected"]}]}}});
        assert!(call(request.clone(), true).is_err());
        assert_eq!(load(), before);
        request["rebind"]["plan"]["targets"][1]["before"] = json!(["old"]);
        call(request.clone(), true).unwrap();
        assert_eq!(load(), json!(["new", "other"]));
        request["rebind"]["restore"] = json!(true);
        call(request.clone(), true).unwrap();
        assert_eq!(load(), before);
        assert!(call(request, true).is_err());
        std::fs::remove_dir_all(dir).unwrap();
    }
}
