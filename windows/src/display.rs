//! UI state contains displayable fields only. Credentials and preview tickets stay off the widget.
use serde::Serialize;
use serde_json::{Value, json};

use crate::settings::{Settings, tr};

#[derive(Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Status {
    Restoring,
    SignedOut,
    SigningIn,
    SignedIn,
    Stale,
    Expired,
    Storage,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Display {
    pub status: Status,
    pub account: Value,
    pub updated_at: Option<i64>,
    pub speeds: Vec<Value>,
    #[serde(skip)]
    pub metric: String,
}

// Owned by the native view after the desktop publishes an update. Localized
// labels are literals; only formatted amounts, readings and model IDs need storage.
#[derive(PartialEq, Eq)]
pub enum WidgetValue {
    Status(&'static str),
    Balance { amount: String, stale: bool },
}

#[derive(PartialEq, Eq)]
pub struct WidgetDetails {
    pub notice: Option<&'static str>,
    pub metric: Option<WidgetMetric>,
    pub speeds: Vec<WidgetSpeed>,
    pub balance_label: &'static str,
    pub model_label: &'static str,
    pub ttft_label: &'static str,
    pub open: &'static str,
}

#[derive(PartialEq, Eq)]
pub struct WidgetMetric {
    pub label: &'static str,
    pub value: String,
}

#[derive(PartialEq, Eq)]
pub struct WidgetSpeed {
    pub id: String,
    pub tps: String,
    pub ttft: String,
}

impl Default for Display {
    fn default() -> Self {
        Self {
            status: Status::Restoring,
            account: Value::Null,
            updated_at: None,
            speeds: vec![],
            metric: String::new(),
        }
    }
}

fn money(value: &Value, account: &Value) -> String {
    let Some(n) = value.as_f64() else {
        return "—".into();
    };
    let symbol = account["symbol"].as_str().unwrap_or_default();
    let unit = account["unit"].as_str().unwrap_or_default();
    if symbol.is_empty() && !unit.is_empty() {
        format!("{n:.2} {unit}")
    } else {
        format!("{symbol}{n:.2}")
    }
}

fn number(value: &Value) -> String {
    match value.as_f64() {
        None => "—".into(),
        Some(x) if x > 0. && x < 0.1 => "<0.1".into(),
        Some(x) => {
            let mut s = format!("{x:.1}");
            if s.ends_with(".0") {
                s.truncate(s.len() - 2);
            }
            s
        }
    }
}

impl Display {
    pub fn reset(&mut self, status: Status) {
        self.status = status;
        self.account = Value::Null;
        self.updated_at = None;
    }

    pub fn web(&self, settings: &Settings) -> Value {
        let mut data = json!(self);
        data["settings"] = json!(settings);
        data["version"] = json!(env!("CARGO_PKG_VERSION"));
        if self.metric != settings.metric && !data["account"].is_null() {
            data["account"]["metric"] = Value::Null;
        }
        if let Some(rows) = data["speeds"].as_array_mut() {
            rows.retain(|row| settings.models.iter().any(|id| row["id"] == *id));
        }
        json!({"op":"state","data":data})
    }

    pub fn widget(&self, settings: &Settings) -> (WidgetValue, WidgetDetails) {
        let lang = &settings.lang;
        let mut lines = WidgetDetails {
            notice: None,
            metric: None,
            speeds: Vec::with_capacity(settings.models.len()),
            balance_label: tr(lang, "Баланс", "Balance", "余额"),
            model_label: tr(lang, "Модель", "Model", "模型"),
            ttft_label: tr(lang, "TTFT (с)", "TTFT (s)", "TTFT (秒)"),
            open: tr(lang, "Открыть WikiVibe", "Open WikiVibe", "打开 WikiVibe"),
        };
        let value = match self.status {
            Status::Restoring => WidgetValue::Status("…"),
            Status::SignedOut | Status::Expired => {
                lines.notice = Some(if self.status == Status::Expired {
                    tr(
                        lang,
                        "Сессия истекла. Войди снова",
                        "Session expired. Sign in again",
                        "会话已过期，请重新登录",
                    )
                } else {
                    tr(
                        lang,
                        "Войди, чтобы увидеть баланс",
                        "Sign in to see your balance",
                        "登录后查看余额",
                    )
                });
                WidgetValue::Status(tr(lang, "Нужен вход", "Signed out", "未登录"))
            }
            Status::SigningIn => WidgetValue::Status(tr(lang, "Вход…", "Signing in…", "登录中…")),
            Status::Storage => {
                WidgetValue::Status(tr(lang, "Хранилище", "Storage error", "存储错误"))
            }
            Status::Stale | Status::SignedIn => {
                let stale = self.status == Status::Stale;
                if stale {
                    lines.notice = Some(tr(
                        lang,
                        "Нет свежих данных",
                        "Data unavailable or out of date",
                        "暂无最新数据",
                    ));
                }
                if self.metric == settings.metric {
                    lines.metric = self.metric_line(lang);
                }
                WidgetValue::Balance {
                    amount: money(&self.account["balance"], &self.account),
                    stale,
                }
            }
        };
        for id in &settings.models {
            let speed = self
                .speeds
                .iter()
                .find(|row| row["id"] == *id)
                .unwrap_or(&Value::Null);
            lines.speeds.push(WidgetSpeed {
                id: id.clone(),
                tps: number(&speed["tps"]),
                ttft: number(&speed["ttft"]),
            });
        }
        (value, lines)
    }

