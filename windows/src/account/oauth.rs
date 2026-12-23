use std::io::{self, Read, Write};
use std::net::{Ipv4Addr, TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::{Duration, Instant};

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use rand::{RngCore, rngs::OsRng};
use serde::Serialize;
use sha2::{Digest, Sha256};
use url::{Url, form_urlencoded};
use zeroize::{Zeroize, Zeroizing};

use super::check_cancel;
use crate::api::{AUTHORIZE, CLIENT_ID, Error, Result, valid_token};

pub(super) const LOGIN_TIMEOUT: Duration = Duration::from_secs(180);
const POLL: Duration = Duration::from_millis(100);

#[derive(Serialize)]
pub(super) struct Exchange {
    client_id: &'static str,
    redirect_uri: String,
    code: String,
    code_verifier: String,
}

impl Drop for Exchange {
    fn drop(&mut self) {
        self.code.zeroize();
        self.code_verifier.zeroize();
    }
}

fn nonce<const N: usize>() -> Result<String> {
    let mut random = Zeroizing::new([0u8; N]);
    OsRng
        .try_fill_bytes(random.as_mut_slice())
        .map_err(|_| Error::Unavailable)?;
    Ok(URL_SAFE_NO_PAD.encode(random.as_slice()))
}

fn challenge(verifier: &str) -> String {
    URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()))
}

pub(super) fn authorize(
    cancel: &AtomicBool,
    open: impl FnOnce(&str) -> Result<()>,
    timeout: Duration,
) -> Result<Exchange> {
    check_cancel(cancel)?;
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).map_err(|_| Error::Browser)?;
    listener.set_nonblocking(true).map_err(|_| Error::Browser)?;
    let authority = listener
        .local_addr()
        .map_err(|_| Error::Browser)?
        .to_string();
    let state = nonce::<32>()?;
    let mut exchange = Exchange {
        client_id: CLIENT_ID,
        redirect_uri: format!("http://{authority}/callback"),
        code: String::new(),
        code_verifier: nonce::<48>()?,
    };
    let url = Url::parse_with_params(
        AUTHORIZE,
        [
            ("client_id", CLIENT_ID),
            ("redirect_uri", exchange.redirect_uri.as_str()),
            ("state", &state),
            ("code_challenge", &challenge(&exchange.code_verifier)),
            ("code_challenge_method", "S256"),
        ],
    )
    .map_err(|_| Error::Invalid)?;
    check_cancel(cancel)?;
    let launch = open(url.as_str());
    check_cancel(cancel)?;
    launch?;
    let deadline = Instant::now() + timeout;
    loop {
        check_cancel(cancel)?;
        if Instant::now() >= deadline {
            return Err(Error::Timeout);
        }
        match listener.accept() {
            Ok((socket, _)) => {
                if let Some(result) = receive(socket, &authority, &state, cancel, deadline) {
                    check_cancel(cancel)?;
                    exchange.code = result?;
                    // The listener is dropped on every exit, before contacting the token endpoint.
                    return Ok(exchange);
                }
            }
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => thread::sleep(POLL),
            Err(e)
                if matches!(
                    e.kind(),
                    io::ErrorKind::Interrupted
                        | io::ErrorKind::ConnectionAborted
                        | io::ErrorKind::ConnectionReset
                ) =>
            {
                continue;
            }
            Err(_) => return Err(Error::Browser),
        }
    }
}

// A stale tab, preconnected socket, or foreign callback cannot settle the current login.
fn receive(
    mut socket: TcpStream,
    authority: &str,
    state: &str,
    cancel: &AtomicBool,
    deadline: Instant,
) -> Option<Result<String>> {
    socket.set_nonblocking(false).ok()?;
    socket.set_read_timeout(Some(POLL)).ok()?;
    socket.set_write_timeout(Some(POLL)).ok()?;
    let stop = deadline.min(Instant::now() + Duration::from_secs(2));
    let mut request = Zeroizing::new([0u8; 16384]);
    let mut used: usize = 0;
    while used < request.len() && !cancel.load(Ordering::Acquire) && Instant::now() < stop {
        let scan = used.saturating_sub(3);
        match socket.read(&mut request[used..]) {
            Ok(0) => return None,
            Ok(n) => used += n,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e)
                if matches!(
                    e.kind(),
                    io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
                ) =>
            {
                continue;
            }
            Err(_) => return None,
        }
        if request[scan..used].windows(4).any(|s| s == b"\r\n\r\n") {
            break;
        }
    }
    if cancel.load(Ordering::Acquire) || Instant::now() >= stop {
        return None;
    }
    let result = parse_callback(
        std::str::from_utf8(&request[..used]).ok()?,
        authority,
        state,
    );
    let (status, body) = if result.is_some() {
        (
            "200 OK",
            "Return to WikiVibe Desktop. Вернитесь в WikiVibe Desktop. 请返回 WikiVibe Desktop。",
        )
    } else {
        (
            "400 Bad Request",
            "Invalid sign-in response. Неверный ответ. 登录响应无效。",
        )
    };
    // Never echo a URL, query, or token. Losing the browser tab cannot undo a valid callback.
    let reply = format!(
        "HTTP/1.1 {status}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: {}\r\n\
         Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    let _ = socket.write_all(reply.as_bytes());
    result
}

