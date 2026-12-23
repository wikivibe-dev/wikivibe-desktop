//! The local WebView can request operations, not URLs, commands or file access.
use crate::api::{Error, Result};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Op {
    Ready,
    SignIn,
    SignOut,
    Refresh,
    Cancel,
    TopUp,
    Website,
    Releases,
    AgentGuide,
    Settings,
    Report,
    Catalog,
    Keys,
    Models,
    Preview,
    PreviewRestore,
    Confirm,
}

impl Op {
    pub fn uses_session(self) -> bool {
        match self {
            Self::SignIn
            | Self::SignOut
            | Self::Refresh
            | Self::Report
            | Self::Keys
            | Self::Models
            | Self::Preview
            | Self::PreviewRestore
            | Self::Confirm => true,
            Self::Ready
            | Self::Cancel
            | Self::TopUp
            | Self::Website
            | Self::Releases
            | Self::AgentGuide
            | Self::Settings
            | Self::Catalog => false,
        }
    }
}

pub struct Request {
    pub id: u64,
    pub op: Op,
    request_id: Option<u64>,
    pub body: Value,
}

pub struct Reply {
    pub id: u64,
    pub op: Op,
    request_id: Option<u64>,
    result: Result<Value>,
}

fn error_code(error: Error) -> &'static str {
    match error {
        Error::Offline => "offline",
        Error::Unauthorized => "unauthorized",
        Error::Invalid => "invalid",
        Error::Storage => "storage",
        Error::Cancelled => "cancelled",
        Error::Timeout => "timeout",
        Error::Browser => "browser",
        Error::Unavailable => "unavailable",
        Error::Conflict => "conflict",
        Error::Node => "node",
    }
}

impl Request {
    pub fn parse(id: u64, message: &str) -> Option<Self> {
        if message.len() > 256 * 1024 {
            return None;
        }
        // Keep the original object for the agent field checks. Only string op names are valid.
        let body: Value = serde_json::from_str(message).ok()?;
        let op = Op::deserialize(body.get("op").filter(|op| op.is_string())?).ok()?;
        let request_id = match body.get("requestId") {
            Some(value) => Some(value.as_u64()?),
            None => None,
        };
        Some(Self {
            id,
            op,
            request_id,
            body,
        })
    }

    pub fn reply(self, result: Result<Value>) -> Reply {
        Reply {
            id: self.id,
            op: self.op,
            request_id: self.request_id,
            result,
        }
    }
}

impl Reply {
    pub fn refresh_error(id: u64, error: Error) -> Self {
        Self {
            id,
            op: Op::Refresh,
            request_id: None,
            result: Err(error),
        }
    }

    pub fn into_message(self, signing_out: bool) -> Value {
        let result = if signing_out && self.op.uses_session() {
            Err(Error::Cancelled)
        } else {
            self.result
        };
        let mut reply = json!({"op":self.op});
        if let Some(id) = self.request_id {
            reply["requestId"] = id.into();
        }
        match result {
            Ok(data) => reply["data"] = data,
            Err(err) => reply["error"] = error_code(err).into(),
        }
        reply
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_unknown_capabilities_and_malformed_request_ids() {
        for input in [
            r#"{"op":"exec"}"#,
            r#"{"op":"openUrl","url":"file:///"}"#,
            r#"{"op":{"keys":null}}"#,
            r#"{"op":"keys","requestId":{}}"#,
            r#"{"op":"keys","requestId":null}"#,
            r#"{"op":"keys","requestId":"1"}"#,
            r#"{"op":"keys","requestId":-1}"#,
            r#"{"op":"keys","requestId":1.5}"#,
            r#"{"op":"keys","requestId":18446744073709551616}"#,
        ] {
            assert!(Request::parse(1, input).is_none(), "{input}");
        }
    }

    #[test]
    fn failed_confirmation_does_not_echo_the_ticket() {
        let request = Request::parse(
            2,
            r#"{"op":"confirm","requestId":19,"ticket":"test-ticket"}"#,
        )
        .unwrap();
        assert_eq!(
            request.reply(Err(Error::Conflict)).into_message(false),
            json!({"op":"confirm","requestId":19,"error":"conflict"})
        );
    }

    #[test]
    fn sign_out_discards_late_preview_data_but_allows_settings() {
        let request = Request::parse(
            4,
            r#"{"op":"previewRestore","requestId":20,"agentIds":["pi"]}"#,
        )
        .unwrap();
        assert_eq!(request.op, Op::PreviewRestore);
        let reply = request.reply(Ok(
            json!({"ticket":"test-ticket","changes":[],"failures":[]}),
        ));
        assert_eq!(reply.id, 4);
        assert_eq!(
            reply.into_message(true),
            json!({"op":"previewRestore","requestId":20,"error":"cancelled"})
        );

        let settings = Request::parse(
            4,
            r#"{"op":"settings","requestId":21,"settings":{"theme":"light"}}"#,
        )
        .unwrap();
        assert_eq!(
            settings.reply(Ok(Value::Null)).into_message(true),
            json!({"op":"settings","requestId":21,"data":null})
        );
    }

    #[test]
    fn sign_out_preserves_public_catalog_data_and_correlation() {
        let request = Request::parse(4, r#"{"op":"catalog","requestId":22}"#).unwrap();
        let reply = request.reply(Ok(json!([{"id":"a/b","name":"A B"}])));
        assert_eq!(
            reply.into_message(true),
            json!({"op":"catalog","requestId":22,"data":[{"id":"a/b","name":"A B"}]})
        );
    }

    #[test]
    fn ready_and_background_refresh_have_no_request_id() {
        assert_eq!(
            Request::parse(1, r#"{"op":"ready"}"#).unwrap().op,
            Op::Ready
        );
        assert_eq!(
            Reply::refresh_error(1, Error::Offline).into_message(false),
            json!({"op":"refresh","error":"offline"})
        );
        assert_eq!(
            Reply::refresh_error(1, Error::Offline).into_message(true),
            json!({"op":"refresh","error":"cancelled"})
        );
    }
}
