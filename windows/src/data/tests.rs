use super::*;

#[test]
fn missing_dashboard_keeps_wallet_and_uses_local_day_stats() {
    let calendar = Calendar {
        today: date("2025-01-01").unwrap(),
        zone: "Asia/Tokyo".into(),
    };
    let read = |path: &str, auth| match (path, auth) {
        ("auth/sso/me", true) => {
            Ok(json!({"user":{"id":4,"username":" ","email":"fixture@example.invalid"}}))
        }
        ("user/profile", true) => Ok(json!({"balance":0,"bonus_balance":"3","username":"other"})),
        ("settings/public", false) => Ok(json!({"balance_unit_symbol":"$"})),
        ("usage/dashboard/stats?timezone=Asia%2FTokyo", true) => Err(Error::Unavailable),
        ("usage/stats?start_date=2025-01-01&end_date=2025-01-01&timezone=Asia%2FTokyo", true) => {
            Ok(json!({"total_actual_cost":0.5}))
        }
        _ => panic!("unexpected query or auth scope"),
    };
    let without_metric = load_snapshot(&calendar, "none", true, read).unwrap();
    assert_eq!(without_metric["today"], 0.5);
    assert!(without_metric["metric"].is_null());
    let data = load_snapshot(&calendar, "month", true, read).unwrap();
    assert_eq!(
        data,
        json!({"name":"fixture@example.invalid","balance":0.0,"bonus":null,"frozen":null,
        "unit":"","symbol":"$","today":0.5,"total":null,"metric":0.5})
    );
}
#[test]
fn background_without_a_hover_metric_does_not_read_usage() {
    let calendar = Calendar {
        today: date("2025-01-02").unwrap(),
        zone: "UTC".into(),
    };
    let read = |path: &str, auth| match (path, auth) {
        ("auth/sso/me", true) => Ok(json!({"user":{"id":4}})),
        ("user/profile", true) => Ok(json!({"balance":0.25})),
        ("settings/public", false) => Ok(json!({"balance_unit_name":"CNY"})),
        _ => panic!("a closed account window must not request the dashboard"),
    };
    let data = load_snapshot(&calendar, "none", false, read).unwrap();
    assert_eq!(data["balance"], 0.25);
    assert_eq!(data["unit"], "CNY");
    assert!(data["today"].is_null() && data["total"].is_null());
}

#[test]
fn invalid_amounts_and_counts_are_not_zeroes() {
    for value in [json!(false), json!("0"), Value::Null] {
        assert_eq!(amount(&value), None);
        assert_eq!(count(&value), None);
    }
    assert_eq!(count(&json!(1.0)), None);
    assert_eq!(count(&json!(-1)), None);
    assert_eq!(count(&json!(1_u64 << 63)), None);
    assert_eq!(count(&json!(0)), Some(0));
    assert_eq!(amount(&json!(-0.25)), Some(-0.25));
    assert_eq!(forecast(Some(-1.0), Some(3.0)), Some(0.0));
    assert_eq!(forecast(Some(2.0), Some(0.0)), None);
    assert_eq!(forecast(None, Some(2.0)), None);
}

#[test]
fn invalid_dates_and_inverted_intervals_are_rejected() {
    for bad in ["2025-02-29", "2024-2-29", "2024-02-29 ", "0000-01-01"] {
        assert!(period(bad, "2025-03-01").is_err());
    }
    assert!(period("2024-03-01", "2024-02-29").is_err());
    assert!(period("2024-01-01", "2024-12-31").is_ok());
    assert!(period("2024-01-01", "2025-01-01").is_err());
}

#[test]
fn key_filter_never_leaks_into_forecast_or_exposes_all_key_charts() {
    let calendar = Calendar {
        today: date("2024-03-01").unwrap(),
        zone: "Europe/Moscow".into(),
    };
    let result = load_report(
        &calendar,
        period("2024-02-23", "2024-02-29").unwrap(),
        Some(17),
        |path| match path {
            "user/profile" => Ok(json!({"balance": 5, "bonus_balance": 200})),
            "usage/stats?start_date=2024-02-23&end_date=2024-02-29&timezone=Europe%2FMoscow&api_key_id=17" => {
                Ok(json!({"total_actual_cost": 2, "total_requests": 0, "total_tokens": "0"}))
            }
            "usage/stats?start_date=2024-02-23&end_date=2024-02-29&timezone=Europe%2FMoscow" => {
                Ok(json!({"total_actual_cost": 10}))
            }
            _ => panic!("unexpected query"),
        },
    ).unwrap();
    assert_eq!(
        result,
        json!({"cost": 2.0, "requests": 0, "tokens": null,
        "forecast": 3.5, "trend": null, "models": null})
    );
}

