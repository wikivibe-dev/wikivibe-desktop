//! The only Node launch site. The executable, script, environment and working
//! directory all come from Windows or the embedded bundle, not from IPC.
use std::{
    fs,
    io::{Read, Write},
    mem::size_of,
    os::windows::{
        fs::MetadataExt,
        io::{AsRawHandle, FromRawHandle, OwnedHandle},
        process::CommandExt,
    },
    path::{Path, PathBuf},
    process::{Command, Stdio},
    thread,
};

use serde_json::{Value, json};
use windows::{
    Win32::{
        Foundation::{HANDLE, WAIT_OBJECT_0, WAIT_TIMEOUT},
        Storage::FileSystem::FILE_ATTRIBUTE_REPARSE_POINT,
        System::{
            Com::CoTaskMemFree,
            JobObjects::{
                AssignProcessToJobObject, CreateJobObjectW, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
                JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JobObjectExtendedLimitInformation,
                SetInformationJobObject,
            },
            Threading::{CREATE_NO_WINDOW, WaitForSingleObject},
        },
        UI::Shell::{
            FOLDERID_Profile, FOLDERID_ProgramFiles, FOLDERID_Windows, KF_FLAG_DEFAULT,
            SHGetKnownFolderPath,
        },
    },
    core::{GUID, PCWSTR},
};
use zeroize::Zeroizing;

use super::{Error, Job, Report, Result};
use crate::resources::AgentBundle;

const LIMIT: usize = 2 * 1024 * 1024;
const TIMEOUT_MS: u32 = 40_000;

// Only these relative labels can reach the WebView, including retired files
// managed by AgentSetup for cleanup/restore. Do not expose the profile path.
pub(super) const TARGETS: &[(&str, &[&str])] = &[
    ("pi", &[".pi/agent/models.json"]),
    ("qwen", &[".qwen/settings.json"]),
    ("droid", &[".factory/settings.json"]),
    (
        "omp",
        &[
            ".omp/agent/models.yml",
            ".omp/agent/models.yaml",
            ".omp/agent/config.yml",
            ".omp/agent/config.yaml",
        ],
    ),
    (
        "opencode",
        &[
            ".config/opencode/opencode.json",
            ".config/opencode/opencode.jsonc",
            ".config/opencode/wikivibe-images.mjs",
            ".config/opencode/wikivibe-images.json",
        ],
    ),
    (
        "claude",
        &[
            ".claude/settings.json",
            ".claude.json",
            ".claude/wikivibe-images.mjs",
            ".claude/wikivibe-images.json",
        ],
    ),
    (
        "codex",
        &[
            ".codex/config.toml",
            ".codex/wikivibe-models.json",
            ".codex/wikivibe.config.toml",
            ".codex/wikivibe-images.mjs",
            ".codex/wikivibe-images.json",
            ".codex/wikivibe-imagegen.mjs",
            ".codex/skills/wikivibe-images/SKILL.md",
        ],
    ),
];

fn known_folder(id: &GUID) -> Result<PathBuf> {
    // SHGetKnownFolderPath returns a NUL-terminated, task-allocated string.
    let raw =
        unsafe { SHGetKnownFolderPath(id, KF_FLAG_DEFAULT, None) }.map_err(|_| Error::Storage)?;
    let path = unsafe { raw.to_string() };
    unsafe { CoTaskMemFree(Some(raw.as_ptr().cast())) };
    let path = PathBuf::from(path.map_err(|_| Error::Storage)?);
    if !path.is_absolute() {
        return Err(Error::Storage);
    }
    Ok(path)
}

pub(super) fn profile() -> Result<PathBuf> {
    known_folder(&FOLDERID_Profile)
}

fn node_exe() -> Result<PathBuf> {
    let directory = known_folder(&FOLDERID_ProgramFiles)
        .map_err(|_| Error::Node)?
        .join("nodejs");
    let exe = directory.join("node.exe");
    // Reject a directory junction or shim pointing outside Program Files.
    for path in [&directory, &exe] {
        let meta = fs::symlink_metadata(path).map_err(|_| Error::Node)?;
        if meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT.0 != 0 {
            return Err(Error::Node);
        }
    }
    Ok(exe)
}

fn process_group() -> Result<OwnedHandle> {
    // An unnamed non-inheritable job: closing our only handle also terminates
    // any ACL helper still holding a pipe, even if Node itself has exited.
    let handle = unsafe { CreateJobObjectW(None, PCWSTR::null()) }.map_err(|_| Error::Node)?;
    let group = unsafe { OwnedHandle::from_raw_handle(handle.0) };
    let mut limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    unsafe {
        SetInformationJobObject(
            handle,
            JobObjectExtendedLimitInformation,
            std::ptr::from_ref(&limits).cast(),
            size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
        )
    }
    .map_err(|_| Error::Node)?;
    Ok(group)
}

