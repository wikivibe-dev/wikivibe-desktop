import os
import time
import unittest
from datetime import date, datetime, timezone
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit

from client import Api, ClientError, Session, Wallet
from session import AccountSession
from test_client import local_http, reply
from usage import hover_metric, report


class UsageTests(unittest.TestCase):
    start = date(2024, 2, 29)
    end = date(2024, 3, 2)

    def setUp(self):
        self.session = Session("access-fixture", "refresh-fixture", time.time() + 3600)
        self.account = AccountSession(Api(), None)
        self.account.current = self.session
        self.account.wallet = Wallet(5, 90, 60, "USD", "$")
        # Sunday 23:30 in Los Angeles, after the spring-forward transition.
        self.instant = datetime(2024, 3, 11, 6, 30, tzinfo=timezone.utc)
        clock = patch("usage.datetime")
        clock.start().now.side_effect = lambda zone: self.instant.astimezone(zone)
        self.addCleanup(clock.stop)
        zone = patch.dict(os.environ, TZ="America/Los_Angeles")
        zone.start()
        self.addCleanup(zone.stop)

    def test_hover_only_reads_the_selected_local_range(self):
        totals = {"total_actual_cost": 14, "total_requests": 0, "total_tokens": 9_000_000_000}
        for metric, first, last, expected in [("today", 10, 10, 14), ("month", 1, 10, 14),
                                               ("requests", 10, 10, 0), ("tokens", 10, 10, 9_000_000_000),
                                               ("forecast", 3, 9, 2.5)]:
            with self.subTest(metric=metric), patch.object(self.account.api, "panel", return_value=totals) as get:
                self.assertEqual(hover_metric(self.account, metric), expected)
                get.assert_called_once()
                url = urlsplit(get.call_args.args[0])
                self.assertEqual(url.path, "usage/stats")
                self.assertEqual(parse_qs(url.query), {"start_date": [f"2024-03-{first:02d}"],
                                                       "end_date": [f"2024-03-{last:02d}"],
                                                       "timezone": ["America/Los_Angeles"]})

    def test_hover_missing_or_hidden_never_substitutes_an_amount(self):
        with patch.object(self.account.api, "panel", return_value={"total_cost": 42, "total_tokens": False}) as get:
            self.assertIsNone(hover_metric(self.account, "hide"))
            get.assert_not_called()
            for metric in ("today", "month", "requests", "tokens", "forecast"):
                self.assertIsNone(hover_metric(self.account, metric))

    def test_calendar_dates_actual_costs_and_account_forecast(self):
        seen = []

        def handle(req):
            url = urlsplit(req.path)
            params = parse_qs(url.query, keep_blank_values=True)
            seen.append((req.command, url.path, req.headers.get("Authorization"), params))
            if url.path.endswith("/trend"):
                reply(req, {"trend": [{"date": "2024-03-02", "actual_cost": 0, "cost": 3},
                                      {"date": "2024-02-29", "actual_cost": 1.25}]})
            elif url.path.endswith("/models"):
                reply(req, {"models": [{"model": "small", "actual_cost": 0.0007, "cost": 5},
                                       {"model": "provider/model", "actual_cost": 1.2493}]})
            elif params.get("start_date") == ["2024-02-29"]:
                reply(req, {"total_actual_cost": 1.25, "total_cost": 9,
                            "total_requests": 9, "total_tokens": 5_000_000_000})
            else:
                reply(req, {"total_actual_cost": 14, "total_cost": 19})

        with local_http(handle) as origin:
            self.account.api = Api(origin=origin)
            result = report(self.account, self.start, self.end)
        self.assertEqual(result, {"cost": 1.25, "requests": 9, "tokens": 5_000_000_000, "forecast": 2.5,
                                  "trend": [("2024-02-29", 1.25), ("2024-03-02", 0)],
                                  "models": [("provider/model", 1.2493), ("small", 0.0007)]})
        dates = {"start_date": ["2024-02-29"], "end_date": ["2024-03-02"], "timezone": ["America/Los_Angeles"]}
        week = dict(dates, start_date=["2024-03-03"], end_date=["2024-03-09"])
        self.assertCountEqual(seen, [("GET", "/api/v1/usage/" + path, "Bearer access-fixture", params)
                                    for path, params in [("stats", dates), ("stats", week),
                                                         ("dashboard/trend", dict(dates, granularity=["day"])),
                                                         ("dashboard/models", dates)]])

    def test_key_id_only_filters_selected_totals_not_previous_seven_full_days(self):
        self.instant = datetime(2024, 2, 29, 19, tzinfo=timezone.utc)
        seen = []

        def panel(path, *, session):
            url = urlsplit(path)
            params = parse_qs(url.query, keep_blank_values=True)
            seen.append((url.path, params))
            if "api_key_id" in params:
                return {"total_cost": 5, "total_requests": 0, "total_tokens": None, "total_input_tokens": 2}
            return {"total_actual_cost": 70}

        with patch.dict(os.environ, TZ=":Asia/Tashkent"), patch.object(self.account.api, "panel", panel):
            result = report(self.account, self.start, self.start, key_id=76)
        self.assertEqual(result, {"cost": None, "requests": 0, "tokens": None, "forecast": 0.5,
                                  "trend": None, "models": None})
        self.assertCountEqual(seen, [
            ("usage/stats", {"start_date": ["2024-02-29"], "end_date": ["2024-02-29"],
                             "timezone": ["Asia/Tashkent"], "api_key_id": ["76"]}),
            ("usage/stats", {"start_date": ["2024-02-23"], "end_date": ["2024-02-29"],
                             "timezone": ["Asia/Tashkent"]})])

    def test_missing_fields_and_bad_rows_are_not_zero_or_no_activity(self):
        self.account.wallet = None
        payload = {"total_requests": True, "total_tokens": 1.5, "total_actual_cost": float("nan"),
                   "trend": [{"date": "2024-02-29", "actual_cost": 0}, {"date": "2024-03-01", "cost": 2}],
                   "models": []}
        with patch.object(self.account.api, "panel", return_value=payload):
            self.assertEqual(report(self.account, self.start, self.end),
                             {"cost": None, "requests": None, "tokens": None,
                              "forecast": None, "trend": None, "models": []})
            payload.update(total_requests=-1, total_tokens=0, total_actual_cost=0, trend=[],
                           models=[{"model": "provider/model", "actual_cost": False}])
            self.assertEqual(report(self.account, self.start, self.end),
                             {"cost": 0, "requests": None, "tokens": 0,
                              "forecast": None, "trend": [], "models": None})

    def test_unavailable_panels_do_not_hide_other_statistics(self):
        def handle(req):
            if "/trend?" in req.path:
                reply(req, {"trend": []}, status=503)
            elif "/models?" in req.path:
                reply(req, {"models": []})
            elif "start_date=2024-03-03" in req.path:
                reply(req, {"total_actual_cost": 7})
            else:
                reply(req, {"total_actual_cost": 0}, code=42)

        with local_http(handle) as origin:
            self.account.api = Api(origin=origin)
            self.assertEqual(report(self.account, self.start, self.end),
                             {"cost": None, "requests": None, "tokens": None,
                              "forecast": 5, "trend": None, "models": []})
        self.assertIs(self.account.current, self.session)

    def test_forecast_requires_positive_actual_spending_and_spendable_balance(self):
        for amount in (None, 0, -1, True, "7", float("inf"), 1e-310):
            with self.subTest(amount=amount), patch.object(self.account.api, "panel", return_value={
                    "total_cost": 1, "total_actual_cost": amount}):
                self.assertIsNone(report(self.account, self.start, self.end)["forecast"])
        self.account.wallet = Wallet(-1, 25, 30, "USD", "$")
        with patch.object(self.account.api, "panel", return_value={"total_actual_cost": 7}):
            self.assertEqual(report(self.account, self.start, self.end)["forecast"], 0)

    def test_invalid_range_or_secret_never_reaches_panel(self):
        with patch.object(self.account.api, "panel", side_effect=AssertionError("Unexpected request")):
            with self.assertRaises(ClientError):
                report(self.account, self.end, self.start)
            for key in (True, "fixture-secret"):
                with self.assertRaises(ClientError):
                    report(self.account, self.start, self.end, key)

    def test_unauthorized_chart_reloads_totals_with_the_new_session(self):
        def handle(req):
            if req.path == "/api/v1/auth/refresh":
                reply(req, {"access_token": "new-access", "refresh_token": "new-refresh"})
            elif req.headers.get("Authorization") == "Bearer new-access":
                reply(req, {"total_actual_cost": 7, "trend": [], "models": []})
            elif "/trend?" in req.path:
                reply(req, None, status=401)
            else:
                reply(req, {"total_actual_cost": 100, "models": [{"model": "stale", "actual_cost": 100}]})

        class Store:
            def save(self, session):
                self.saved = session

        with local_http(handle) as origin:
            self.account.api = Api(origin=origin)
            self.account.store = Store()
            result = report(self.account, self.start, self.end)
        self.assertEqual(result, {"cost": 7, "requests": None, "tokens": None, "forecast": 5,
                                  "trend": [], "models": []})
        self.assertIs(self.account.current, self.account.store.saved)

    def test_sign_out_discards_in_flight_report(self):
        def panel(path, *, session):
            self.account.current = None
            return {"total_actual_cost": 12}

        with patch.object(self.account.api, "panel", panel), self.assertRaises(ClientError):
            report(self.account, self.start, self.end)
