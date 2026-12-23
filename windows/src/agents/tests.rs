use std::{
    collections::HashMap,
    fs,
    path::{Path, PathBuf},
};

use super::*;

const ACCESS: &str = "session-fixture";
const PERSONAL: &str = "keys?page=1&page_size=100&scope=personal";
const TEAM: &str = "keys?page=1&page_size=100&scope=team";
const KEY: &str = "fixture-api-key";
const ROOT: &str = "test-profile";

struct Fixture {
    pages: HashMap<&'static str, Result<Value>>,
    models: Value,
    reply: Value,
    profile: Option<PathBuf>,
    forbid_setup: bool,
}

impl Default for Fixture {
    fn default() -> Self {
        let page = json!({"pages":1, "items":[{"id":7, "name":"Work", "status":"active",
            "key":KEY, "expires_at":"2099-12-01T01:02:03.123456789+02:00"}]});
        Self {
            pages: HashMap::from([
                (PERSONAL, Ok(page)),
                (TEAM, Ok(json!({"pages":0,"items":[]}))),
            ]),
            models: json!({"data":[
                {"id":"route/text", "type":"text", "protocols":["openai_chat_completions"], "debug":KEY},
                {"id":"disabled", "available":false}, {"id":"other"}
            ]}),
            reply: json!({"ok":true, "fingerprint":"a".repeat(64),
                "changes":[{"agentId":"pi", "path":Path::new(ROOT).join(".pi/agent/models.json"),
                    "secretOnDisk":true, "private":KEY}], "failures":[], "catalogs":[{"raw":KEY}]}),
            profile: None,
            forbid_setup: false,
        }
    }
}

impl Backend for Fixture {
    fn page(&self, path: &str, _: &str) -> Result<Value> {
        self.pages[path].clone()
    }

    fn models(&self, _: &str, _: &str) -> Result<Value> {
        assert!(!self.forbid_setup, "incompatible key sent to gateway");
        Ok(self.models.clone())
    }

    fn run(&self, job: &Job<'_>) -> Result<Report> {
        assert!(!self.forbid_setup, "incompatible selection sent to runner");
        if let Some(profile) = &self.profile {
            return node::run(job, profile);
        }
        node::report(
            &serde_json::to_vec(&self.reply).unwrap(),
            job,
            Path::new(ROOT),
        )
    }
}

impl Fixture {
    fn row(&mut self) -> &mut Value {
        &mut self.pages.get_mut(PERSONAL).unwrap().as_mut().unwrap()["items"][0]
    }
}

fn preview() -> Value {
    json!({"requestId":21, "op":"preview", "keyId":7, "scope":"personal",
        "gateway":"https://api.wikivibe.dev/v1", "agentIds":["pi"], "models":["route/text"]})
}

fn confirm(preview: &Value) -> Value {
    json!({"op":"confirm", "ticket":preview["ticket"].as_str().unwrap()})
}

#[test]
fn paginated_keys_keep_report_only_rows_and_distinct_scopes() {
    let mut f = Fixture::default();
    let second = f
        .pages
        .insert(
            PERSONAL,
            Ok(json!({"pages":2,"items":[
                {"id":3,"name":"Masked", "status":"active", "key":"sk-***"},
                {"id":4,"name":format!("Was {KEY}"), "status":"inactive", "key":KEY},
                {"id":5,"name":ACCESS, "status":"active", "key":KEY,"team_owner_disabled":true}
            ]})),
        )
        .unwrap();
    f.pages
        .insert("keys?page=2&page_size=100&scope=personal", second);
    f.pages.insert(
        TEAM,
        Ok(json!({"pages":1, "items":[
            {"id":7,"name":"Team", "status":"active", "key":KEY},
            {"id":7,"name":"Duplicate", "status":"active", "key":"different"}
        ]})),
    );
    let mut agents = Agents::default();
    let keys = json!({"op":"keys"});
    let rows = agents.dispatch(&f, ACCESS, &keys).unwrap();
    assert_eq!(
        rows,
        json!({"unavailableScope":null,"items":[
            {"id":3,"name":"#3","usable":false,"scope":"personal"},
            {"id":4,"name":"#4","usable":false,"scope":"personal"},
            {"id":5,"name":"#5","usable":false,"scope":"personal"},
            {"id":7,"name":"#7","usable":true,"scope":"personal"},
            {"id":7,"name":"#7","usable":true,"scope":"team"}
        ]})
    );
    let result = agents.dispatch(&f, ACCESS, &preview()).unwrap();
    assert_eq!(result["changes"][0]["path"], "~/.pi/agent/models.json");
    f.pages.insert(TEAM, Err(Error::Unavailable));
    let personal = agents.dispatch(&f, ACCESS, &keys).unwrap();
    assert_eq!(
        personal,
        json!({"unavailableScope":"team","items":&rows["items"].as_array().unwrap()[..4]})
    );
    f.pages.insert(TEAM, Err(Error::Unauthorized));
    assert_eq!(agents.dispatch(&f, ACCESS, &keys), Err(Error::Unauthorized));
}

