"""Demo Control Center - Entra-to-SIEM streaming demo.

One web app to run and show the demo: a presenter view with live delay and volume, a live sign-in stopwatch,
health, load modes, the outage test, evidence and a look inside the event hub. It runs on Azure App Service behind
Microsoft Entra sign-in (only the presenter can sign in) and uses its managed identity for every Azure call.

Local preview with sample data:
    set DEMO_MOCK=1
    python app.py            then open http://localhost:8000
"""
import json
import os
import re
import threading
from datetime import timedelta
from urllib.parse import urlparse

from flask import Flask, abort, jsonify, render_template, request, send_from_directory
from werkzeug.exceptions import HTTPException

import demo_backend as dbk

app = Flask(__name__)
backend = dbk.create_backend()
DATA_DIR = dbk.env("DEMO_DATA_DIR") or os.path.join(dbk.HERE, ".data")
jobs = dbk.Jobs(DATA_DIR)
STOPWATCH_FILE = os.path.join(DATA_DIR, "stopwatch.json")
ZIP_NAME = re.compile(r"^evidence-\d{8}-\d{4}-[0-9a-f]{8}\.zip$")
sw_lock = threading.Lock()


def user():
    # App Service authentication sets this header after sign-in; clients cannot supply it themselves.
    return request.headers.get("X-MS-CLIENT-PRINCIPAL-NAME", "local preview" if backend.mock else "unknown")


@app.before_request
def protect_writes():
    # Changes come only from this app's own pages: a custom header (other sites would need a CORS preflight,
    # which this app never allows) and, when the browser sends one, a matching Origin.
    if request.method == "POST":
        if request.headers.get("X-Demo-Request") != "1":
            abort(403)
        origin = request.headers.get("Origin")
        if origin and urlparse(origin).netloc != request.host:
            abort(403)


@app.after_request
def security_headers(resp):
    if request.path.startswith("/api/"):
        resp.headers["Cache-Control"] = "no-store"
    resp.headers["X-Content-Type-Options"] = "nosniff"
    resp.headers["X-Frame-Options"] = "DENY"
    resp.headers["Referrer-Policy"] = "same-origin"
    return resp


@app.errorhandler(Exception)
def handle_error(exc):
    if isinstance(exc, HTTPException):
        return exc
    app.logger.exception("request failed")
    return jsonify(error=str(exc)), 500


# ---------------------------------------------------------------------------------------------- pages
@app.get("/")
def present():
    return render_template("present.html", page="present", user=user(), mock=backend.mock)


@app.get("/operate")
def operate():
    return render_template("operate.html", page="operate", user=user(), mock=backend.mock,
                           modes=list(backend.modes.values()))


@app.get("/delay")
def delay_page():
    return render_template("delay.html", page="delay", user=user(), mock=backend.mock)


@app.get("/healthz")
def healthz():
    return "ok"


# ---------------------------------------------------------------------------------------------- read
@app.get("/api/summary")
def api_summary():
    return jsonify(backend.summary())


@app.get("/api/charts")
def api_charts():
    return jsonify(backend.charts())


@app.get("/api/delay")
def api_delay():
    window = request.args.get("window", "24h")
    if window not in dbk.DELAY_WINDOWS:
        return jsonify(error="Choose 1h, 24h or 3d"), 400
    return jsonify(backend.delay(window))


@app.get("/api/health")
def api_health():
    return jsonify(backend.health())


@app.get("/api/jobs")
def api_jobs():
    return jsonify(jobs.list())


@app.get("/api/hub")
def api_hub():
    partitions = min(32, max(1, request.args.get("partitions", 10, type=int)))
    return jsonify(events=backend.peek_hub(partitions=partitions), timing=getattr(backend, "peek_timing", None))


@app.get("/api/evidence/<name>")
def api_evidence_zip(name):
    if not ZIP_NAME.match(name):
        abort(404)
    return send_from_directory(os.path.join(DATA_DIR, "evidence"), name, as_attachment=True)


# ---------------------------------------------------------------------------------------------- live sign-in stopwatch
def read_stopwatch():
    with sw_lock:
        if os.path.exists(STOPWATCH_FILE):
            with open(STOPWATCH_FILE, encoding="utf-8") as f:
                return json.load(f)
        return {}


def write_stopwatch(state):
    with sw_lock:
        with open(STOPWATCH_FILE, "w", encoding="utf-8") as f:
            json.dump(state, f)


@app.get("/api/stopwatch")
def api_stopwatch():
    state = read_stopwatch()
    if not state.get("start"):
        return jsonify(running=False, events=[])
    start = dbk.parse_time(state["start"])
    return jsonify(running=True, start=state["start"], by=state.get("by"), now=dbk.iso(dbk.utcnow()),
                   events=backend.stopwatch(start))


@app.post("/api/stopwatch/start")
def api_stopwatch_start():
    start = dbk.utcnow() - timedelta(seconds=backend.stopwatch_head_start)
    write_stopwatch({"start": dbk.iso(start), "by": user()})
    return jsonify(ok=True)


@app.post("/api/stopwatch/reset")
def api_stopwatch_reset():
    write_stopwatch({})
    return jsonify(ok=True)


# ---------------------------------------------------------------------------------------------- operations (jobs)
def start_job(kind, title, fn, **kwargs):
    try:
        return jsonify(jobs.start(kind, title, user(), fn, **kwargs))
    except ValueError as exc:
        return jsonify(error=str(exc)), 409


@app.post("/api/mode")
def api_mode():
    name = backend.resolve_mode((request.get_json(silent=True) or {}).get("mode") or "")
    if not name:
        return jsonify(error="Unknown load mode"), 400
    return start_job("mode", f"Load mode {name}", backend.set_mode, name=name)


@app.post("/api/outage")
def api_outage():
    minutes = int((request.get_json(silent=True) or {}).get("minutes", 0))
    if minutes not in (10, 15, 30):
        return jsonify(error="Choose 10, 15 or 30 minutes"), 400
    return start_job("outage", f"Outage test, ADX stopped {minutes} minutes", backend.outage_test, minutes=minutes)


@app.post("/api/evidence")
def api_evidence():
    body = request.get_json(silent=True) or {}
    try:
        start, end = dbk.parse_wib(body.get("start", "")), dbk.parse_wib(body.get("end", ""))
        xs = dbk.parse_wib(body["exclFrom"]) if body.get("exclFrom") else None
        xe = dbk.parse_wib(body["exclTo"]) if body.get("exclTo") else None
    except ValueError:
        return jsonify(error="Use the format YYYY-MM-DD HH:MM (WIB)"), 400
    if not start < end <= dbk.utcnow() or end - start > timedelta(hours=49):
        return jsonify(error="The window must end in the past and be at most 49 hours long"), 400
    if bool(xs) != bool(xe) or (xs and not start <= xs < xe <= end + timedelta(hours=2)):
        return jsonify(error="Give both ends of the window to leave out, inside the evidence window"), 400
    title = f"Evidence {body['start']} to {body['end']} WIB"
    return start_job("evidence", title, backend.evidence, start=start, end=end, excl_from=xs, excl_to=xe, data_dir=DATA_DIR)


if __name__ == "__main__":
    app.run(host="127.0.0.1", port=int(os.environ.get("PORT", "8000")), threaded=True)
