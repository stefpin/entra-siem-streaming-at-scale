"""Backend of the Demo Control Center (Entra-to-SIEM streaming demo).

Talks to Azure Resource Manager, Azure Data Explorer, Azure Monitor and Event Hubs with the app's managed identity
(AZURE_CLIENT_ID on App Service; the Azure CLI sign-in when run on a laptop), runs the long operations as jobs and
offers a mock mode with sample data for local previews (DEMO_MOCK=1).
"""
import asyncio
import csv
import json
import math
import os
import random
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
import zipfile
from datetime import datetime, timedelta, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
UTC = timezone.utc
WIB = timezone(timedelta(hours=7))
ARM = "https://management.azure.com"
API = {"app": "2024-03-01", "adx": "2023-08-15", "eh": "2024-01-01", "metrics": "2023-10-01"}
EH_METRICS = [("IncomingBytes", "Total"), ("OutgoingBytes", "Total"), ("IncomingMessages", "Total"),
              ("ThrottledRequests", "Total"), ("ServerErrors", "Total"), ("UserErrors", "Total")]
ADX_METRICS = [("IngestionVolumeInMB", "Total"), ("IngestionUtilization", "Average,Maximum"),
               ("DiscoveryLatency", "Average,Maximum"), ("EventsProcessed", "Total"), ("CPU", "Average,Maximum")]
DIURNAL = [0.35, 0.30, 0.30, 0.30, 0.35, 0.50, 0.90, 1.80, 3.00, 2.80, 2.00, 1.50,
           1.20, 1.40, 1.30, 1.20, 1.10, 0.90, 0.70, 0.55, 0.45, 0.40, 0.40, 0.35]
DIURNAL = [x * 24.0 / sum(DIURNAL) for x in DIURNAL]
EH_TU_BYTES_PER_SEC = 1e6     # Event Hubs Standard: 1 MB/s in per throughput unit


def env(name, default=""):
    return os.environ.get(name, default)


def find_config(name):
    """Config files travel with the app (80-deploy-webapp.ps1 copies them) or sit in scripts\\config locally."""
    for path in (os.path.join(HERE, name), os.path.join(HERE, "..", "..", "config", name)):
        if os.path.exists(path):
            return path
    raise RuntimeError(name + " not found")


def load_modes():
    """Load modes, old names (1x -> light) and the reference baseline from load-modes.json."""
    with open(env("DEMO_MODES_FILE") or find_config("load-modes.json"), encoding="utf-8-sig") as f:
        doc = json.load(f)
    modes = {m["name"]: m for m in doc["modes"]}
    aliases = {a: m["name"] for m in doc["modes"] for a in (m.get("aliases") or [])}
    return modes, aliases, doc.get("baseline", {})


def load_profile():
    """The reference day (traffic-profile.json): raw values for the generator and factors averaging 1.0."""
    try:
        with open(find_config("traffic-profile.json"), encoding="utf-8-sig") as f:
            raw = [float(v) for v in json.load(f)["gbPer15Min"]]
    except (RuntimeError, OSError, ValueError, KeyError):
        raw = [1.0] * 96
    mean = sum(raw) / len(raw)
    return ",".join(f"{v:g}" for v in raw), [v / mean for v in raw]


PROFILE_TEXT, PROFILE = load_profile()


def profile_factor(when):
    """The reference curve at a moment (Jakarta time), interpolated between points."""
    local = when.astimezone(WIB)
    pos = (local.hour * 3600 + local.minute * 60 + local.second) / 86400.0 * len(PROFILE)
    i = int(pos) % len(PROFILE)
    return PROFILE[i] + (PROFILE[(i + 1) % len(PROFILE)] - PROFILE[i]) * (pos - int(pos))


def utcnow():
    return datetime.now(UTC)


