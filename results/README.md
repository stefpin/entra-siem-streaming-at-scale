# Test results

Evidence collected by [`scripts/ops/60-evidence.ps1`](../scripts/ops/60-evidence.ps1),
[`65-premium-test.ps1`](../scripts/ops/65-premium-test.ps1) and [`66-growth-test.ps1`](../scripts/ops/66-growth-test.ps1)
during the tests of 23–27 November 2026 (times in UTC+7 unless a column says UTC). Methodology and the full write-up are
in [docs/TESTING.md](../docs/TESTING.md) and [docs/ENTRA-EXPORT-LATENCY.md](../docs/ENTRA-EXPORT-LATENCY.md).

> [!NOTE]
> Tests A to C replayed a measured enterprise day. Their per-minute and per-hour volume series are not published, so
> the shape of that day stays private. Their summaries, completeness, throttling and delay statistics are published. Test D
> ran at flat rates and is published in full. Resource-name suffixes are replaced with `xxxxx`.

## Layout

| Folder | Test | Key files |
|---|---|---|
| [`raw/A-light-baseline`](raw/A-light-baseline) | A: light load (18 GB/day), a 24-hour evidence window | `summary.txt`, `completeness.csv`, `latency_buckets.csv` |
| [`raw/B-24h-real-volume-standard`](raw/B-24h-real-volume-standard) | B: 24 h at the reference day's volume on Event Hubs Standard (32 TU), including the 36-minute SIEM-outage drill | `summary.txt`, `throttling_by_minute.csv`, `bursts.csv` |
| [`raw/C-side-by-side-standard`](raw/C-side-by-side-standard) · [`raw/C-side-by-side-premium`](raw/C-side-by-side-premium) | C: Standard (32 TU) and Premium (4 PU) side by side for 24 h, same load | `summary.txt`, `completeness.csv`, `throttling_by_minute.csv` |
| [`raw/D-growth-premium`](raw/D-growth-premium) | D: stepped growth on Premium with 100 partitions (23 → 228 MB/s) | `steps_report.csv`, `summary.txt`, per-step 1-minute metrics |
| [`delay`](delay) | Delay of real Entra records, 23–27 Nov | `delay_windows.json`, `delay_by_type_all.json`, `delay_by_hour_all.json`, `delay_histogram_all.json`, `export_detail.json` |

## File reference

| File | Content |
|---|---|
| `summary.txt` | Volume on four meters, completeness, throttling by operation and code, pipeline delay, pass marks |
| `completeness.csv` | Per generator: expected, unique, missing and duplicate records, delivered %, GB, ledger totals, retries, errors |
| `latency_buckets.csv` | Real Entra records per log type: end-to-end p50/p95/p99, Entra-to-hub p95, hub-to-ADX p95, share in 5/15/60-minute buckets |
| `latency_real.csv` | Demo users and the latency canary: delay per log type |
| `latency_synth.csv` · `pipeline_delay.csv` | Event Hubs → searchable for the synthetic load (per record and per minute) |
| `throttling_by_minute.csv` | Every minute with throttled requests and the operations involved (read, send) from the hub's error logs |
| `bursts.csv` | Start and end of the generator's catch-up bursts |
| `peak_minute.csv` | Busiest minute and average rate into Event Hubs |
| `steps_report.csv` (D) | Per growth step: target and measured MB/s, PU, replicas, ADX nodes, throttled and errors, CPU and memory, pipeline delay, records, missing |
| `eventhubs_1min_*.csv` · `premium_cpu_memory_1min_*.csv` (D) | Azure Monitor metrics per minute for each step |
| `delay/export_detail.json` | Entra export detail: every row vs first copy, re-sent copies, the step split, per type, per hour, per day |

## Reading the summaries

- The 24-hour real-volume summary (B) reports a real-record p95 of 848 s end to end. That figure **includes the
  36-minute SIEM-outage drill**, when records waited in the hub on purpose. The delay statistics in `delay/` leave the
  outage window out.
- `duplicates` in `completeness.csv` counts **retried sends from the generator** that Event Hubs accepted twice. They are
  extra copies, never missing records. A SIEM sees them the same way it sees Entra's own re-sent batches.
- A `FAIL` on "No throttling" on Standard comes from **retried read throttling** (server busy 50011, or the throughput
  allowance 50002 during the outage catch-up). Entra's sends were never throttled, and nothing was lost.
