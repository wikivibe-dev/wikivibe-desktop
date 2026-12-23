//! Load only the requested key and derive the runner's model descriptors from
//! the selected gateway. A model in web input is an ID, never a descriptor.
use std::collections::{BTreeSet, HashSet};

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use zeroize::Zeroizing;

use super::{Backend, Error, Result};
use crate::api::valid_token;

const SCOPES: [&str; 2] = ["personal", "team"];
const GATEWAYS: [&str; 2] = [
    "https://api.wikivibe.dev/v1",
    "https://vapi.wikivibe.dev/v1",
];
const RESPONSES: &str = "openai_responses";
const CHAT: &str = "openai_chat_completions";
const ANTHROPIC: &str = "anthropic_messages";
const PROTOCOLS: [&str; 3] = [RESPONSES, CHAT, ANTHROPIC];
const MAX_PAGES: u64 = 10_000;
// Bound both the temporary secret set and the number of substring checks.
const MAX_NAMED_ROWS: usize = 256;

fn key_id(value: &Value) -> Result<i64> {
    // IDs round-trip through a JavaScript number, never a floating-point alias.
    value
        .as_i64()
        .filter(|id| (1..=9_007_199_254_740_991).contains(id))
        .ok_or(Error::Invalid)
}

fn visible(text: &str) -> bool {
    !text.trim().is_empty() && text.encode_utf16().count() <= 256 && !text.chars().any(|c| {
        c.is_control() || matches!(c, '\u{ad}' | '\u{600}'..='\u{605}' | '\u{61c}' | '\u{6dd}'
            | '\u{70f}' | '\u{890}'..='\u{891}' | '\u{8e2}' | '\u{180e}' | '\u{200b}'..='\u{200f}'
            | '\u{2028}'..='\u{202e}' | '\u{2060}'..='\u{206f}' | '\u{feff}' | '\u{fff9}'..='\u{fffb}'
            | '\u{110bd}' | '\u{110cd}' | '\u{13430}'..='\u{1343f}' | '\u{1bca0}'..='\u{1bca3}'
            | '\u{1d173}'..='\u{1d17a}' | '\u{e0001}' | '\u{e0020}'..='\u{e007f}')
    })
}

pub(super) struct Key {
    secret: Zeroizing<String>,
    protocols: Option<Vec<&'static str>>,
}

impl Key {
    fn active(row: &mut Value, access: &str) -> Option<Self> {
        if row["status"] != "active"
            || !matches!(row["team_owner_disabled"], Value::Null | Value::Bool(false))
        {
            return None;
        }
        if !row["expires_at"].is_null() {
            let raw = row["expires_at"].as_str()?;
            if !raw.is_ascii()
                || raw.as_bytes().get(10) != Some(&b'T')
                || raw.ends_with('z')
                || raw.get(17..19) == Some("60")
                || DateTime::parse_from_rfc3339(raw).ok()? <= Utc::now()
            {
                return None;
            }
        }
        let secret = row["key"].as_str()?;
        // OMP treats !commands, $variables and bare ENV_NAMES as indirection.
        if secret.len() > 4096
            || !valid_token(secret)
            || secret == access
            || secret.starts_with('!')
            || secret.contains(['*', '$'])
            || (!secret.as_bytes()[0].is_ascii_digit()
                && secret
                    .bytes()
                    .all(|b| b.is_ascii_uppercase() || b.is_ascii_digit() || b == b'_'))
        {
            return None;
        }
        let group = &row["group"];
        if !group.is_null() && !group.is_object() {
            return None;
        }
        let protocols = match &group["allowed_client_protocols"] {
            Value::Null => None,
            Value::Array(values) if values.is_empty() && row["routing_mode"] == "auto" => None,
            Value::Array(values) if values.iter().all(Value::is_string) => Some(
                PROTOCOLS
                    .into_iter()
                    .filter(|p| values.iter().any(|v| v == *p))
                    .collect(),
            ),
            _ => return None,
        };
        let Value::String(secret) = row["key"].take() else {
            return None;
        };
        Some(Self {
            secret: Zeroizing::new(secret),
            protocols,
        })
    }

    fn usable(&self) -> bool {
        self.protocols.as_ref().is_none_or(|list| !list.is_empty())
    }

