use super::*;
#[test]
fn stale_project_window_cannot_overwrite_remove_or_resurrect() {
    let dir = std::env::temp_dir().join(format!(
        "trove-cas-{}-{}",
        std::process::id(),
        crate::now_ms()
    ));
    let edit = |old: Option<&str>, next: Option<&str>| {
        let doc = next.map(|revision| json!({"revision":revision,"members":["a"]}));
        let op = json!({"library":"lib_a","changes":[{"kind":"project","id":"p","expected":old,"record":doc}]});
        records(&dir, "lib_a", &op.to_string(), true)
    };
    edit(None, Some("a")).unwrap();
    edit(Some("a"), Some("b")).unwrap();
    assert_eq!(edit(Some("a"), Some("c")).unwrap_err(), "project_conflict");
    assert_eq!(edit(Some("a"), None).unwrap_err(), "project_conflict");
    edit(Some("b"), None).unwrap();
    assert_eq!(edit(Some("b"), Some("c")).unwrap_err(), "project_conflict");
    std::fs::remove_dir_all(dir).unwrap();
}
#[test]
fn stale_review_edits_cannot_replace_decisions_or_recreate_removed_tasks() {
    let dir = std::env::temp_dir().join(format!(
        "trove-review-cas-{}-{}",
        std::process::id(),
        crate::now_ms()
    ));
    let run = |q: Value, w| records(&dir, "lib_a", &q.to_string(), w);
    let save = |expected: Option<&str>, item: Value| {
        run(
            json!({"library":"lib_a","changes":[{"kind":"review","id":"r","expected":expected,"record":item}]}),
            true,
        )
    };
    let read = |summary: bool| {
        run(
            json!({"library":"lib_a","kind":"review","id":"r","summary":summary}),
            false,
        )
        .unwrap()
    };
    let task = json!({"revision":"a","libraryID":"lib_a","decisions":{"a":1,"b":0},"rounds":[["b","a"],["a"]]});
    save(None, task.clone()).unwrap();
    assert_eq!(read(false), json!([task]));
    assert!(save(Some("a"), json!({"revision":"b","decisions":{"a":-1}})).is_err());
    assert_eq!(read(false), json!([task]));
    let edited = json!({"revision":"b","archived":true,"decisions":{"b":2}});
    save(Some("a"), edited.clone()).unwrap();
    assert_eq!(read(true), json!([{"revision":"b"}]));
    assert_eq!(
        save(Some("a"), json!({"revision":"c","decisions":{"a":1}})).unwrap_err(),
        "review_conflict"
    );
    assert_eq!(save(Some("a"), Value::Null).unwrap_err(), "review_conflict");
    assert!(save(Some("b"), edited.clone()).is_err());
    assert_eq!(read(false), json!([edited]));
    save(Some("b"), Value::Null).unwrap();
    assert_eq!(save(Some("b"), task).unwrap_err(), "review_conflict");
    assert_eq!(read(true), json!([]));
    std::fs::remove_dir_all(dir).unwrap();
}
#[test]
fn earlier_review_receives_a_revision_on_first_edit() {
    let dir = std::env::temp_dir().join(format!(
        "trove-review-existing-{}-{}",
        std::process::id(),
        crate::now_ms()
    ));
    let run = |q: Value, w| records(&dir, "lib_a", &q.to_string(), w);
    run(json!({"library":"lib_a","changes":[]}), true).unwrap();
    let file = dir.join("workspaces/lib_a/records.sqlite");
    let conn = Connection::open(file).unwrap();
    apply_connection_pragmas(&conn).unwrap();
    conn.execute("INSERT INTO work VALUES('review','r','{}',1)", [])
        .unwrap();
    drop(conn);
    assert_eq!(
        run(json!({"library":"lib_a","kind":"review"}), false).unwrap(),
        json!([{"revision":""}])
    );
    let edit = json!({"library":"lib_a","changes":[{"kind":"review","id":"r","expected":"","record":{"revision":"next"}}]});
    run(edit.clone(), true).unwrap();
    assert_eq!(run(edit, true).unwrap_err(), "review_conflict");
    std::fs::remove_dir_all(dir).unwrap();
}
#[test]
fn migration_rollback_and_order() {
    let dir = std::env::temp_dir().join(format!(
        "trove-work-{}-{}",
        std::process::id(),
        crate::now_ms()
    ));
    let run = |q: Value, w| records(&dir, "lib_a", &q.to_string(), w);
    let data = json!({"libraryID":"lib_a","assets":{"ids":["b","a"]}});
    let mut migrate = json!({"library":"lib_a","migrate":true,"changes":[{"kind":"list","id":"l","record":data},{"kind":"task","id":"bad","record":{"libraryID":"other"}}]});
    let get = json!({"library":"lib_a","kind":"list"});
    assert!(run(migrate.clone(), true).is_err());
    assert_eq!(run(get.clone(), false).unwrap(), json!([]));
    migrate["changes"].as_array_mut().unwrap().pop();
    run(migrate.clone(), true).unwrap();
    run(migrate, true).unwrap();
    assert_eq!(run(get.clone(), false).unwrap(), json!([data]));
    assert!(run(json!({"library":"../x"}), false).is_err());
    run(
        json!({"library":"lib_a","changes":[{"kind":"list","id":"l"}]}),
        true,
    )
    .unwrap();
    assert_eq!(run(get, false).unwrap(), json!([]));
    assert_eq!(
        ordered_delta(r#"{"before":["b","a"],"after":["e","a","d","e"]}"#).unwrap(),
        json!({"added":["e","d"],"removed":["b"]})
    );
    run(json!({"library":"lib_a","changes":[{"kind":"project","id":"p","record":{"revision":"a","members":["b","c","d"]}}]}),true).unwrap();
    let page = run(
        json!({"library":"lib_a","kind":"project","member_offset":1,"member_limit":1}),
        false,
    )
    .unwrap();
    assert_eq!(page, json!([{"revision":"a","members":["c"]}]));
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn migration_detects_duplicate_ids_and_reordered_baselines_before_publication() {
    let dir = std::env::temp_dir().join(format!(
        "trove-verify-import-{}-{}",
        std::process::id(),
        crate::now_ms()
    ));
    let write = |changes: Value| {
        records(
            &dir,
            "lib_a",
            &json!({"library":"lib_a","migrate":true,"changes":changes}).to_string(),
            true,
        )
    };
    let read = |kind: &str| {
        records(
            &dir,
            "lib_a",
            &json!({"library":"lib_a","kind":kind}).to_string(),
            false,
        )
        .unwrap()
    };
    let query = json!({"kind":"query","id":"q","record":{"original":["a","b"]}});
    let task = json!({"kind":"task","id":"t","record":{"entries":[{"status":"success"}]}});
    assert!(write(json!([task, task])).is_err());
    assert_eq!(read("_schema"), json!([]));
    assert_eq!(read("task"), json!([]));
    records(&dir, "lib_a", r#"{"library":"lib_a","changes":[]}"#, true).unwrap();
    let db = Connection::open(dir.join("workspaces/lib_a/records.sqlite")).unwrap();
    apply_connection_pragmas(&db).unwrap();
    // Preserve the row count while deliberately swapping the two results.
    db.execute_batch(
        r#"CREATE TRIGGER reorder AFTER INSERT ON members WHEN NEW.kind='query'
        BEGIN UPDATE members SET item=CASE WHEN NEW.pos=0 THEN '"b"' ELSE '"a"' END
        WHERE kind=NEW.kind AND id=NEW.id AND pos=NEW.pos; END;"#,
    )
    .unwrap();
    assert!(write(json!([task, query])).is_err());
    assert_eq!(read("_schema"), json!([]));
    assert_eq!(read("task"), json!([]));
    assert_eq!(read("query"), json!([]));
    db.execute_batch("DROP TRIGGER reorder").unwrap();
    drop(db);
    write(json!([task, query])).unwrap();
    assert_eq!(read("query")[0], query["record"]);
    assert_eq!(read("task")[0]["entries"], task["record"]["entries"]);
    std::fs::remove_dir_all(dir).unwrap();
}