fn parse_callback(request: &str, authority: &str, expected_state: &str) -> Option<Result<String>> {
    let mut lines = request.strip_suffix("\r\n\r\n")?.split("\r\n");
    let query = lines
        .next()?
        .strip_prefix("GET /callback?")?
        .strip_suffix(" HTTP/1.1")?;
    let mut host = None;
    for line in lines {
        let (name, value) = line.split_once(':')?;
        if name.is_empty()
            || !name.bytes().all(|b| b.is_ascii_graphic())
            || value.bytes().any(|b| b != b'\t' && b.is_ascii_control())
        {
            return None;
        }
        let value = value.trim_matches([' ', '\t']);
        if name.eq_ignore_ascii_case("Host") {
            if host.replace(value).is_some() {
                return None;
            }
        } else if name.eq_ignore_ascii_case("Transfer-Encoding")
            || (name.eq_ignore_ascii_case("Content-Length") && value != "0")
        {
            return None;
        }
    }
    if host != Some(authority)
        || query.contains('#')
        || !query.bytes().all(|b| b.is_ascii_graphic())
    {
        return None;
    }
    // form_urlencoded preserves malformed percent escapes; these are not valid codes.
    for tail in query.as_bytes().split(|b| *b == b'%').skip(1) {
        if !tail.get(..2)?.iter().all(u8::is_ascii_hexdigit) {
            return None;
        }
    }
    let (mut state, mut code, mut error) = (None, None, None);
    for (index, (key, value)) in form_urlencoded::parse(query.as_bytes()).enumerate() {
        if index >= 32 {
            return None;
        }
        let field = match key.as_ref() {
            "state" => &mut state,
            "code" => &mut code,
            "error" => &mut error,
            _ => continue,
        };
        if !valid_token(&value) || field.replace(value).is_some() {
            return None;
        }
    }
    let state = state?;
    if state.len() != expected_state.len() {
        return None;
    }
    let mismatch = state
        .bytes()
        .zip(expected_state.bytes())
        .fold(0, |diff, (a, b)| diff | (a ^ b));
    if mismatch != 0 {
        return None;
    }
    match (code, error) {
        (Some(code), None) => Some(Ok(code.into_owned())),
        (None, Some(error)) if matches!(error.as_ref(), "denied" | "access_denied") => {
            Some(Err(Error::Cancelled))
        }
        (None, Some(_)) => Some(Err(Error::Unavailable)),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::allowed_link;
    use std::collections::HashMap;
    use std::net::SocketAddr;

    #[test]
    fn rejects_wrong_routes_hosts_ambiguous_values_and_encoded_duplicates() {
        let parse = |target: &str| {
            parse_callback(
                &format!("GET {target} HTTP/1.1\r\nHost: 127.0.0.1:1234\r\n\r\n"),
                "127.0.0.1:1234",
                "local",
            )
        };
        for target in [
            "http://127.0.0.1:1234/callback?state=local&code=x",
            "/anything/../callback?state=local&code=x",
            "/callback/?state=local&code=x",
            "/callback?code=x",
            "/callback?state=wrong&error=denied",
            "/callback?state=local&%73tate=local&code=x",
            "/callback?state=local&code=x&code=y",
            "/callback?state=local&error=denied&code=x",
            "/callback?state=local&error=denied&error=denied",
            "/callback?state=local&code=",
            "/callback?state=local&code=%00",
            "/callback?state=local&code=%ff",
            "/callback?state=local&code=%q1",
            "/callback?state=local&code=x#fragment",
        ] {
            assert_eq!(parse(target), None);
        }
        for headers in [
            "Host: localhost:1234",
            "Host: 127.0.0.1:1235",
            "Host: 127.0.0.1:1234\r\nHost: other",
            "Host: 127.0.0.1:1234\r\n Host: other",
            "Host: 127.0.0.1:1234\r\nContent-Length: 1",
            "Host: 127.0.0.1:1234\r\nTransfer-Encoding: chunked",
        ] {
            let request = format!("GET /callback?state=local&code=x HTTP/1.1\r\n{headers}\r\n\r\n");
            assert_eq!(parse_callback(&request, "127.0.0.1:1234", "local"), None);
        }
        for reason in ["denied", "access_denied"] {
            assert_eq!(
                parse(&format!("/callback?state=local&error={reason}")),
                Some(Err(Error::Cancelled))
            );
        }
        assert_eq!(
            parse("/callback?state=local&error=server_error"),
            Some(Err(Error::Unavailable))
        );
        assert_eq!(
            parse("/callback?state=local&code=a%2Bb"),
            Some(Ok("a+b".to_owned()))
        );
    }

    #[test]
    fn s256_uses_the_unpadded_urlsafe_rfc_7636_vector() {
        assert_eq!(
            challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
            "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        );
    }

    fn address(url: &str) -> SocketAddr {
        let link = Url::parse(url).unwrap();
        let redirect = link
            .query_pairs()
            .find(|p| p.0 == "redirect_uri")
            .unwrap()
            .1;
        redirect
            .strip_prefix("http://")
            .unwrap()
            .strip_suffix("/callback")
            .unwrap()
            .parse()
            .unwrap()
    }

    #[test]
    fn only_a_matching_callback_can_complete_the_loopback_exchange() {
        let mut sockets = Vec::new();
        let mut params = HashMap::<String, String>::new();
        let exchange = authorize(&AtomicBool::new(false), |url| {
            assert!(allowed_link(url));
            assert!(!allowed_link(&format!("{url}&access_token=extra")));
            let link = Url::parse(url).unwrap();
            params.extend(link.query_pairs().into_owned());
            let addr = address(url);
            assert_eq!(addr.ip(), Ipv4Addr::LOCALHOST);
            for state in ["foreign", params["state"].as_str()] {
                let mut socket = TcpStream::connect_timeout(&addr, Duration::from_secs(2)).unwrap();
                socket.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
                write!(socket, "GET /callback?state={state}&code=issued-code HTTP/1.1\r\nHost: {addr}\r\n\r\n").unwrap();
                sockets.push(socket);
            }
            Ok(())
        }, Duration::from_secs(3)).unwrap();
        assert_eq!(exchange.code, "issued-code");
        assert_eq!(exchange.client_id, "desktop");
        assert_eq!(exchange.redirect_uri, params["redirect_uri"]);
        assert_eq!(challenge(&exchange.code_verifier), params["code_challenge"]);
        assert!(!params.contains_key("code_verifier"));
        for (mut socket, status) in sockets.into_iter().zip(["HTTP/1.1 400", "HTTP/1.1 200"]) {
            let mut response = String::new();
            socket.read_to_string(&mut response).unwrap();
            assert!(response.starts_with(status));
            assert!(!response.contains("issued-code"));
        }
    }

    #[test]
    fn cancellation_timeout_and_browser_failure_leave_no_listener() {
        let cancelled = AtomicBool::new(true);
        assert!(matches!(
            authorize(&cancelled, |_| panic!("must not launch"), LOGIN_TIMEOUT),
            Err(Error::Cancelled)
        ));
        for reason in [Error::Cancelled, Error::Browser, Error::Timeout] {
            let cancel = AtomicBool::new(false);
            let mut addr = None;
            let result = authorize(
                &cancel,
                |url| {
                    addr = Some(address(url));
                    match reason {
                        Error::Browser => return Err(Error::Browser),
                        Error::Cancelled => cancel.store(true, Ordering::Release),
                        _ => (),
                    }
                    Ok(())
                },
                Duration::ZERO,
            );
            assert_eq!(result.err(), Some(reason));
            let _rebound = TcpListener::bind(addr.unwrap()).unwrap();
        }
    }
}
