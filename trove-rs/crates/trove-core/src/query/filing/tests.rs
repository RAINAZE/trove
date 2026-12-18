use super::*;
use crate::record::{InternedStr, ThinStr};
use crate::test_support::{make_folder, unique_temp_path};
use serde_json::{json, Value};

#[test]
fn explicit_imports_and_history_exclude_hidden_deleted_and_reviewed_items() {
    let path = unique_temp_path("trove_inbox_planner", ".trovelib");
    let mut store = trove_store::Store::create_managed(&path, "Filing test").unwrap();
    store
        .create_folders_batch(
            &[make_folder("A", "Travel"), make_folder("B", "Private")],
            "seed",
        )
        .unwrap();
    drop(store);
    let mut lib = Library::open(&path, None).unwrap();
    for (id, folder) in [
        ("old", "A"),
        ("secret", "B"),
        ("1", ""),
        ("2", ""),
        ("skip", ""),
        ("gone", ""),
        ("reviewed", ""),
    ] {
        let mut r = ItemRecord::placeholder();
        r.id = id.into();
        r.name = "view".into();
        r.ext_lower = InternedStr::intern("png");
        r.tags = vec!["Travel".into()];
        r.url = ThinStr::new("https://user:secret@images.example:8080/path?q=secret");
        r.first_palette_color = Some([255, 0, 0]);
        if !folder.is_empty() {
            r.folders = vec![folder.into()];
        }
        r.is_deleted = id == "gone";
        r.triage = if id == "reviewed" { 1 } else { 0 };
        lib.records.push(r);
    }
    let mut req = json!({"revision":lib.rev,"hidden":["B"],"excluded":["skip"],"mode":"batch",
      "batches":[{"id":"real","ids":["1","2","reviewed"]}],"page":0});
    let read = |req: &Value| {
        serde_json::from_str::<Value>(&lib.filing_suggestions_json(&req.to_string()).unwrap())
            .unwrap()
    };
    let plan = read(&req);
    assert_eq!(plan["total"], 2);
    assert_eq!(plan["groups"][0]["matches"], 1);
    assert_eq!(plan["groups"][0]["batch"], "real");
    assert_eq!(plan["groups"][0]["folder"], "A");
    assert_eq!(plan["groups"][0]["source"], "images.example");
    req["hidden"] = json!([]);
    req["mode"] = json!("similar");
    let similar = read(&req);
    assert_eq!(similar["suggested"], 0);
    assert_eq!(similar["groups"][0]["color"], "red");
    assert_eq!(similar["groups"][0]["ids"], json!(["1", "2"]));
    req["untagged"] = json!(true);
    req["hidden"] = json!(["B"]);
    assert_eq!(read(&req)["total"], 0);
    req["revision"] = json!(lib.rev + 1);
    assert!(lib.filing_suggestions_json(&req.to_string()).is_err());
    lib.records[0].tags.clear();
    lib.records[1].tags.clear();
    req["revision"] = json!(lib.rev);
    let missing: Value =
        serde_json::from_str(&lib.filing_suggestions_json(&req.to_string()).unwrap()).unwrap();
    assert_eq!(missing["total"], 1);
    assert_eq!(missing["groups"][0]["ids"], json!(["old"]));
    drop(lib);
    std::fs::remove_dir_all(path).unwrap();
}

fn sample(id: &str, destination: &str, name: &str) -> ItemRecord {
    let mut r = ItemRecord::placeholder();
    r.id = id.into();
    if !destination.is_empty() {
        r.folders.push(destination.into());
    }
    r.ext_lower = InternedStr::intern("png");
    r.set_name_and_lower(name.to_owned());
    r
}

fn with_inbox(run: impl FnOnce(&mut Library, Value)) {
    let path = unique_temp_path("trove_inbox_features", ".trovelib");
    let mut store = trove_store::Store::create_managed(&path, "Filing test").unwrap();
    store
        .create_folders_batch(
            &[
                make_folder("A", "Editorial"),
                make_folder("B", "Travel"),
                make_folder("hidden", "Private"),
            ],
            "seed",
        )
        .unwrap();
    drop(store);
    let mut library = Library::open(&path, None).unwrap();
    let req = json!({"revision":library.rev,"page":0,"mode":"time","hidden":["hidden"],"excluded":[],"batches":[]});
    run(&mut library, req);
    drop(library);
    std::fs::remove_dir_all(path).unwrap();
}

fn read_plan(lib: &Library, req: &Value) -> Value {
    serde_json::from_str(&lib.filing_suggestions_json(&req.to_string()).unwrap()).unwrap()
}

