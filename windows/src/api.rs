use std::io::{self, Read};
use std::mem::size_of;
use std::time::Duration;

use reqwest::blocking::{Client, RequestBuilder};
use reqwest::{StatusCode, header, redirect, retry};
use serde::Serialize;
use serde_json::Value;
use url::{Url, form_urlencoded};
use windows::Win32::System::Com::{
    COINIT_APARTMENTTHREADED, COINIT_DISABLE_OLE1DDE, CoInitializeEx, CoUninitialize,
};
use windows::Win32::UI::Shell::{
    SEE_MASK_FLAG_NO_UI, SEE_MASK_NOASYNC, SHELLEXECUTEINFOW, ShellExecuteExW,
};
use windows::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;
use windows::core::{HSTRING, PCWSTR, w};
use zeroize::Zeroizing;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Error {
    Offline,
    Unauthorized,
    Invalid,
    Storage,
    Cancelled,
    Timeout,
    Browser,
    Unavailable,
    Conflict,
    Node,
}

pub type Result<T, E = Error> = std::result::Result<T, E>;

pub const AGENT_GUIDES: [(&str, &str); 7] = [
    ("codex", "https://github.com/openai/codex"),
    ("omp", "https://omp.sh"),
    ("opencode", "https://opencode.ai/v1/docs/"),
    ("claude", "https://code.claude.com/docs/en/setup"),
    ("pi", "https://pi.dev"),
    ("qwen", "https://qwenlm.github.io/qwen-code-docs/"),
    ("droid", "https://docs.factory.com/droid-cli/quickstart"),
];
pub const RELEASES: &str = "https://github.com/wikivibe-dev/wikivibe-desktop/releases";
pub const AUTHORIZE: &str = "https://auth.wikivibe.dev/api/v1/auth/sso/authorize";
pub const CLIENT_ID: &str = "desktop";
const LIMIT: usize = 2 * 1024 * 1024;

pub struct Api {
    client: Client,
}

impl Api {
    pub fn new() -> Result<Self> {
        let client = Client::builder()
            .https_only(true)
            .no_proxy()
            .redirect(redirect::Policy::none())
            .retry(retry::never())
            .connect_timeout(Duration::from_secs(5))
            .build()
            .map_err(|_| Error::Unavailable)?;
        Ok(Self { client })
    }

    pub fn panel(&self, path: &str, access: Option<&str>, body: Option<&Value>) -> Result<Value> {
        self.panel_request(path, access, body)
    }

    // Serialize borrowed credentials directly, without copying them into a JSON tree.
    pub fn post_auth(&self, path: &str, body: &impl Serialize) -> Result<Value> {
        self.panel_request(path, None, Some(body))
    }

    fn panel_request(
        &self,
        path: &str,
        access: Option<&str>,
        body: Option<&impl Serialize>,
    ) -> Result<Value> {
        let url = panel_url(path)?;
        let request = match body {
            Some(json) => self.client.post(url).json(json),
            None => self.client.get(url),
        };
        let route = (access.is_some() || body.is_some()).then(|| route(path));
        panel_data(send(request, access, route)?)
    }

    pub fn models(&self, gateway: &str, key: &str) -> Result<Value> {
        let url = match gateway {
            "https://api.wikivibe.dev/v1" => "https://api.wikivibe.dev/v1/models",
            "https://vapi.wikivibe.dev/v1" => "https://vapi.wikivibe.dev/v1/models",
            _ => return Err(Error::Invalid),
        };
        let response = send(self.client.get(url), Some(key), None)?;
        if !response.get("data").is_some_and(Value::is_array) {
            return Err(Error::Invalid);
        }
        Ok(response)
    }
}

fn route(path: &str) -> &str {
    path.split_once('?').map_or(path, |(route, _)| route)
}

fn panel_url(path: &str) -> Result<Url> {
    let route = route(path);
    let first = route.split('/').next().unwrap_or_default();
    if first.is_empty()
        || first.contains(':')
        || path.contains(['#', '\\'])
        || path.chars().any(char::is_control)
    {
        return Err(Error::Invalid);
    }
    let url = Url::parse(&format!("https://api.wikivibe.dev/api/v1/{path}"))
        .map_err(|_| Error::Invalid)?;
    // Reject normalization of dot segments, including percent-encoded traversal.
    if url.path().strip_prefix("/api/v1/") != Some(route) {
        return Err(Error::Invalid);
    }
    Ok(url)
}