#[test]
fn names_exclude_other_keys_even_on_later_pages_and_duplicate_rows() {
    let mut f = Fixture::default();
    f.row()["name"] = json!("Personal late-duplicate");
    f.pages.insert(
        TEAM,
        Ok(json!({"pages":2,"items":[
            {"id":8,"key":"first-team","name":format!("Team {KEY}")},
            {"id":9,"key":"other-team","name":"Contains late-team"},
            {"id":10,"key":"normal-key","name":"  Work  "}
        ]})),
    );
    f.pages.insert(
        "keys?page=2&page_size=100&scope=team",
        Ok(json!({"pages":2,"items":[
            {"id":8,"key":"late-duplicate","status":"inactive"},
            {"id":11,"key":"late-team","name":"Contains first-team"}
        ]})),
    );
    let mut agents = Agents::default();
    let keys = json!({"op":"keys"});
    let rows = agents.dispatch(&f, ACCESS, &keys).unwrap();
    assert_eq!(
        rows["items"],
        json!([
            {"id":7,"name":"#7","scope":"personal","usable":true},
            {"id":8,"name":"#8","scope":"team","usable":false},
            {"id":9,"name":"#9","scope":"team","usable":false},
            {"id":10,"name":"Work","scope":"team","usable":false},
            {"id":11,"name":"#11","scope":"team","usable":false}
        ])
    );
    f.pages.insert(TEAM, Err(Error::Unavailable));
    let partial = agents.dispatch(&f, ACCESS, &keys).unwrap();
    assert_eq!(partial["items"][0]["name"], "#7");
}

#[test]
fn unverifiable_catalogs_use_ids_even_for_otherwise_safe_names() {
    let mut agents = Agents::default();
    let keys = json!({"op":"keys"});
    let mut f = Fixture::default();
    for key in [json!("sk-***"), Value::Null] {
        f.pages
            .insert(TEAM, Ok(json!({"pages":1,"items":[{"id":9,"key":key}]})));
        let rows = agents.dispatch(&f, ACCESS, &keys).unwrap();
        assert_eq!(rows["items"][0]["name"], "#7");
    }
    f.pages.insert(TEAM, Ok(json!({"pages":2,"items":[]})));
    f.pages.insert(
        "keys?page=2&page_size=100&scope=team",
        Ok(json!({"pages":1,"items":[]})),
    );
    let rows = agents.dispatch(&f, ACCESS, &keys).unwrap();
    assert_eq!(rows["items"][0]["name"], "#7");

    let duplicates = vec![json!({"id":9,"key":"team-key"}); 100];
    for path in [
        TEAM,
        "keys?page=2&page_size=100&scope=team",
        "keys?page=3&page_size=100&scope=team",
    ] {
        f.pages
            .insert(path, Ok(json!({"pages":3,"items":duplicates})));
    }
    let rows = agents.dispatch(&f, ACCESS, &keys).unwrap();
    assert_eq!(rows["items"][0]["name"], "#7");
}

#[test]
fn bad_page_does_not_expose_a_partial_scope_or_hide_other_scopes() {
    let mut agents = Agents::default();
    for pages in [json!(false), json!(10_001), json!(-1), json!("2")] {
        let mut f = Fixture::default();
        let bad_page = json!({"pages":pages,"items":[]});
        f.pages.get_mut(PERSONAL).unwrap().as_mut().unwrap()["pages"] = json!(2);
        f.pages
            .insert("keys?page=2&page_size=100&scope=personal", Ok(bad_page));
        f.pages.insert(
            TEAM,
            Ok(json!({"pages":1,"items":[{"id":9,"name":"Team"}]})),
        );
        let rows = agents.dispatch(&f, ACCESS, &json!({"op":"keys"})).unwrap();
        assert_eq!(
            rows,
            json!({"unavailableScope":"personal","items":[
                {"id":9,"name":"#9","scope":"team","usable":false}
            ]})
        );
    }
}