    pub(super) fn supports(&self, agent: &str) -> bool {
        self.protocols.as_ref().is_none_or(|protocols| {
            let has = |name: &str| protocols.contains(&name);
            match agent {
                "codex" => has(RESPONSES),
                "claude" => has(ANTHROPIC),
                _ => has(RESPONSES) || has(CHAT),
            }
        })
    }
}

// A lookup can stop at the first matching ID; a list consumes every page.
fn visit<T>(
    api: &impl Backend,
    access: &str,
    scope: &str,
    mut row: impl FnMut(i64, &mut Value) -> Result<Option<T>>,
) -> Result<(Option<T>, bool)> {
    let mut first_pages = None;
    let mut stable = true;
    for page in 1..=MAX_PAGES {
        let path = format!("keys?page={page}&page_size=100&scope={scope}");
        let mut data = api.page(&path, access)?;
        let pages = data["pages"]
            .as_u64()
            .filter(|n| *n <= MAX_PAGES)
            .ok_or(Error::Invalid)?;
        let items = data
            .get_mut("items")
            .and_then(Value::as_array_mut)
            .filter(|rows| rows.len() <= 100)
            .ok_or(Error::Invalid)?;
        stable &= *first_pages.get_or_insert(pages) == pages
            && if items.is_empty() {
                page == 1 && pages <= 1
            } else {
                pages >= page
            };
        for item in items {
            if let Some(result) = row(key_id(&item["id"])?, item)? {
                return Ok((Some(result), stable));
            }
        }
        if page >= pages {
            return Ok((None, stable));
        }
    }
    Err(Error::Invalid)
}

fn take_string(row: &mut Value, field: &str) -> Option<Zeroizing<String>> {
    match row.get_mut(field)?.take() {
        Value::String(s) => Some(Zeroizing::new(s)),
        _ => None,
    }
}

fn candidate_name(row: &mut Value, access: &str) -> Option<Zeroizing<String>> {
    let raw = take_string(row, "name")?;
    let trimmed = raw.trim();
    if !visible(trimmed) || trimmed.contains(access) {
        return None;
    }
    Some(if trimmed.len() == raw.len() {
        raw
    } else {
        Zeroizing::new(trimmed.to_owned())
    })
}

pub(super) fn keys(api: &impl Backend, access: &str) -> Result<Value> {
    let mut keys = Vec::new();
    let mut unavailable_scope = None;
    // Never publish a candidate until all rows (including duplicates) are known.
    let mut labels = Some((Vec::new(), Vec::new()));
    for scope in SCOPES {
        let mut seen = HashSet::new();
        let start = keys.len();
        let result = visit::<()>(api, access, scope, |id, row| {
            let first = seen.insert(id);
            let active = if first {
                Key::active(row, access)
            } else {
                None
            };
            if first {
                let usable = active.as_ref().is_some_and(Key::usable);
                keys.push(json!({"id":id,"scope":scope,"usable":usable}));
            }
            let secret = match active {
                Some(key) => Some(key.secret),
                None => take_string(row, "key"),
            };
            if let Some((secrets, names)) = &mut labels {
                let Some(secret) = secret.filter(|s| {
                    secrets.len() < MAX_NAMED_ROWS
                        && s.len() <= 4096
                        && valid_token(s)
                        && !s.contains('*')
                }) else {
                    labels = None;
                    return Ok(None);
                };
                secrets.push(secret);
                if first {
                    names.push(candidate_name(row, access));
                }
            }
            Ok(None)
        });
        if !matches!(result, Ok((_, true))) {
            labels = None;
        }
        if let Err(error) = result {
            // A denied team scope need not invalidate personal keys. Never show
            // a partial pagination result, or swallow a session refresh request.
            if matches!(error, Error::Unauthorized | Error::Cancelled)
                || unavailable_scope.is_some()
            {
                return Err(error);
            }
            unavailable_scope = Some(scope);
            keys.truncate(start);
        }
    }
    for (index, item) in keys.iter_mut().enumerate() {
        let name = labels.as_mut().and_then(|(secrets, names)| {
            let name = names[index].as_mut()?;
            (!secrets.iter().any(|key| name.contains(key.as_str())))
                .then(|| std::mem::take(&mut **name))
        });
        item["name"] = Value::String(name.unwrap_or_else(|| format!("#{}", item["id"])));
    }
    let mut result = json!({"unavailableScope":unavailable_scope});
    result["items"] = Value::Array(keys);
    Ok(result)
}