def iso(dt):
    return dt.astimezone(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_time(text):
    """ISO 8601 from ADX or ARM (any number of fractional digits, Z or offset) -> aware datetime."""
    if not text:
        return None
    text = str(text).replace("Z", "+00:00")
    if "." in text:
        head, rest = text.split(".", 1)
        digits = "".join(ch for ch in rest if ch.isdigit())
        text = head + "." + digits[:6].ljust(6, "0") + rest[len(digits):]
    dt = datetime.fromisoformat(text)
    return dt if dt.tzinfo else dt.replace(tzinfo=UTC)


def parse_wib(text):
    """'YYYY-MM-DD HH:MM' in Jakarta time -> UTC datetime."""
    return datetime.strptime(text.strip(), "%Y-%m-%d %H:%M").replace(tzinfo=WIB).astimezone(UTC)


def wib_text(dt):
    return dt.astimezone(WIB).strftime("%Y-%m-%d %H:%M")


def first(rows):
    return rows[0] if rows else {}


def num(value, default=0.0):
    try:
        return float(value) if value is not None else default
    except (TypeError, ValueError):
        return default


def gen_env(app):
    containers = app.get("properties", {}).get("template", {}).get("containers", [])
    return {e["name"]: e.get("value") for e in (containers[0].get("env", []) if containers else [])}


class TTLCache:
    def __init__(self):
        self.lock = threading.Lock()
        self.data = {}

    def get(self, key, ttl, fn):
        with self.lock:
            hit = self.data.get(key)
            if hit and time.time() - hit[0] < ttl:
                return hit[1]
        value = fn()
        with self.lock:
            self.data[key] = (time.time(), value)
        return value

    def clear(self):
        with self.lock:
            self.data.clear()


# ---------------------------------------------------------------------------------------------- KQL
Q_DELAY = """DemoEvents(1d)
| summarize Events = count(), P50 = percentile(EndToEndSec, 50), P95 = percentile(EndToEndSec, 95),
            P99 = percentile(EndToEndSec, 99), EntraP95 = percentile(EntraToHubSec, 95),
            HubP50 = percentile(HubToAdxSec, 50), HubP95 = percentile(HubToAdxSec, 95)"""
Q_VOLUME = """VolumeByMinute(70m) | summarize MB = sum(MB) by T | order by T asc"""
Q_GB24 = """union (SynthEvents | where EnqueuedTime > ago(24h) | summarize B = sum(RecordBytes)),
      (EntraEvents | where EnqueuedTime > ago(24h) | summarize B = sum(RecordBytes))
| summarize GB = sum(B) / 1e9"""
Q_COMPLETE = """Completeness(ago(75m), ago(15m))"""
Q_FRESH = """union
    (EntraEvents | where EnqueuedTime > ago(1d) | summarize Last = max(EnqueuedTime) by Source = strcat("Entra: ", Category)),
    (SynthEvents | where EnqueuedTime > ago(1h) | summarize Last = max(EnqueuedTime) by Source = "Synthetic load"),
    (GeneratorLedger | where WindowEnd > ago(1h) | summarize Last = max(WindowEnd) by Source = "Generator ledger")
| extend MinutesAgo = round((now() - Last) / 1m, 1)
| order by MinutesAgo asc"""
Q_LEDGER = """GeneratorLedger
| where WindowEnd between (ago(6m) .. ago(1m))
| summarize Bytes = sum(Bytes), Target = avg(TargetMBps), Retries = sum(Retries), Errors = sum(Errors) by GeneratorId
| summarize AchievedMBps = sum(Bytes) / 1e6 / 300, TargetMBps = sum(Target), Retries = sum(Retries),
            Errors = sum(Errors), Replicas = count()"""
Q_DELAY_TREND = """DemoEvents(3d)
| summarize P50 = percentile(EndToEndSec, 50), P95 = percentile(EndToEndSec, 95), Events = count() by T = bin(EventTime, 30m)
| order by T asc"""
Q_VOLUME_TREND = """VolumeByMinute(2h) | project T, Kind, MBps | order by T asc"""
Q_STOPWATCH = """EntraEvents
| where EnqueuedTime > datetime({start}) - 10m
| where EventTime >= datetime({start}) - 2m
| where Identity in~ (DemoUpns())
| extend Searchable = ingestion_time()
| project EventTime, EnqueuedTime, Searchable, Identity, Category, ResultType, ErrorCode
| order by EventTime asc
| take 30"""
Q_LAG = """SynthEvents | where EnqueuedTime > ago(3h) | summarize LagMin = round((now() - max(EnqueuedTime)) / 1m, 1)"""
# Every real Entra record of the last 24 hours, measured the way a SIEM measures it (in XSIAM: _insert_time - _time)
Q_LAT24 = """EntraEvents
| where EnqueuedTime > ago(1d)
| extend Searchable = ingestion_time()
| extend EndToEnd = (Searchable - EventTime) / 1s, EntraToHub = (EnqueuedTime - EventTime) / 1s, HubToAdx = (Searchable - EnqueuedTime) / 1s
| summarize Records = count(), P50 = percentile(EndToEnd, 50), P95 = percentile(EndToEnd, 95), P99 = percentile(EndToEnd, 99),
            EntraP95 = percentile(EntraToHub, 95), HubP95 = percentile(HubToAdx, 95),
            Within5 = 100.0 * countif(EndToEnd <= 300) / count()"""
# Event Hubs -> searchable for the synthetic load: the SIEM's share of the delay, under load
Q_PIPE15 = """SynthEvents
| where EnqueuedTime > ago(15m)
| extend HubToAdx = (ingestion_time() - EnqueuedTime) / 1s
| summarize Records = count(), P50 = percentile(HubToAdx, 50), P95 = percentile(HubToAdx, 95), P99 = percentile(HubToAdx, 99), MaxSec = max(HubToAdx)"""
Q_PIPE_TREND = """SynthEvents
| where EnqueuedTime > ago(2h)
| extend HubToAdx = (ingestion_time() - EnqueuedTime) / 1s
| summarize P95 = percentile(HubToAdx, 95), MaxSec = max(HubToAdx) by T = bin(EnqueuedTime, 1m)
| order by T asc"""
Q_PHASE = """GeneratorLedger
| where WindowEnd > ago(2m)
| extend Phase = tostring(column_ifexists("Phase", ""))
| top 1 by WindowEnd desc
| project Phase"""

# "Where the time goes": every real Entra record that arrived in the window (synthetic records have no Entra step).
# T0 = the event in Entra (EventTime), T1 = enqueued in Event Hubs, T2 = searchable in ADX (ingestion_time()).
DELAY_WINDOWS = {"1h": ("1h", "5m"), "24h": ("24h", "1h"), "3d": ("3d", "3h")}   # lookback, trend bin
Q_DLY_BASE = """let dly = EntraEvents
| where EnqueuedTime > ago({lookback})
| extend Searchable = ingestion_time()
| extend EntraToHub = (EnqueuedTime - EventTime) / 1s, HubToAdx = (Searchable - EnqueuedTime) / 1s, EndToEnd = (Searchable - EventTime) / 1s;
"""
Q_DLY_JOURNEY = """dly
| summarize Records = count(),
    EntraP50 = percentile(EntraToHub, 50), EntraP95 = percentile(EntraToHub, 95), EntraP99 = percentile(EntraToHub, 99),
    HubP50 = percentile(HubToAdx, 50), HubP95 = percentile(HubToAdx, 95), HubP99 = percentile(HubToAdx, 99),
    P50 = percentile(EndToEnd, 50), P95 = percentile(EndToEnd, 95), P99 = percentile(EndToEnd, 99),
    EntraSum = sum(EntraToHub), HubSum = sum(HubToAdx),
    Within5 = 100.0 * countif(EndToEnd <= 300) / count(), Within5Whole = 100.0 * countif(EndToEnd < 360) / count()"""
Q_DLY_HIST = """dly
| extend Bin = toint(floor(EndToEnd / 60.0, 1))
| extend Bin = iff(Bin < 0, 0, iff(Bin > 15, 15, Bin))
| summarize Records = count() by Bin
| order by Bin asc"""
Q_DLY_TYPES = """dly
| summarize Records = count(),
    EntraP50 = percentile(EntraToHub, 50), EntraP95 = percentile(EntraToHub, 95),
    HubP50 = percentile(HubToAdx, 50), HubP95 = percentile(HubToAdx, 95),
    P50 = percentile(EndToEnd, 50), P95 = percentile(EndToEnd, 95), P99 = percentile(EndToEnd, 99),
    Within5 = 100.0 * countif(EndToEnd <= 300) / count(), Within5Whole = 100.0 * countif(EndToEnd < 360) / count(),
    B5to15 = 100.0 * countif(EndToEnd > 300 and EndToEnd <= 900) / count(),
    B15to60 = 100.0 * countif(EndToEnd > 900 and EndToEnd <= 3600) / count(),
    Over60 = 100.0 * countif(EndToEnd > 3600) / count()
    by Category
| order by Records desc"""
Q_DLY_TREND = """union (dly | extend Category = "All log types"), dly
| summarize P50 = percentile(EndToEnd, 50), P95 = percentile(EndToEnd, 95), Records = count() by Category, T = bin(EnqueuedTime, {tbin})
| order by Category asc, T asc"""
# Interactive sign-ins by result: interrupted sign-ins (MFA required, password expired) reach the export much later.
Q_DLY_SIGNIN = """EntraEvents
| where EnqueuedTime > ago(7d) and Category == "SignInLogs"
| extend EndToEnd = (ingestion_time() - EventTime) / 1s
| summarize Records = count(), P50 = percentile(EndToEnd, 50), P95 = percentile(EndToEnd, 95) by ResultType
| order by Records desc"""

RETRY_THROTTLED = "in a minute with throttled requests"
RETRY_OTHER = "no throttled request that minute"


def evidence_queries(s, e, excl):
    xq = excl.replace("EventTime", "EnqueuedTime")
    return {
        "volume_by_hour": f"union (SynthEvents | where EventTime between (datetime({s}) .. datetime({e})) | project EventTime, RecordBytes), (EntraEvents | where EventTime between (datetime({s}) .. datetime({e})) | project EventTime, RecordBytes) | summarize GB = sum(RecordBytes) / 1e9 by HourWib = bin(EventTime + 7h, 1h) | extend MBps = GB * 1000 / 3600 | order by HourWib asc",
        "completeness": f"Completeness(datetime({s}), datetime({e}))",
        "latency_real": f"EntraEvents | where EventTime between (datetime({s}) .. datetime({e})) {excl}| where Identity in~ (DemoUpns()) or AppDisplayName =~ 'esd-latency-canary' | extend Searchable = ingestion_time() | extend EntraToHub = (EnqueuedTime - EventTime) / 1s, HubToAdx = (Searchable - EnqueuedTime) / 1s, Total = (Searchable - EventTime) / 1s | summarize Events = count(), p50 = percentile(Total, 50), p95 = percentile(Total, 95), p99 = percentile(Total, 99), Max = max(Total), EntraToHub_p95 = percentile(EntraToHub, 95), HubToAdx_p95 = percentile(HubToAdx, 95) by Category",
        "latency_buckets": f"let rows = EntraEvents | where EventTime between (datetime({s}) .. datetime({e})) {excl}| extend Searchable = ingestion_time() | extend EntraToHub = (EnqueuedTime - EventTime) / 1s, HubToAdx = (Searchable - EnqueuedTime) / 1s, EndToEnd = (Searchable - EventTime) / 1s; union (rows | extend Category = 'All log types'), rows | summarize Records = count(), EndToEndP50 = round(percentile(EndToEnd, 50)), EndToEndP95 = round(percentile(EndToEnd, 95)), EndToEndP99 = round(percentile(EndToEnd, 99)), EntraToHubP95 = round(percentile(EntraToHub, 95)), HubToAdxP95 = round(percentile(HubToAdx, 95), 1), Within5MinPct = round(100.0 * countif(EndToEnd <= 300) / count(), 1), Min5to15Pct = round(100.0 * countif(EndToEnd > 300 and EndToEnd <= 900) / count(), 1), Min15to60Pct = round(100.0 * countif(EndToEnd > 900 and EndToEnd <= 3600) / count(), 1), Over60MinPct = round(100.0 * countif(EndToEnd > 3600) / count(), 2) by Category | order by Category == 'All log types' desc, Records desc",
        "latency_synth": f"SynthEvents | where EventTime between (datetime({s}) .. datetime({e})) {excl}| extend HubToAdx = (ingestion_time() - EnqueuedTime) / 1s | summarize Records = count(), p50 = percentile(HubToAdx, 50), p95 = percentile(HubToAdx, 95), p99 = percentile(HubToAdx, 99)",
        "pipeline_delay": f"SynthEvents | where EnqueuedTime between (datetime({s}) .. datetime({e})) {xq}| extend HubToAdx = (ingestion_time() - EnqueuedTime) / 1s | summarize P95 = percentile(HubToAdx, 95), MaxSec = max(HubToAdx) by T = bin(EnqueuedTime, 1m) | summarize Minutes = count(), MedianMinuteP95 = round(percentile(P95, 50), 1), WorstMinuteP95 = round(max(P95), 1), WorstMax = round(max(MaxSec), 1)",
        "peak_minute": f"SynthEvents | where EventTime between (datetime({s}) .. datetime({e})) | summarize MB = sum(RecordBytes) / 1e6 by bin(EventTime, 1m) | summarize PeakMBps = max(MB) / 60, AvgMBps = avg(MB) / 60",
        "bursts": f"GeneratorLedger | where WindowStart between (datetime({s}) .. datetime({e})) and tostring(column_ifexists('Phase', '')) has 'catch-up' | summarize BurstStart = min(WindowStart), BurstEnd = max(WindowEnd), Generators = dcount(GeneratorId) by Burst = bin(WindowStart, 1h) | project BurstStartWib = BurstStart + 7h, BurstEndWib = BurstEnd + 7h, Generators | order by BurstStartWib asc",
        # Generator retries per minute; evidence() marks each against the minutes in which Event Hubs throttled requests
        "retries": f"GeneratorLedger | where WindowStart >= datetime({s}) and WindowEnd <= datetime({e}) and Retries > 0 | summarize Retries = sum(Retries), Generators = dcount(GeneratorId) by MinuteUtc = bin(WindowStart, 1m), EndMinuteUtc = bin(WindowEnd, 1m) | order by MinuteUtc asc",
    }


def minute_key(value):
    return str(value or "")[:16]


def split_retries(retry_rows, eh_min):
    """Event Hubs counts every request it throttles, so a generator retry is throttling only if Event Hubs throttled
    requests in the same minute. The others are reconnects of idle connections (after a burst pause or at low load)."""
    throttled = {minute_key(r.get("TimeUtc")) for r in eh_min
                 if r.get("Metric") == "ThrottledRequests" and num(r.get("Total")) > 0}
    rows, during, other = [], 0, 0
    for r in retry_rows:
        hit = minute_key(r.get("MinuteUtc")) in throttled or minute_key(r.get("EndMinuteUtc")) in throttled
        n = int(num(r.get("Retries")))
        if hit:
            during += n
        else:
            other += n
        rows.append(dict(r, Kind=RETRY_THROTTLED if hit else RETRY_OTHER))
    return rows, during, other


def event_row(r):
    t0, t1, t2 = parse_time(r.get("EventTime")), parse_time(r.get("EnqueuedTime")), parse_time(r.get("Searchable"))
    return {"identity": r.get("Identity"), "category": r.get("Category"), "result": r.get("ResultType"),
            "error": r.get("ErrorCode"), "t0": iso(t0), "t1": iso(t1), "t2": iso(t2),
            "entraToHub": round((t1 - t0).total_seconds(), 1), "hubToAdx": round((t2 - t1).total_seconds(), 1),
            "total": round((t2 - t0).total_seconds(), 1)}


# ---------------------------------------------------------------------------------------------- shared views
class BaseBackend:
    mock = False
    stopwatch_head_start = 0      # seconds; the mock starts the stopwatch in the past so the preview fills quickly

    def __init__(self):
        self.cache = TTLCache()
        self.modes, self.aliases, self.baseline = load_modes()

    def resolve_mode(self, name):
        """Mode name for a name or an old name (1x -> light); None when unknown."""
        name = self.aliases.get(name, name)
        return name if name in self.modes else None

    # --- composed views used by the pages
    def summary(self):
        return self.cache.get("summary", 20, self._summary)

    def _summary(self):
        delay = first(self.cache.get("delay", 60, lambda: self.kql(Q_DELAY)))
        lat = first(self.cache.get("lat24", 120, lambda: self.kql(Q_LAT24)))
        pipe = first(self.cache.get("pipe15", 20, lambda: self.kql(Q_PIPE15)))
        vol = self.cache.get("volume", 20, lambda: self.kql(Q_VOLUME))
        gb24 = first(self.cache.get("gb24", 300, lambda: self.kql(Q_GB24)))
        comp = self.cache.get("complete", 300, lambda: self.kql(Q_COMPLETE))
        health = self.health()
        rows = [r for r in vol if r.get("T")][:-1]           # drop the minute still being filled
        last_hour = rows[-60:]
        gb_hour = sum(num(r["MB"]) for r in last_hour) / 1000.0
        return {
            "delay": {"events": int(num(delay.get("Events"))), "p50": num(delay.get("P50")), "p95": num(delay.get("P95")),
                      "p99": num(delay.get("P99")), "entraP95": num(delay.get("EntraP95")),
                      "hubP50": num(delay.get("HubP50")), "hubP95": num(delay.get("HubP95"))},
            "latency": {"records": int(num(lat.get("Records"))), "p50": num(lat.get("P50")), "p95": num(lat.get("P95")),
                        "p99": num(lat.get("P99")), "entraP95": num(lat.get("EntraP95")), "hubP95": num(lat.get("HubP95")),
                        "within5": num(lat.get("Within5")), "targetP95": 300},
            "pipeline": {"records": int(num(pipe.get("Records"))), "p50": num(pipe.get("P50")), "p95": num(pipe.get("P95")),
                         "p99": num(pipe.get("P99")), "max": num(pipe.get("MaxSec"))},
            "volume": {"mbpsNow": num(rows[-1]["MB"]) / 60.0 if rows else 0.0, "gbLastHour": gb_hour,
                       "projectedGbDay": gb_hour * 24.0 if len(last_hour) >= 50 else None,
                       "gbLast24h": num(gb24.get("GB"))},
            "completeness": {"expected": int(sum(num(r.get("Expected")) for r in comp)),
                             "missing": int(sum(num(r.get("Missing")) for r in comp)),
                             "duplicates": int(sum(num(r.get("Duplicates")) for r in comp)),
                             "window": "the hour ending 15 minutes ago"},
            "baseline": self.baseline,
            "health": health,
            "updated": iso(utcnow()),
        }

    def charts(self):
        return self.cache.get("charts", 60, lambda: {"delay": self.kql(Q_DELAY_TREND), "volume": self.kql(Q_VOLUME_TREND),
                                                     "pipeline": self.kql(Q_PIPE_TREND), "baseline": self.baseline})

    def stopwatch(self, start):
        return [event_row(r) for r in self.kql(Q_STOPWATCH.format(start=iso(start)))]

    def delay(self, window):
        """Where the time goes: the delay of real Entra records split into Entra's export and the pipeline."""
        if window not in DELAY_WINDOWS:
            raise ValueError("Unknown window")
        return self.cache.get("delay:" + window, 60, lambda: self._delay(window))

    def _delay(self, window):
        lookback, tbin = DELAY_WINDOWS[window]
        base = Q_DLY_BASE.format(lookback=lookback)
        j = first(self.kql("// delay:journey\n" + base + Q_DLY_JOURNEY))
        hist = [0] * 16
        for r in self.kql("// delay:hist\n" + base + Q_DLY_HIST):
            b = int(num(r.get("Bin"), -1))
            if 0 <= b <= 15:
                hist[b] += int(num(r.get("Records")))
        types = [{"category": r.get("Category"), "records": int(num(r.get("Records"))),
                  "entraP50": num(r.get("EntraP50")), "entraP95": num(r.get("EntraP95")),
                  "hubP50": num(r.get("HubP50")), "hubP95": num(r.get("HubP95")),
                  "p50": num(r.get("P50")), "p95": num(r.get("P95")), "p99": num(r.get("P99")),
                  "within5": num(r.get("Within5")), "within5Whole": num(r.get("Within5Whole")),
                  "b5to15": num(r.get("B5to15")), "b15to60": num(r.get("B15to60")), "over60": num(r.get("Over60"))}
                 for r in self.kql("// delay:types\n" + base + Q_DLY_TYPES)]
        trend = {}
        for r in self.kql("// delay:trend\n" + base + Q_DLY_TREND.format(tbin=tbin)):
            trend.setdefault(r.get("Category"), []).append([r.get("T"), num(r.get("P50")), num(r.get("P95")), int(num(r.get("Records")))])
        signin = [{"result": str(r.get("ResultType")), "records": int(num(r.get("Records"))), "p50": num(r.get("P50")),
                   "p95": num(r.get("P95"))} for r in self.cache.get("delay:signin", 300, lambda: self.kql(Q_DLY_SIGNIN))]
        entra_sum, hub_sum = num(j.get("EntraSum")), num(j.get("HubSum"))
        return {
            "window": window, "updated": iso(utcnow()), "targetSec": 300,
            "journey": {"records": int(num(j.get("Records"))),
                        "entraP50": num(j.get("EntraP50")), "entraP95": num(j.get("EntraP95")), "entraP99": num(j.get("EntraP99")),
                        "hubP50": num(j.get("HubP50")), "hubP95": num(j.get("HubP95")), "hubP99": num(j.get("HubP99")),
                        "p50": num(j.get("P50")), "p95": num(j.get("P95")), "p99": num(j.get("P99")),
                        "shareEntra": 100.0 * entra_sum / (entra_sum + hub_sum) if entra_sum + hub_sum > 0 else None,
                        "within5": num(j.get("Within5")), "within5Whole": num(j.get("Within5Whole"))},
            "histogram": hist, "types": types, "trend": trend, "signin": signin,
        }

    def health(self):
        return self.cache.get("health", 20, self._health)

    # --- evidence (same queries and pass marks as ops\60-evidence.ps1)
    def evidence(self, log, job, start, end, excl_from=None, excl_to=None, data_dir="."):
        s, e = iso(start), iso(end)
        excl = ""
        if excl_from and excl_to:
            excl = f"| where not(EventTime between (datetime({iso(excl_from)}) .. datetime({iso(excl_to)}))) "
        folder = os.path.join(data_dir, "evidence", job["id"])
        os.makedirs(folder, exist_ok=True)
        results = {}
        for name, query in evidence_queries(s, e, excl).items():
            log(f"Query {name}")
            results[name] = self.kql(query)
            write_csv(os.path.join(folder, name + ".csv"), results[name])
        log("Azure Monitor metrics of Event Hubs and ADX")
        eh = self.metrics("eh", EH_METRICS, f"{s}/{e}", "PT1H")
        eh_min = self.metrics("eh", [("IncomingBytes", "Total"), ("OutgoingBytes", "Total"), ("ThrottledRequests", "Total")],
                              f"{s}/{e}", "PT1M")
        adx = self.metrics("adx", ADX_METRICS, f"{s}/{e}", "PT1H")
        write_csv(os.path.join(folder, "eventhubs_metrics.csv"), eh)
        write_csv(os.path.join(folder, "eventhubs_metrics_1min.csv"), eh_min)
        write_csv(os.path.join(folder, "adx_metrics.csv"), adx)
        retry_rows, retries_throttled, retries_other = split_retries(results["retries"], eh_min)
        write_csv(os.path.join(folder, "retries.csv"), retry_rows)
        tu = int(num(self.health().get("eh", {}).get("tu"), 0))

        def total(rows, metric, field="Total"):
            return sum(num(r.get(field)) for r in rows if r["Metric"] == metric)

        hours = (end - start).total_seconds() / 3600.0
        target_gb = num(self.baseline.get("referenceGbPerDay"), 413)
        records_gb = sum(num(r.get("GB")) for r in results["volume_by_hour"])
        eh_gb = total(eh, "IncomingBytes") / 1e9
        adx_gb = total(adx, "IngestionVolumeInMB") / 1e9  # reported in bytes despite its name
        ledger_gb = sum(num(r.get("LedgerGB")) for r in results["completeness"])
        missing = int(sum(num(r.get("Missing")) for r in results["completeness"]))
        dups = int(sum(num(r.get("Duplicates")) for r in results["completeness"]))
        retries = int(sum(num(r.get("Retries")) for r in results["completeness"]))
        throttled = total(eh, "ThrottledRequests")
        server_errors = total(eh, "ServerErrors")
        busiest = max([num(r.get("Total")) for r in eh_min if r["Metric"] == "IncomingBytes"] or [0.0]) / 60e6
        cap_pct = 100.0 * busiest * 1e6 / (tu * EH_TU_BYTES_PER_SEC) if tu else 0.0
        util = max([num(r.get("Maximum")) for r in adx if r["Metric"] == "IngestionUtilization"] or [0.0])
        peak = first(results["peak_minute"])
        pipe = first(results["pipeline_delay"])
        allr = next((r for r in results["latency_buckets"] if r.get("Category") == "All log types"), {})
        meters_ok = hours >= 24 and min(records_gb, eh_gb, adx_gb, ledger_gb) >= target_gb
        mark = lambda ok, fail="FAIL": "PASS" if ok else fail  # noqa: E731
        lines = [
            f"Entra-to-SIEM streaming demo - evidence {wib_text(start)} to {wib_text(end)} WIB ({hours:.1f} hours)",
            "",
            f"Volume (decimal GB): records in ADX {records_gb:.1f} | Event Hubs incoming bytes {eh_gb:.1f} | ADX ingestion volume {adx_gb:.1f} | generator ledger {ledger_gb:.1f}",
            f"Rate: average {num(peak.get('AvgMBps')):.2f} MB/s, busiest minute of the synthetic load {num(peak.get('PeakMBps')):.2f} MB/s; "
            f"busiest minute into Event Hubs {busiest:.2f} MB/s = {cap_pct:.0f}% of {tu} throughput units",
            f"Completeness: missing records {missing}, duplicates {dups}; generator retries {retries}",
            f"Generator retries by kind: {retries_other} in minutes without any throttled request at Event Hubs (reconnects of "
            f"idle connections after a burst pause or at low load; not throttling), {retries_throttled} in minutes with throttled requests",
            f"Event Hubs throttled requests: {throttled:.0f}, server errors: {server_errors:.0f}   ADX ingestion utilisation max: {util:.0f}%",
            f"Event Hubs to searchable (synthetic load, per minute): median p95 {num(pipe.get('MedianMinuteP95')):.1f} s, "
            f"worst minute p95 {num(pipe.get('WorstMinuteP95')):.1f} s, slowest record {num(pipe.get('WorstMax')):.1f} s",
            f"Real Entra records, all log types (whole-minute buckets): {num(allr.get('Within5MinPct')):.1f}% within 5 minutes, p95 "
            f"{num(allr.get('EndToEndP95')):.0f} s end to end, of which Entra to Event Hubs p95 {num(allr.get('EntraToHubP95')):.0f} s "
            f"and Event Hubs to ADX p95 {num(allr.get('HubToAdxP95')):.1f} s",
            "",
            "Pass marks:",
            f"  [{mark(meters_ok, 'CHECK')}] At least {target_gb:.0f} GB in 24 hours on every meter (the reference day)",
            f"  [{mark(missing == 0)}] Every sent record received (missing = 0)",
            f"  [{mark(throttled == 0 and retries_throttled == 0)}] No throttling: 0 throttled requests at Event Hubs and no "
            f"generator retry in a minute with throttled requests",
            f"  [{mark(cap_pct <= 70)}] Busiest minute at most 70% of the hub's throughput units",
            f"  [{mark(util < 70)}] ADX ingestion utilisation under 70%",
            f"  [{mark(num(pipe.get('WorstMinuteP95'), 999) <= 60)}] Event Hubs to searchable p95 at most 60 s in every minute, bursts included",
            "  [REPORT] Entra's own export delay (outside the pipeline): see latency_buckets.csv",
            "",
            "Files: latency_real.csv (demo users and canary), latency_buckets.csv (every real record, whole-minute buckets), latency_synth.csv and",
            "pipeline_delay.csv (Event Hubs to ADX under load), bursts.csv, retries.csv (generator retries per minute by kind),",
            "eventhubs_metrics_1min.csv (throttling per minute).",
        ]
        if excl:
            lines.append(f"Delay figures leave out {wib_text(excl_from)} to {wib_text(excl_to)} WIB (outage test).")
        with open(os.path.join(folder, "summary.txt"), "w", encoding="utf-8") as f:
            f.write("\n".join(lines) + "\n")
        zip_path = os.path.join(data_dir, "evidence", f"evidence-{start.astimezone(WIB):%Y%m%d-%H%M}-{job['id']}.zip")
        with zipfile.ZipFile(zip_path, "w", zipfile.ZIP_DEFLATED) as z:
            for name in sorted(os.listdir(folder)):
                z.write(os.path.join(folder, name), name)
        log("Evidence ready: " + os.path.basename(zip_path))
        return {"summary": lines, "zip": os.path.basename(zip_path)}

    # --- outage test (same steps as ops\50-outage-drill.ps1)
    time_scale = 1.0     # the mock backend shortens the waits

    def outage_test(self, log, job, minutes, poll=30, lag_poll=60):
        log(f"Stopping ADX for {minutes} minutes; the generator keeps sending and Event Hubs keeps every event.")
        t0 = utcnow()
        self.adx_power("stop")
        self.wait_adx("Stopped", log, poll)
        log("ADX stopped.")
        wait = minutes * 60 * self.time_scale
        remaining = wait - (utcnow() - t0).total_seconds()
        while remaining > 0:
            time.sleep(min(remaining, 60 * self.time_scale))
            remaining = wait - (utcnow() - t0).total_seconds()
            if remaining > 0:
                log(f"Outage running, {remaining / 60 / self.time_scale:.0f} minutes left.")
        log("Starting ADX again.")
        self.adx_power("start")
        self.wait_adx("Running", log, poll)
        t1 = utcnow()
        log("ADX running. Watching the backlog until data is current again (lag under 2 minutes).")
        while True:
            time.sleep(lag_poll)
            lag = num(first(self.kql(Q_LAG)).get("LagMin"), 999.0)
            log(f"Newest synthetic event in ADX is {lag:.1f} minutes old.")
            if lag <= 2:
                break
        t2 = utcnow()
        catch_up = (t2 - t1).total_seconds() / 60.0
        log(f"Backlog cleared {catch_up:.1f} minutes after ADX was running again.")
        self.cache.clear()
        return {"outageFromWib": wib_text(t0), "outageToWib": wib_text(t1), "catchUpMinutes": round(catch_up, 1),
                "excludeFromWib": wib_text(t0), "excludeToWib": wib_text(t2 + timedelta(minutes=5))}

    def wait_adx(self, want, log, poll, timeout=3600):
        start = time.time()
        while time.time() - start < timeout:
            state = self.adx_state()
            if state == want:
                return
            time.sleep(poll)
        raise RuntimeError(f"ADX did not reach state {want} within {timeout // 60} minutes")


def write_csv(path, rows):
    cols = []
    for r in rows:
        for k in r:
            if k not in cols:
                cols.append(k)
    with open(path, "w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=cols or ["empty"])
        w.writeheader()
        for r in rows:
            w.writerow(r)


# ---------------------------------------------------------------------------------------------- Azure
class AzureBackend(BaseBackend):
    def __init__(self):
        super().__init__()
        from azure.identity import DefaultAzureCredential
        self.cred = DefaultAzureCredential(exclude_interactive_browser_credential=True)
        self._tokens, self._tlock = {}, threading.Lock()
        sub, rg = env("DEMO_SUBSCRIPTION_ID"), env("DEMO_RESOURCE_GROUP", "rg-entra-siem-demo")
        base = f"/subscriptions/{sub}/resourceGroups/{rg}/providers"
        self.ns, self.hub, self.cg = env("DEMO_EH_NAMESPACE"), env("DEMO_EH_NAME", "entra-logs"), env("DEMO_EH_CONSUMER_GROUP", "viewer")
        self.adx_uri, self.db = env("DEMO_ADX_URI").rstrip("/"), env("DEMO_ADX_DATABASE", "entra_siem")
        self.ids = {"gen": f"{base}/Microsoft.App/containerApps/{env('DEMO_GENERATOR_APP', 'ca-esd-generator')}",
                    "canary": f"{base}/Microsoft.App/jobs/{env('DEMO_CANARY_JOB', 'caj-esd-canary')}",
                    "adx": f"{base}/Microsoft.Kusto/clusters/{env('DEMO_ADX_NAME')}",
                    "eh": f"{base}/Microsoft.EventHub/namespaces/{self.ns}"}

    # --- plumbing
    def _token(self, scope):
        with self._tlock:
            tok = self._tokens.get(scope)
            if tok and tok.expires_on - 300 > time.time():
                return tok.token
        tok = self.cred.get_token(scope)
        with self._tlock:
            self._tokens[scope] = tok
        return tok.token

    def _http(self, method, url, scope, body=None, timeout=60):
        data = json.dumps(body).encode("utf-8") if body is not None else None
        req = urllib.request.Request(url, data=data, method=method, headers={
            "Authorization": "Bearer " + self._token(scope), "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                raw = resp.read()
                return json.loads(raw) if raw else {}
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode("utf-8", "replace")[:400]
            raise RuntimeError(f"{method} {url.split('?')[0]} returned HTTP {exc.code}: {detail}") from None

    def arm(self, method, key, api, body=None, suffix=""):
        return self._http(method, f"{ARM}{self.ids[key]}{suffix}?api-version={api}", ARM + "/.default", body)

    def kql(self, query):
        body = self._http("POST", f"{self.adx_uri}/v1/rest/query", self.adx_uri + "/.default",
                          {"db": self.db, "csl": query}, timeout=120)
        table = body["Tables"][0]
        cols = [c["ColumnName"] for c in table["Columns"]]
        return [dict(zip(cols, row)) for row in table["Rows"]]

    def metrics(self, key, specs, timespan, interval):
        out = []
        for name, agg in specs:
            q = urllib.parse.urlencode({"metricnames": name, "timespan": timespan, "interval": interval,
                                        "aggregation": agg, "api-version": API["metrics"]})
            try:
                body = self._http("GET", f"{ARM}{self.ids[key]}/providers/microsoft.insights/metrics?{q}", ARM + "/.default")
            except RuntimeError:
                continue
            for m in body.get("value", []):
                for ts in m.get("timeseries", []):
                    for d in ts.get("data", []):
                        out.append({"Metric": m["name"]["value"], "TimeUtc": d.get("timeStamp"), "Total": d.get("total"),
                                    "Average": d.get("average"), "Maximum": d.get("maximum")})
        return out

    # --- status
    def live_mode(self):
        return gen_env(self.arm("GET", "gen", API["app"])).get("LOAD_MODE", "?")

    def adx_state(self):
        return self.arm("GET", "adx", API["adx"]).get("properties", {}).get("state")

    def adx_power(self, action):
        self.arm("POST", "adx", API["adx"], suffix="/" + action)

    def _health(self):
        adx, eh, app = self.arm("GET", "adx", API["adx"]), self.arm("GET", "eh", API["eh"]), self.arm("GET", "gen", API["app"])
        runs = self.arm("GET", "canary", API["app"], suffix="/executions").get("value", [])
        runs = sorted(runs, key=lambda r: r.get("properties", {}).get("startTime") or "", reverse=True)[:5]
        ledger = first(self.kql(Q_LEDGER))
        phase = first(self.kql(Q_PHASE)).get("Phase") or ""
        end = utcnow()
        span = f"{iso(end - timedelta(minutes=15))}/{iso(end)}"
        ehm = self.metrics("eh", [("IncomingBytes", "Total"), ("ThrottledRequests", "Total")], span, "PT1M")
        adxm = self.metrics("adx", [("IngestionUtilization", "Average")], span, "PT5M")
        incoming = [r for r in ehm if r["Metric"] == "IncomingBytes"]
        last5 = incoming[-6:-1]
        busiest = max([num(r.get("Total")) for r in incoming[:-1]] or [0.0]) / 60.0
        tu = eh.get("sku", {}).get("capacity") or 0
        genv = gen_env(app)
        mode = genv.get("LOAD_MODE", "?")
        return {
            "mode": self.resolve_mode(mode) or mode,
            "adx": {"state": adx.get("properties", {}).get("state"), "nodes": adx.get("sku", {}).get("capacity"),
                    "sku": adx.get("sku", {}).get("name"),
                    "utilization": max([num(r.get("Average")) for r in adxm] or [0.0])},
            "eh": {"tu": tu, "maxTu": eh.get("properties", {}).get("maximumThroughputUnits"),
                   "localAuthDisabled": eh.get("properties", {}).get("disableLocalAuth"),
                   "mbpsIn": (sum(num(r.get("Total")) for r in last5) / max(len(last5), 1)) / 60e6,
                   "capacityPct": 100.0 * busiest / (tu * EH_TU_BYTES_PER_SEC) if tu else 0.0,
                   "throttled15m": sum(num(r.get("Total")) for r in ehm if r["Metric"] == "ThrottledRequests")},
            "generator": {"dailyGb": num(genv.get("DAILY_GB")), "shape": genv.get("SHAPE"), "replicas": int(num(genv.get("REPLICAS"), 1)),
                          "burstEveryMin": int(num(genv.get("BURST_EVERY_MIN"), 0)), "phase": phase,
                          "achievedMBps": num(ledger.get("AchievedMBps")), "targetMBps": num(ledger.get("TargetMBps")),
                          "retries5m": int(num(ledger.get("Retries"))), "errors5m": int(num(ledger.get("Errors")))},
            "canary": [{"start": r.get("properties", {}).get("startTime"), "status": r.get("properties", {}).get("status")} for r in runs],
            "freshness": self.kql(Q_FRESH),
            "updated": iso(end),
        }

    # --- load modes: targeted updates instead of a full redeployment
    def set_mode(self, log, job, name):
        name = self.resolve_mode(name)
        target = self.modes[name]
        ns = self.arm("GET", "eh", API["eh"])
        cluster = self.arm("GET", "adx", API["adx"])
        eh_up = target["ehBaseTu"] >= (ns.get("sku", {}).get("capacity") or 0)
        adx_up = target["adxNodes"] >= (cluster.get("sku", {}).get("capacity") or 0)
        burst = target.get("burst")
        log(f"Switching to {name} ({target['label']}): {target['dailyGb']} GB/day ({target['shape']}"
            f"{', catch-up burst every %s min' % burst['everyMin'] if burst else ''}), {target['replicas']} generator replica(s), "
            f"ADX {target['adxNodes']} nodes, Event Hubs {target['ehBaseTu']} TU (auto-inflate to {target['ehMaxTu']}).")
        # More capacity first, then the generator, then less capacity, so the load never outgrows the hub or ADX.
        steps = [s for up, s in ((eh_up, self._set_eh), (adx_up, self._set_adx)) if up] + [self._set_generator]
        steps += [s for up, s in ((adx_up, self._set_adx), (eh_up, self._set_eh)) if not up]
        for step in steps:
            step(target, log)
        self.cache.clear()
        log(f"Mode {name} is active.")
        return {"mode": name}

    def _set_eh(self, target, log):
        ns = self.arm("GET", "eh", API["eh"])
        have, want = ns.get("sku", {}).get("capacity"), target["ehBaseTu"]
        have_max, want_max = ns.get("properties", {}).get("maximumThroughputUnits"), target.get("ehMaxTu", 10)
        if have == want and have_max == want_max:
            log(f"Event Hubs already at {want} throughput units (auto-inflate to {want_max}).")
            return
        log(f"Event Hubs: {have} -> {want} throughput units, auto-inflate ceiling {have_max} -> {want_max}.")
        self.arm("PATCH", "eh", API["eh"], {"sku": {"name": "Standard", "tier": "Standard", "capacity": want},
                                           "properties": {"isAutoInflateEnabled": True, "maximumThroughputUnits": want_max}})
        for _ in range(60):
            ns = self.arm("GET", "eh", API["eh"])
            if (ns.get("properties", {}).get("provisioningState") == "Succeeded" and ns.get("sku", {}).get("capacity") == want
                    and ns.get("properties", {}).get("maximumThroughputUnits") == want_max):
                log("Event Hubs updated.")
                return
            time.sleep(10)
        raise RuntimeError("Event Hubs did not finish updating within 10 minutes")

    def _set_adx(self, target, log):
        cluster = self.arm("GET", "adx", API["adx"])
        sku, state = cluster.get("sku", {}), cluster.get("properties", {}).get("state")
        if state != "Running":
            raise RuntimeError(f"ADX is {state}; it must be Running to change its size")
        if sku.get("capacity") == target["adxNodes"]:
            log(f"ADX already has {target['adxNodes']} nodes.")
            return
        log(f"ADX: {sku.get('capacity')} -> {target['adxNodes']} nodes. This takes 10-20 minutes; ingestion continues.")
        self.arm("PATCH", "adx", API["adx"], {"sku": {"name": sku["name"], "tier": sku.get("tier", "Standard"),
                                                     "capacity": target["adxNodes"]}})
        start = time.time()
        while time.time() - start < 2700:
            time.sleep(30)
            cluster = self.arm("GET", "adx", API["adx"])
            props = cluster.get("properties", {})
            if (props.get("state") == "Running" and props.get("provisioningState") == "Succeeded"
                    and cluster.get("sku", {}).get("capacity") == target["adxNodes"]):
                log(f"ADX has {target['adxNodes']} nodes.")
                return
            if int(time.time() - start) % 180 < 30:
                log(f"ADX still updating ({props.get('state')}, {int((time.time() - start) / 60)} min).")
        raise RuntimeError("ADX did not finish scaling within 45 minutes")

    def _set_generator(self, target, log):
        app = self.arm("GET", "gen", API["app"])
        template = app["properties"]["template"]
        container = template["containers"][0]
        burst = target.get("burst") or {}
        values = {"DAILY_GB": str(target["dailyGb"]), "SHAPE": target["shape"], "REPLICAS": str(target["replicas"]),
                  "LOAD_MODE": target["name"], "THREADS": str(target.get("threads", 4)),
                  "MESSAGE_BYTES": str(int(target.get("eventKb", 240) * 1000)), "PROFILE": PROFILE_TEXT,
                  "BURST_EVERY_MIN": str(burst.get("everyMin", 0)), "BURST_OFFSET_MIN": str(burst.get("offsetMin", 20)),
                  "BURST_PAUSE_SEC": str(burst.get("pauseSec", 180)), "BURST_FACTOR": str(burst.get("factor", 2.0))}
        for item in container.get("env", []):
            if item["name"] in values:
                item["value"] = values.pop(item["name"])
        container["env"] = container.get("env", []) + [{"name": k, "value": v} for k, v in values.items()]
        container["resources"] = {"cpu": float(target["cpu"]), "memory": target["memory"]}
        template["scale"] = dict(template.get("scale") or {}, minReplicas=target["replicas"], maxReplicas=target["replicas"])
        log(f"Generator: {target['replicas']} replica(s) of {target['cpu']} vCPU, {target['dailyGb']} GB/day.")
        self.arm("PATCH", "gen", API["app"], {"properties": {"template": template}})
        for _ in range(60):
            time.sleep(10)
            props = self.arm("GET", "gen", API["app"]).get("properties", {})
            if props.get("provisioningState") == "Succeeded" and props.get("latestReadyRevisionName") == props.get("latestRevisionName"):
                log(f"Generator running revision {props.get('latestRevisionName')}.")
                return
        raise RuntimeError("The generator did not become ready within 10 minutes")

    # --- inside the hub
    def peek_hub(self, count=20, partitions=10, seconds=15):
        """The newest events in the hub. Reads the last event of every partition through the namespace's Kafka endpoint
        (one connection, port 9093) and falls back to AMQP over WebSockets (consumer group viewer, port 443), which needs
        one connection per partition and is much slower on a 1-vCPU plan. Raises with the reason when nothing can be read."""
        try:
            return self._peek_hub_kafka(count, min(seconds, 8))
        except Exception as exc:  # any Kafka problem: use AMQP instead
            kafka_error = f"{type(exc).__name__}: {exc}"
            print(f"inside the hub: Kafka read failed, using AMQP: {kafka_error}", flush=True)
        try:
            events = asyncio.run(asyncio.wait_for(self._peek_hub(count, partitions, seconds), seconds + 30))
        except asyncio.TimeoutError:
            raise RuntimeError(f"Reading the hub took longer than {seconds + 30} seconds.") from None
        self.peek_timing["kafka_error"] = kafka_error
        return events

    def _peek_hub_kafka(self, count, seconds):
        from confluent_kafka import Consumer, TopicPartition
        scope = f"https://{self.ns}.servicebus.windows.net/.default"

        def oauth_cb(_config):
            tok = self.cred.get_token(scope)
            return tok.token, tok.expires_on

        conf = {"bootstrap.servers": f"{self.ns}.servicebus.windows.net:9093", "security.protocol": "SASL_SSL",
                "sasl.mechanism": "OAUTHBEARER", "oauth_cb": oauth_cb, "group.id": "esd-control-peek",
                "enable.auto.commit": False, "enable.auto.offset.store": False, "auto.offset.reset": "latest",
                "socket.timeout.ms": 10000, "fetch.wait.max.ms": 200, "log_level": 0}
        try:
            import certifi
            conf["ssl.ca.location"] = certifi.where()
        except ImportError:
            pass
        t0 = time.monotonic()
        timing = self.peek_timing = {"via": "kafka"}
        consumer = Consumer(conf)
        latest, errors = {}, []
        try:
            consumer.poll(0)  # serves the OAuth token callback before the first request
            topic = consumer.list_topics(self.hub, timeout=5).topics.get(self.hub)
            if topic is None or topic.error:
                raise RuntimeError(f"event hub {self.hub}: {topic.error if topic else 'not found'}")
            timing["metadata"] = round(time.monotonic() - t0, 2)
            # Timestamp -1 asks for each partition's end offset (Kafka ListOffsets), all partitions in one request.
            ends = consumer.offsets_for_times([TopicPartition(self.hub, p, -1) for p in sorted(topic.partitions)], timeout=10)
            assign = [TopicPartition(self.hub, tp.partition, tp.offset - 1) for tp in ends if tp.offset > 0]
            timing["offsets"] = round(time.monotonic() - t0, 2)
            consumer.assign(assign)
            deadline = time.monotonic() + seconds
            while time.monotonic() < deadline and len(latest) < len(assign):
                for msg in consumer.consume(num_messages=100, timeout=0.5):
                    if msg.error():
                        errors.append(str(msg.error()))
                    else:
                        latest[msg.partition()] = describe_event(str(msg.partition()), KafkaEvent(msg))
            timing["events"] = round(time.monotonic() - t0, 2)
        finally:
            consumer.close()
            timing["closed"] = round(time.monotonic() - t0, 2)
        if not latest:
            raise RuntimeError(errors[0] if errors else "no events read")
        return sorted(latest.values(), key=lambda e: e["enqueued"], reverse=True)[:count]

    async def _peek_hub(self, count, partitions, seconds):
        from azure.eventhub import TransportType
        from azure.eventhub.aio import EventHubConsumerClient
        client = EventHubConsumerClient(fully_qualified_namespace=f"{self.ns}.servicebus.windows.net",
                                        eventhub_name=self.hub, consumer_group=self.cg, credential=AsyncCredential(self.cred),
                                        transport_type=TransportType.AmqpOverWebsocket)
        per_partition = math.ceil(count / partitions)
        got, errors, tasks, need = {}, [], [], {}

        async def on_event(partition_context, event):
            if event is not None:
                events = got.setdefault(partition_context.partition_id, [])
                if len(events) < need.get(partition_context.partition_id, 0):
                    events.append(describe_event(partition_context.partition_id, event))

        async def on_error(partition_context, error):
            errors.append(f"partition {getattr(partition_context, 'partition_id', '?')}: {error}")

        t0 = time.monotonic()
        timing = self.peek_timing = {}
        try:
            pids = await client.get_partition_ids()
            timing["ids"] = round(time.monotonic() - t0, 2)
            props = [p for p in await asyncio.gather(*(client.get_partition_properties(p) for p in pids)) if not p["is_empty"]]
            timing["properties"] = round(time.monotonic() - t0, 2)
            props.sort(key=lambda p: p["last_enqueued_time_utc"], reverse=True)
            for p in props[:partitions]:
                first = max(p["beginning_sequence_number"], p["last_enqueued_sequence_number"] - per_partition + 1)
                need[p["id"]] = p["last_enqueued_sequence_number"] - first + 1
                tasks.append(asyncio.create_task(client.receive(
                    on_event=on_event, on_error=on_error, partition_id=p["id"], starting_position=first,
                    starting_position_inclusive=True, max_wait_time=2, prefetch=per_partition)))
            deadline = time.monotonic() + seconds
            while time.monotonic() < deadline and any(len(got.get(pid, [])) < n for pid, n in need.items()):
                await asyncio.sleep(0.2)
            timing["events"] = round(time.monotonic() - t0, 2)
        finally:
            # Cancel the receivers first: after close() each one would still sleep out its 30 s load-balancing interval.
            for task in tasks:
                task.cancel()
            if tasks:
                await asyncio.gather(*tasks, return_exceptions=True)
            timing["stopped"] = round(time.monotonic() - t0, 2)
            await client.close()
            timing["closed"] = round(time.monotonic() - t0, 2)
        events = sorted((e for evs in got.values() for e in evs), key=lambda e: e["enqueued"], reverse=True)[:count]
        if errors:
            print("inside the hub: " + "; ".join(errors[:3]), flush=True)
        if not events and errors:
            raise RuntimeError("Could not read the hub: " + errors[0])
        return events


class KafkaEvent:
    """An event read through the Kafka endpoint, shaped like azure.eventhub.EventData for describe_event."""

    def __init__(self, msg):
        self.properties = {k: amqp_text(v) for k, v in (msg.headers() or [])}
        self._body = msg.value() or b""
        self.enqueued_time = datetime.fromtimestamp(msg.timestamp()[1] / 1000, UTC)

    def body_as_str(self, encoding="UTF-8"):
        return self._body.decode(encoding, "replace")


def amqp_text(value):
    """Kafka consumers see the AMQP encoding of properties set by AMQP or HTTPS senders (str8 0xA1, str32 0xB1)."""
    if not value:
        return ""
    if value[0] == 0xA1 and len(value) >= 2:
        return value[2:2 + value[1]].decode("utf-8", "replace")
    if value[0] == 0xB1 and len(value) >= 5:
        return value[5:5 + int.from_bytes(value[1:5], "big")].decode("utf-8", "replace")
    return value.decode("utf-8", "replace")


class AsyncCredential:
    """Lets the async Event Hubs client use the app's synchronous Azure credential."""

    def __init__(self, cred):
        self._cred = cred

    async def get_token(self, *scopes, **kwargs):
        return await asyncio.to_thread(self._cred.get_token, *scopes, **kwargs)

    async def close(self):
        pass

    async def __aenter__(self):
        return self

    async def __aexit__(self, *args):
        pass


def describe_event(partition, event):
    """Summary of one Event Hubs event. Shows no identities or IP addresses."""
    props = {}
    for k, v in (event.properties or {}).items():
        props[k.decode() if isinstance(k, bytes) else str(k)] = v.decode() if isinstance(v, bytes) else v
    body = event.body_as_str(encoding="UTF-8")
    table = props.get("Table")
    kind = {"SynthRaw": "synthetic", "GeneratorLedger": "generator ledger"}.get(table, "real Entra")
    records, head = 0, {}
    try:
        doc = json.loads(body)
        recs = doc.get("records", []) if isinstance(doc, dict) else []
        records = len(recs)
        r0 = recs[0] if recs else {}
        head = {"category": r0.get("category"), "operation": r0.get("operationName"), "result": r0.get("resultType")}
    except ValueError:
        pass
    return {"enqueued": iso(event.enqueued_time), "partition": partition, "kind": kind,
            "bytes": len(body.encode("utf-8")), "records": records, "first": head}


# ---------------------------------------------------------------------------------------------- mock (local preview)
# "Where the time goes" sample data: aggregates of the real Entra records measured in this demo's tenant on 25 Nov 2026
# (records per minute of delay, 0..15+; per log type: records, Entra p50/p95, end-to-end p99, % within 5 min exact and
# counted in whole minutes, % in 5-15, 15-60 and over 60 min). No identities.
MOCK_DELAY_HIST = [0, 67, 1700, 4754, 4382, 1797, 517, 353, 286, 200, 134, 120, 68, 66, 56, 150]
MOCK_DELAY_TYPES = [
    ("MicrosoftServicePrincipalSignInLogs", 6195, 231, 444, 822, 84.8, 92.7, 14.8, 0.5, 0.0),
    ("ManagedIdentitySignInLogs", 3189, 235, 505, 854, 82.3, 91.6, 17.0, 0.7, 0.0),
    ("MicrosoftGraphActivityLogs", 1889, 338, 743, 1340, 34.6, 54.4, 61.6, 3.9, 0.0),
    ("NonInteractiveUserSignInLogs", 1729, 265, 506, 850, 71.0, 90.1, 28.2, 0.8, 0.0),
    ("ServicePrincipalSignInLogs", 1563, 266, 504, 808, 69.2, 88.6, 30.2, 0.6, 0.0),
    ("SignInLogs", 32, 246, 2379, 2462, 75.0, 81.2, 12.5, 12.5, 0.0),
    ("AzureADGraphActivityLogs", 27, 195, 252, 283, 100.0, 100.0, 0.0, 0.0, 0.0),
    ("AuditLogs", 26, 365, 541, 542, 46.2, 46.2, 53.8, 0.0, 0.0),
]
MOCK_SIGNIN = [("0", 77, 250.3, 577.9), ("50203", 4, 2379.3, 2505.3), ("50074", 3, 1794.1, 1905.5), ("50055", 2, 2499.4, 2575.9),
               ("50199", 2, 130.7, 1751.2), ("50126", 1, 147.1, 147.1), ("50140", 1, 275.7, 275.7)]


class MockBackend(BaseBackend):
    """Sample data with the same shapes as AzureBackend, for local previews and screenshots. The delay figures of real
    Entra events are the ones measured in this demo's tenant on 22-25 Nov 2026."""
    mock = True
    stopwatch_head_start = 280

    def __init__(self):
        super().__init__()
        mode = self.resolve_mode(env("DEMO_MOCK_MODE", "real")) or "real"
        m = self.modes[mode]
        self.state = {"mode": mode, "adxNodes": m["adxNodes"], "ehTu": m["ehBaseTu"], "ehMaxTu": m.get("ehMaxTu", 10),
                      "adxState": "Running"}
        self.speed = float(env("DEMO_MOCK_SPEED", "60"))   # how much faster than real time the mock jobs run
        self.time_scale = 1.0 / self.speed
        random.seed(7)

    def _phase(self, when):
        burst = self.modes[self.state["mode"]].get("burst")
        if not burst:
            return "normal"
        t = (when.timestamp() - burst["offsetMin"] * 60) % (burst["everyMin"] * 60)
        catch_up = burst["pauseSec"] / (burst["factor"] - 1.0)
        return "pause" if t < burst["pauseSec"] else "catch-up" if t < burst["pauseSec"] + catch_up else "normal"

    def _rate(self, when, with_bursts=True):
        m = self.modes[self.state["mode"]]
        f = profile_factor(when) if m["shape"] == "profile" else 1.0
        rate = m["dailyGb"] * 1e9 / 86400 / 1e6 * f
        phase = self._phase(when) if with_bursts else "normal"
        return 0.0 if phase == "pause" else rate * m["burst"]["factor"] if phase == "catch-up" else rate

    def _minute_rate(self, t):
        return sum(self._rate(t + timedelta(seconds=s)) for s in range(0, 60, 5)) / 12.0

    def kql(self, query):
        now = utcnow()
        if query.startswith("// delay:"):
            return self._delay_rows(query, now)
        if query.startswith('EntraEvents\n| where EnqueuedTime > ago(7d) and Category == "SignInLogs"'):
            return [{"ResultType": r, "Records": n, "P50": p50, "P95": p95} for r, n, p50, p95 in MOCK_SIGNIN]
        if query.startswith("VolumeByMinute(70m)"):
            return [{"T": iso(now - timedelta(minutes=i)), "MB": (self._minute_rate(now - timedelta(minutes=i)) * random.uniform(0.98, 1.02) + 0.001) * 60}
                    for i in range(70, -1, -1)]
        if query.startswith("union (SynthEvents | where EnqueuedTime > ago(24h)"):
            return [{"GB": 437.2}]
        if query.startswith("Completeness(ago("):
            return [{"GenId": g, "Expected": 84112, "Unique": 84112, "Missing": 0, "Duplicates": 0}
                    for g in ("3fa1c2d9", "8be07a41", "51d0c3e2", "a7f29b10", "c02e44d8", "e91b7f35", "0d6a2c47", "6b3e9f81")]
        if query.startswith("DemoEvents(1d)"):
            return [{"Events": 1436, "P50": 252.4, "P95": 601.9, "P99": 868.2, "EntraP95": 600.8, "HubP50": 0.7, "HubP95": 0.8}]
        if query.startswith("EntraEvents\n| where EnqueuedTime > ago(1d)\n| extend Searchable"):
            return [{"Records": 11842, "P50": 246.0, "P95": 597.0, "P99": 930.0, "EntraP95": 596.0, "HubP95": 0.8, "Within5": 74.9}]
        if query.startswith("SynthEvents\n| where EnqueuedTime > ago(15m)"):
            return [{"Records": 1243377, "P50": 15.4, "P95": 24.6, "P99": 29.3, "MaxSec": 38.7}]
        if query.startswith("SynthEvents\n| where EnqueuedTime > ago(2h)"):
            out = []
            for i in range(120, 0, -1):
                t = now - timedelta(minutes=i)
                busy = self._phase(t) == "catch-up"
                p95 = (34.0 if busy else 23.0) + random.uniform(-3, 4)
                out.append({"T": iso(t), "P95": p95, "MaxSec": p95 + random.uniform(3, 9)})
            return out
        if query.startswith("GeneratorLedger\n| where WindowEnd > ago(2m)"):
            return [{"Phase": self._phase(now)}]
        if query.startswith("DemoEvents(3d)"):
            out = []
            for i in range(144, 0, -1):
                t = now - timedelta(minutes=30 * i)
                p50 = 250 + 20 * math.sin(i / 7.0) + random.uniform(-12, 12)
                out.append({"T": iso(t), "P50": p50, "P95": p50 + 330 + random.uniform(-40, 60), "Events": 30})
            return out
        if query.startswith("VolumeByMinute(2h)"):
            out = []
            for i in range(120, 0, -1):
                t = now - timedelta(minutes=i)
                out.append({"T": iso(t), "Kind": "synthetic", "MBps": self._minute_rate(t) * random.uniform(0.98, 1.02)})
                out.append({"T": iso(t), "Kind": "real", "MBps": 0.0004 * random.uniform(0.5, 1.5)})
            return out
        if query.startswith("union\n    (EntraEvents"):
            rows = [("Synthetic load", 0.2), ("Generator ledger", 0.2), ("Entra: MicrosoftServicePrincipalSignInLogs", 0.4),
                    ("Entra: ManagedIdentitySignInLogs", 1.1), ("Entra: ServicePrincipalSignInLogs", 1.6),
                    ("Entra: NonInteractiveUserSignInLogs", 2.3), ("Entra: MicrosoftGraphActivityLogs", 3.9),
                    ("Entra: AuditLogs", 41.0), ("Entra: SignInLogs", 52.3)]
            return [{"Source": s, "Last": iso(now - timedelta(minutes=m)), "MinutesAgo": m} for s, m in rows]
        if query.startswith("GeneratorLedger | where WindowStart >= datetime("):
            return []  # evidence 'retries': the sample generator never retries
        if query.startswith("GeneratorLedger"):
            rate = self._rate(now, with_bursts=False)
            return [{"AchievedMBps": rate * 0.998, "TargetMBps": rate, "Retries": 0, "Errors": 0,
                     "Replicas": self.modes[self.state["mode"]]["replicas"]}]
        if query.startswith("EntraEvents\n| where EnqueuedTime > datetime("):
            start = parse_time(query.split("datetime(", 1)[1].split(")", 1)[0])
            plan = [("staff01", "50126", "50126", 8, 252.6, 0.8), ("staff01", "50126", "50126", 31, 229.8, 0.7),
                    ("manager01", "50074", "50074", 58, 247.5, 0.8), ("manager01", "0", "0", 66, 239.6, 0.7)]
            rows = []
            for user, result, err, at, e2h, h2a in plan:
                t0 = start + timedelta(seconds=at)
                if t0 + timedelta(seconds=e2h + h2a) <= now:
                    rows.append({"EventTime": iso(t0), "EnqueuedTime": iso(t0 + timedelta(seconds=e2h)),
                                 "Searchable": iso(t0 + timedelta(seconds=e2h + h2a)),
                                 "Identity": f"{user}@{env('DEMO_TENANT_DOMAIN', 'contoso.onmicrosoft.com')}",
                                 "Category": "SignInLogs", "ResultType": result, "ErrorCode": err})
            return rows
        if query.startswith("SynthEvents | where EnqueuedTime > ago(3h)"):
            return [{"LagMin": 1.2}]
        # evidence queries (most specific first)
        if query.startswith("let rows = EntraEvents"):
            return [{"Category": c, "Records": n, "EndToEndP50": p50, "EndToEndP95": p95, "EndToEndP99": p99, "EntraToHubP95": p95 - 1,
                     "HubToAdxP95": 0.8, "Within5MinPct": w5, "Min5to15Pct": round(100 - w5 - 1.1, 1), "Min15to60Pct": 1.1, "Over60MinPct": 0.0}
                    for c, n, p50, p95, p99, w5 in [("All log types", 35211, 246, 597, 930, 74.9),
                                                    ("MicrosoftServicePrincipalSignInLogs", 15804, 230, 547, 857, 83.1),
                                                    ("ManagedIdentitySignInLogs", 8055, 236, 605, 870, 80.1),
                                                    ("ServicePrincipalSignInLogs", 4010, 265, 599, 869, 69.4),
                                                    ("MicrosoftGraphActivityLogs", 3591, 338, 712, 1301, 37.1),
                                                    ("NonInteractiveUserSignInLogs", 3556, 265, 568, 941, 70.8)]]
        if "MedianMinuteP95" in query:
            return [{"Minutes": 1440, "MedianMinuteP95": 23.4, "WorstMinuteP95": 41.7, "WorstMax": 52.9}]
        if "BurstStartWib" in query:
            day = now.replace(hour=11, minute=0, second=0, microsecond=0) - timedelta(days=1)
            return [{"BurstStartWib": iso(day + timedelta(hours=h, minutes=27)), "BurstEndWib": iso(day + timedelta(hours=h, minutes=26)),
                     "Generators": 8} for h in range(24)]
        if "volume_by_hour" in query or "HourWib" in query:
            day = now.replace(minute=0, second=0, microsecond=0)
            return [{"HourWib": iso(day - timedelta(hours=h) + timedelta(hours=7)),
                     "GB": self._rate(day - timedelta(hours=h), with_bursts=False) * 3.6,
                     "MBps": self._rate(day - timedelta(hours=h), with_bursts=False)} for h in range(24, 0, -1)]
        if "PeakMBps" in query:
            return [{"PeakMBps": 21.62, "AvgMBps": 5.05}]
        if "EntraToHub_p95" in query:
            return [{"Category": "ServicePrincipalSignInLogs", "Events": 1431, "p50": 252.1, "p95": 601.0, "p99": 868.9,
                     "Max": 1411.0, "EntraToHub_p95": 600.2, "HubToAdx_p95": 0.8}]
        if "HubToAdx = (ingestion_time()" in query:
            return [{"Records": 81253309, "p50": 15.2, "p95": 24.8, "p99": 31.5}]
        if query.startswith("Completeness(datetime("):
            return [{"GenId": g, "Expected": 10156663, "Unique": 10156663, "Missing": 0, "Duplicates": 0, "LedgerGB": 54.3, "Retries": 0}
                    for g in ("3fa1c2d9", "8be07a41", "51d0c3e2", "a7f29b10", "c02e44d8", "e91b7f35", "0d6a2c47", "6b3e9f81")]
        return []

    def _delay_rows(self, query, now):
        f = 1 / 24.0 if "ago(1h)" in query else 3.0 if "ago(3d)" in query else 1.0
        kind = query.split("\n", 1)[0][len("// delay:"):]
        if kind == "journey":
            n = int(sum(MOCK_DELAY_HIST) * f)
            return [{"Records": n, "EntraP50": 247.7, "EntraP95": 553.2, "EntraP99": 901.2, "HubP50": 0.67, "HubP95": 0.79,
                     "HubP99": 0.81, "P50": 248.3, "P95": 553.6, "P99": 901.2, "EntraSum": n * 287.0, "HubSum": n * 0.67,
                     "Within5": 74.4, "Within5Whole": 86.7}]
        if kind == "hist":
            return [{"Bin": b, "Records": max(1, int(c * f))} for b, c in enumerate(MOCK_DELAY_HIST) if c]
        if kind == "types":
            return [{"Category": c, "Records": max(1, int(n * f)), "EntraP50": e50, "EntraP95": e95, "HubP50": 0.67,
                     "HubP95": 0.79, "P50": e50 + 0.7, "P95": e95 + 0.8, "P99": p99, "Within5": w5, "Within5Whole": wb,
                     "B5to15": b1, "B15to60": b2, "Over60": b3}
                    for c, n, e50, e95, p99, w5, wb, b1, b2, b3 in MOCK_DELAY_TYPES]
        if kind == "trend":
            step, count = ((timedelta(minutes=5), 12) if f < 1 else (timedelta(hours=3), 24) if f > 1
                           else (timedelta(hours=1), 24))
            rows = []
            for c, n, e50, e95, *_ in [("All log types", sum(t[1] for t in MOCK_DELAY_TYPES), 248, 554)] + MOCK_DELAY_TYPES:
                for i in range(count, 0, -1):
                    wave = math.sin(i / 3.0 + len(c))
                    rows.append({"Category": c, "T": iso(now - step * i), "Records": max(1, int(n * f / count)),
                                 "P50": e50 * (1 + 0.06 * wave) + random.uniform(-8, 8),
                                 "P95": e95 * (1 + 0.1 * wave) + random.uniform(-25, 25)})
            return rows
        return []

    def metrics(self, key, specs, timespan, interval):
        start, end = (parse_time(x) for x in timespan.split("/"))
        step = timedelta(hours=1) if interval == "PT1H" else timedelta(minutes=5) if interval == "PT5M" else timedelta(minutes=1)
        out, t = [], start
        while t < end:
            secs = step.total_seconds()
            rate = self._rate(t, with_bursts=False) if step >= timedelta(hours=1) else self._minute_rate(t)
            for name, _ in specs:
                value = {"IncomingBytes": rate * 1.004e6 * secs, "OutgoingBytes": rate * 1.004e6 * secs,
                         "IncomingMessages": rate * 1e6 / 73500 * secs, "IngestionVolumeInMB": rate * 1.01e6 * secs,
                         "EventsProcessed": rate * 1e6 / 73500 * secs}.get(name, 0.0)
                avg = {"IngestionUtilization": 18.0 + 30 * rate / 22.0, "DiscoveryLatency": 1.8, "CPU": 20.0 + 35 * rate / 22.0}.get(name)
                out.append({"Metric": name, "TimeUtc": iso(t), "Total": value, "Average": avg, "Maximum": (avg or 0) * 1.3 or None})
            t += step
        return out

    def live_mode(self):
        return self.state["mode"]

    def adx_state(self):
        return self.state["adxState"]

    def adx_power(self, action):
        self.state["adxState"] = "Stopped" if action == "stop" else "Running"

    def _health(self):
        m = self.modes[self.state["mode"]]
        now = utcnow()
        rate = self._rate(now, with_bursts=False)
        busiest = max(self._minute_rate(now - timedelta(minutes=i)) for i in range(1, 16))
        tu = self.state["ehTu"]
        return {"mode": self.state["mode"],
                "adx": {"state": self.state["adxState"], "nodes": self.state["adxNodes"], "sku": "Standard_E2ads_v5",
                        "utilization": 18.0 + 30 * rate / 22.0},
                "eh": {"tu": tu, "maxTu": self.state["ehMaxTu"], "localAuthDisabled": True,
                       "mbpsIn": self._minute_rate(now - timedelta(minutes=1)) * 1.004,
                       "capacityPct": 100.0 * busiest * 1.004 / tu if tu else 0.0, "throttled15m": 0},
                "generator": {"dailyGb": m["dailyGb"], "shape": m["shape"], "replicas": m["replicas"],
                              "burstEveryMin": (m.get("burst") or {}).get("everyMin", 0), "phase": self._phase(now),
                              "achievedMBps": rate * 0.998, "targetMBps": rate, "retries5m": 0, "errors5m": 0},
                "canary": [{"start": iso(now - timedelta(minutes=i, seconds=now.second)), "status": "Succeeded"} for i in range(5)],
                "freshness": self.kql("union\n    (EntraEvents"), "updated": iso(now)}

    def set_mode(self, log, job, name):
        name = self.resolve_mode(name)
        target = self.modes[name]
        log(f"Switching to {name} ({target['label']}): {target['dailyGb']} GB/day ({target['shape']}), {target['replicas']} "
            f"generator replica(s), ADX {target['adxNodes']} nodes, Event Hubs {target['ehBaseTu']} TU (auto-inflate to {target['ehMaxTu']}).")
        if (self.state["ehTu"], self.state["ehMaxTu"]) != (target["ehBaseTu"], target["ehMaxTu"]):
            log(f"Event Hubs: {self.state['ehTu']} -> {target['ehBaseTu']} throughput units, auto-inflate ceiling "
                f"{self.state['ehMaxTu']} -> {target['ehMaxTu']}.")
            self.state["ehTu"], self.state["ehMaxTu"] = target["ehBaseTu"], target["ehMaxTu"]
        if self.state["adxNodes"] != target["adxNodes"]:
            log(f"ADX: {self.state['adxNodes']} -> {target['adxNodes']} nodes. This takes 10-20 minutes; ingestion continues.")
            time.sleep(900 / self.speed)
            self.state["adxNodes"] = target["adxNodes"]
            log(f"ADX has {target['adxNodes']} nodes.")
        log(f"Generator: {target['replicas']} replica(s) of {target['cpu']} vCPU, {target['dailyGb']} GB/day.")
        time.sleep(90 / self.speed)
        self.state["mode"] = name
        self.cache.clear()
        log(f"Mode {name} is active.")
        return {"mode": name}

    def outage_test(self, log, job, minutes, poll=30, lag_poll=60):
        return super().outage_test(log, job, minutes, poll=1, lag_poll=2)

    def peek_hub(self, count=20, partitions=10, seconds=8):
        now = utcnow()
        self.peek_timing = {"via": "kafka", "closed": 2.4}
        cats = [c for c, _ in (("NonInteractiveUserSignInLogs", 0), ("MicrosoftGraphActivityLogs", 0),
                               ("MicrosoftServicePrincipalSignInLogs", 0), ("ManagedIdentitySignInLogs", 0), ("SignInLogs", 0))]
        out = []
        for i in range(count):
            real = i in (3, 11)
            cat = "MicrosoftServicePrincipalSignInLogs" if real else random.choice(cats)
            op = "Microsoft Graph Activity" if cat == "MicrosoftGraphActivityLogs" else "Sign-in activity"
            out.append({"enqueued": iso(now - timedelta(seconds=0.4 * i)), "partition": str((i * 7) % 32),
                        "kind": "real Entra" if real else "synthetic", "bytes": random.randint(1800, 4200) if real else random.randint(73000, 74800),
                        "records": 1 if real else random.randint(11, 16),
                        "first": {"category": cat, "operation": op,
                                  "result": "0" if real else random.choice(["0", "0", "0", "50126"])}})
        return out

# ---------------------------------------------------------------------------------------------- jobs
class Jobs:
    """Long operations (mode switches, outage test, evidence) run one at a time in a background thread.
    The job list is kept in DEMO_DATA_DIR/jobs.json, which survives app restarts."""

    def __init__(self, data_dir):
        self.dir = data_dir
        os.makedirs(data_dir, exist_ok=True)
        self.file = os.path.join(data_dir, "jobs.json")
        self.lock = threading.RLock()
        self.items = []
        if os.path.exists(self.file):
            try:
                with open(self.file, encoding="utf-8") as f:
                    self.items = json.load(f)
            except (OSError, ValueError):
                self.items = []
        for job in self.items:
            if job.get("status") == "running":
                job["status"] = "interrupted"
                job["log"].append({"t": iso(utcnow()), "text": "The app restarted while this job was running."})
        self._save()

    def _save(self):
        with self.lock:
            tmp = self.file + ".tmp"
            with open(tmp, "w", encoding="utf-8") as f:
                json.dump(self.items[:30], f)
            os.replace(tmp, self.file)

    def running(self):
        with self.lock:
            return next((j for j in self.items if j["status"] == "running"), None)

    def start(self, kind, title, user, fn, **kwargs):
        with self.lock:
            busy = self.running()
            if busy:
                raise ValueError(f"Wait until '{busy['title']}' has finished.")
            job = {"id": uuid.uuid4().hex[:8], "kind": kind, "title": title, "user": user, "status": "running",
                   "started": iso(utcnow()), "ended": None, "log": [], "result": None}
            self.items.insert(0, job)
            self._save()
        threading.Thread(target=self._run, args=(job, fn, kwargs), daemon=True).start()
        return job

    def _run(self, job, fn, kwargs):
        def log(text):
            with self.lock:
                job["log"].append({"t": iso(utcnow()), "text": text})
                self._save()
        try:
            result = fn(log=log, job=job, **kwargs)
            with self.lock:
                job["result"], job["status"] = result, "succeeded"
        except Exception as exc:  # report every failure on the page
            log(f"Failed: {exc}")
            with self.lock:
                job["status"] = "failed"
        finally:
            with self.lock:
                job["ended"] = iso(utcnow())
                self._save()

    def list(self):
        with self.lock:
            return json.loads(json.dumps(self.items[:20]))

    def get(self, job_id):
        with self.lock:
            return next((j for j in self.items if j["id"] == job_id), None)


def create_backend():
    return MockBackend() if env("DEMO_MOCK") == "1" else AzureBackend()