#[test]
fn empty_scope_is_a_success_but_both_failed_or_interrupted_scopes_are_not() {
    let mut agents = Agents::default();
    let keys = json!({"op":"keys"});
    let mut f = Fixture::default();
    f.pages.insert(PERSONAL, Err(Error::Offline));
    assert_eq!(
        agents.dispatch(&f, ACCESS, &keys).unwrap(),
        json!({"unavailableScope":"personal","items":[]})
    );
    f.pages.insert(TEAM, Err(Error::Unavailable));
    assert!(agents.dispatch(&f, ACCESS, &keys).is_err());
    for error in [Error::Cancelled, Error::Unauthorized] {
        f.pages.insert(TEAM, Err(error));
        assert_eq!(agents.dispatch(&f, ACCESS, &keys), Err(error));
        f.pages.insert(PERSONAL, Err(error));
        f.pages.remove(TEAM);
        assert_eq!(agents.dispatch(&f, ACCESS, &keys), Err(error));
        f.pages.insert(PERSONAL, Err(Error::Unavailable));
    }
}

#[test]
fn expired_disabled_command_and_malformed_keys_are_not_candidates() {
    let mut agents = Agents::default();
    for (field, invalid) in [
        ("expires_at", json!("2001-01-01T00:00:00Z")),
        ("expires_at", json!("2099-01-01T00:00:00")),
        ("team_owner_disabled", json!("false")),
        ("status", json!("inactive")),
        ("key", json!("!command")),
        ("key", json!("$ENV")),
        ("key", json!("ENV_KEY")),
        ("key", json!(ACCESS)),
        ("key", json!("")),
        ("key", json!("embedded space")),
        ("key", json!("hidden***")),
        ("key", json!("ab\ncd")),
        ("key", json!("x".repeat(4097))),
        ("group", json!({"allowed_client_protocols":[false]})),
    ] {
        let mut f = Fixture::default();
        f.row()[field] = invalid;
        assert!(agents.dispatch(&f, ACCESS, &preview()).is_err());
    }
    let mut f = Fixture::default();
    f.row()["group"] = json!({"allowed_client_protocols":[]});
    f.row()["routing_mode"] = json!("auto");
    let result = agents.dispatch(&f, ACCESS, &preview()).unwrap();
    assert_eq!(result["changes"][0]["path"], "~/.pi/agent/models.json");
}

#[test]
fn incompatible_agents_block_the_entire_preview_without_contacting_gateway_or_node() {
    let mut agents = Agents::default();
    let mut f = Fixture::default();
    let stale = confirm(&agents.dispatch(&f, ACCESS, &preview()).unwrap());
    f.forbid_setup = true;
    f.row()["group"] = json!({"allowed_client_protocols":["openai_chat_completions",KEY]});
    let mut selection = preview();
    selection["agentIds"] = json!(["codex", "pi", "claude"]);
    assert_eq!(
        agents.dispatch(&f, ACCESS, &selection).unwrap(),
        json!({
            "ticket":null,"changes":[],"failures":[
                {"agentId":"codex","error":"incompatibleProtocol"},
                {"agentId":"claude","error":"incompatibleProtocol"}
            ]
        })
    );
    assert_eq!(agents.dispatch(&f, ACCESS, &stale), Err(Error::Conflict));
    for protocols in [json!(["anthropic_messages"]), json!([]), json!(["unknown"])] {
        f.row()["group"] = json!({"allowed_client_protocols":protocols});
        assert_eq!(
            agents.dispatch(&f, ACCESS, &preview()).unwrap(),
            json!({
                "ticket":null,"changes":[],"failures":[{"agentId":"pi","error":"incompatibleProtocol"}]
            })
        );
    }
}

#[test]
fn models_are_only_safe_public_fields_from_available_entries() {
    let mut f = Fixture::default();
    let mut agents = Agents::default();
    let request = json!({"op":"models","gateway":"https://vapi.wikivibe.dev/v1",
        "scope":"personal", "keyId":7});
    assert_eq!(
        agents.dispatch(&f, ACCESS, &request).unwrap(),
        json!([{"id":"other"},{"id":"route/text","type":"text"}])
    );
    for (field, invalid) in [
        ("type", json!(KEY)),
        ("id", json!(format!("route/{KEY}"))),
        ("id", json!("model\u{202e}d")),
        ("id", json!(ACCESS)),
        ("available", json!(1)),
        ("protocols", json!([null])),
    ] {
        let mut bad = Fixture::default();
        bad.models["data"][0][field] = invalid;
        assert!(agents.dispatch(&bad, ACCESS, &request).is_err());
    }
    f.models = json!({"data":[["route/text","text",null,true]]});
    assert_eq!(agents.dispatch(&f, ACCESS, &request), Err(Error::Invalid));
    f.models = json!({"data":[{"id":"route/text","available":false}]});
    assert_eq!(
        agents.dispatch(&f, ACCESS, &request),
        Err(Error::Unavailable)
    );
}

