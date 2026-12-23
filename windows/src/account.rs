mod oauth;
mod storage;
#[cfg(test)]
mod tests;

use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json::Value;
use zeroize::Zeroize;

use crate::api::{Api, CLIENT_ID, Error, Result, open_browser, valid_token};
use crate::settings;
use storage::Store;

#[derive(Serialize, Deserialize)]
struct Session {
    access: String,
    refresh: String,
    expires_at: u64,
}

impl Drop for Session {
    fn drop(&mut self) {
        self.access.zeroize();
        self.refresh.zeroize();
    }
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

impl Session {
    fn valid(&self) -> bool {
        valid_token(&self.access) && valid_token(&self.refresh)
    }

    fn issued(mut data: Value, previous: Option<&Self>, issued_at: u64) -> Result<Self> {
        let fields = data.as_object_mut().ok_or(Error::Invalid)?;
        if let Some(kind) = fields.get("token_type")
            && !kind
                .as_str()
                .is_some_and(|s| s.eq_ignore_ascii_case("Bearer"))
        {
            return Err(Error::Invalid);
        }
        let lifetime = match fields.get("expires_in") {
            None | Some(Value::Null) => 300,
            Some(seconds) => seconds
                .as_i64()
                .and_then(|n| i32::try_from(n).ok())
                .ok_or(Error::Invalid)?,
        };
        let Some(Value::String(access)) = fields.remove("access_token") else {
            return Err(Error::Invalid);
        };
        let refresh = match fields.remove("refresh_token") {
            Some(Value::String(s)) => s,
            Some(Value::Null) | None => String::new(),
            _ => return Err(Error::Invalid),
        };
        let session = Self {
            access,
            refresh: if refresh.is_empty() {
                previous.ok_or(Error::Invalid)?.refresh.clone()
            } else {
                refresh
            },
            expires_at: issued_at.saturating_add(lifetime.max(0) as u64),
        };
        if !session.valid() {
            return Err(Error::Invalid);
        }
        Ok(session)
    }
}

#[derive(Serialize)]
struct Refresh<'a> {
    client_id: &'static str,
    refresh_token: &'a str,
}

#[derive(Serialize)]
struct Revoke<'a> {
    refresh_token: &'a str,
}

impl Api {
    fn revoker(&self) -> impl FnOnce(&str) -> Result<()> {
        move |refresh_token| {
            self.post_auth("auth/logout", &Revoke { refresh_token })
                .map(drop)
        }
    }
}

// The worker owns this account exclusively, including while a request is in flight.
pub struct Account {
    current: Option<Session>,
    store: Store,
}

impl Account {
    pub fn restore() -> Result<Self> {
        Self::from_store(Store::new(&settings::data_dir()))
    }

    fn from_store(store: Store) -> Result<Self> {
        Ok(Self {
            current: store.load()?,
            store,
        })
    }

    pub fn signed_out() -> Self {
        Self {
            current: None,
            store: Store::new(&settings::data_dir()),
        }
    }

    pub fn is_signed_in(&self) -> bool {
        self.current.is_some()
    }

    pub fn sign_in(&mut self, api: &Api, cancel: &AtomicBool) -> Result<()> {
        let check = || check_cancel(cancel);
        check()?;
        if self.is_signed_in() {
            return Err(Error::Conflict);
        }
        let exchange = oauth::authorize(cancel, open_browser, oauth::LOGIN_TIMEOUT)?;
        check()?;
        self.accept(
            api.post_auth("auth/sso/token", &exchange),
            check,
            api.revoker(),
        )
    }

    fn accept(
        &mut self,
        response: Result<Value>,
        check: impl Fn() -> Result<()>,
        revoke: impl FnOnce(&str) -> Result<()>,
    ) -> Result<()> {
        let session = match response.and_then(|value| Session::issued(value, None, now())) {
            Ok(session) => session,
            Err(error) => {
                check()?;
                return Err(error);
            }
        };
        if let Err(error) = check().and_then(|()| self.store.save(&session)) {
            let _ = revoke(&session.refresh);
            return Err(error);
        }
        if let Err(error) = check() {
            self.clear_and_revoke(Some(session), revoke)?;
            return Err(error);
        }
        self.current = Some(session);
        Ok(())
    }

    pub fn sign_out(&mut self, api: &Api) -> Result<()> {
        self.sign_out_with(api.revoker())
    }

    fn sign_out_with(&mut self, revoke: impl FnOnce(&str) -> Result<()>) -> Result<()> {
        let session = self.current.take();
        self.clear_and_revoke(session, revoke)
    }

    fn clear_and_revoke(
        &mut self,
        session: Option<Session>,
        revoke: impl FnOnce(&str) -> Result<()>,
    ) -> Result<()> {
        let local = self.store.clear();
        if let Some(session) = session {
            // Offline revocation must neither undo local logout nor mask a storage failure.
            let _ = revoke(&session.refresh);
        }
        local
    }

    pub fn authorized<T>(&mut self, api: &Api, op: impl FnMut(&str) -> Result<T>) -> Result<T> {
        self.with_refresh(
            op,
            |refresh_token| {
                api.post_auth(
                    "auth/refresh",
                    &Refresh {
                        client_id: CLIENT_ID,
                        refresh_token,
                    },
                )
            },
            api.revoker(),
        )
    }

    fn with_refresh<T>(
        &mut self,
        mut op: impl FnMut(&str) -> Result<T>,
        refresh: impl FnOnce(&str) -> Result<Value>,
        revoke: impl FnOnce(&str) -> Result<()>,
    ) -> Result<T> {
        let session = self.current.as_ref().ok_or(Error::Unauthorized)?;
        if now() + 30 < session.expires_at {
            match op(&session.access) {
                Err(Error::Unauthorized) => (),
                result => return result,
            }
        }
        // Preemptive renewal and a reactive retry share the same one-refresh budget.
        let renewed = refresh(&session.refresh)
            .and_then(|value| Session::issued(value, Some(session), now()));
        let next = match renewed {
            Ok(next) => next,
            Err(Error::Unauthorized) => {
                self.current = None;
                self.store.clear()?;
                return Err(Error::Unauthorized);
            }
            Err(error) => return Err(error),
        };
        if let Err(error) = self.store.save(&next) {
            // A rotated refresh may already have invalidated the stored one.
            let rotated = next.refresh != session.refresh;
            self.current = None;
            self.clear_and_revoke(rotated.then_some(next), revoke)?;
            return Err(error);
        }
        let result = op(&self.current.insert(next).access);
        if matches!(result, Err(Error::Unauthorized)) {
            self.sign_out_with(revoke)?;
        }
        result
    }
}

fn check_cancel(cancel: &AtomicBool) -> Result<()> {
    if cancel.load(Ordering::Acquire) {
        Err(Error::Cancelled)
    } else {
        Ok(())
    }
}
