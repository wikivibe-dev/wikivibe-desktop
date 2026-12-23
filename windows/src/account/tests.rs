use std::fs::{self, File, OpenOptions};
use std::os::windows::fs::OpenOptionsExt;
use std::path::PathBuf;

use rand::{RngCore, rngs::OsRng};
use serde_json::json;

use super::*;

// Only synthetic credentials in a new directory; never call settings::data_dir here.
struct Sandbox(PathBuf);

impl Sandbox {
    fn new() -> Self {
        let path = std::env::temp_dir().join(format!("wikivibe-auth-{:x}", OsRng.next_u64()));
        fs::create_dir(&path).unwrap();
        Self(path)
    }

    fn restore(&self) -> Result<Account> {
        Account::from_store(Store::new(&self.0))
    }

    fn signed_in(&self) -> Account {
        let mut account = self.restore().unwrap();
        account
            .accept(
                Ok(tokens("first", "old-refresh")),
                || Ok(()),
                unexpected_revoke,
            )
            .unwrap();
        account
    }

    fn lock_session(&self) -> File {
        OpenOptions::new()
            .read(true)
            .share_mode(0)
            .open(self.0.join("session.dpapi"))
            .unwrap()
    }
}

impl Drop for Sandbox {
    fn drop(&mut self) {
        fs::remove_dir_all(&self.0).unwrap();
    }
}

fn tokens(access: &str, refresh: &str) -> Value {
    json!({"access_token":access, "refresh_token":refresh, "expires_in":3600, "token_type":"Bearer"})
}

fn unexpected_revoke(_: &str) -> Result<()> {
    panic!("no refresh token should be revoked")
}

#[test]
fn validates_tokens_and_preserves_a_missing_refresh_only_on_renewal() {
    let previous = Session::issued(tokens("first", "old-refresh"), None, 100).unwrap();
    assert_eq!(previous.expires_at, 3700);
    let renewed = Session::issued(json!({"access_token":"next"}), Some(&previous), 200).unwrap();
    assert_eq!(renewed.refresh, "old-refresh");
    assert_eq!(renewed.expires_at, 500);
    for value in [
        json!({"access_token":"next"}),
        tokens("", "token"),
        tokens("t\r\nx", "token"),
        tokens("test", "not valid"),
        json!({"access_token":"a","refresh_token":"b","expires_in":true}),
        json!({"access_token":"a","refresh_token":"b","token_type":"Basic"}),
    ] {
        assert!(matches!(
            Session::issued(value, None, 0),
            Err(Error::Invalid)
        ));
    }
}

#[test]
fn cancellation_revokes_once_before_or_after_saving_the_exchange() {
    for after_save in [false, true] {
        let dir = Sandbox::new();
        let mut account = dir.restore().unwrap();
        let file = dir.0.join("session.dpapi");
        let cancel = AtomicBool::new(!after_save);
        let mut revocations = 0;
        let result = account.accept(
            Ok(tokens("unused", "unused-refresh")),
            || {
                if file.exists() {
                    assert!(after_save, "already cancelled credentials were saved");
                    cancel.store(true, Ordering::Release);
                }
                check_cancel(&cancel)
            },
            |refresh| {
                revocations += 1;
                assert_eq!(refresh, "unused-refresh");
                assert!(!file.exists());
                Err(Error::Offline)
            },
        );
        assert_eq!(result, Err(Error::Cancelled));
        assert_eq!(revocations, 1);
        assert!(!account.is_signed_in());
        assert!(!dir.restore().unwrap().is_signed_in());
    }
}

#[test]
fn failed_or_invalid_exchanges_honor_cancellation_without_revoking() {
    let dir = Sandbox::new();
    let mut account = dir.restore().unwrap();
    for (response, cancelled, expected) in [
        (Err(Error::Offline), true, Error::Cancelled),
        (Err(Error::Offline), false, Error::Offline),
        (Ok(tokens("", "unused-refresh")), true, Error::Cancelled),
        (Ok(tokens("", "unused-refresh")), false, Error::Invalid),
    ] {
        let cancel = AtomicBool::new(cancelled);
        assert_eq!(
            account.accept(response, || check_cancel(&cancel), unexpected_revoke),
            Err(expected)
        );
        assert!(!account.is_signed_in());
    }
    assert!(!dir.restore().unwrap().is_signed_in());
}

#[test]
fn unauthorized_retries_the_entire_operation_once_after_durable_rotation() {
    let dir = Sandbox::new();
    let mut account = dir.signed_in();
    let value = account.with_refresh(
        |access| match access {
            "first" => Err(Error::Unauthorized),
            "second" => {
                let restored = dir.restore()?.current.unwrap();
                assert_eq!(restored.refresh, "rotated-refresh");
                Ok(42)
            }
            _ => panic!("unexpected credential"),
        },
        |refresh| {
            assert_eq!(refresh, "old-refresh");
            Ok(tokens("second", "rotated-refresh"))
        },
        unexpected_revoke,
    );
    assert_eq!(value, Ok(42));
    let protected = fs::read(dir.0.join("session.dpapi")).unwrap();
    let secret = b"rotated-refresh";
    assert!(!protected.windows(secret.len()).any(|s| s == secret));
}