pub(super) struct Source {
    id: i64,
    scope: &'static str,
    gateway: &'static str,
    selected: BTreeSet<String>,
}

#[derive(Deserialize, Serialize)]
struct Model {
    id: String,
    #[serde(rename = "type", skip_serializing_if = "Option::is_none")]
    kind: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    protocols: Option<Vec<String>>,
    #[serde(skip_serializing)]
    available: Option<bool>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Configuration {
    #[serde(serialize_with = "str::serialize")]
    api_key: Zeroizing<String>,
    base_url: &'static str,
    protocols: Option<Vec<&'static str>>,
    models: Vec<Model>,
}

impl Source {
    pub(super) fn parse(request: &Value) -> Result<Self> {
        let id = key_id(&request["keyId"])?;
        let scope = SCOPES
            .into_iter()
            .find(|s| request["scope"] == *s)
            .ok_or(Error::Invalid)?;
        let gateway = GATEWAYS
            .into_iter()
            .find(|g| request["gateway"] == *g)
            .ok_or(Error::Invalid)?;
        let mut selected = BTreeSet::new();
        if request["op"] == "preview" {
            for id in request["models"].as_array().ok_or(Error::Invalid)? {
                let id = id.as_str().filter(|id| visible(id)).ok_or(Error::Invalid)?;
                if !selected.insert(id.to_owned()) {
                    return Err(Error::Invalid);
                }
            }
            if selected.is_empty() {
                return Err(Error::Invalid);
            }
        }
        Ok(Self {
            id,
            scope,
            gateway,
            selected,
        })
    }

    pub(super) fn key(&self, api: &impl Backend, access: &str) -> Result<Key> {
        visit(api, access, self.scope, |id, row| {
            if id != self.id {
                return Ok(None);
            }
            Key::active(row, access).map(Some).ok_or(Error::Unavailable)
        })?
        .0
        .ok_or(Error::Unavailable)
    }

    pub(super) fn load(&self, api: &impl Backend, access: &str, key: Key) -> Result<Configuration> {
        if !key.usable() {
            return Err(Error::Unavailable);
        }
        let Key { secret, protocols } = key;
        let mut response = api.models(self.gateway, &secret)?;
        let data = response
            .get_mut("data")
            .and_then(Value::as_array_mut)
            .ok_or(Error::Invalid)?;
        let safe = |s: &str| visible(s) && !s.contains(secret.as_str()) && !s.contains(access);
        let mut models = Vec::new();
        for row in data {
            if !row.is_object() {
                return Err(Error::Invalid);
            }
            let mut model: Model =
                serde_json::from_value(row.take()).map_err(|_| Error::Invalid)?;
            if model.available == Some(false) {
                continue;
            }
            if !safe(&model.id) || model.kind.as_deref().is_some_and(|kind| !safe(kind)) {
                return Err(Error::Invalid);
            }
            if self.selected.is_empty() || self.selected.contains(&model.id) {
                if let Some(list) = &mut model.protocols {
                    list.retain(|p| PROTOCOLS.contains(&p.as_str()));
                }
                models.push(model);
            }
        }
        models.sort_by(|a, b| a.id.cmp(&b.id));
        models.dedup_by(|a, b| a.id == b.id);
        if models.is_empty() || (!self.selected.is_empty() && models.len() != self.selected.len()) {
            return Err(Error::Unavailable);
        }
        Ok(Configuration {
            api_key: secret,
            base_url: self.gateway,
            protocols,
            models,
        })
    }
}

impl Configuration {
    pub(super) fn public_models(self) -> Value {
        Value::Array(
            self.models
                .into_iter()
                .map(|model| {
                    let mut item = serde_json::Map::new();
                    item.insert("id".into(), Value::String(model.id));
                    if let Some(kind) = model.kind {
                        item.insert("type".into(), Value::String(kind));
                    }
                    Value::Object(item)
                })
                .collect(),
        )
    }
}