#[test]
fn input_cannot_replace_the_credentials_gateway_paths_or_catalog() {
    let f = Fixture::default();
    let mut agents = Agents::default();
    for (field, forged) in [
        (
            "gateway",
            json!("https://api.wikivibe.dev/v1@elsewhere.invalid"),
        ),
        ("gateway", json!("https://api.wikivibe.dev/v1/")),
        ("scope", json!("personal&x=1")),
        ("keyId", json!(8)),
        ("keyId", json!(7.0)),
        ("keyId", json!(-1)),
        ("agentIds", json!(["install"])),
        ("agentIds", json!(["pi", "pi"])),
        ("models", json!([])),
        ("models", json!(["route/text", "route/text"])),
        ("models", json!(["unknown"])),
        ("models", json!(["route/text", "disabled"])),
        ("models", json!([{"id":"route/text"}])),
        ("apiKey", json!("replace")),
        ("runner", json!("evil.mjs")),
        ("path", json!("../other")),
        ("operation", json!("apply")),
        ("fingerprint", json!("b".repeat(64))),
    ] {
        let mut forged_request = preview();
        forged_request[field] = forged;
        assert!(agents.dispatch(&f, ACCESS, &forged_request).is_err());
    }
}

#[test]
fn previews_strip_secrets_and_consume_tickets_on_success_or_conflict() {
    let mut f = Fixture::default();
    let mut agents = Agents::default();
    let mut result = agents.dispatch(&f, ACCESS, &preview()).unwrap();
    let apply = confirm(&result);
    assert_ne!(apply["ticket"], f.reply["fingerprint"]);
    result.as_object_mut().unwrap().remove("ticket");
    assert_eq!(
        result,
        json!({"changes":[{"agentId":"pi","path":"~/.pi/agent/models.json",
        "secretOnDisk":true}],"failures":[]})
    );
    assert_eq!(
        agents.dispatch(&f, ACCESS, &apply).unwrap(),
        json!({"count":1,"failures":[]})
    );
    assert_eq!(agents.dispatch(&f, ACCESS, &apply), Err(Error::Conflict));
    let apply = confirm(&agents.dispatch(&f, ACCESS, &preview()).unwrap());
    f.reply = json!({"ok":false,"error":"conflict"});
    assert_eq!(agents.dispatch(&f, ACCESS, &apply), Err(Error::Conflict));
    assert_eq!(agents.dispatch(&f, ACCESS, &apply), Err(Error::Conflict));
}

#[test]
fn confirm_revalidates_current_key_models_and_ticket_before_running() {
    let mut agents = Agents::default();
    for change in 0..6 {
        let mut f = Fixture::default();
        let request = confirm(&agents.dispatch(&f, ACCESS, &preview()).unwrap());
        match change {
            0 => f.row()["key"] = json!("rotated-key"),
            1 => f.row()["status"] = json!("revoked"),
            2 => f.models["data"][0]["available"] = json!(false),
            3 => f.models["data"][0]["protocols"] = json!(["openai_responses"]),
            4 => f.models["data"][0]["type"] = json!("image"),
            _ => {
                f.row()["group"] = json!({"allowed_client_protocols":["anthropic_messages"]});
                f.forbid_setup = true;
            }
        }
        assert_eq!(agents.dispatch(&f, ACCESS, &request), Err(Error::Conflict));
        assert_eq!(
            agents.dispatch(&Fixture::default(), ACCESS, &request),
            Err(Error::Conflict)
        );
    }
    let f = Fixture::default();
    let apply = confirm(&agents.dispatch(&f, ACCESS, &preview()).unwrap());
    let wrong = json!({"op":"confirm","ticket":"not-issued"});
    assert_eq!(agents.dispatch(&f, ACCESS, &wrong), Err(Error::Conflict));
    assert_eq!(agents.dispatch(&f, ACCESS, &apply), Err(Error::Conflict));
    let apply = confirm(&agents.dispatch(&f, ACCESS, &preview()).unwrap());
    let mut forged = apply.clone();
    forged["path"] = json!("different");
    assert!(agents.dispatch(&f, ACCESS, &forged).is_err());
    assert_eq!(agents.dispatch(&f, ACCESS, &apply), Err(Error::Conflict));
    let apply = confirm(&agents.dispatch(&f, ACCESS, &preview()).unwrap());
    agents.dispatch(&f, ACCESS, &json!({"op":"keys"})).unwrap();
    assert_eq!(agents.dispatch(&f, ACCESS, &apply), Err(Error::Conflict));
}