pub fn valid_token(token: &str) -> bool {
    !token.is_empty() && token.bytes().all(|b| b.is_ascii_graphic())
}

fn send(mut request: RequestBuilder, bearer: Option<&str>, account: Option<&str>) -> Result<Value> {
    if let Some(token) = bearer {
        if !valid_token(token) {
            return Err(Error::Invalid);
        }
        request = request.bearer_auth(token);
    }
    let response = request
        .header(header::ACCEPT, "application/json")
        .timeout(Duration::from_secs(12))
        .send()
        .map_err(network_error)?;
    check_status(response.status(), account)?;
    if response.content_length().is_some_and(|n| n > LIMIT as u64) {
        return Err(Error::Invalid);
    }
    decode(response)
}

fn network_error(error: reqwest::Error) -> Error {
    if error.is_timeout() {
        Error::Timeout
    } else if error.is_builder() {
        Error::Invalid
    } else {
        Error::Offline
    }
}

fn check_status(status: StatusCode, account: Option<&str>) -> Result<()> {
    match status {
        status if status.is_success() => Ok(()),
        // A denied team/personal scope or gateway credential says nothing about OAuth.
        StatusCode::FORBIDDEN if account == Some("keys") => Err(Error::Unavailable),
        StatusCode::FORBIDDEN | StatusCode::UNAUTHORIZED if account.is_some() => {
            Err(Error::Unauthorized)
        }
        StatusCode::REQUEST_TIMEOUT => Err(Error::Timeout),
        status if status.is_redirection() || status == StatusCode::BAD_REQUEST => {
            Err(Error::Invalid)
        }
        _ => Err(Error::Unavailable),
    }
}

