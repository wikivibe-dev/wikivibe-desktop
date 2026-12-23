use crate::api::{Api, Error, Result};
use chrono::{DateTime, Datelike, Duration, Local, NaiveDate, SecondsFormat, Utc};
use serde_json::{Value, json};
use std::collections::HashSet;
use url::form_urlencoded::byte_serialize;

#[cfg(test)]
mod tests;

fn amount(value: &Value) -> Option<f64> {
    value.as_f64().filter(|v| v.is_finite())
}

fn count(value: &Value) -> Option<i64> {
    value.as_i64().filter(|v| *v >= 0)
}

fn visible(c: char) -> bool {
    !c.is_control()
        && !matches!(c, '\u{ad}' | '\u{61c}' | '\u{200b}'..='\u{200f}' | '\u{2028}'..='\u{202e}' | '\u{2060}'..='\u{206f}' | '\u{feff}')
}

fn text(value: &Value) -> String {
    value
        .as_str()
        .unwrap_or_default()
        .trim()
        .chars()
        .filter(|&c| visible(c))
        .collect()
}

// Unsupported panels mean unknown data, but an expired session must retry as a whole.
fn optional(response: Result<Value>) -> Result<Value> {
    match response {
        Err(Error::Unauthorized) => Err(Error::Unauthorized),
        Err(_) => Ok(Value::Null),
        ok => ok,
    }
}

type Period = (NaiveDate, NaiveDate);

fn date(value: &str) -> Result<NaiveDate> {
    let day = NaiveDate::parse_from_str(value, "%Y-%m-%d").map_err(|_| Error::Invalid)?;
    if day.year() < 1 || day.to_string() != value || value.len() != 10 {
        return Err(Error::Invalid);
    }
    Ok(day)
}

fn period(from: &str, to: &str) -> Result<Period> {
    let range = (date(from)?, date(to)?);
    // Both endpoints are included. Keep a custom range within the UI's one-year limit.
    (0..366)
        .contains(&(range.1 - range.0).num_days())
        .then_some(range)
        .ok_or(Error::Invalid)
}

struct Calendar {
    today: NaiveDate,
    zone: String,
}

impl Calendar {
    fn current() -> Self {
        match iana_time_zone::get_timezone() {
            Ok(zone) => Self {
                today: Local::now().date_naive(),
                zone,
            },
            Err(_) => Self {
                today: Utc::now().date_naive(),
                zone: "UTC".into(),
            },
        }
    }

    fn week(&self) -> Period {
        (
            self.today - Duration::days(7),
            self.today - Duration::days(1),
        )
    }

    fn query(&self, panel: &str, range: Option<Period>, key: Option<i64>) -> String {
        let mut path = format!("usage/{panel}?");
        let offset = path.len();
        let mut query = url::form_urlencoded::Serializer::for_suffix(&mut path, offset);
        if let Some((start, end)) = range {
            query.append_pair("start_date", &start.to_string());
            query.append_pair("end_date", &end.to_string());
        }
        query.append_pair("timezone", &self.zone);
        if let Some(id) = key {
            query.append_pair("api_key_id", &id.to_string());
        }
        if panel == "dashboard/trend" {
            query.append_pair("granularity", "day");
        }
        query.finish();
        path
    }
}

fn forecast(balance: Option<f64>, cost: Option<f64>) -> Option<f64> {
    let days = balance?.max(0.0) / cost.filter(|v| *v > 0.0)? * 7.0;
    days.is_finite().then_some(days)
}

pub fn snapshot(api: &Api, access: &str, metric: &str, window_open: bool) -> Result<Value> {
    load_snapshot(
        &Calendar::current(),
        metric,
        window_open,
        |path, authenticated| api.panel(path, authenticated.then_some(access), None),
    )
}