#[test]
fn second_401_clears_the_session_including_after_proactive_refresh() {
    for expired in [false, true] {
        let dir = Sandbox::new();
        let mut account = dir.signed_in();
        if expired {
            account.current.as_mut().unwrap().expires_at = 0;
        }
        let mut calls = 0;
        let mut revocations = 0;
        let result: Result<()> = account.with_refresh(
            |_| {
                calls += 1;
                Err(Error::Unauthorized)
            },
            |_| Ok(tokens("second", "new-refresh")),
            |refresh| {
                revocations += 1;
                assert_eq!(refresh, "new-refresh");
                assert!(!dir.restore().unwrap().is_signed_in());
                Err(Error::Offline)
            },
        );
        assert_eq!(result, Err(Error::Unauthorized));
        assert_eq!(calls, if expired { 1 } else { 2 });
        assert_eq!(revocations, 1);
        assert!(!account.is_signed_in());
        assert!(!dir.restore().unwrap().is_signed_in());
    }
}

#[test]
fn a_scope_or_gateway_refusal_never_rotates_the_session() {
    let dir = Sandbox::new();
    let mut account = dir.signed_in();
    let result: Result<()> = account.with_refresh(
        |_| Err(Error::Unavailable),
        |_| panic!("a gateway error must not trigger account renewal"),
        unexpected_revoke,
    );
    assert_eq!(result, Err(Error::Unavailable));
    assert!(account.is_signed_in());
    assert_eq!(
        dir.restore().unwrap().current.unwrap().refresh,
        "old-refresh"
    );
}

#[test]
fn a_temporary_failure_after_rotation_keeps_the_new_session() {
    let dir = Sandbox::new();
    let mut account = dir.signed_in();
    account.current.as_mut().unwrap().expires_at = 0;
    let result: Result<()> = account.with_refresh(
        |access| {
            assert_eq!(access, "second");
            Err(Error::Timeout)
        },
        |_| Ok(tokens("second", "new-refresh")),
        unexpected_revoke,
    );
    assert_eq!(result, Err(Error::Timeout));
    assert_eq!(account.current.unwrap().refresh, "new-refresh");
    assert_eq!(
        dir.restore().unwrap().current.unwrap().refresh,
        "new-refresh"
    );
}

#[test]
fn only_revocation_forgets_a_failed_refresh() {
    for error in [
        Error::Offline,
        Error::Timeout,
        Error::Invalid,
        Error::Unauthorized,
    ] {
        let dir = Sandbox::new();
        let mut account = dir.signed_in();
        let result: Result<()> = account.with_refresh(
            |_| Err(Error::Unauthorized),
            |_| Err(error),
            unexpected_revoke,
        );
        assert_eq!(result, Err(error));
        assert_eq!(account.is_signed_in(), error != Error::Unauthorized);
        assert_eq!(
            dir.restore().unwrap().is_signed_in(),
            error != Error::Unauthorized
        );
    }
}

#[test]
fn logout_is_local_before_revocation_even_when_offline() {
    let dir = Sandbox::new();
    let mut account = dir.signed_in();
    let mut revoked = false;
    account
        .sign_out_with(|refresh| {
            assert_eq!(refresh, "old-refresh");
            assert!(!dir.restore().unwrap().is_signed_in());
            revoked = true;
            Err(Error::Offline)
        })
        .unwrap();
    assert!(revoked);
    assert!(!account.is_signed_in());
}

#[test]
fn failed_deletion_blocks_restore_and_retries_without_loading_old_tokens() {
    for (renewal, expected) in [
        (None, Some("old-refresh")),
        (Some(tokens("second", "rotated")), Some("rotated")),
        (Some(json!({"access_token":"second"})), None),
    ] {
        let dir = Sandbox::new();
        let mut account = dir.signed_in();
        let lock = dir.lock_session();
        let mut revocations = 0;
        let revoke = |refresh: &str| {
            revocations += 1;
            assert_eq!(Some(refresh), expected);
            assert!(dir.0.join("restore-blocked").exists());
            Err(Error::Offline)
        };
        let result: Result<()> = if let Some(response) = renewal {
            account.with_refresh(
                |access| {
                    assert_eq!(access, "first");
                    Err(Error::Unauthorized)
                },
                |_| Ok(response),
                revoke,
            )
        } else {
            account.sign_out_with(revoke)
        };
        assert_eq!(result, Err(Error::Storage));
        assert_eq!(revocations, if expected.is_some() { 1 } else { 0 });
        assert!(!account.is_signed_in());
        assert!(dir.0.join("restore-blocked").exists());
        assert!(matches!(dir.restore(), Err(Error::Storage)));
        drop(lock);
        assert!(!dir.restore().unwrap().is_signed_in());
        assert!(!dir.0.join("session.dpapi").exists());
        assert!(!dir.0.join("restore-blocked").exists());
    }
}

#[test]
fn unreadable_storage_is_not_absence_and_failed_first_save_does_not_sign_in() {
    let dir = Sandbox::new();
    let mut account = dir.restore().unwrap();
    fs::write(dir.0.join("session.dpapi"), b"not a DPAPI blob").unwrap();
    assert!(matches!(dir.restore(), Err(Error::Storage)));
    let _lock = dir.lock_session();
    let mut revocations = 0;
    let result = account.accept(
        Ok(tokens("test", "unsaved-refresh")),
        || Ok(()),
        |refresh| {
            revocations += 1;
            assert_eq!(refresh, "unsaved-refresh");
            Err(Error::Offline)
        },
    );
    assert_eq!(result, Err(Error::Storage));
    assert_eq!(revocations, 1);
    assert!(!account.is_signed_in());
}