fn decode(reader: impl Read) -> Result<Value> {
    let mut bytes = Zeroizing::new(Vec::new());
    reader
        .take(LIMIT as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(|error| {
            let timeout = error.kind() == io::ErrorKind::TimedOut
                || error
                    .get_ref()
                    .and_then(|e| e.downcast_ref::<reqwest::Error>())
                    .is_some_and(reqwest::Error::is_timeout);
            if timeout {
                Error::Timeout
            } else {
                Error::Offline
            }
        })?;
    if bytes.len() > LIMIT {
        return Err(Error::Invalid);
    }
    serde_json::from_slice(&bytes).map_err(|_| Error::Invalid)
}

fn panel_data(mut envelope: Value) -> Result<Value> {
    if envelope.get("code").and_then(Value::as_i64) != Some(0) {
        return Err(Error::Invalid);
    }
    envelope
        .get_mut("data")
        .map(Value::take)
        .ok_or(Error::Invalid)
}

pub(crate) fn allowed_link(link: &str) -> bool {
    if matches!(
        link,
        "https://api.wikivibe.dev/" | "https://api.wikivibe.dev/purchase" | RELEASES
    ) || AGENT_GUIDES.iter().any(|(_, guide)| link == *guide)
    {
        return true;
    }
    // The only dynamic link is the exact public PKCE request made by the desktop client.
    let Some(query) = link
        .strip_prefix(AUTHORIZE)
        .and_then(|s| s.strip_prefix('?'))
    else {
        return false;
    };
    if !query.bytes().all(|b| b.is_ascii_graphic()) {
        return false;
    }
    let mut pairs = form_urlencoded::parse(query.as_bytes());
    let mut field = |key: &str| pairs.next().filter(|(name, _)| name == key).map(|p| p.1);
    let nonce = |s: &str| {
        s.len() == 43
            && s.bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
    };
    field("client_id").as_deref() == Some(CLIENT_ID)
        && field("redirect_uri").is_some_and(|uri| {
            uri.strip_prefix("http://127.0.0.1:")
                .and_then(|s| s.strip_suffix("/callback"))
                .and_then(|p| p.parse::<u16>().ok())
                .is_some_and(|p| p != 0)
        })
        && field("state").as_deref().is_some_and(nonce)
        && field("code_challenge").as_deref().is_some_and(nonce)
        && field("code_challenge_method").as_deref() == Some("S256")
        && pairs.next().is_none()
}

pub fn open_browser(url: &str) -> Result<()> {
    if !allowed_link(url) {
        return Err(Error::Browser);
    }
    let target = HSTRING::from(url);
    let mut info = SHELLEXECUTEINFOW {
        cbSize: size_of::<SHELLEXECUTEINFOW>() as u32,
        fMask: SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI,
        lpVerb: w!("open"),
        lpFile: PCWSTR(target.as_ptr()),
        nShow: SW_SHOWNORMAL.0,
        ..Default::default()
    };
    // The worker has no message pump. Balance S_FALSE on an existing GUI STA too.
    unsafe {
        CoInitializeEx(None, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE)
            .ok()
            .map_err(|_| Error::Browser)?;
        let result = ShellExecuteExW(&mut info);
        CoUninitialize();
        result.map_err(|_| Error::Browser)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn only_a_rejected_account_credential_can_trigger_refresh() {
        for status in [StatusCode::UNAUTHORIZED, StatusCode::FORBIDDEN] {
            assert_eq!(check_status(status, None), Err(Error::Unavailable));
            assert_eq!(
                check_status(status, Some("auth/refresh")),
                Err(Error::Unauthorized)
            );
            assert_eq!(
                check_status(status, Some("user/profile")),
                Err(Error::Unauthorized)
            );
        }
        let keys = Some(route("keys?page=1&scope=team"));
        assert_eq!(
            check_status(StatusCode::UNAUTHORIZED, keys),
            Err(Error::Unauthorized)
        );
        assert_eq!(
            check_status(StatusCode::FORBIDDEN, keys),
            Err(Error::Unavailable)
        );
        assert_eq!(
            check_status(StatusCode::TEMPORARY_REDIRECT, keys),
            Err(Error::Invalid)
        );
    }

    #[test]
    fn envelope_requires_integer_success_even_with_usable_data() {
        for code in [json!(false), json!("0"), json!(0.0), json!(401)] {
            assert_eq!(
                panel_data(json!({"code":code,"data":{}})),
                Err(Error::Invalid)
            );
        }
        assert_eq!(panel_data(json!({"code":0})), Err(Error::Invalid));
        assert_eq!(
            panel_data(json!({"code":0,"data":[1,2]})),
            Ok(json!([1, 2]))
        );
    }

    #[test]
    fn streaming_limit_counts_bytes_even_after_valid_json() {
        let mut bytes = b"{}".to_vec();
        bytes.resize(2 * 1024 * 1024, b' ');
        assert_eq!(decode(bytes.as_slice()), Ok(json!({})));
        bytes.push(b' ');
        assert_eq!(decode(bytes.as_slice()), Err(Error::Invalid));
        assert_eq!(decode(&b"{\"data\":"[..]), Err(Error::Invalid));
    }

    #[test]
    fn only_relative_panel_paths_and_approved_browser_destinations() {
        for path in [
            "/keys",
            "//elsewhere",
            "../keys",
            "%2e%2e/keys",
            "keys#x",
            "https://elsewhere/",
            "mailto:user",
        ] {
            assert_eq!(panel_url(path), Err(Error::Invalid));
        }
        assert_eq!(
            panel_url("usage/stats?timezone=Europe%2FMoscow")
                .unwrap()
                .as_str(),
            "https://api.wikivibe.dev/api/v1/usage/stats?timezone=Europe%2FMoscow"
        );
        assert!(allowed_link("https://api.wikivibe.dev/purchase"));
        assert!(allowed_link("https://github.com/openai/codex"));
        for link in [
            "http://api.wikivibe.dev/",
            "https://api.wikivibe.dev/purchase?token=sample",
            "https://api.wikivibe.dev@elsewhere/",
            "https://github.com/openai/codex/other",
            "https://auth.wikivibe.dev/api/v1/auth/sso/authorize?client_id=api",
        ] {
            assert!(!allowed_link(link));
        }
    }
}
