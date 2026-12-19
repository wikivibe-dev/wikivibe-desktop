"""Session-authenticated usage reports over inclusive local calendar dates."""

import math
import os
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from urllib.parse import urlencode
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from client import ClientError, Unauthorized, display_text, unreadable
from i18n import tr


def _zone_names():
    yield os.getenv("TZ", "").removeprefix(":")
    try:
        yield str(Path("/etc/localtime").resolve())
    except (OSError, RuntimeError):
        pass
    try:
        yield Path("/etc/timezone").read_text(encoding="ascii").strip()
    except (OSError, UnicodeError):
        pass


def _local_zone():
    # The current UTC offset or abbreviation alone cannot describe a DST boundary.
    for name in _zone_names():
        if name.startswith("/"):
            name = name.partition("/zoneinfo/")[2]
        if name:
            try:
                return ZoneInfo(name)
            except (ValueError, ZoneInfoNotFoundError, OSError):
                continue
    return timezone.utc


def _amount(value):
    if type(value) not in (int, float):
        return None
    try:
        return value if math.isfinite(value) else None
    except OverflowError:
        return None


def _count(value):
    return value if type(value) is int and 0 <= value < 2**63 else None


def _series(rows, label):
    if not isinstance(rows, list):
        return None
    pairs = []
    for row in rows:
        if not isinstance(row, dict):
            return None
        name = row.get(label)
        cost = _amount(row.get("actual_cost"))
        if cost is None or not isinstance(name, str) or not name.strip() or name != display_text(name):
            return None
        pairs.append((name, cost))
    if label == "date":
        pairs.sort(key=lambda pair: pair[0])
    else:
        pairs.sort(key=lambda pair: pair[1], reverse=True)
    return pairs


def _get(account, session, zone, path, first, last, **filters):
    query = urlencode({"start_date": first.isoformat(), "end_date": last.isoformat(),
                       "timezone": str(zone), **filters})
    try:
        return account.api.panel("usage/" + path + "?" + query, session=session)
    except Unauthorized:
        raise  # Retry the whole report, not just the failed request.
    except ClientError:
        return {}  # Older servers may support only some of the panels.
    finally:
        if account.current is not session:
            raise ClientError(tr("The WikiVibe session changed. Refresh the report."))


def _forecast(wallet, totals):
    cost = _amount(totals.get("total_actual_cost"))
    if wallet is not None and cost is not None and cost > 0:
        return _amount(max(0, wallet.regular) / cost * 7)


def hover_metric(account, metric):
    """Fetch only the selected account-wide total; never load report charts on hover."""
    if metric not in ("today", "month", "requests", "tokens", "forecast") or account.wallet is None:
        return None
    zone = _local_zone()
    today = datetime.now(zone).date()
    first = last = today
    if metric == "month":
        first = today.replace(day=1)
    elif metric == "forecast":
        first, last = today - timedelta(days=7), today - timedelta(days=1)
    totals = account.authorized(lambda session: _get(account, session, zone, "stats", first, last))
    if metric == "forecast":
        return _forecast(account.wallet, totals)
    if metric in ("requests", "tokens"):
        return _count(totals.get("total_" + metric))
    return _amount(totals.get("total_actual_cost"))


def report(account, start: date, end: date, key_id=None):
    """Return actual spending, counts, charts and fractional days of regular balance.

    Only range totals support a key filter. The forecast is always account-wide.
    Unavailable fields are None; an empty series means confirmed no activity.
    """
    if start > end:
        raise ClientError(tr("The start date must not be after the end date."))
    if key_id is not None and type(key_id) is not int:
        raise unreadable()
    zone = _local_zone()
    today = datetime.now(zone).date()
    week = (today - timedelta(days=7), today - timedelta(days=1))

    def load(session):
        def get(path, first=start, last=end, **filters):
            return _get(account, session, zone, path, first, last, **filters)

        trend = models = None
        if key_id is None:
            totals = get("stats")
            trend = _series(get("dashboard/trend", granularity="day").get("trend"), "date")
            models = _series(get("dashboard/models").get("models"), "model")
        else:
            totals = get("stats", api_key_id=key_id)

        forecast = None
        wallet = account.wallet
        if wallet is not None:
            baseline = totals if key_id is None and (start, end) == week else get("stats", *week)
            forecast = _forecast(wallet, baseline)

        return {"cost": _amount(totals.get("total_actual_cost")),
                "requests": _count(totals.get("total_requests")),
                "tokens": _count(totals.get("total_tokens")),
                "forecast": forecast, "trend": trend, "models": models}

    return account.authorized(load)
