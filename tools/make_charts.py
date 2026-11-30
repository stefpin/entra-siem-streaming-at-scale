"""Builds the charts in docs/images from the published test results (results/). Run: python tools/make_charts.py"""
import csv
import json
import os

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402

ROOT = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
RES = os.path.join(ROOT, "results")
IMG = os.path.join(ROOT, "docs", "images")
os.makedirs(IMG, exist_ok=True)

BLUE, NAVY, GOLD, GREEN, GREY, AMBER, RED = "#0078D4", "#243A5E", "#FFB900", "#107C10", "#8A8886", "#C69200", "#C42B1C"
plt.rcParams.update({"font.family": "Segoe UI", "font.size": 11, "axes.spines.top": False, "axes.spines.right": False,
                     "axes.titleweight": "bold", "axes.titlesize": 13, "axes.titlelocation": "left"})


def load(path):
    with open(os.path.join(RES, path), encoding="utf-8-sig") as f:
        return json.load(f)


def save(fig, name):
    fig.savefig(os.path.join(IMG, name), dpi=160, bbox_inches="tight", facecolor="white")
    plt.close(fig)
    print("wrote", name)


# 1. Growth on Premium: throughput and CPU per step
with open(os.path.join(RES, "raw", "D-growth-premium", "steps_report.csv"), encoding="utf-8-sig") as f:
    steps = list(csv.DictReader(f))
labels = [f"{s['Step'].split('-')[0]}\n{s['PU']} PU" for s in steps]
mbps = [float(s["InAvgMBps"]) for s in steps]
cpu = [float(s["CpuMaxPct"]) for s in steps]
fig, ax = plt.subplots(figsize=(9, 4.6))
bars = ax.bar(labels, mbps, color=BLUE, width=0.6)
for b, v, c in zip(bars, mbps, cpu):
    ax.text(b.get_x() + b.get_width() / 2, v + 4, f"{v:.0f} MB/s\nCPU {c:.0f}%", ha="center", va="bottom", fontsize=10.5,
            color=NAVY, fontweight="bold")
ax.set_ylabel("Into Event Hubs, MB/s (20-minute average)")
ax.set_ylim(0, 280)
ax.set_title("Event Hubs Premium growth test: 0 lost, 0 throttled, at most 21% CPU")
ax.text(0, -0.2, f"{sum(int(s['Records']) for s in steps):,} records across the steps, 0 missing, 0 errors. "
        "Premium namespace with 100 partitions.", transform=ax.transAxes, fontsize=9.5, color=GREY)
save(fig, "growth-throughput.png")

# 2. Where the time goes: median and p95 of real Entra records, Entra's export vs Event Hubs to searchable
w = load("delay/delay_windows.json")["all"]
fig, ax = plt.subplots(figsize=(9, 2.9))
rows = [("p95", w["E95"], w["H95"]), ("median", w["E50"], w["H50"])]
for i, (lab, e, h) in enumerate(rows):
    ax.barh(i, e / 60, color=NAVY, height=0.55)
    ax.barh(i, max(h / 60, 0.06), left=e / 60, color=GOLD, height=0.55)
    ax.text(e / 60 / 2, i, f"Entra's export  {e / 60:.1f} min", ha="center", va="center", color="white", fontweight="bold")
    ax.text(e / 60 + 0.15, i, f"+ {h:.1f} s Event Hubs → searchable", va="center", color=AMBER, fontweight="bold")
ax.set_yticks(range(len(rows)), [r[0] for r in rows])
ax.set_xlim(0, 14.5)
ax.set_xlabel("minutes from the event in Entra (T0)")
ax.set_title(f"Over 99.7% of the delay is created inside Entra ({w['Records']:,} real records)")
save(fig, "where-the-time-goes.png")

# 3. Delay distribution of real Entra records (whole minutes, end to end)
hist = {h["Bin"]: h["Records"] for h in load("delay/delay_histogram_all.json")}
total = sum(hist.values())
bins = list(range(16))
pct = [100.0 * hist.get(b, 0) / total for b in bins]
colors = [BLUE if 1 <= b <= 4 else ("#9CC9F0" if b < 15 else AMBER) for b in bins]
fig, ax = plt.subplots(figsize=(9, 4))
ax.bar([f"{b}" if b < 15 else "15+" for b in bins], pct, color=colors)
ax.set_xlabel("minutes from the event to searchable (whole minutes)")
ax.set_ylabel("share of records, %")
ax.set_title("Most records arrive 2–5 minutes after the event; a long tail sets the p95")
save(fig, "delay-distribution.png")

# 4. Two ways to count: every row vs each record once (first copy)
x = load("delay/export_detail.json")
f1 = x["first"]
vals = [("median", w["T50"], f1["T50"]), ("p95", w["T95"], f1["T95"]), ("p99", w["T99"], f1["T99"])]
fig, ax = plt.subplots(figsize=(9, 3.8))
idx = range(len(vals))
ax.bar([i - 0.18 for i in idx], [v[1] / 60 for v in vals], width=0.36, color=GREY, label="every row Entra sends")
ax.bar([i + 0.18 for i in idx], [v[2] / 60 for v in vals], width=0.36, color=GREEN, label="each record once (first copy)")
for i, v in enumerate(vals):
    ax.text(i - 0.18, v[1] / 60 + 0.2, f"{v[1] / 60:.1f}", ha="center", fontsize=10)
    ax.text(i + 0.18, v[2] / 60 + 0.2, f"{v[2] / 60:.1f}", ha="center", fontsize=10, color=GREEN, fontweight="bold")
ax.axhline(5, color=RED, lw=1.2, ls="--")
ax.text(-0.5, 5.15, "5 min", color=RED, ha="left", fontsize=10)
ax.set_xticks(list(idx), [v[0] for v in vals])
ax.set_ylabel("minutes, event to searchable")
ax.legend(frameon=False, loc="upper left")
copies = 100.0 * x["bytes"]["LaterRows"] / x["bytes"]["Rows"]
ax.set_title(f"About {copies:.0f}% of rows are re-sent copies; counted once, the p95 is {f1['T95'] / 60:.1f} min")
save(fig, "two-ways-to-count.png")
