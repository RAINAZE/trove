use super::*;
use crate::record::{ExifSummary, InternedStr};
use crate::test_support::unique_temp_path;
use serde_json::{json, Value};

fn with_items(test: impl FnOnce(&mut Library)) {
    let path = unique_temp_path("trove_pair_advice", ".trovelib");
    drop(trove_store::Store::create_managed(&path, "Pair test").unwrap());
    let mut lib = Library::open(&path, None).unwrap();
    for (id, ext, px) in [("a", "dng", 900.), ("b", "jpg", 300.)] {
        let mut r = ItemRecord::placeholder();
        r.name = "portrait".into();
        r.ext_lower = InternedStr::intern(ext);
        r.ext = r.ext_lower;
        r.id = id.into();
        r.px = px;
        r.size = Some(px as i64);
        r.exif = Some(Box::new(ExifSummary {
            taken_at_ms: Some(px as i64),
            ..Default::default()
        }));
        lib.id_to_idx.insert(id.into(), lib.records.len());
        lib.records.push(r);
    }
    test(&mut lib);
    drop(lib);
    std::fs::remove_dir_all(path).unwrap();
}

#[test]
fn advice_observes_protection_and_rejects_stale_or_private_groups() {
    with_items(|l| {
        let mut req = json!({"revision":l.rev,"hidden":["locked"],"protected":["b"],"mode":"visual",
            "groups":[{"id":"g","ids":["a","b"],"recommended":"a"}]});
        let read = |l: &Library| {
            serde_json::from_str::<Value>(&l.duplicate_advice_json(&req.to_string()).unwrap())
                .unwrap()
        };
        let row = read(l);
        assert_eq!(row["g"]["keep"]["smart"], "b");
        assert_eq!(row["g"]["keep"]["highestResolution"], "a");
        assert_eq!(row["g"]["protected"]["b"], json!(["project"]));
        assert!(row["g"]["relations"]
            .as_array()
            .unwrap()
            .contains(&json!("burst")));
        l.records[0].folders = vec!["locked".into()];
        assert_eq!(read(l), json!({}));
        req["revision"] = json!(l.rev + 1);
        assert!(l.duplicate_advice_json(&req.to_string()).is_err());
    })
}

#[test]
fn pair_requires_matching_source_scope_and_unsplit_matching_capture() {
    with_items(|l| {
        let req =
            json!({"revision":l.rev,"hidden":[],"protected":[],"mode":"companions","groups":[]});
        let read = |l: &Library| {
            serde_json::from_str::<Value>(&l.duplicate_advice_json(&req.to_string()).unwrap())
                .unwrap()
        };
        assert_eq!(read(l)["pair:a"]["relations"], json!(["raw"]));
        l.records[0].exif.as_mut().unwrap().taken_at_ms = Some(6000);
        assert_eq!(read(l), json!({}));
        l.records[0].ext_lower = InternedStr::intern("psd");
        assert_eq!(read(l)["pair:a"]["relations"], json!(["design"]));
        l.records[1].bundle_policy = 2;
        assert_eq!(read(l), json!({}));
        l.records[1].bundle_policy = 0;
        l.records[1].folders = vec!["elsewhere".into()];
        assert_eq!(read(l), json!({}));
    })
}

#[test]
fn selected_palette_is_deduplicated_and_skips_hidden_folders() {
    with_items(|l| {
        l.records[0].first_palette_color = Some([0, 12, 150]);
        l.records[1].first_palette_color = Some([11, 12, 150]);
        l.records[1].folders = vec!["secret".into()];
        let req = json!({"revision":l.rev,"hidden":["secret"],"ids":["a","a","b","missing"]});
        let result: Value =
            serde_json::from_str(&l.board_colors_json(&req.to_string()).unwrap()).unwrap();
        assert_eq!(
            result,
            json!({"palette":["#000C96"],"primary":{"a":"#000C96"}})
        );
    })
}