pub(super) fn run(job: &Job<'_>, home: &Path) -> Result<Report> {
    let input = Zeroizing::new(serde_json::to_vec(job).map_err(|_| Error::Invalid)?);
    if input.len() > LIMIT || !home.is_absolute() {
        return Err(Error::Invalid);
    }
    let node = node_exe()?;
    let bundle = AgentBundle::unpack()?;
    let runner = bundle.runner();
    if !runner.is_absolute() {
        return Err(Error::Storage);
    }
    let group = process_group()?;
    let mut child = Command::new(node)
        .arg(&runner)
        .current_dir(runner.parent().ok_or(Error::Storage)?)
        .env_clear()
        .env("SystemRoot", known_folder(&FOLDERID_Windows)?)
        .env("USERPROFILE", home)
        .creation_flags(CREATE_NO_WINDOW.0)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| Error::Node)?;
    let process = HANDLE(child.as_raw_handle());
    // The verified runner blocks on stdin. Do not send even the first byte
    // until its entire descendant tree is under the timeout.
    if unsafe { AssignProcessToJobObject(HANDLE(group.as_raw_handle()), process) }.is_err() {
        let _ = child.kill();
        return Err(Error::Node);
    }
    let mut stdin = child.stdin.take().ok_or(Error::Node)?;
    let stdout = child.stdout.take().ok_or(Error::Node)?;
    // Both pipe directions are subject to the deadline, including a stalled
    // stdin write. The runner consumes one complete request before replying.
    let pipes = thread::Builder::new()
        .spawn(move || -> std::io::Result<_> {
            stdin.write_all(&input)?;
            drop(stdin);
            drop(input);
            let mut output = Zeroizing::new(Vec::new());
            stdout.take((LIMIT + 1) as u64).read_to_end(&mut output)?;
            Ok(output)
        })
        .map_err(|_| Error::Node)?;
    let status = unsafe { WaitForSingleObject(process, TIMEOUT_MS) };
    drop(group);
    let output = pipes.join();
    if status == WAIT_TIMEOUT {
        return Err(Error::Timeout);
    }
    if status != WAIT_OBJECT_0
        || !child
            .try_wait()
            .map_err(|_| Error::Node)?
            .is_some_and(|s| s.success())
    {
        return Err(Error::Node);
    }
    let bytes = output.map_err(|_| Error::Node)?.map_err(|_| Error::Node)?;
    report(&bytes, job, home)
}

fn failure_code(code: &str) -> &str {
    match code {
        "noCompatibleModels" | "conflict" | "locked" | "unsafePath" | "invalidConfiguration" => {
            code
        }
        _ => "setupFailed",
    }
}

pub(super) fn report(bytes: &[u8], job: &Job<'_>, home: &Path) -> Result<Report> {
    if bytes.len() > LIMIT {
        return Err(Error::Invalid);
    }
    let reply: Value = serde_json::from_slice(bytes).map_err(|_| Error::Invalid)?;
    if !reply["ok"].as_bool().ok_or(Error::Invalid)? {
        return Err(match reply["error"].as_str() {
            Some("nodeMissing") => Error::Node,
            Some("conflict" | "locked") => Error::Conflict,
            Some("unsafePath" | "invalidConfiguration") => Error::Invalid,
            _ => Error::Unavailable,
        });
    }
    let fingerprint = if job.fingerprint.is_none() {
        let stamp = reply["fingerprint"].as_str().ok_or(Error::Invalid)?;
        if stamp.len() != 64
            || !stamp
                .bytes()
                .all(|c| matches!(c, b'0'..=b'9' | b'a'..=b'f'))
        {
            return Err(Error::Invalid);
        }
        Some(stamp.to_owned())
    } else {
        None
    };
    let selected = |row: &Value| {
        job.agent_ids
            .iter()
            .copied()
            .find(|id| row["agentId"] == *id)
            .ok_or(Error::Invalid)
    };
    let mut changes = Vec::new();
    for row in reply["changes"].as_array().ok_or(Error::Invalid)? {
        let agent = selected(row)?;
        let path = Path::new(row["path"].as_str().ok_or(Error::Invalid)?);
        let relative = path.strip_prefix(home).map_err(|_| Error::Invalid)?;
        let (_, paths) = TARGETS
            .iter()
            .find(|(id, _)| *id == agent)
            .ok_or(Error::Invalid)?;
        let label = paths
            .iter()
            .find(|label| relative == Path::new(label))
            .ok_or(Error::Invalid)?;
        let mut change = json!({"agentId":agent, "path":format!("~/{label}")});
        if let Some(flag) = row.get("secretOnDisk") {
            change["secretOnDisk"] = Value::Bool(flag.as_bool().ok_or(Error::Invalid)?);
        }
        changes.push(change);
    }
    let mut failures = Vec::new();
    for row in reply["failures"].as_array().ok_or(Error::Invalid)? {
        let agent = selected(row)?;
        let code = failure_code(row["error"].as_str().ok_or(Error::Invalid)?);
        failures.push(json!({"agentId":agent, "error":code}));
    }
    Ok(Report {
        changes,
        failures,
        fingerprint,
    })
}