    fn metric_line(&self, lang: &str) -> Option<WidgetMetric> {
        let v = &self.account["metric"];
        if !v.is_number() {
            return None;
        }
        let (label, value) = match self.metric.as_str() {
            "today" => (
                tr(lang, "Расходы сегодня", "Spent today", "今日费用"),
                money(v, &self.account),
            ),
            "month" => (
                tr(lang, "За месяц", "This month", "本月费用"),
                money(v, &self.account),
            ),
            "requests" => (
                tr(lang, "Запросы сегодня", "Requests today", "今日请求"),
                v.to_string(),
            ),
            "tokens" => (
                tr(lang, "Токены сегодня", "Tokens today", "今日令牌"),
                v.to_string(),
            ),
            "forecast" => (
                tr(lang, "Осталось дней", "Days left", "预计剩余天数"),
                number(v),
            ),
            _ => return None,
        };
        Some(WidgetMetric { label, value })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unconfirmed_balance_is_distinct_from_zero_and_logout_forgets_it() {
        let settings = Settings::default();
        let mut view = Display {
            status: Status::SignedIn,
            account: json!({"balance":0,"unit":"CNY"}),
            ..Default::default()
        };
        assert!(matches!(view.widget(&settings).0,
            WidgetValue::Balance { amount, stale: false } if amount == "0.00 CNY"));
        view.status = Status::Stale;
        let (value, lines) = view.widget(&settings);
        assert!(matches!(value,
            WidgetValue::Balance { amount, stale: true } if amount == "0.00 CNY"));
        assert!(lines.notice.is_some());
        view.reset(Status::SignedOut);
        assert_eq!(view.web(&settings)["data"]["account"], Value::Null);
        let (value, lines) = view.widget(&settings);
        assert!(matches!(value, WidgetValue::Status(_)));
        assert!(lines.metric.is_none());
        view.status = Status::SignedIn;
        assert!(matches!(view.widget(&settings).0,
            WidgetValue::Balance { amount, stale: false } if amount == "—"));
    }

    #[test]
    fn changing_metric_does_not_relabel_a_previous_amount_as_requests() {
        let display = Display {
            status: Status::SignedIn,
            account: json!({"metric":12.5}),
            metric: "today".into(),
            ..Default::default()
        };
        let next = Settings {
            metric: "requests".into(),
            ..Default::default()
        };
        assert!(display.widget(&next).1.metric.is_none());
        assert!(display.web(&next)["data"]["account"]["metric"].is_null());
    }

    #[test]
    fn separators_in_model_ids_cannot_move_readings_between_columns() {
        let id = "provider/模型 · preview    2026-01-long-context";
        let settings = Settings {
            lang: "en".into(),
            metric: "today".into(),
            models: vec![id.into(), "provider/模型".into(), "missing".into()],
            ..Default::default()
        };
        let view = Display {
            status: Status::SignedIn,
            account: json!({"metric":0.2, "symbol":"$"}),
            metric: "today".into(),
            speeds: vec![
                json!({"id":"provider/模型", "tps":0, "ttft":null}),
                json!({"id":id, "tps":32, "ttft":0.04}),
            ],
            ..Default::default()
        };
        let (_, lines) = view.widget(&settings);
        let metric = lines.metric.unwrap();
        assert_eq!(metric.value, "$0.20");
        let [long, short, missing] = lines.speeds.as_slice() else {
            panic!("a model without samples still needs a row");
        };
        assert_eq!(long.id, id);
        assert_eq!(long.tps, "32");
        assert_eq!(long.ttft, "<0.1");
        assert_eq!(short.id, "provider/模型");
        assert_eq!(short.tps, "0");
        assert_eq!(short.ttft, "—");
        assert_eq!(missing.tps, "—");
        assert_eq!(missing.ttft, "—");
    }
}