fn load_snapshot(
    calendar: &Calendar,
    metric: &str,
    window_open: bool,
    panel: impl Fn(&str, bool) -> Result<Value>,
) -> Result<Value> {
    let get = |path: &str| panel(path, true);
    let me = get("auth/sso/me")?;
    let user = &me["user"];
    user["id"].as_i64().ok_or(Error::Invalid)?;
    let name = ["username", "email"]
        .into_iter()
        .map(|field| text(&user[field]))
        .find(|s| !s.is_empty())
        .unwrap_or_else(|| "WikiVibe".into());
    let profile = get("user/profile")?;
    let balance = amount(&profile["balance"]);
    let settings = optional(panel("settings/public", false))?;
    let dashboard = if window_open || metric == "today" {
        optional(get(&calendar.query("dashboard/stats", None, None)))?
    } else {
        Value::Null
    };
    let day = calendar.today;
    let stats = |range| optional(get(&calendar.query("stats", Some(range), None)));
    let mut today = amount(&dashboard["today_actual_cost"]);
    let counts = matches!(metric, "requests" | "tokens");
    let totals = if counts
        || (today.is_none()
            && (window_open || metric == "today" || (metric == "month" && day.day() == 1)))
    {
        let totals = stats((day, day))?;
        today = today.or_else(|| amount(&totals["total_actual_cost"]));
        totals
    } else {
        Value::Null
    };
    let selected = match metric {
        "today" => json!(today),
        "month" if day.day() == 1 => json!(today),
        "month" => {
            let first = day.with_day(1).ok_or(Error::Invalid)?;
            json!(amount(&stats((first, day))?["total_actual_cost"]))
        }
        "requests" | "tokens" => {
            let field = if metric == "tokens" {
                "total_tokens"
            } else {
                "total_requests"
            };
            json!(count(&totals[field]))
        }
        "forecast" if balance.is_some() => {
            let baseline = stats(calendar.week())?;
            json!(forecast(balance, amount(&baseline["total_actual_cost"])))
        }
        _ => Value::Null,
    };
    Ok(json!({
        "name": name, "balance": balance, "bonus": amount(&profile["bonus_balance"]),
        "frozen": amount(&profile["frozen_balance"]), "unit": text(&settings["balance_unit_name"]),
        "symbol": text(&settings["balance_unit_symbol"]), "today": today,
        "total": amount(&dashboard["total_actual_cost"]), "metric": selected,
    }))
}

fn series(rows: &Value, label: &str) -> Option<Vec<Value>> {
    let mut pairs = Vec::new();
    for row in rows.as_array()? {
        let name = row[label].as_str()?;
        if name.trim().is_empty() || !name.chars().all(visible) {
            return None;
        }
        pairs.push((name, amount(&row["actual_cost"])?));
    }
    if label == "date" {
        pairs.sort_by_key(|pair| pair.0);
    } else {
        pairs.sort_by(|a, b| b.1.total_cmp(&a.1));
    }
    Some(
        pairs
            .into_iter()
            .map(|(name, cost)| json!({(label): name, "cost": cost}))
            .collect(),
    )
}

pub fn report(api: &Api, access: &str, from: &str, to: &str, key_id: Option<i64>) -> Result<Value> {
    let calendar = Calendar::current();
    let range = period(from, to)?;
    if range.1 > calendar.today
        || key_id.is_some_and(|id| !(1..=9_007_199_254_740_991).contains(&id))
    {
        return Err(Error::Invalid);
    }
    load_report(&calendar, range, key_id, |path| {
        api.panel(path, Some(access), None)
    })
}

fn load_report(
    calendar: &Calendar,
    range: Period,
    key: Option<i64>,
    get: impl Fn(&str) -> Result<Value>,
) -> Result<Value> {
    let usage = |panel, period, id| optional(get(&calendar.query(panel, Some(period), id)));
    let totals_result = get(&calendar.query("stats", Some(range), key));
    let totals_error = totals_result.as_ref().err().copied();
    let totals = optional(totals_result)?;
    let cost = amount(&totals["total_actual_cost"]);
    let (trend, models) = if key.is_none() {
        let daily = usage("dashboard/trend", range, None)?;
        let models = usage("dashboard/models", range, None)?;
        (
            series(&daily["trend"], "date"),
            series(&models["models"], "model"),
        )
    } else {
        (None, None)
    };
    // Keep the last confirmed report in the window if every selected panel failed.
    if trend.is_none()
        && models.is_none()
        && let Some(error) = totals_error
    {
        return Err(error);
    }
    let balance = amount(&optional(get("user/profile"))?["balance"]);
    let baseline = match balance {
        None => None,
        Some(_) if key.is_none() && range == calendar.week() => cost,
        Some(_) => amount(&usage("stats", calendar.week(), None)?["total_actual_cost"]),
    };
    let mut result = json!({
        "cost": cost, "requests": count(&totals["total_requests"]),
        "tokens": count(&totals["total_tokens"]), "forecast": forecast(balance, baseline),
    });
    result["trend"] = trend.map_or(Value::Null, Value::Array);
    result["models"] = models.map_or(Value::Null, Value::Array);
    Ok(result)
}

