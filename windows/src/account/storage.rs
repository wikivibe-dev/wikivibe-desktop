use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};

use rand::{RngCore, rngs::OsRng};
use windows::Win32::Foundation::{HLOCAL, LocalFree};
use windows::Win32::Security::Cryptography::{
    CRYPT_INTEGER_BLOB, CRYPTPROTECT_UI_FORBIDDEN, CryptProtectData, CryptUnprotectData,
};
use windows::core::PCWSTR;
use zeroize::{Zeroize, Zeroizing};

use super::Session;
use crate::api::{Error, Result};

// The serialized account is smaller than the API response, plus DPAPI framing.
const MAX_BLOB: usize = 2 * 1024 * 1024 + 4096;

pub(super) struct Store {
    file: PathBuf,
    blocked: PathBuf,
}

impl Store {
    pub(super) fn new(dir: &Path) -> Self {
        Self {
            file: dir.join("session.dpapi"),
            blocked: dir.join("restore-blocked"),
        }
    }

    pub(super) fn load(&self) -> Result<Option<Session>> {
        if self.blocked.try_exists().map_err(|_| Error::Storage)? {
            // A previous logout failed. Only retry deletion, never decrypt that session.
            self.clear()?;
            return Ok(None);
        }
        let file = match File::open(&self.file) {
            Ok(file) => file,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(_) => return Err(Error::Storage),
        };
        let mut bytes = Vec::new();
        file.take(MAX_BLOB as u64 + 1)
            .read_to_end(&mut bytes)
            .map_err(|_| Error::Storage)?;
        if bytes.is_empty() || bytes.len() > MAX_BLOB {
            return Err(Error::Storage);
        }
        let data = Blob::crypt(&mut bytes, false)?;
        let session: Session = serde_json::from_slice(data.bytes()).map_err(|_| Error::Storage)?;
        if !session.valid() {
            return Err(Error::Storage);
        }
        Ok(Some(session))
    }

    pub(super) fn save(&self, session: &Session) -> Result<()> {
        let mut plain = Zeroizing::new(serde_json::to_vec(session).map_err(|_| Error::Storage)?);
        let encrypted = Blob::crypt(&mut plain, true)?;
        drop(plain);
        if encrypted.bytes().len() > MAX_BLOB {
            return Err(Error::Storage);
        }
        fs::create_dir_all(self.file.parent().ok_or(Error::Storage)?)
            .map_err(|_| Error::Storage)?;
        let mut nonce = [0; 8];
        OsRng
            .try_fill_bytes(&mut nonce)
            .map_err(|_| Error::Storage)?;
        let tmp = self
            .file
            .with_extension(format!("{:016x}.tmp", u64::from_ne_bytes(nonce)));
        let mut file = File::create_new(&tmp).map_err(|_| Error::Storage)?;
        let written = file
            .write_all(encrypted.bytes())
            .and_then(|_| file.sync_all());
        drop(file);
        // Same-directory rename replaces atomically; neither file ever contains plaintext.
        if written.and_then(|_| fs::rename(&tmp, &self.file)).is_err() {
            let _ = fs::remove_file(tmp);
            return Err(Error::Storage);
        }
        remove(&self.blocked)
    }

    pub(super) fn clear(&self) -> Result<()> {
        // If marking fails (or the marker exists), still attempt the actual deletion.
        let _ = File::create_new(&self.blocked);
        remove(&self.file)?;
        remove(&self.blocked)
    }
}

fn remove(path: &Path) -> Result<()> {
    match fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(_) => Err(Error::Storage),
    }
}

// Own the output allocation returned by Crypt[Un]protectData until parsing/writing is done.
struct Blob(CRYPT_INTEGER_BLOB);

impl Blob {
    fn crypt(bytes: &mut [u8], encrypt: bool) -> Result<Self> {
        let input = CRYPT_INTEGER_BLOB {
            cbData: bytes.len().try_into().map_err(|_| Error::Storage)?,
            pbData: bytes.as_mut_ptr(),
        };
        let mut output = CRYPT_INTEGER_BLOB::default();
        // No LOCAL_MACHINE flag: only the current Windows user can unprotect the blob.
        let flags = CRYPTPROTECT_UI_FORBIDDEN;
        unsafe {
            if encrypt {
                CryptProtectData(&input, PCWSTR::null(), None, None, None, flags, &mut output)
            } else {
                CryptUnprotectData(&input, None, None, None, None, flags, &mut output)
            }
        }
        .map_err(|_| Error::Storage)?;
        if output.pbData.is_null() {
            return Err(Error::Storage);
        }
        Ok(Self(output))
    }

    fn bytes(&self) -> &[u8] {
        // DPAPI allocated cbData bytes on success. No other owner frees the allocation.
        unsafe { std::slice::from_raw_parts(self.0.pbData, self.0.cbData as usize) }
    }
}

impl Drop for Blob {
    fn drop(&mut self) {
        unsafe {
            std::slice::from_raw_parts_mut(self.0.pbData, self.0.cbData as usize).zeroize();
            let _ = LocalFree(Some(HLOCAL(self.0.pbData.cast())));
        }
    }
}