#[test]
fn filename_visual_and_named_people_need_visible_support() {
    with_inbox(|lib, mut req| {
        lib.records.extend([
            sample("a", "A", "海报_001.png"),
            sample("b", "B", "IMG_0002"),
            sample("c", "B", "Draft"),
            sample("x", "hidden", "海报_002"),
            sample("pending", "", "海报_003"),
        ]);
        let card = |lib: &Library, req: &Value| read_plan(lib, req)["groups"][0].clone();
        let by_name = card(lib, &req);
        assert_eq!(by_name["folder"], "A");
        assert_eq!(by_name["reason"], "filename");
        assert_eq!(by_name["evidence"], "海报");
        assert_eq!(by_name["matches"], 1);
        lib.records[4].set_name_and_lower("IMG_0004".into());
        assert!(card(lib, &req)["folder"].is_null());
        for i in [1, 2, 4] {
            let item = &mut lib.records[i];
            item.width = Some(160.0);
            item.height = Some(90.0);
            item.first_palette_color = Some([255, 0, 0]);
        }
        let visual = card(lib, &req);
        assert_eq!(visual["reason"], "visual");
        assert_eq!(visual["evidence"], "red");
        assert_eq!(visual["evidence_shape"], "landscape");
        assert_eq!(visual["folder"], "B");
        for i in [0, 4] {
            lib.records[i].people.push("Ava".into());
        }
        assert!(!card(lib, &req).to_string().contains("Ava"));
        req["people"] = json!(["Ava"]);
        let person = card(lib, &req);
        assert_eq!(person["reason"], "person");
        assert_eq!(person["folder"], "A");
        req["blocked"] = json!(["A"]);
        assert!(!card(lib, &req).to_string().contains("Ava"));
        lib.records[4].privacy_flags = crate::record::PRIVACY_NO_AI_INDEX;
        assert!(card(lib, &req)["folder"].is_null());
    });
}

#[test]
fn conflict_and_feedback_follow_current_membership() {
    with_inbox(|lib, mut req| {
        lib.records.extend([
            sample("a", "A", "Red"),
            sample("b", "B", "Blue"),
            sample("new", "", "Other"),
        ]);
        lib.records[0].tags = vec!["design".into()];
        lib.records[1].tags = vec!["tour".into()];
        lib.records[2].tags = vec!["tour".into(), "design".into()];
        assert_eq!(read_plan(lib, &req)["suggested"], 0);
        lib.records[2].tags.reverse();
        assert_eq!(read_plan(lib, &req)["suggested"], 0);
        req["confirmed"] = json!({"a":"A"});
        let confirmed = read_plan(lib, &req);
        assert_eq!(confirmed["groups"][0]["folder"], "A");
        assert_eq!(confirmed["groups"][0]["confirmations"], 1);
        req["ignored"] = json!({"new":"A"});
        let ignored = read_plan(lib, &req);
        assert_eq!(ignored["suggested"], 0);
        assert_eq!(ignored["total"], 1);
        assert_eq!(ignored["groups"][0]["ignored"], true);
        assert!(ignored["groups"][0]["folder"].is_null());
        lib.records[0].folders.clear();
        let undone = read_plan(lib, &req);
        let pending = undone["groups"]
            .as_array()
            .unwrap()
            .iter()
            .find(|c| c["ids"] == json!(["new"]))
            .unwrap();
        assert_eq!(pending["folder"], "B");
        assert_eq!(pending["confirmations"], 0);
        assert_eq!(pending["ignored"], false);
    });
}

#[test]
fn timeline_uses_exif_then_creation_and_never_hides_late_arrivals() {
    with_inbox(|lib, mut req| {
        let time = Local
            .with_ymd_and_hms(2026, 1, 12, 12, 0, 0)
            .single()
            .unwrap()
            .timestamp_millis();
        let yesterday = time - 86_400_000;
        let mut first = sample("first", "", "One");
        first.btime = Some(yesterday);
        first.exif = Some(Box::new(crate::record::ExifSummary {
            taken_at_ms: Some(time),
            ..Default::default()
        }));
        let mut second = sample("second", "", "Two");
        second.btime = Some(time - 1000);
        second.url = ThinStr::new("https://example.test/");
        let mut third = sample("third", "", "Three");
        third.btime = Some(yesterday);
        lib.records.extend([third, first, second]);
        req["batches"] = json!([{"id":"original","ids":["first","third"]}]);
        let plan = read_plan(lib, &req);
        assert_eq!(plan["groups"][0]["ids"], json!(["first", "second"]));
        assert_eq!(plan["groups"][0]["date"], time);
        assert_eq!(plan["groups"][1]["ids"], json!(["third"]));
        lib.records.push(sample("later", "", "Four"));
        let latest = read_plan(lib, &req);
        assert_eq!(latest["total"], 4);
        assert_eq!(latest["groups"][2]["ids"], json!(["later"]));
    });
}
