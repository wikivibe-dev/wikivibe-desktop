//! The worker owns at most one preview. Only an opaque, single-use ticket and
//! redacted metadata cross the WebView boundary; the runner never gets web JSON.
mod catalog;
mod node;
#[cfg(test)]
mod tests;

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use rand::{RngCore, rngs::OsRng};
use serde::Serialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::api::{Api, Error, Result};
use catalog::{Configuration, Source};

#[derive(Default)]
pub struct Agents {
    pending: Option<Pending>,
}

struct Plan {
    agents: Vec<&'static str>,
    // None is restore. Store IDs only, never the key or its original API row.
    source: Option<Source>,
}

struct Pending {
    ticket: String,
    plan: Plan,
    fingerprint: String,
    configuration: [u8; 32],
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Job<'a> {
    operation: &'static str,
    agent_ids: &'a [&'static str],
    #[serde(skip_serializing_if = "Option::is_none")]
    value: Option<Configuration>,
    #[serde(skip_serializing_if = "Option::is_none")]
    fingerprint: Option<&'a str>,
}

enum Preparation<'a> {
    Ready(Job<'a>, [u8; 32]),
    Incompatible(Vec<&'static str>),
}

struct Report {
    changes: Vec<Value>,
    failures: Vec<Value>,
    fingerprint: Option<String>,
}

// Keep the two external boundaries replaceable by isolated fixtures. Validation,
// selection, ticket handling and decoding the runner response are shared.
trait Backend {
    fn page(&self, path: &str, access: &str) -> Result<Value>;
    fn models(&self, gateway: &str, key: &str) -> Result<Value>;
    fn run(&self, job: &Job<'_>) -> Result<Report>;
}

impl Backend for Api {
    fn page(&self, path: &str, access: &str) -> Result<Value> {
        self.panel(path, Some(access), None)
    }

    fn models(&self, gateway: &str, key: &str) -> Result<Value> {
        Api::models(self, gateway, key)
    }

    fn run(&self, job: &Job<'_>) -> Result<Report> {
        node::run(job, &node::profile()?)
    }
}

fn fields(request: &Value, allowed: &[&str]) -> Result<()> {
    let body = request.as_object().ok_or(Error::Invalid)?;
    if body.get("requestId").is_some_and(|id| !id.is_u64())
        || body.keys().any(|name| {
            !matches!(name.as_str(), "op" | "requestId") && !allowed.contains(&name.as_str())
        })
    {
        return Err(Error::Invalid);
    }
    Ok(())
}

impl Plan {
    fn parse(request: &Value, restore: bool) -> Result<Self> {
        let source = if restore {
            fields(request, &["agentIds"])?;
            None
        } else {
            fields(
                request,
                &["agentIds", "keyId", "scope", "gateway", "models"],
            )?;
            Some(Source::parse(request)?)
        };
        let ids = request["agentIds"].as_array().ok_or(Error::Invalid)?;
        if ids.is_empty() || ids.len() > node::TARGETS.len() {
            return Err(Error::Invalid);
        }
        let mut agents = Vec::with_capacity(ids.len());
        for id in ids {
            let agent = node::TARGETS
                .iter()
                .find(|(name, _)| id == *name)
                .ok_or(Error::Invalid)?
                .0;
            if agents.contains(&agent) {
                return Err(Error::Invalid);
            }
            agents.push(agent);
        }
        Ok(Self { agents, source })
    }

    fn prepare<'a>(
        &'a self,
        api: &impl Backend,
        access: &str,
        stamp: Option<&'a str>,
    ) -> Result<Preparation<'a>> {
        let operation = match (self.source.is_some(), stamp.is_some()) {
            (true, false) => "preview",
            (true, true) => "apply",
            (false, false) => "previewRestore",
            (false, true) => "restore",
        };
        let value = if let Some(source) = &self.source {
            let key = source.key(api, access)?;
            let incompatible: Vec<_> = self
                .agents
                .iter()
                .copied()
                .filter(|agent| !key.supports(agent))
                .collect();
            if !incompatible.is_empty() {
                return Ok(Preparation::Incompatible(incompatible));
            }
            Some(source.load(api, access, key)?)
        } else {
            None
        };
        // Catch rotation, revocation and capability changes before even starting
        // a writer. The runner independently binds this input AND on-disk files.
        let mut digest = Sha256::new();
        serde_json::to_writer(&mut digest, &value).map_err(|_| Error::Invalid)?;
        let job = Job {
            operation,
            agent_ids: &self.agents,
            value,
            fingerprint: stamp,
        };
        Ok(Preparation::Ready(job, digest.finalize().into()))
    }
}

impl Agents {
    pub fn handle(&mut self, api: &Api, access: &str, request: &Value) -> Result<Value> {
        self.dispatch(api, access, request)
    }

    fn dispatch(&mut self, api: &impl Backend, access: &str, request: &Value) -> Result<Value> {
        // Invalidate before any parsing, I/O or failure, including a bad ticket,
        // another selection, an interrupted request or a stale preview.
        let pending = self.pending.take();
        match request["op"].as_str().ok_or(Error::Invalid)? {
            "keys" => {
                fields(request, &[])?;
                catalog::keys(api, access)
            }
            "models" => {
                fields(request, &["keyId", "scope", "gateway"])?;
                let source = Source::parse(request)?;
                let key = source.key(api, access)?;
                Ok(source.load(api, access, key)?.public_models())
            }
            op @ ("preview" | "previewRestore") => {
                let plan = Plan::parse(request, op == "previewRestore")?;
                let (report, configuration) = match plan.prepare(api, access, None)? {
                    Preparation::Ready(job, configuration) => (api.run(&job)?, configuration),
                    Preparation::Incompatible(ids) => {
                        let failures: Vec<_> = ids
                            .into_iter()
                            .map(|id| json!({"agentId":id,"error":"incompatibleProtocol"}))
                            .collect();
                        return Ok(json!({"changes":[],"ticket":null,"failures":failures}));
                    }
                };
                if !report.changes.is_empty() {
                    let mut nonce = [0; 16];
                    OsRng
                        .try_fill_bytes(&mut nonce)
                        .map_err(|_| Error::Unavailable)?;
                    self.pending = Some(Pending {
                        ticket: URL_SAFE_NO_PAD.encode(nonce),
                        plan,
                        fingerprint: report.fingerprint.ok_or(Error::Invalid)?,
                        configuration,
                    });
                }
                Ok(json!({
                    "changes":report.changes, "failures":report.failures,
                    "ticket":self.pending.as_ref().map(|p| &p.ticket)
                }))
            }
            "confirm" => {
                fields(request, &["ticket"])?;
                let ticket = request["ticket"].as_str().ok_or(Error::Invalid)?;
                let saved = pending
                    .filter(|p| p.ticket == ticket)
                    .ok_or(Error::Conflict)?;
                let Preparation::Ready(job, configuration) = saved
                    .plan
                    .prepare(api, access, Some(&saved.fingerprint))
                    .map_err(|error| match error {
                        Error::Invalid | Error::Unavailable => Error::Conflict,
                        other => other,
                    })?
                else {
                    return Err(Error::Conflict);
                };
                if saved.configuration != configuration {
                    return Err(Error::Conflict);
                }
                let report = api.run(&job)?;
                Ok(json!({"count":report.changes.len(), "failures":report.failures}))
            }
            _ => Err(Error::Invalid),
        }
    }
}