#[test]
fn an_offline_refresh_does_not_replace_a_report_with_empty_data() {
    let calendar = Calendar {
        today: date("2025-03-16").unwrap(),
        zone: "UTC".into(),
    };
    for key in [None, Some(99)] {
        let result = load_report(&calendar, calendar.week(), key, |_| Err(Error::Offline));
        assert_eq!(result, Err(Error::Offline));
    }
    let partial = load_report(&calendar, calendar.week(), None, |path| {
        if path.starts_with("usage/dashboard/trend?") {
            Ok(json!({"trend":[]}))
        } else {
            Err(Error::Offline)
        }
    })
    .unwrap();
    assert_eq!(partial["trend"], json!([]));
    assert!(partial["cost"].is_null());
}

#[test]
fn unavailable_series_are_distinct_from_confirmed_empty_activity() {
    assert_eq!(series(&json!([]), "date"), Some(vec![]));
    assert_eq!(series(&Value::Null, "date"), None);
    assert_eq!(
        series(
            &json!([{"model":"A","actual_cost":0},
        {"model":"B","actual_cost":false}]),
            "model"
        ),
        None
    );
    assert_eq!(
        series(
            &json!([{"model":"A","actual_cost":0},
        {"model":"B","actual_cost":1}]),
            "model"
        )
        .unwrap(),
        [
            json!({"model":"B","cost":1.0}),
            json!({"model":"A","cost":0.0})
        ]
    );
}

#[test]
fn optional_panels_never_hide_session_expiration() {
    assert_eq!(optional(Err(Error::Unauthorized)), Err(Error::Unauthorized));
    assert_eq!(optional(Err(Error::Offline)), Ok(Value::Null));
}

#[test]
fn catalog_deduplicates_and_ids_cannot_change_the_route() {
    let rows = json!([{"models":[{"id":"..","display_name":"bad"},
        {"id":"a/b","display_name":"  A   B "}]},
        {"models":[{"id":"a/b","display_name":"alias"}]}]);
    assert_eq!(
        parse_catalog(&rows).unwrap(),
        json!([{"id":"a/b","name":"A B"}])
    );
    assert_eq!(segment("a/b ?#%+").unwrap(), "a%2Fb%20%3F%23%25%2B");
    assert!(segment(" .. ").is_err());
    assert!(segment("a\nb").is_err());
    assert!(segment(&"x".repeat(257)).is_err());
}

#[test]
fn displayed_rates_expire_even_if_the_network_is_busy() {
    let end = timestamp(&json!("2025-02-01T04:00:00Z")).unwrap();
    let mut rows = [
        json!({"end":"2025-02-01T04:00:00Z","tps":0.0,"ttft":0.3}),
        json!({"end":"2025-02-01T04:02:00Z","tps":30.0,"ttft":0.1}),
    ];
    assert_eq!(
        expire_speeds(&mut rows, end + Duration::minutes(14)),
        Some(60_001)
    );
    assert_eq!(
        expire_speeds(&mut rows, end + Duration::seconds(901)),
        Some(119_001)
    );
    assert!(rows[0]["tps"].is_null() && rows[0]["ttft"].is_null());
    assert_eq!(rows[1]["tps"], 30.0);
    assert_eq!(expire_speeds(&mut rows, end + Duration::minutes(18)), None);
    assert!(rows[1]["tps"].is_null());
}

#[test]
fn speed_uses_absolute_time_and_requires_fresh_positive_sampling() {
    let mut row = json!({"model":"a", "hours":24,
        "coverage":{"start":"2025-02-01T04:00:00Z", "end":"2025-02-01T01:00:00-03:00"},
        "summary":{"metric_sample_count":1, "avg_ttft_ms":250, "avg_tokens_per_sec":0}});
    let end = timestamp(&row["coverage"]["end"]).unwrap();
    for age in [-300, 900] {
        let data = reading("a", &row, end + Duration::seconds(age)).unwrap();
        assert_eq!(data["ttft"], 0.25);
        assert_eq!(data["tps"], 0.0);
        assert_eq!(data["end"], "2025-02-01T04:00:00Z");
    }
    for age in [-301, 901] {
        let data = reading("a", &row, end + Duration::seconds(age)).unwrap();
        assert!(data["ttft"].is_null() && data["tps"].is_null());
    }
    assert!(reading("b", &row, end).is_err());
    row["summary"]["metric_sample_count"] = json!(0);
    assert!(reading("a", &row, end).unwrap()["ttft"].is_null());
    row["summary"]["metric_sample_count"] = json!(false);
    assert!(reading("a", &row, end).is_err());
    row["summary"] = Value::Null;
    assert!(reading("a", &row, end).unwrap()["samples"].is_null());
    for start in ["2025-02-01T04:00:01Z", "2025-02-01T04:00:00"] {
        row["coverage"]["start"] = json!(start);
        assert!(reading("a", &row, end).is_err());
    }
}
