"use strict";
// Demo Control Center - browser code for the Present and Operate pages (no external libraries).

const TZ = "Asia/Jakarta";
const $ = (id) => document.getElementById(id);

async function api(path, body) {
  const opts = body === undefined ? {} : {
    method: "POST",
    headers: { "Content-Type": "application/json", "X-Demo-Request": "1" },
    body: JSON.stringify(body),
  };
  const resp = await fetch(path, opts);
  const data = await resp.json().catch(() => ({}));
  if (!resp.ok) throw new Error(data.error || "HTTP " + resp.status);
  return data;
}

function esc(text) {
  return String(text ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
}
function fmt(n, digits) {
  return n === null || n === undefined || isNaN(n) ? "–"
    : Number(n).toLocaleString("en-US", { minimumFractionDigits: digits, maximumFractionDigits: digits });
}
function dur(sec) {
  if (sec === null || sec === undefined || isNaN(sec)) return "–";
  sec = Math.round(sec);
  if (sec < 60) return sec + " s";
  return Math.floor(sec / 60) + " min " + String(sec % 60).padStart(2, "0") + " s";
}
function wib(isoText, withDate) {
  if (!isoText) return "–";
  const o = { timeZone: TZ, hour: "2-digit", minute: "2-digit", second: "2-digit", hour12: false };
  if (withDate) Object.assign(o, { day: "2-digit", month: "short" });
  return new Date(isoText).toLocaleString("en-GB", o);
}
const hhmm = (t) => new Date(t).toLocaleTimeString("en-GB", { timeZone: TZ, hour: "2-digit", minute: "2-digit", hour12: false });
const dayhh = (t) => new Date(t).toLocaleString("en-GB", { timeZone: TZ, day: "2-digit", month: "short", hour: "2-digit", minute: "2-digit", hour12: false });
function setText(id, text) { const el = $(id); if (el) el.textContent = text; }
function setDot(id, level) { const el = $(id); if (el) el.className = "dot " + level; }
const RESULTS = { "0": "Success", "50126": "Wrong password", "50074": "MFA required", "50076": "MFA required",
  "50140": "Stay signed in?", "50053": "Account locked", "50055": "Password expired" };

function tickClock() { setText("clock", new Date().toLocaleTimeString("en-GB", { timeZone: TZ, hour12: false }) + " WIB"); }
tickClock();
setInterval(tickClock, 1000);

// Small SVG line chart: series = [{name, color, points: [[timeMs, value], ...]}]
function chart(svg, series, opts) {
  const W = 640, H = 230, L = 50, R = 12, T = 26, B = 28;
  const pts = series.flatMap((s) => s.points);
  if (!pts.length) { svg.innerHTML = '<text x="320" y="120" text-anchor="middle" class="axis">No data yet</text>'; return; }
  const x0 = Math.min(...pts.map((p) => p[0])), x1 = Math.max(...pts.map((p) => p[0]));
  const y1 = Math.max(opts.minMax || 0, Math.max(...pts.map((p) => p[1])) * 1.15) || 1;
  const X = (t) => L + (W - L - R) * (t - x0) / Math.max(1, x1 - x0);
  const Y = (v) => T + (H - T - B) * (1 - v / y1);
  let h = "";
  for (let i = 0; i <= 4; i++) {
    const y = Y(y1 * i / 4);
    h += `<line x1="${L}" x2="${W - R}" y1="${y}" y2="${y}" class="grid"/>`;
    h += `<text x="${L - 6}" y="${y + 4}" text-anchor="end" class="axis">${opts.yfmt(y1 * i / 4)}</text>`;
    const t = x0 + (x1 - x0) * i / 4;
    const anchor = i === 0 ? "start" : i === 4 ? "end" : "middle";
    h += `<text x="${X(t)}" y="${H - 8}" text-anchor="${anchor}" class="axis">${opts.xfmt(t)}</text>`;
  }
  (opts.refs || []).filter((r) => r.v <= y1).forEach((r) => {
    h += `<line x1="${L}" x2="${W - R}" y1="${Y(r.v)}" y2="${Y(r.v)}" class="ref"/>`;
    h += `<text x="${W - R - 4}" y="${Y(r.v) - 4}" text-anchor="end" class="axis">${r.label}</text>`;
  });
  series.forEach((s, i) => {
    const d = s.points.map((p) => `${X(p[0]).toFixed(1)},${Y(p[1]).toFixed(1)}`).join(" ");
    h += `<polyline points="${d}" fill="none" stroke="${s.color}" stroke-width="2.2"/>`;
    h += `<rect x="${L + 4 + i * 170}" y="6" width="14" height="4" fill="${s.color}"/>`;
    h += `<text x="${L + 22 + i * 170}" y="12" class="legend">${s.name}</text>`;
  });
  svg.innerHTML = h;
}

// ------------------------------------------------------------------------------------------ Present page
async function loadSummary() {
  try {
    const s = await api("/api/summary");
    const h = s.health, fresh = h.freshness || [], base = s.baseline || {};
    const entra = fresh.filter((f) => String(f.Source).startsWith("Entra:")).map((f) => f.MinutesAgo);
    const entraAge = entra.length ? Math.min(...entra) : null;
    setText("entra-last", entraAge === null ? "–" : dur(entraAge * 60));
    setDot("d-entra", entraAge === null ? "grey" : entraAge < 15 ? "green" : entraAge < 30 ? "amber" : "red");
    setText("hub-in", fmt(h.eh.mbpsIn, 2));
    setText("hub-tu", `${h.eh.tu} throughput units (auto up to ${h.eh.maxTu}) · busiest minute ${fmt(h.eh.capacityPct, 0)}% used`);
    setDot("d-hub", h.eh.throttled15m > 0 ? "red" : h.eh.capacityPct > 70 ? "amber" : "green");
    const synth = fresh.find((f) => f.Source === "Synthetic load");
    setText("adx-fresh", synth ? dur(synth.MinutesAgo * 60) : "–");
    setText("adx-nodes", `${h.adx.nodes} nodes · ${h.adx.state} · ingestion load ${fmt(h.adx.utilization, 0)}%`);
    setDot("d-adx", h.adx.state !== "Running" ? "red" : synth && synth.MinutesAgo > 2 ? "amber" : "green");

    const l = s.latency;
    setText("k-w5", l.records ? fmt(l.within5, 0) + "%" : "–");
    $("k-w5").className = "value " + (l.records && l.p95 <= l.targetP95 ? "good" : l.records ? "bad" : "");
    setText("k-w5-foot", l.records ? `target 95% · p95 ${dur(l.p95)} end to end, ${dur(Math.abs(l.p95 - l.targetP95))} `
      + `${l.p95 <= l.targetP95 ? "under" : "over"} the 5-minute target · Entra → Event Hubs p95 ${dur(l.entraP95)} · `
      + `${fmt(l.records, 0)} records` : "Waiting for events");
    const p = s.pipeline;
    setText("k-pipe", p.records ? fmt(p.p95, 1) + " s" : "–");
    $("k-pipe").className = "value " + (p.records && p.p95 <= 60 ? "good" : p.records ? "bad" : "");
    setText("k-pipe-foot", p.records ? `synthetic load, last 15 min · median ${fmt(p.p50, 1)} s · slowest ${fmt(p.max, 0)} s · real events ${fmt(l.hubP95, 1)} s` : "");
    setText("k-thr", fmt(h.eh.throttled15m, 0));
    $("k-thr").className = "value " + (h.eh.throttled15m === 0 ? "good" : "bad");
    setText("k-thr-foot", `busiest minute ${fmt(h.eh.capacityPct, 0)}% of ${h.eh.tu} throughput units · generator ${h.generator.retries5m} retries (5 min)`);
    const v = s.volume, refGb = base.referenceGbPerDay || 413;
    setText("k-vol", fmt(v.gbLast24h, 0) + " GB");
    setText("k-vol-foot", `${fmt(v.gbLast24h / refGb, 2)}× the reference day (${refGb} GB) · now ${fmt(v.mbpsNow, 2)} MB/s`);
    const c = s.completeness;
    setText("k-lost", fmt(c.missing, 0));
    $("k-lost").className = "value " + (c.missing === 0 ? "good" : "bad");
    setText("k-lost-foot", `of ${fmt(c.expected, 0)} records sent in ${c.window} · ${fmt(c.duplicates, 0)} duplicates`);
    const d = s.delay;
    setText("k-delay", d.events ? dur(d.p95) : "–");
    setText("k-delay-foot", d.events ? `p95 · median ${dur(d.p50)} · p99 ${dur(d.p99)} · Event Hubs → searchable ${fmt(d.hubP95, 1)} s · ${fmt(d.events, 0)} events` : "Waiting for events");
    const phase = h.generator.phase ? ` · generator ${h.generator.phase}` : "";
    setText("updated", `Updated ${wib(s.updated)} WIB · load mode ${h.mode}${phase}`);
  } catch (e) {
    setText("updated", "Could not refresh: " + e.message);
  }
}

async function loadCharts() {
  try {
    const c = await api("/api/charts");
    const base = c.baseline || {};
    const delay = c.delay.map((r) => [Date.parse(r.T), r.P50 / 60, r.P95 / 60]);
    chart($("c-delay"), [
      { name: "median (p50)", color: "#0078D4", points: delay.map((p) => [p[0], p[1]]) },
      { name: "p95", color: "#C69200", points: delay.map((p) => [p[0], p[2]]) },
    ], { yfmt: (v) => v.toFixed(1) + " min", xfmt: dayhh, minMax: 6, refs: [{ v: 5, label: "target p95: 5 min" }] });
    const byTime = {};
    c.volume.forEach((r) => {
      const t = Date.parse(r.T);
      byTime[t] = (byTime[t] || 0) + Number(r.MBps || 0);
    });
    const times = Object.keys(byTime).map(Number).sort((a, b) => a - b).slice(0, -1);
    const refAvg = (base.referenceGbPerDay || 413) * 1e9 / 86400 / 1e6, refPeak = base.referencePeakMBps || 10.3;
    chart($("c-volume"), [{ name: "Entra-format logs into ADX", color: "#0078D4", points: times.map((t) => [t, byTime[t]]) }],
      { yfmt: (v) => v.toFixed(1), xfmt: hhmm, minMax: 12, refs: [{ v: refAvg, label: `reference average ${refAvg.toFixed(1)} MB/s` }, { v: refPeak, label: `reference busiest 15 min ${refPeak} MB/s` }] });
    const pipe = (c.pipeline || []).map((r) => [Date.parse(r.T), Number(r.P95), Number(r.MaxSec)]).slice(0, -1);
    chart($("c-pipe"), [
      { name: "p95 per minute", color: "#107C10", points: pipe.map((p) => [p[0], p[1]]) },
      { name: "slowest record", color: "#9CA3AF", points: pipe.map((p) => [p[0], p[2]]) },
    ], { yfmt: (v) => v.toFixed(0) + " s", xfmt: hhmm, minMax: 70, refs: [{ v: 60, label: "pass mark: 60 s" }] });
  } catch (e) { /* the next refresh tries again */ }
}

let swStart = null;
async function loadStopwatch() {
  try {
    const s = await api("/api/stopwatch");
    swStart = s.running ? Date.parse(s.start) : null;
    const rows = $("sw-rows");
    if (!s.running) { rows.innerHTML = '<tr><td colspan="7" class="muted">Not started.</td></tr>'; return; }
    if (!s.events.length) { rows.innerHTML = '<tr><td colspan="7" class="muted">Waiting for the first sign-in to arrive…</td></tr>'; return; }
    const longest = Math.max(...s.events.map((e) => e.total), 1);
    rows.innerHTML = s.events.map((e) => {
      const a = 100 * e.entraToHub / longest, b = Math.max(0.8, 100 * e.hubToAdx / longest);
      return `<tr><td>${wib(e.t0)}</td><td>${esc(String(e.identity).split("@")[0])}</td>
        <td><span class="tag ${e.result === "0" ? "ok" : "bad"}">${esc(RESULTS[e.result] || "Error " + e.result)}</span></td>
        <td>${dur(e.entraToHub)}</td><td>${fmt(e.hubToAdx, 1)} s</td><td><b>${dur(e.total)}</b></td>
        <td class="bar-col"><div class="bar"><span class="seg entra" style="width:${a}%"></span><span class="seg hub" style="width:${b}%"></span></div></td></tr>`;
    }).join("");
  } catch (e) { /* keep the last view */ }
}

function initPresent() {
  setInterval(() => setText("sw-clock", swStart ? mmss((Date.now() - swStart) / 1000) : "00:00"), 500);
  $("sw-start").onclick = async () => { await api("/api/stopwatch/start", {}); loadStopwatch(); };
  $("sw-reset").onclick = async () => { await api("/api/stopwatch/reset", {}); loadStopwatch(); };
  loadSummary(); loadCharts(); loadStopwatch(); loadTeaser();
  setInterval(loadSummary, 20000); setInterval(loadCharts, 60000); setInterval(loadStopwatch, 5000); setInterval(loadTeaser, 60000);
}
function mmss(sec) {
  sec = Math.max(0, Math.floor(sec));
  return String(Math.floor(sec / 60)).padStart(2, "0") + ":" + String(sec % 60).padStart(2, "0");
}

// ------------------------------------------------------------------------------------------ Operate page
async function loadHealth() {
  try {
    const h = await api("/api/health");
    const g = h.generator;
    const burst = g.burstEveryMin ? ` · catch-up burst every ${g.burstEveryMin} min (now: ${esc(g.phase || "normal")})` : "";
    const rows = [
      ["Load mode", `<b>${esc(h.mode)}</b> · ${fmt(g.dailyGb, 0)} GB/day (${esc(g.shape)}) · ${g.replicas} generator replica(s)${burst}`],
      ["Generator", `${fmt(g.achievedMBps, 2)} MB/s sent of ${fmt(g.targetMBps, 2)} target · ${g.retries5m} retries · ${g.errors5m} errors (5 min)`],
      ["Event Hubs", `${h.eh.tu} TU now (auto up to ${h.eh.maxTu}) · ${fmt(h.eh.mbpsIn, 2)} MB/s in · busiest minute ${fmt(h.eh.capacityPct, 0)}% of capacity · ${fmt(h.eh.throttled15m, 0)} throttled (15 min) · ${h.eh.localAuthDisabled ? "keys disabled" : "<span class='warn'>keys enabled</span>"}`],
      ["Azure Data Explorer", `${esc(h.adx.state)} · ${h.adx.nodes} × ${esc(h.adx.sku)} · ingestion utilisation ${fmt(h.adx.utilization, 0)}%`],
      ["Canary, last runs", h.canary.map((r) => `${wib(r.start)} ${esc(r.status)}`).join(" · ") || "No runs"],
    ];
    $("health").innerHTML = "<tbody>" + rows.map((r) => `<tr><th>${r[0]}</th><td>${r[1]}</td></tr>`).join("") + "</tbody>";
    // Synthetic load and the canary arrive all the time; other Entra log types only when something happens.
    const stale = (f) => (["Synthetic load", "Generator ledger"].includes(f.Source) && f.MinutesAgo > 5)
      || (f.Source === "Entra: ServicePrincipalSignInLogs" && f.MinutesAgo > 20);
    $("fresh").innerHTML = "<tbody>" + (h.freshness || []).map((f) =>
      `<tr><th>${esc(f.Source)}</th><td class="${stale(f) ? "warn" : ""}">${dur(f.MinutesAgo * 60)} ago</td></tr>`).join("") + "</tbody>";
    document.querySelectorAll("button.mode").forEach((b) => b.classList.toggle("current", b.dataset.mode === h.mode));
  } catch (e) {
    $("health").innerHTML = `<tbody><tr><td class="warn">Could not refresh: ${esc(e.message)}</td></tr></tbody>`;
  }
}

async function loadJobs() {
  try {
    const list = await api("/api/jobs");
    if (!list.length) { $("jobs").innerHTML = '<div class="muted">No jobs yet.</div>'; return; }
    $("jobs").innerHTML = list.map((j) => {
      const link = j.result && j.result.zip ? ` · <a href="/api/evidence/${encodeURIComponent(j.result.zip)}">download ${esc(j.result.zip)}</a>` : "";
      const lines = j.log.slice(-10).map((l) => `<div><span class="t">${wib(l.t)}</span> ${esc(l.text)}</div>`).join("");
      const summary = j.result && j.result.summary ? `<pre class="summary">${esc(j.result.summary.join("\n"))}</pre>` : "";
      return `<details ${j.status === "running" ? "open" : ""}><summary><span class="tag ${j.status}">${j.status}</span> ${esc(j.title)}
        <span class="small">· ${wib(j.started, true)} · ${esc(j.user)}</span>${link}</summary><div class="log">${lines}</div>${summary}</details>`;
    }).join("");
  } catch (e) { /* the next refresh tries again */ }
}

async function runJob(path, body) {
  try { await api(path, body); loadJobs(); } catch (e) { alert(e.message); }
}

function initOperate() {
  document.querySelectorAll("button.mode").forEach((b) => {
    b.onclick = () => {
      const cost = Number(b.dataset.cost);
      const msg = `Switch the load to ${b.dataset.label} (${b.dataset.mode})?\n\n${b.dataset.note}\n\n` +
        (cost > 0 ? `Costs about US$${cost.toFixed(2)} per hour more than Light.` : "No extra cost.");
      if (confirm(msg)) runJob("/api/mode", { mode: b.dataset.mode });
    };
  });
  $("out-go").onclick = () => {
    const minutes = Number($("out-min").value);
    if (confirm(`Stop ADX for ${minutes} minutes? The load keeps flowing and Event Hubs keeps every event.`)) runJob("/api/outage", { minutes });
  };
  $("ev-go").onclick = () => runJob("/api/evidence", { start: $("ev-start").value, end: $("ev-end").value, exclFrom: $("ev-xs").value, exclTo: $("ev-xe").value });
  $("hub-go").onclick = async () => {
    const body = $("hub").querySelector("tbody");
    $("hub-go").disabled = true;
    body.innerHTML = '<tr><td colspan="6" class="muted">Reading…</td></tr>';
    try {
      const r = await api("/api/hub");
      body.innerHTML = r.events.map((e) => `<tr><td>${wib(e.enqueued)}</td><td>${esc(e.partition)}</td>
        <td><span class="tag ${e.kind === "real Entra" ? "ok" : ""}">${esc(e.kind)}</span></td><td>${e.records}</td>
        <td>${fmt(e.bytes / 1024, 0)} KB</td><td>${esc([e.first.category, e.first.operation, e.first.result].filter(Boolean).join(" · "))}</td></tr>`).join("")
        || '<tr><td colspan="6" class="muted">The hub has no events.</td></tr>';
    } catch (e) {
      body.innerHTML = `<tr><td colspan="6" class="warn">${esc(e.message)}</td></tr>`;
    } finally {
      $("hub-go").disabled = false;
    }
  };
  loadHealth(); loadJobs();
  setInterval(loadHealth, 20000); setInterval(loadJobs, 5000);
}

// ------------------------------------------------------------------------------------------ Where the time goes
const LOG_NAMES = {
  SignInLogs: "Interactive user sign-ins", NonInteractiveUserSignInLogs: "Non-interactive user sign-ins",
  ServicePrincipalSignInLogs: "Service principal sign-ins", ManagedIdentitySignInLogs: "Managed identity sign-ins",
  MicrosoftServicePrincipalSignInLogs: "Microsoft service sign-ins", MicrosoftGraphActivityLogs: "Microsoft Graph activity",
  AzureADGraphActivityLogs: "Azure AD Graph (legacy)", GraphNotificationsActivityLogs: "Graph notifications",
  AuditLogs: "Directory audit", ProvisioningLogs: "Provisioning", ADFSSignInLogs: "AD FS sign-ins", RiskyUsers: "Risky users",
  UserRiskEvents: "User risk detections", RiskyServicePrincipals: "Risky service principals",
  ServicePrincipalRiskEvents: "Service principal risk detections", RiskyAgents: "Risky agents", AgentRiskEvents: "Agent risk detections",
  MicrosoftGraphPolicyLogs: "Graph policy evaluations", PreAuthenticationDiscoveryLogs: "Pre-authentication discovery",
  EnrichedOffice365AuditLogs: "Enriched Microsoft 365 audit", NetworkAccessTrafficLogs: "Global Secure Access traffic",
};
const RESULT_NAMES = Object.assign({}, RESULTS, { "50203": "Authenticator not registered", "50199": "Confirmation required" });
const WINDOW_NAMES = { "1h": "last hour", "24h": "24 hours", "3d": "3 days" };
const dly = { window: "24h", data: null, wholeMinutes: false, open: new Set(), animated: false };
const TYPE_AXIS_MIN = 12;

function mclock(sec) {
  if (sec === null || sec === undefined || isNaN(sec)) return "–";
  sec = Math.round(sec);
  return Math.floor(sec / 60) + ":" + String(sec % 60).padStart(2, "0");
}
function secs(s) { return s === null || s === undefined || isNaN(s) ? "–" : fmt(s, s < 10 ? 1 : 0) + " s"; }
function within(t) { return dly.wholeMinutes ? t.within5Whole : t.within5; }
function shareP95(j) { return 100 * j.entraP95 / ((j.entraP95 + j.hubP95) || 1); }

// The target applied to a p95: exactly, or in whole minutes like a SIEM's XQL check (5 min 59 s still counts as 5 minutes)
function targetOf(p95) {
  if (dly.wholeMinutes) {
    const m = Math.floor(p95 / 60);
    return { limit: 360, met: m <= 5, value: `${m} min`, gap: `${Math.abs(m - 5)} min`, name: "5 min, whole minutes" };
  }
  return { limit: 300, met: p95 <= 300, value: dur(p95), gap: dur(Math.abs(p95 - 300)), name: "target 5 min" };
}

function renderJourney(d) {
  const j = d.journey, svg = $("j-track");
  if (!j.records) {
    svg.innerHTML = '<text x="600" y="130" text-anchor="middle" class="lbl">No real Entra records in this window yet.</text>';
    setText("j-headline", "Waiting for real Entra records…");
    return;
  }
  const anim = !dly.animated, tg = targetOf(j.p95);
  const W = 1200, L = 34, R = 34, maxMin = Math.min(15, Math.max(7, Math.ceil(j.entraP95 / 60 + 0.8)));
  const X = (sec) => L + (W - L - R) * Math.max(0, Math.min(sec, maxMin * 60)) / (maxMin * 60);
  const y = 132, h = 40, ex = X(j.entraP95), mx = X(j.entraP50), tx = X(tg.limit), over = !tg.met && ex > tx;
  let s = "";
  for (let m = 0; m <= maxMin; m++) {
    s += `<line x1="${X(m * 60)}" x2="${X(m * 60)}" y1="${y - 6}" y2="${y + h + 6}" class="t-grid"/>`;
    s += `<text x="${X(m * 60)}" y="${y + h + 24}" text-anchor="middle" class="axis">${m} min</text>`;
  }
  s += `<rect x="${L}" y="${y}" width="${W - L - R}" height="${h}" rx="${h / 2}" class="trk-bg"/>`;
  s += `<defs><pattern id="dly-hatch" width="10" height="10" patternUnits="userSpaceOnUse" patternTransform="rotate(45)">`
    + `<rect width="5" height="10" fill="#D13438" fill-opacity=".85"/></pattern>`
    + `<clipPath id="dly-bar"><rect x="${L}" y="${y}" width="${ex - L}" height="${h}" rx="${h / 2}"/></clipPath></defs>`;
  s += `<rect x="${L}" y="${y}" width="${ex - L}" height="${h}" rx="${h / 2}" class="trk-entra ${anim ? "grow" : ""}"><title>95% of the records leave Entra within ${dur(j.entraP95)}</title></rect>`;
  if (over) s += `<rect x="${tx}" y="${y}" width="${ex - tx}" height="${h}" clip-path="url(#dly-bar)" fill="url(#dly-hatch)" class="${anim ? "fade" : ""}"><title>${tg.gap} over the target</title></rect>`;
  if (Math.min(tx, ex) - L > 330) s += `<text x="${L + 20}" y="${y + h / 2 + 5}" class="lbl-w">Inside Microsoft Entra · its own export</text>`;
  s += `<rect x="${mx - 1.5}" y="${y + 5}" width="3" height="${h - 10}" rx="1.5" class="trk-med ${anim ? "fade" : ""}"><title>Half of the records leave Entra within ${dur(j.entraP50)}</title></rect>`;
  s += `<rect x="${ex - 2}" y="${y - 6}" width="5" height="${h + 12}" rx="2" class="trk-hub"><title>Event Hubs → searchable: ${secs(j.hubP95)} (p95)</title></rect>`;
  // the pipeline step is too short to see at this scale, so a magnifier shows it
  const bw = 380, bh = 80, bx = Math.min(Math.max(ex - bw / 2, L), W - R - bw), by = 2;
  s += `<g class="${anim ? "fade" : ""}">`;
  s += `<line x1="${ex}" x2="${ex}" y1="${by + bh}" y2="${y - 7}" stroke="#7CC48F" stroke-width="1.5" stroke-dasharray="3 3"/>`;
  s += `<rect x="${bx}" y="${by}" width="${bw}" height="${bh}" rx="10" class="callout"/>`;
  s += `<circle cx="${bx + 36}" cy="${by + 36}" r="17" class="lens"/>`;
  s += `<line x1="${bx + 48}" y1="${by + 48}" x2="${bx + 60}" y2="${by + 60}" stroke="#1A8F3C" stroke-width="5" stroke-linecap="round"/>`;
  s += `<rect x="${bx + 27}" y="${by + 32}" width="18" height="8" rx="2" class="trk-hub"/>`;
  s += `<text x="${bx + 76}" y="${by + 25}" class="co">T1 → T2 · Event Hubs → searchable</text>`;
  s += `<text x="${bx + 76}" y="${by + 62}" class="co-big">${secs(j.hubP95)}</text>`;
  s += `<text x="${bx + 160}" y="${by + 50}" class="co">p95 · median ${secs(j.hubP50)}</text>`;
  s += `<text x="${bx + 160}" y="${by + 67}" class="co">${fmt(100 - shareP95(j), 1)}% of the p95 delay</text>`;
  s += `</g>`;
  s += `<line x1="${tx}" x2="${tx}" y1="${y - 30}" y2="${y + h + 10}" class="target"/>`;
  s += `<text x="${tx - 7}" y="${y - 18}" text-anchor="end" class="tgt">${tg.name}</text>`;
  if (over) {
    s += `<path d="M${tx} ${y - 6} V${y - 11} H${ex} V${y - 6}" class="over-br"/>`;
    s += `<text x="${tx + 8}" y="${y - 18}" class="tgt">${tg.gap} over the target</text>`;
  } else {
    s += `<text x="${tx + 8}" y="${y - 18}" class="ok-l">p95 within the target</text>`;
  }
  s += `<text x="${L}" y="${y - 18}" class="st-b">T0 · event in Entra ID</text>`;
  s += `<text x="${mx}" y="${y + h + 50}" text-anchor="middle" class="lbl">median ${dur(j.entraP50)}</text>`;
  const clipped = j.entraP95 > maxMin * 60;
  s += `<text x="${Math.min(ex, W - R - 80)}" y="${y + h + 50}" text-anchor="middle" class="lbl-b ${over ? "red" : ""}">p95 ${tg.value}${clipped ? " ›" : ""}</text>`;
  svg.innerHTML = s;
  $("j-headline").innerHTML = `At the 95th percentile, <b class="e">${fmt(shareP95(j), 1)}%</b> of the delay happens `
    + `<b class="e">inside Microsoft Entra</b>, before a record reaches Event Hubs. From Event Hubs to searchable takes `
    + `<b class="h">${secs(j.hubP95)}</b>.`;
}

function renderStats(d) {
  const j = d.journey;
  if (!j.records) return;
  const tg = targetOf(j.p95), w = within(j);
  $("j-entra").innerHTML = `${dur(j.entraP95)}<span class="u">p95</span>`;
  setText("j-entra-foot", `median ${dur(j.entraP50)} · p99 ${dur(j.entraP99)} · Microsoft Entra's own export pipeline: `
    + "no setting, Event Hubs tier or SIEM changes this step");
  $("j-hub").innerHTML = `${secs(j.hubP95)}<span class="u">p95</span>`;
  setText("j-hub-foot", `median ${secs(j.hubP50)} · p99 ${secs(j.hubP99)} · Event Hubs plus the SIEM's ingestion: `
    + "the part this design controls, the same at full volume");
  $("j-w5").innerHTML = `${tg.value}<span class="u">p95 end to end</span>`;
  $("j-w5").style.color = tg.met ? "var(--green)" : "var(--red)";
  $("j-w5-foot").innerHTML = `<b class="${tg.met ? "ok-t" : "over-t"}">${tg.gap} ${tg.met ? "under" : "over"} the target</b>`
    + `<div class="gauge" title="${fmt(w, 1)}% of the records within 5 minutes; the target needs 95%">`
    + `<span class="${w >= 95 ? "g" : "r"}" style="width:${Math.min(100, w)}%"></span><i style="left:95%"></i></div>`
    + `<b>${fmt(w, 1)}%</b> of ${fmt(j.records, 0)} records within 5 min${dly.wholeMinutes ? " (whole minutes)" : ""}`
    + ` · the target needs <b>95%</b>`;
}

function renderHist(d) {
  const svg = $("h-chart"), hist = d.histogram, total = hist.reduce((a, b) => a + b, 0);
  if (!total) { svg.innerHTML = '<text x="280" y="160" text-anchor="middle" class="axis">No data yet</text>'; setText("h-foot", ""); return; }
  const anim = !dly.animated;
  const W = 560, H = 320, L = 40, R = 40, T = 50, B = 46, n = hist.length, slot = (W - L - R) / n;
  const pct = hist.map((c) => 100 * c / total), top = Math.min(100, Math.max(20, Math.ceil(Math.max(...pct) * 1.12 / 20) * 20));
  const Y = (v) => T + (H - T - B) * (1 - v / top);
  const inBins = dly.wholeMinutes ? 6 : 5;
  let s = "";
  for (let i = 0; i <= 4; i++) {
    const v = top * i / 4;
    s += `<line x1="${L}" x2="${W - R}" y1="${Y(v)}" y2="${Y(v)}" class="grid"/>`;
    s += `<text x="${L - 6}" y="${Y(v) + 4}" text-anchor="end" class="axis">${v.toFixed(0)}%</text>`;
  }
  pct.forEach((p, i) => {
    const x = L + i * slot + 3, w = slot - 6, cls = i < inBins ? "bar-g" : i < 15 ? "bar-a" : "bar-r";
    const label = i === 15 ? "15 minutes or more" : `${i}–${i + 1} minutes`;
    s += `<rect x="${x}" y="${Y(p)}" width="${w}" height="${Math.max(0, Y(0) - Y(p))}" rx="2" class="${cls} ${anim ? "rise" : ""}" `
      + `style="animation-delay:${i * 35}ms"><title>${label}: ${fmt(p, 1)}% (${fmt(hist[i], 0)} records)</title></rect>`;
    if (p >= 1.5) s += `<text x="${x + w / 2}" y="${Y(p) - 5}" text-anchor="middle" class="pct">${p.toFixed(0)}%</text>`;
    s += `<text x="${x + w / 2}" y="${H - B + 16}" text-anchor="middle" class="axis">${i === 15 ? "15+" : i}</text>`;
  });
  const tx = L + inBins * slot;
  s += `<line x1="${tx}" x2="${tx}" y1="${T - 12}" y2="${H - B}" class="target"/>`;
  s += `<text x="${tx + 5}" y="${T - 2}" class="tgt">${dly.wholeMinutes ? "5 min, whole minutes" : "5 min"}</text>`;
  s += `<text x="${(L + W - R) / 2}" y="${H - 8}" text-anchor="middle" class="axis">minutes from the event in Entra to searchable</text>`;
  // running total: the share of the records searchable by then; the target asks for 95% by 5 minutes
  const Yc = (v) => T + (H - T - B) * (1 - v / 100);
  let cum = 0, cross = null;
  const pts = [[L, Yc(0)]];
  pct.forEach((p, i) => {
    if (cross === null && cum + p >= 95) cross = L + (Math.min(i, 15) + (p ? (95 - cum) / p : 0) * (i < 15 ? 1 : 0.5)) * slot;
    cum += p;
    pts.push([L + (i < 15 ? i + 1 : 16) * slot, Yc(Math.min(cum, 100))]);
  });
  const inside = pct.slice(0, inBins).reduce((a, b) => a + b, 0);
  s += `<line x1="${L}" x2="${W - R}" y1="${Yc(95)}" y2="${Yc(95)}" class="p95-line"/>`;
  [0, 50, 95].forEach((v) => {
    s += `<text x="${W - R + 6}" y="${Yc(v) + 4}" class="cum-ax ${v === 95 ? "b" : ""}">${v}%</text>`;
  });
  s += `<text x="4" y="${T - 16}" class="axis">per minute</text>`;
  s += `<text x="${W - 2}" y="${T - 16}" text-anchor="end" class="cum-l">running total</text>`;
  s += `<polyline points="${pts.map((q) => q.map((v) => v.toFixed(1)).join(",")).join(" ")}" class="cum ${anim ? "fade" : ""}"/>`;
  s += `<circle cx="${tx}" cy="${Yc(inside)}" r="4" class="cum-pt"><title>${fmt(inside, 1)}% of the records by 5 minutes</title></circle>`;
  s += `<circle cx="${tx}" cy="${Yc(95)}" r="6" class="tgt-pt"><title>The target: 95% of the records by 5 minutes</title></circle>`;
  if (cross !== null) {
    s += `<circle cx="${cross}" cy="${Yc(95)}" r="4.5" class="cum-pt"><title>95% of the records are searchable by ${dur(d.journey.p95)} (the p95)</title></circle>`;
    s += `<text x="${Math.min(cross + 8, W - R - 4)}" y="${Yc(95) + 16}" text-anchor="${cross + 150 > W - R ? "end" : "start"}" class="cum-b">p95 ${dur(d.journey.p95)}</text>`;
  }
  s += `<text x="${L}" y="18" class="ann ${inside >= 95 ? "g" : "r"}">${inside.toFixed(1)}% within 5 min · target 95%</text>`;
  s += `<text x="${W - R}" y="18" text-anchor="end" class="ann r">${pct[15].toFixed(1)}% take 15 min or more</text>`;
  svg.innerHTML = s;
  setText("h-foot", "Bars: the share of records per minute of delay. Line: the running total – the target needs it at 95% "
    + `(red circle) by 5 minutes; ${inside >= 95 ? `it is at ${fmt(inside, 1)}% by then, so the target is met`
      : `it reaches 95% only at ${dur(d.journey.p95)}`}. The spread comes from Entra's export; `
    + "the pipeline adds under a second to every record.");
}

function miniTrack(t) {
  const W = 300, max = TYPE_AXIS_MIN * 60, X = (sec) => 4 + (W - 8) * Math.min(Math.max(sec, 0), max) / max, y = 15;
  const tg = targetOf(t.p95), tx = X(tg.limit), ex = X(t.p95);
  let s = `<rect x="4" y="${y - 5}" width="${W - 8}" height="10" rx="5" class="trk-bg"/>`;
  s += `<rect x="4" y="${y - 5}" width="${ex - 4}" height="10" rx="5" class="trk-entra"/>`;
  if (!tg.met && ex > tx) s += `<rect x="${tx}" y="${y - 5}" width="${ex - tx}" height="10" rx="5" fill="url(#dly-hatch)"/>`;
  s += `<rect x="${X(t.p50) - 1}" y="${y - 3}" width="2" height="6" rx="1" class="trk-med"/>`;
  s += `<rect x="${ex - 1.5}" y="${y - 8}" width="3" height="16" rx="1" class="trk-hub"/>`;
  s += `<line x1="${tx}" x2="${tx}" y1="1" y2="29" class="target"/>`;
  if (t.p95 > max) s += `<path d="M${W - 12} ${y - 6} L${W - 2} ${y} L${W - 12} ${y + 6} Z" fill="#D13438"/>`;
  return `<svg class="mini" viewBox="0 0 ${W} 30"><title>p95 ${dur(t.p95)} · median ${dur(t.p50)} · Event Hubs → searchable p95 ${secs(t.hubP95)}</title>${s}</svg>`;
}

function axisSvg() {
  const W = 300, X = (m) => 4 + (W - 8) * m / TYPE_AXIS_MIN;
  const ticks = [0, 5, 10].map((m) => `<text x="${X(m)}" y="13" text-anchor="${m ? "middle" : "start"}" class="axis">${m} min</text>`).join("");
  return `<svg class="mini" viewBox="0 0 ${W} 18" style="height:18px">${ticks}</svg>`;
}

function minibar(t) {
  const g = within(t), a = Math.max(0, t.b5to15 - (g - t.within5));
  const parts = [["g", g, dly.wholeMinutes ? "within 5 min (whole minutes)" : "within 5 min"], ["a", a, "5–15 min"],
    ["r", t.b15to60, "15–60 min"], ["d", t.over60, "over 60 min"]];
  return parts.filter((p) => p[1] > 0).map((p) => `<span class="${p[0]}" style="width:${p[1]}%" title="${p[2]}: ${fmt(p[1], 1)}%"></span>`).join("");
}

function typeRow(t, isAll, count) {
  const w = within(t), cls = w >= 95 ? "good" : w >= 80 ? "mid" : "bad", tg = targetOf(t.p95), ok = tg.met;
  const few = !isAll && t.records < 100 ? '<span class="few" title="Under 100 records in the window: the percentiles can swing">few</span>' : "";
  const name = isAll ? "All log types" : (LOG_NAMES[t.category] || t.category);
  const tech = isAll ? `${count} log types in the window` : t.category;
  return `<div class="trow ${isAll ? "all" : ""} ${dly.open.has(t.category) ? "open" : ""}" data-cat="${esc(t.category)}" title="Click for the trend and details">
    <div class="tname"><b>${esc(name)}</b><span>${esc(tech)}</span></div>
    <div class="num">${fmt(t.records, 0)}${few}</div>
    <div>${miniTrack(t)}</div>
    <div class="num"><b class="${ok ? "" : "p95-bad"}">${mclock(t.p95)}</b> <small>· ${mclock(t.p50)}</small></div>
    <div><span class="chip" title="Event Hubs → searchable, p95">${secs(t.hubP95)}</span></div>
    <div><span class="w5 ${cls}">${fmt(w, 0)}%</span><div class="minibar">${minibar(t)}</div></div>
    <div class="verdict ${ok ? "ok" : "no"}" title="${ok ? "p95 within the target" : "p95 " + tg.value + ", " + tg.gap + " over the target"}">${ok ? "✓" : "✗"}</div>
  </div><div class="tdetail" data-detail="${esc(t.category)}"></div>`;
}

function renderTypes(d) {
  const j = d.journey, types = d.types;
  if (!types.length) { $("types").innerHTML = '<div class="muted">No real Entra records in this window yet.</div>'; return; }
  const n = types.reduce((a, t) => a + t.records, 0);
  const avg = (k) => types.reduce((a, t) => a + t[k] * t.records, 0) / n;
  const all = { category: "All log types", records: j.records, entraP50: j.entraP50, p50: j.p50, p95: j.p95, p99: j.p99, hubP95: j.hubP95,
    within5: j.within5, within5Whole: j.within5Whole, b5to15: avg("b5to15"), b15to60: avg("b15to60"), over60: avg("over60"),
    entraP95: j.entraP95, hubP50: j.hubP50 };
  const head = `<div class="trow thead"><div>Log type</div><div>Records</div><div>${axisSvg()}</div><div>p95 · median</div>`
    + `<div>Pipeline p95</div><div>Within 5 min</div><div title="Is the p95 within 5 minutes?">Target met</div></div>`;
  $("types").innerHTML = head + typeRow(all, true, types.length) + types.map((t) => typeRow(t, false)).join("");
}

function statTable(t) {
  const row = (k, v) => `<tr><th>${k}</th><td>${v}</td></tr>`;
  return '<table class="kv"><tbody>'
    + row("Records", fmt(t.records, 0))
    + row("T0 → T1 inside Entra", `p95 ${dur(t.entraP95)}<br>median ${dur(t.entraP50)}`)
    + row("T1 → T2 pipeline", `p95 ${secs(t.hubP95)} · median ${secs(t.hubP50)}`)
    + row("End to end", `p95 ${dur(t.p95)} · median ${dur(t.p50)}<br>p99 ${dur(t.p99)}`)
    + row("Within 5 min", `${fmt(t.within5, 1)}%<br><small>whole minutes: ${fmt(t.within5Whole, 1)}%</small>`)
    + row("Later", `5–15 min ${fmt(t.b5to15, 1)}%<br>15–60 min ${fmt(t.b15to60, 1)}% · over 60 min ${fmt(t.over60, 1)}%`)
    + "</tbody></table>";
}

function renderDetail(cat) {
  const d = dly.data, el = document.querySelector(`.tdetail[data-detail="${CSS.escape(cat)}"]`);
  if (!d || !el) return;
  const t = cat === "All log types" ? Object.assign({ records: d.journey.records }, d.journey, { category: cat,
    b5to15: 0, b15to60: 0, over60: 0 }) : d.types.find((x) => x.category === cat);
  if (cat === "All log types") {
    const n = d.types.reduce((a, x) => a + x.records, 0) || 1;
    ["b5to15", "b15to60", "over60"].forEach((k) => { t[k] = d.types.reduce((a, x) => a + x[k] * x.records, 0) / n; });
  }
  let right = `<h5>The numbers</h5>${statTable(t)}`;
  if (cat === "SignInLogs" && d.signin.length) {
    right += `<h5 style="margin-top:12px">By result, last 7 days <small>(min:s)</small></h5><table class="res"><thead><tr><th>Result</th><th>Records</th><th>Median</th><th>p95</th></tr></thead><tbody>`
      + d.signin.map((r) => `<tr><td>${esc(RESULT_NAMES[r.result] || "Error " + r.result)} <small>${esc(r.result)}</small></td><td>${r.records}</td>`
        + `<td>${mclock(r.p50)}</td><td>${mclock(r.p95)}</td></tr>`).join("") + "</tbody></table>";
    const late = d.signin.filter((r) => r.result !== "0" && r.p50 > 900);
    if (late.length) right += `<div class="note">Interrupted sign-ins (${late.map((r) => esc(RESULT_NAMES[r.result] || r.result)).join(", ")}) `
      + "arrived 30–40 minutes after the event in this tenant. Small sample: confirm in your own tenant.</div>";
  }
  if (cat === "ServicePrincipalSignInLogs") right += '<div class="note">Includes the latency canary: one real sign-in every minute.</div>';
  el.innerHTML = `<div><h5>p95 and median over the window (minutes)</h5><svg viewBox="0 0 640 230"></svg></div><div>${right}</div>`;
  const pts = (d.trend[cat] || []).map((r) => [Date.parse(r[0]), r[1] / 60, r[2] / 60]);
  chart(el.querySelector("svg"), [
    { name: "median", color: "#2F6FC9", points: pts.map((p) => [p[0], p[1]]) },
    { name: "p95", color: "#C69200", points: pts.map((p) => [p[0], p[2]]) },
  ], { yfmt: (v) => v.toFixed(1) + " min", xfmt: d.window === "1h" ? hhmm : dayhh, minMax: 6, refs: [{ v: 5, label: "target 5 min" }] });
}

function renderTakeaways(d) {
  const j = d.journey, el = $("takeaways");
  if (!el || !j.records) return;
  const solid = d.types.filter((t) => t.records >= 100).sort((a, b) => within(b) - within(a));
  const tg = targetOf(j.p95);
  const items = [
    `At the 95th percentile, <b>${fmt(shareP95(j), 1)}%</b> of the delay is spent inside Microsoft Entra. The pipeline adds `
      + `<b>${secs(j.hubP95)}</b> (p95) to every record, whatever the log type.`,
    `The target needs <b>95%</b> of records within 5 minutes; Entra's export delivers <b>${fmt(j.within5, 0)}%</b> here `
      + `(<b>${fmt(j.within5Whole, 0)}%</b> counted in whole minutes). The p95 is <b>${tg.value}</b>, `
      + `${tg.gap} ${tg.met ? "under" : "over"} the target.`,
  ];
  if (solid.length > 1) {
    const best = solid[0], worst = solid[solid.length - 1];
    items.push(`Fastest busy log type: <b>${esc(LOG_NAMES[best.category] || best.category)}</b>, ${fmt(within(best), 0)}% within 5 min. `
      + `Slowest: <b>${esc(LOG_NAMES[worst.category] || worst.category)}</b>, ${fmt(within(worst), 0)}%.`);
  }
  if (d.histogram[0] === 0) items.push("No record became searchable within its first minute: Entra holds every record for a while before export.");
  el.innerHTML = `<h5>Key takeaways</h5><ul>${items.map((i) => `<li>${i}</li>`).join("")}</ul>`;
}

function renderDelay() {
  const d = dly.data;
  if (!d) return;
  renderJourney(d); renderStats(d); renderHist(d); renderTypes(d); renderTakeaways(d);
  dly.open.forEach((c) => renderDetail(c));
  dly.animated = true;
  setText("updated", `Updated ${wib(d.updated)} WIB · ${fmt(d.journey.records, 0)} real Entra records · window: ${WINDOW_NAMES[d.window]}`);
}

async function loadDelay() {
  try {
    dly.data = await api("/api/delay?window=" + dly.window);
    renderDelay();
  } catch (e) {
    setText("updated", "Could not refresh: " + e.message);
  }
}

async function loadTeaser() {
  try {
    const j = (await api("/api/delay?window=24h")).journey;
    if (!j.records) return;
    $("teaser-text").innerHTML = `At the 95th percentile, <b class="e">${fmt(shareP95(j), 1)}%</b> of the delay happens inside `
      + `Microsoft Entra, before Event Hubs · Event Hubs → searchable takes <b class="h">${secs(j.hubP95)}</b> · see it per log type`;
  } catch (e) { /* keep the default text */ }
}

function initDelay() {
  document.querySelectorAll("#win button").forEach((b) => {
    b.onclick = () => {
      document.querySelectorAll("#win button").forEach((x) => x.classList.toggle("on", x === b));
      dly.window = b.dataset.w; dly.animated = false; dly.open.clear();
      loadDelay();
    };
  });
  $("wholeminutes").onchange = (e) => { dly.wholeMinutes = e.target.checked; renderDelay(); };
  $("types").onclick = (ev) => {
    const row = ev.target.closest(".trow");
    if (!row || row.classList.contains("thead")) return;
    const cat = row.dataset.cat;
    if (dly.open.has(cat)) dly.open.delete(cat); else dly.open.add(cat);
    row.classList.toggle("open");
    if (row.classList.contains("open")) renderDetail(cat);
  };
  loadDelay();
  setInterval(loadDelay, 60000);
}

if (document.body.dataset.page === "present") initPresent();
if (document.body.dataset.page === "operate") initOperate();
if (document.body.dataset.page === "delay") initDelay();
