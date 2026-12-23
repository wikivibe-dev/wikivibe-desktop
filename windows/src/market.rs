//! Public performance requests share neither credentials nor the account refresh schedule.
use crate::{
    api::{Api, Error, Result},
    data,
};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    time::{Duration, Instant},
};

const MIN_INTERVAL: Duration = Duration::from_secs(60);
const CATALOG_TTL: Duration = Duration::from_secs(3600);
const SPEED_TTL: Duration = Duration::from_secs(300);

#[derive(Default)]
pub struct Market {
    catalog: Option<(Instant, Result<Value>)>,
    attempts: HashMap<String, Instant>,
    next: Option<Instant>,
}

impl Market {
    pub fn catalog(&mut self, api: &Api) -> Result<&Value> {
        if let Some((when, res)) = &self.catalog {
            let ttl = if res.is_ok() {
                CATALOG_TTL
            } else {
                MIN_INTERVAL
            };
            if when.elapsed() < ttl {
                return self.cached();
            }
        }
        self.catalog = Some((Instant::now(), data::catalog(api)));
        self.cached()
    }

    fn cached(&self) -> Result<&Value> {
        self.catalog
            .as_ref()
            .ok_or(Error::Unavailable)?
            .1
            .as_ref()
            .map_err(|e| *e)
    }

    pub fn select(&mut self, selected: &[String]) {
        self.next = (!selected.is_empty()).then(Instant::now);
    }

    pub fn due(&self) -> Option<Instant> {
        self.next
    }

    pub fn refresh(&mut self, api: &Api, selected: &[String], speeds: &mut Vec<Value>) {
        self.next = Some(Instant::now() + SPEED_TTL);
        self.attempts
            .retain(|_, when| when.elapsed() < MIN_INTERVAL);
        let mut rows = Vec::with_capacity(selected.len());
        for id in selected {
            let known = self
                .catalog(api)
                .ok()
                .and_then(Value::as_array)
                .is_some_and(|models| models.iter().any(|model| model["id"] == *id));
            let reading = if !known {
                None
            } else if let Some(when) = self.attempts.get(id) {
                self.next = self.next.map(|next| next.min(*when + MIN_INTERVAL));
                speeds.iter().find(|row| row["id"] == *id).cloned()
            } else {
                self.attempts.insert(id.clone(), Instant::now());
                data::speed(api, id).ok()
            };
            rows.push(reading.unwrap_or_else(
                || json!({"id":id,"tps":null,"ttft":null,"end":null,"samples":null}),
            ));
        }
        *speeds = rows;
    }
}
