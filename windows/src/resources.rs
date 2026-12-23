use std::{fs, path::PathBuf};

use base64::{Engine, engine::general_purpose::STANDARD};
use rand::{RngCore, rngs::OsRng};

use crate::api::{Error, Result};

pub const ICON_PNG: &[u8] =
    include_bytes!("../../Sources/Assets.xcassets/glyph-wikivibe.imageset/wikivibe.png");

// One local document, one nonce, no runtime module loader or filesystem URLs.
const CLIENT_JS: &str = concat!(
    "(() => {\n'use strict';\n",
    include_str!("../ui/i18n.js"),
    "\n",
    include_str!("../ui/bridge.js"),
    "\n",
    include_str!("../ui/report.js"),
    "\n",
    include_str!("../ui/app.js"),
    "\n})();"
);

pub fn client_html() -> String {
    let mut bytes = [0; 18];
    OsRng.fill_bytes(&mut bytes);
    include_str!("../ui/index.html")
        .replace("{{NONCE}}", &STANDARD.encode(bytes))
        .replace(
            "{{ICON}}",
            &format!("data:image/png;base64,{}", STANDARD.encode(ICON_PNG)),
        )
        .replace("{{CSS}}", include_str!("../ui/app.css"))
        .replace("{{JS}}", CLIENT_JS)
}

// Package the same adapters as Linux/macOS, never execute a user-provided runner.
// A fresh directory for each invocation also avoids shared state across upgrades.
macro_rules! resources {
    ($($name:literal),+ $(,)?) => {
        &[$(($name, include_bytes!(concat!("../../Sources/Resources/AgentSetup/", $name)) as &[u8])),+]
    };
}

const ADAPTERS: &[(&str, &[u8])] = resources![
    "runner.mjs",
    "adapters.mjs",
    "windows-acl.mjs",
    "package.json",
    "wikivibe-imagegen.mjs",
    "wikivibe-images.SKILL.md",
    "vendor/jsonc-parser/lib/esm/main.js",
    "vendor/yaml/browser/index.js",
    "JSONC-PARSER-LICENSE.txt",
    "YAML-LICENSE.txt",
];

pub struct AgentBundle(PathBuf);

impl AgentBundle {
    pub fn unpack() -> Result<Self> {
        let root = crate::settings::data_dir();
        let path = root.join(format!("AgentSetup-{:032x}", rand::random::<u128>()));
        fs::create_dir_all(root).map_err(|_| Error::Storage)?;
        fs::create_dir(&path).map_err(|_| Error::Storage)?;
        let bundle = Self(path);
        for &(name, contents) in ADAPTERS {
            let dest = bundle.0.join(name);
            fs::create_dir_all(dest.parent().unwrap()).map_err(|_| Error::Storage)?;
            fs::write(dest, contents).map_err(|_| Error::Storage)?;
        }
        Ok(bundle)
    }

    pub fn runner(&self) -> PathBuf {
        self.0.join("runner.mjs")
    }
}

impl Drop for AgentBundle {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}
