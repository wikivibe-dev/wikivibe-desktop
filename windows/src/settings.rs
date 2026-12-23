use std::{fs, io, path::PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::Value;
use windows::Win32::Globalization::GetUserDefaultLocaleName;

use crate::api::{Error, Result};

#[cfg(test)]
pub fn data_dir() -> PathBuf {
    static ROOT: std::sync::LazyLock<PathBuf> = std::sync::LazyLock::new(|| {
        std::env::temp_dir().join(format!("WikiVibe-test-{:032x}", rand::random::<u128>()))
    });
    ROOT.clone()
}

#[cfg(not(test))]
pub fn data_dir() -> PathBuf {
    // Never use the current directory as a fallback for profile data.
    let root = std::env::var_os("LOCALAPPDATA")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .expect("LOCALAPPDATA is required");
    root.join("WikiVibe").join("Desktop")
}

pub fn tr<'a>(lang: &str, ru: &'a str, en: &'a str, zh: &'a str) -> &'a str {
    match lang {
        "ru" => ru,
        "zh-CN" => zh,
        _ => en,
    }
}

fn system_language() -> String {
    let mut buffer = [0; 85];
    let len = unsafe { GetUserDefaultLocaleName(&mut buffer) };
    let locale = String::from_utf16_lossy(&buffer[..len.max(1) as usize - 1]);
    match locale.split('-').next() {
        Some("ru") => "ru",
        Some("zh") => "zh-CN",
        _ => "en",
    }
    .into()
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
#[serde(default, rename_all = "camelCase", deny_unknown_fields)]
pub struct Settings {
    pub lang: String,
    pub theme: String,
    pub scale: u32,
    pub topmost: bool,
    pub visible: bool,
    pub position: Option<[i32; 2]>,
    pub metric: String,
    pub models: Vec<String>,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            lang: system_language(),
            theme: "dark".into(),
            scale: 100,
            topmost: true,
            visible: true,
            position: None,
            metric: "today".into(),
            models: Vec::new(),
        }
    }
}

impl Settings {
    pub fn load() -> Self {
        let file = data_dir().join("widget.json");
        fs::read(file)
            .ok()
            .and_then(|b| serde_json::from_slice::<Self>(&b).ok())
            .filter(Self::valid)
            .unwrap_or_default()
    }

    fn valid(&self) -> bool {
        matches!(self.lang.as_str(), "ru" | "en" | "zh-CN")
            && matches!(self.theme.as_str(), "dark" | "gray" | "light")
            && matches!(self.scale, 85 | 100 | 125 | 150)
            && self
                .position
                .is_none_or(|xy| xy.iter().all(|n| n.unsigned_abs() < (1 << 30)))
            && matches!(
                self.metric.as_str(),
                "none" | "today" | "month" | "requests" | "tokens" | "forecast"
            )
            && self.models.len() <= 3
            && self
                .models
                .iter()
                .enumerate()
                .all(|(i, id)| crate::data::valid_model_id(id) && !self.models[..i].contains(id))
    }

    // Position comes only from the native drag handler, never the web document.
    pub fn patched(&self, patch: &Value) -> Result<Self> {
        let fields = patch.as_object().ok_or(Error::Invalid)?;
        if fields.contains_key("position") {
            return Err(Error::Invalid);
        }
        let mut current = serde_json::to_value(self).map_err(|_| Error::Invalid)?;
        for (field, value) in fields {
            *current.get_mut(field).ok_or(Error::Invalid)? = value.clone();
        }
        let next: Self = serde_json::from_value(current).map_err(|_| Error::Invalid)?;
        next.valid().then_some(next).ok_or(Error::Invalid)
    }

    pub fn save(&self) -> io::Result<()> {
        let root = data_dir();
        fs::create_dir_all(&root)?;
        let tmp = root.join(format!("widget-{:016x}.tmp", rand::random::<u64>()));
        let file = fs::File::create_new(&tmp)?;
        let result = serde_json::to_writer(file, self)
            .map_err(io::Error::other)
            .and_then(|_| fs::rename(&tmp, root.join("widget.json")));
        if result.is_err() {
            let _ = fs::remove_file(tmp);
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn changing_theme_preserves_drag_and_selected_models() {
        let current = Settings {
            position: Some([-1200, 40]),
            models: vec!["a/b".into()],
            ..Default::default()
        };
        let next = current.patched(&json!({"theme":"light"})).unwrap();
        assert_eq!(next.position, Some([-1200, 40]));
        assert_eq!(next.models, ["a/b"]);
        assert_eq!(next.theme, "light");
    }

    #[test]
    fn restart_preserves_widget_preferences_without_reusing_a_stale_position() {
        let settings = Settings {
            position: Some([-431, 108]),
            theme: "gray".into(),
            scale: 125,
            lang: "zh-CN".into(),
            ..Default::default()
        };
        settings.save().unwrap();
        assert_eq!(Settings::load(), settings);
        let changed = Settings {
            position: Some([10, 32]),
            ..settings
        };
        changed.save().unwrap();
        assert_eq!(Settings::load(), changed);
        fs::remove_file(data_dir().join("widget.json")).unwrap();
    }
    #[test]
    fn web_cannot_move_window_or_supply_unsafe_preferences() {
        for bad in [
            json!({"position":[0,0]}),
            json!({"scale":0}),
            json!({"models":["."]}),
            json!({"models":["a","a"]}),
            json!({"token":"private"}),
            json!({"models":["a","b","c","d"]}),
            json!({"models":["model\u{202e}d"]}),
        ] {
            assert_eq!(Settings::default().patched(&bad), Err(Error::Invalid));
        }
    }
}