#[test]
fn runner_cannot_smuggle_a_path_error_text_or_ticket_without_changes() {
    let mut agents = Agents::default();
    for path in [
        PathBuf::from("other-profile/.pi/agent/models.json"),
        Path::new(ROOT).join(".pi/../private"),
        Path::new(ROOT).join(".pi/agent/models.json:stream"),
        Path::new(ROOT).join(".codex/config.toml"),
    ] {
        let mut f = Fixture::default();
        f.reply["changes"][0]["path"] = json!(path);
        assert!(agents.dispatch(&f, ACCESS, &preview()).is_err());
    }
    let mut f = Fixture::default();
    f.reply["catalogs"] = json!(["x".repeat(2 * 1024 * 1024)]);
    assert_eq!(agents.dispatch(&f, ACCESS, &preview()), Err(Error::Invalid));
    f.reply["catalogs"] = json!([]);
    f.reply["fingerprint"] = json!("not-a-stamp");
    assert!(agents.dispatch(&f, ACCESS, &preview()).is_err());
    f.reply = json!({"ok":true,"fingerprint":"b".repeat(64),"changes":[],
        "failures":[{"agentId":"pi","error":KEY,"raw":ACCESS}]});
    assert_eq!(
        agents.dispatch(&f, ACCESS, &preview()).unwrap(),
        json!({"ticket":null,"changes":[],"failures":[{"agentId":"pi","error":"setupFailed"}]})
    );
    f.reply["failures"][0]["agentId"] = json!("codex");
    assert!(agents.dispatch(&f, ACCESS, &preview()).is_err());
    f.reply = json!({"ok":false, "error":"nodeMissing"});
    assert_eq!(agents.dispatch(&f, ACCESS, &preview()), Err(Error::Node));
}

#[test]
#[ignore = "requires Windows, Node.js 22+ in Program Files and Windows PowerShell"]
fn packaged_runner_round_trip() {
    struct Scratch(PathBuf);
    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    let root = std::env::temp_dir().join(format!("WikiVibe-agent-{:032x}", rand::random::<u128>()));
    fs::create_dir(&root).unwrap();
    let dir = Scratch(root);
    // Windows initializes this standard profile folder on first use of the shell.
    let roaming = dir.0.join("AppData/Roaming");
    fs::create_dir_all(&roaming).unwrap();
    let target = dir.0.join(".pi/agent/models.json");
    let mut f = Fixture {
        profile: Some(dir.0.clone()),
        ..Fixture::default()
    };
    let mut agents = Agents::default();
    let pending = agents.dispatch(&f, ACCESS, &preview()).unwrap();
    assert_eq!(pending["changes"][0]["path"], "~/.pi/agent/models.json");
    for folder in [&dir.0, &dir.0.join("AppData")] {
        let mut entries = fs::read_dir(folder).unwrap();
        assert!(roaming.starts_with(entries.next().unwrap().unwrap().path()));
        assert!(entries.next().is_none());
    }
    assert!(fs::read_dir(&roaming).unwrap().next().is_none());
    let applied = agents.dispatch(&f, ACCESS, &confirm(&pending)).unwrap();
    assert_eq!(applied, json!({"count":1, "failures":[]}));
    let config: Value = serde_json::from_slice(&fs::read(&target).unwrap()).unwrap();
    let provider = &config["providers"]["wikivibe"];
    assert_eq!(provider["apiKey"], KEY);
    assert_eq!(provider["baseUrl"], "https://api.wikivibe.dev/v1");
    assert_eq!(provider["models"][0]["id"], "route/text");
    assert_eq!(provider["models"].as_array().unwrap().len(), 1);
    f.pages.clear(); // Restore must not depend on continued key or gateway access.
    let undo = json!({"op":"previewRestore","agentIds":["pi"]});
    let restore = agents.dispatch(&f, ACCESS, &undo).unwrap();
    assert!(target.is_file());
    assert_eq!(
        agents.dispatch(&f, ACCESS, &confirm(&restore)).unwrap(),
        json!({"count":1,"failures":[]})
    );
    assert!(!target.exists());
}