const MARKET: &str = "marketplace/models";

pub fn catalog(api: &Api) -> Result<Value> {
    parse_catalog(&api.panel(MARKET, None, None)?)
}

pub(crate) fn valid_model_id(id: &str) -> bool {
    id.len() <= 256 && !matches!(id.trim(), "" | "." | "..") && id.chars().all(visible)
}

fn parse_catalog(data: &Value) -> Result<Value> {
    let mut ids = HashSet::new();
    let mut models = Vec::new();
    for group in data.as_array().ok_or(Error::Invalid)? {
        for model in group["models"].as_array().ok_or(Error::Invalid)? {
            let id = model["id"].as_str().ok_or(Error::Invalid)?;
            let display = &model["display_name"];
            if !display.is_string() {
                return Err(Error::Invalid);
            }
            if valid_model_id(id) && ids.insert(id) {
                let name = text(display)
                    .split_whitespace()
                    .collect::<Vec<_>>()
                    .join(" ");
                models.push(json!({"id": id, "name": if name.is_empty() { id } else { &name }}));
            }
        }
    }
    Ok(Value::Array(models))
}

fn segment(id: &str) -> Result<String> {
    if !valid_model_id(id) {
        return Err(Error::Invalid);
    }
    // Form encoding uses '+' for space, which would be literal in a path segment.
    Ok(byte_serialize(id.as_bytes())
        .map(|s| if s == "+" { "%20" } else { s })
        .collect())
}

pub fn speed(api: &Api, id: &str) -> Result<Value> {
    let path = format!("{MARKET}/{}/performance?hours=24", segment(id)?);
    let row = api.panel(&path, None, None)?;
    reading(id, &row, Utc::now())
}

fn timestamp(value: &Value) -> Result<DateTime<Utc>> {
    let stamp = value.as_str().ok_or(Error::Invalid)?;
    if stamp.as_bytes().get(10) != Some(&b'T') || stamp.ends_with('z') {
        return Err(Error::Invalid);
    }
    DateTime::parse_from_rfc3339(stamp)
        .map(|time| time.to_utc())
        .map_err(|_| Error::Invalid)
}

const SPEED_AGE: Duration = Duration::minutes(15);
const CLOCK_SKEW: Duration = Duration::minutes(5);

// The UI owns expiration: a network request on the worker can outlive a sample.
pub fn expire_speeds(rows: &mut [Value], now: DateTime<Utc>) -> Option<u32> {
    let mut next = None;
    for row in rows {
        if row["tps"].is_null() && row["ttft"].is_null() {
            continue;
        }
        if let Ok(end) = timestamp(&row["end"])
            && (-CLOCK_SKEW..=SPEED_AGE).contains(&(now - end))
        {
            let ms = (SPEED_AGE - (now - end)).num_milliseconds() as u32 + 1;
            next = Some(next.map_or(ms, |old: u32| old.min(ms)));
        } else {
            row["tps"] = Value::Null;
            row["ttft"] = Value::Null;
        }
    }
    next
}

fn reading(id: &str, row: &Value, now: DateTime<Utc>) -> Result<Value> {
    let start = timestamp(&row["coverage"]["start"])?;
    let end = timestamp(&row["coverage"]["end"])?;
    if row["model"] != id || row["hours"].as_i64() != Some(24) || start > end {
        return Err(Error::Invalid);
    }
    let summary = &row["summary"];
    let samples = if summary.is_null() {
        None
    } else {
        Some(count(&summary["metric_sample_count"]).ok_or(Error::Invalid)?)
    };
    let fresh = (-CLOCK_SKEW..=SPEED_AGE).contains(&(now - end));
    let metric =
        |field: &str| amount(&summary[field]).filter(|v| *v >= 0.0 && fresh && samples > Some(0));
    Ok(json!({
        "id": id, "samples": samples, "end": end.to_rfc3339_opts(SecondsFormat::AutoSi, true),
        "tps": metric("avg_tokens_per_sec"), "ttft": metric("avg_ttft_ms").map(|ms| ms / 1000.0),
    }))
}
