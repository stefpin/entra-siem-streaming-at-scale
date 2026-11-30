# Testing

How the reference implementation was tested, how to run the same tests, and what they showed. Four tests ran from 23 to
27 November 2026 in Azure Indonesia Central. Across tests B, C and D, **354,224,056 synthetic records were tracked one
by one and none was lost**. The published evidence is in [`../results/`](../results/README.md); the charts below are
built from it with [`tools/make_charts.py`](../tools/make_charts.py) (`python tools/make_charts.py` from the repository
root).

> [!NOTE]
> The traffic profile shipped in [`config/traffic-profile.json`](../scripts/config/traffic-profile.json) is
> **synthetic**: a smooth business day of about 413 GB, with the busiest 15 minutes at about 10.3 MB/s and the quietest
> at about 1.3 MB/s. The tests replayed a measured enterprise day of the same volume and peak, which is not published.
> A re-run therefore reproduces the volume and the peak, not the exact shape of the tested day.

## Contents

- [What the tests had to prove](#what-the-tests-had-to-prove)
- [Methodology](#methodology)
- [Run the tests](#run-the-tests)
- [Results](#results)
- [What the results mean](#what-the-results-mean)

## What the tests had to prove

| Question | Pass mark |
|---|---|
| Can the hub carry a whole day at enterprise volume? | At least **413 GB in 24 hours** on all four volume meters |
| Is anything lost? | **0 missing** synthetic records |
| Does the pipeline keep up, bursts included? | Event Hubs → searchable **p95 at most 60 s in every minute** |
| Is Entra's export ever pushed back? | **0 throttled sends** |
| Is there headroom? | Busiest minute at most **70% of capacity** (throughput units on Standard; CPU in every minute on Premium, with memory reported alongside) |
| How long until an Entra event is searchable? | **Reported, not a pass mark**: most of it happens inside Entra, outside the pipeline |

`60-evidence.ps1` checks a window against these marks and writes the outcome to `summary.txt` as `[PASS]`, `[FAIL]`,
`[CHECK]` (the window is shorter than 24 hours or below the volume target) or `[REPORT]`. Instead of *0 throttled sends*
it applies a stricter mark, **No throttling**, which fails on any throttled request, retried reads included; the
summary's *Throttled requests by operation* line and `throttling_by_minute.csv` show which operation each throttled
minute belonged to. It also checks the stand-in's own headroom (**ADX ingestion utilisation under 70%**). In the
published summaries, *No throttling* fails on every Standard window (in B and C every throttled request found in the
hub's error logs was a read; test A ran before those logs were switched on), and the ADX mark fails in tests A and B.
Neither means a lost record.

## Methodology

### Every synthetic record can be counted

The generator ([`app/generator.py`](../scripts/app/generator.py)) builds records in Entra's export format from templates
(captured from your tenant by `35-capture-templates.ps1`, or built in). Each generator process picks a random
8-hex-digit **generator ID** when it starts and numbers its records with a **sequence number**, written where Entra puts
a record's ID:

```text
GGGGGGGG-5ee0-4d00-8000-SSSSSSSSSSSS      generator ID + 12-digit sequence number
```

ADX extracts both into `SynthEvents.GenId` and `SynthEvents.Seq`. For each generator, `Completeness(from, to)` computes
`Expected` (last minus first sequence number, plus one), `Unique` (distinct sequence numbers received), `Missing`
(`Expected − Unique`) and `Duplicates` (extra copies from retried sends). Records time-stamped up to 10 minutes either
side of the window still count, so the edges of the window don't create false gaps. A restarted generator gets a new
ID, so sequences never mix.

The generator also keeps a **ledger**: every 10 seconds each generator writes what it sent (records, bytes, events,
requests, retries, errors, mode, target rate and phase) to `GeneratorLedger`. `Completeness` shows the ledger totals
next to the received counts, an independent cross-check of what was sent.

### Three timestamps

| Timestamp | Column | Meaning |
|---|---|---|
| **T0** | `EventTime` | The record's own time: when the sign-in or change happened in Entra (synthetic records: when the generator built the record) |
| **T1** | `EnqueuedTime` | When Event Hubs accepted the event |
| **T2** | `ingestion_time()` | When the record became searchable in ADX |

*Entra's export* is T1 − T0, *the pipeline* (Event Hubs → searchable) is T2 − T1, and *end to end* is T2 − T0. For
synthetic records only T2 − T1 is meaningful; `PipelineDelay()` reports its p50, p95, p99 and maximum per minute.

### Real Entra records and the latency canary

The diagnostic setting exports all 25 categories to the same hub, and ADX expands every exported batch into one row per
record in `EntraEvents`, with streaming ingestion. Besides the tenant's own activity, two sources make sure there is
always something to measure: the **latency canary** (`caj-esd-canary`) signs in as the app `esd-latency-canary` every
minute, and the demo users (`staff01`, `manager01`) sign in during demos. `LatencyByCategory(from, to)` gives the delay
per log type.

Entra sometimes **re-sends whole batches**: about 7% of the rows are copies of records already delivered, a median 5.5
minutes after the first copy. The results therefore count real records two ways: **every row** (what a SIEM receives)
and **the first copy of each record** (keyed on the record ID).

### Four volume meters

| Meter | Source |
|---|---|
| Records in ADX | Sum of `RecordBytes` of synthetic and real records |
| Event Hubs incoming bytes | Namespace metric *Incoming Bytes* |
| ADX ingestion volume | Cluster metric *Ingestion volume* for the database |
| Generator ledger | Bytes the generators say they sent |

The volume mark passes only if all four reach the target, so no single meter can flatter the result.

### Load shape

The `real` load mode sends the reference day plus 5% (435 GB/day) and adds an hourly **catch-up burst** at 20 minutes
past each hour: all replicas pause for 180 seconds, then send at twice the rate until the pause is made up (about three
minutes). The hour's volume is unchanged; the bursts imitate Entra delivering a late batch. See
[OPERATIONS.md](OPERATIONS.md#load-modes) for every mode.

## Run the tests

### Before you start

- The core is deployed and healthy ([SETUP.md](SETUP.md#verification-checklist)), ideally with captured record
  templates.
- All times passed to the scripts are `'yyyy-MM-dd HH:mm'` in UTC+7 (WIB). The dates below are examples.
- Run `60-evidence.ps1` at least 15 minutes after a window ends, and within 7 days (synthetic records expire after 7
  days). Evidence goes to `evidence\` (local, excluded from Git).
- Each 24-hour test at real volume costs roughly US$4 an hour on top of Light; C and D add their test namespaces, extra
  generators and ADX nodes.

### Test A: light baseline

Run Light for 60 hours and collect the evidence for a 24-hour window of it:

```powershell
.\40-set-load.ps1 -Mode light
.\60-evidence.ps1 -StartWib '2026-12-01 15:30' -EndWib '2026-12-02 15:30' -TargetGb 18 -Label light
```

Purpose: the delay of real Entra records with almost no load, as the baseline for the busier tests. `-TargetGb 18`
compares the volume with Light's target instead of the reference day.

### Test B: 24 hours at real volume with a SIEM outage

1. Switch to Real volume. The switch takes 15–25 minutes; allow five more, then start the 24-hour window at the next
   round time.

   ```powershell
   .\40-set-load.ps1 -Mode real
   ```

2. Watch the Control Center or run `.\45-status.ps1` a few times during the day.
3. After the busiest period of the day, run the **outage drill**. It stops ADX (the reader) while the load keeps
   running, starts it again and watches the backlog until the newest synthetic record is under two minutes old. The
   outage lasts the requested minutes plus ADX's start-up time; each step is logged with its time to
   `evidence\outage-test-<yyyyMMdd-HHmm>.txt`. *Operate › Outage test* in the Control Center does the same.

   ```powershell
   .\50-outage-drill.ps1 -Minutes 30
   ```

4. Prove the catch-up with queries **E2** (completeness for a window covering the outage) and **E5** (the catch-up curve
   in 5-minute bins; set `outageStart` and `outageEnd` in UTC) from [`adx/queries.kql`](../scripts/adx/queries.kql).
5. At least 15 minutes after the window ends, and before switching back, collect the evidence. Leave the outage and the
   catch-up out of the delay figures, and pass the base throughput units (auto-inflate raised them during the
   catch-up). The drill log's lines are in WIB; its last line gives the outage window in UTC (add 7 hours).

   ```powershell
   .\60-evidence.ps1 -StartWib '2026-12-01 18:00' -EndWib '2026-12-02 18:00' `
       -ExcludeFromWib '2026-12-02 14:00' -ExcludeToWib '2026-12-02 15:30' -ThroughputUnits 32 -Label real-volume
   .\40-set-load.ps1 -Mode light
   ```

### Test C: Standard and Premium side by side

[`65-premium-test.ps1`](../scripts/ops/65-premium-test.ps1) puts a Premium namespace next to the Standard one. A second
generator sends the same load to it at the same time, and the same ADX cluster reads it into its own database.

```powershell
.\65-premium-test.ps1 -Action hub                 # Premium namespace evhns-esd-prem-<suffix> (4 PU): hub, consumer group, network rules, roles, error logs
.\65-premium-test.ps1 -Action adx                 # + database entra_siem_premium (setup.kql) and data connection dc-entra-logs-premium; ADX running and idle
.\65-premium-test.ps1 -Action gen -Mode light     # optional smoke test: second generator ca-esd-generator-prem at Light
.\65-premium-test.ps1 -Action check -Minutes 15   # completeness and Event Hubs -> searchable p95 of both databases, last 15 minutes
.\65-premium-test.ps1 -Action start               # ADX 10 nodes, Standard 32 TU (auto-inflate 40), Premium 4 PU, then both generators at real
.\65-premium-test.ps1 -Action status              # any time: both hubs, ADX, both generators
```

| Action | Does |
|---|---|
| `capacity` / `load` | The two halves of `start`: capacity first, then load (the order the Control Center uses) |
| `stop` | Deletes the second generator, the data connection and the Premium namespace; keeps the database |

Parameters: `-Mode` (for `gen`, default `light`), `-ProcessingUnits` (default 4), `-AdxNodes` (default 10), `-Minutes`
(for `check`, default 15). After 24 hours, collect the evidence for both namespaces over the same window:

```powershell
# resource ID of the Premium namespace (use your resource group if you changed DEMO_RESOURCE_GROUP)
$prem = az eventhubs namespace list -g rg-entra-siem-demo --query "[?starts_with(name, 'evhns-esd-prem-')].id" -o tsv
.\60-evidence.ps1 -StartWib '2026-12-03 21:00' -EndWib '2026-12-04 21:00' -ThroughputUnits 32 -Label dual-standard
.\60-evidence.ps1 -StartWib '2026-12-03 21:00' -EndWib '2026-12-04 21:00' -NamespaceId $prem -Database entra_siem_premium -Label dual-premium
.\65-premium-test.ps1 -Action stop
.\40-set-load.ps1 -Mode light
```

### Test D: stepped growth on Premium

[`66-growth-test.ps1`](../scripts/ops/66-growth-test.ps1) builds a Premium namespace with **100 partitions** and 24-hour
retention (`evhns-esd-grow-<suffix>`), its own generator (`ca-esd-generator-grow`, flat rate, 73,000-byte events) and
database (`entra_siem_growth`, data connection `dc-entra-logs-growth`). Each step holds for 20 minutes:

| Step | `-RateMBps` | Processing units | Generator replicas | ADX nodes | Represents (about) |
|---|---:|---:|---:|---:|---|
| S1 | 22 | 1 | 8 | 10 | A catch-up burst at the reference day's busiest time |
| S2 | 22 | 2 | 8 | 20 | The same on 2 PU |
| S3 | 54 | 4 | 16 | 20 | 5× the busiest hour |
| S4 | 108 | 4 | 24 | 32 | 10× the busiest hour |
| S5 | 216 | 4 | 48 | 32 | 20× the busiest hour, only if everything is stable |

ADX was scaled up during S2 and S4: the stand-in needed more nodes as the rate rose; the hub didn't. Typical sequence:

```powershell
.\66-growth-test.ps1 -Action std-light                  # Standard side to Light first, ADX untouched
.\66-growth-test.ps1 -Action hub -ProcessingUnits 1     # growth namespace, hub, roles, error logs
.\66-growth-test.ps1 -Action adx                        # + database, tables and data connection
.\66-growth-test.ps1 -Action adxnodes -AdxNodes 10      # 10-20 minutes, ingestion continues (waits up to 45 minutes)

# S1: 22 MB/s on 1 PU
.\66-growth-test.ps1 -Action gen -RateMBps 22 -Replicas 8
.\66-growth-test.ps1 -Action status                     # hub in/out MB/s, throttling, CPU and memory, ledger, pipeline p95
.\66-growth-test.ps1 -Action mark -Label S1 -FromWib '2026-12-05 21:00' -ToWib '2026-12-05 21:20' -Note '22 MB/s on 1 PU'

# S2: the same rate on 2 PU
.\66-growth-test.ps1 -Action pu -ProcessingUnits 2      # about 30 seconds
.\66-growth-test.ps1 -Action adxnodes -AdxNodes 20
.\66-growth-test.ps1 -Action mark -Label S2 -FromWib '2026-12-05 21:25' -ToWib '2026-12-05 21:45'

# S3: 54 MB/s on 4 PU
.\66-growth-test.ps1 -Action pu -ProcessingUnits 4
.\66-growth-test.ps1 -Action gen -RateMBps 54 -Replicas 16
.\66-growth-test.ps1 -Action mark -Label S3 -FromWib '2026-12-05 22:10' -ToWib '2026-12-05 22:30'

# S4 and S5 the same way: -RateMBps 108 -Replicas 24, then -RateMBps 216 -Replicas 48, with -Action adxnodes -AdxNodes 32
.\66-growth-test.ps1 -Action report                     # evidence\<yyyyMMdd-HHmm>-growth\
.\66-growth-test.ps1 -Action stop                       # deletes generator, data connection and namespace; keeps the database
```

Start each step's window only after the new generator revision is running: during a change, old and new replicas
briefly overlap and send together. `report` writes `steps.csv`, `steps_report.csv`, `summary.txt` and, per step,
`eventhubs_1min_<label>.csv` and `premium_cpu_memory_1min_<label>.csv`. Other parameters: `-Threads` (default 8).

### Optional: calibration and the undersized hub

`step-50`, `real-peak` and `step-200` hold flat rates to calibrate the generator and ADX before a 24-hour test;
`undersized` shows the real peak against a 2-TU hub (throttling expected, 20 minutes, then switch to `real-peak`).
These are procedures, not part of the published results. See [OPERATIONS.md](OPERATIONS.md#load-modes).

## Results

### At a glance

| Test | What ran | Result |
|---|---|---|
| **A** | Light baseline, 18 GB/day, 60 hours, Standard | Baseline for the delay of real records: p95 10:00 end to end |
| **B** | Real volume for 24 hours with a 36-minute SIEM outage, Standard 32 TU (auto-inflate 40), 32 partitions, 7-day retention | 459.9 GB, 85,061,635 records, **0 missing**; 269 throttled requests, every logged one a read, never a send from Entra |
| **C** | Standard 32 TU and Premium 4 PU side by side for 24 hours, same load | **0 missing** on both; Standard 14 server-busy reads, Premium **0** throttled |
| **D** | Stepped growth on Premium with 100 partitions, up to 228.2 MB/s | 99,023,221 records, **0 missing, 0 throttled**, at most 21% CPU in a step |
| **B + C + D** | | **354,224,056 records tracked, 0 lost** |

### Results of test A: light baseline

The evidence covers a 24-hour window of the 60-hour run ([`raw/A-light-baseline`](../results/raw/A-light-baseline)):
0 missing, and the pipeline and capacity marks passed. Its volume mark reads `[CHECK]` because that summary compared
Light's 18 GB/day with the 413 GB reference day. Test A's main value is the delay of real records at almost no load:
an end-to-end p95 of 10:00 over the whole 60 hours (see [below](#delay-of-real-entra-records)).

### Results of test B: real volume on Standard

| Pass mark | Result |
|---|---|
| At least 413 GB in 24 hours on all four meters | **Pass**: 459.9 GB into Event Hubs (Real volume: the reference day plus 5%, with hourly catch-up bursts at 2×) |
| 0 missing | **Pass**: 85,061,635 records, 0 missing |
| Pipeline p95 at most 60 s in every minute | **Pass** (see [`summary.txt`](../results/raw/B-24h-real-volume-standard/summary.txt)) |
| 0 throttled sends | **Pass**: 269 throttled requests in total; every one in the error logs was a read (262 logged, 7 not logged); never a send from Entra |
| Busiest minute at most 70% of capacity | **Pass**: 67% of 32 TU |

The **SIEM outage** lasted 36 minutes. Event Hubs kept every event; when the reader came back it caught up at up to
about 93 MB/s. Auto-inflate raised the hub from 32 to 40 TU, and 251 reads were throttled during the catch-up (code
50002, above the read allowance). All were retried and nothing was lost. When the reader restarted, its partitions
changed owner and the namespace counted 19 user errors, again without loss.

> [!NOTE]
> The real-record line in B's `summary.txt` includes the outage window, when records waited in the hub on purpose. The
> delay figures below leave it out.

### Results of test C: Standard and Premium side by side

| | Standard, 32 TU (auto-inflate 40) | Premium, 4 PU |
|---|---|---|
| Records tracked | 85,068,461 | 85,070,739 |
| Missing | 0 | 0 |
| Throttled requests | 14 reads in five short episodes, code 50011 (*server busy*), each retried within seconds | 0 |
| Cause | Transient service-side condition at or below 67% load, not too few throughput units | — |
| Busiest minute | 67% of 32 TU | 2% CPU, 6% memory |
| Pipeline p95 at most 60 s in every minute | Pass | Pass |

Both namespaces carried the same day without loss. Premium did it without a single throttled request and with almost all
of its capacity unused.

### Results of test D: stepped growth on Premium

![Throughput and CPU per growth step](images/growth-throughput.png)

| Step | Average rate into Event Hubs | Processing units | CPU (max) | Event Hubs → searchable in ADX (median of the per-minute p95) |
|---|---:|---:|---:|---:|
| S1 | 23.2 MB/s | 1 | 17% | 30–31 s |
| S2 | 23.2 MB/s | 2 | 9% | 30–31 s |
| S3 | 57 MB/s | 4 | 6% | 49 s |
| S4 | 114.9 MB/s | 4 | 11% | 78 s |
| S5 | 228.2 MB/s | 4 | 21% | 109 s |

- **99,023,221 records, 0 missing, 0 throttled, 0 server or user errors** across the steps. Measured rates are slightly
  above the `-RateMBps` targets.
- Memory peaked at 27% on 1 PU (S1), 22% on 2 PU (S2) and 11% at 228.2 MB/s on 4 PU (S5).
- The single highest minute, **322.5 MB/s**, came while old and new generator replicas overlapped between steps; it
  used 30% CPU.
- From 57 MB/s upwards, the stand-in's Event Hubs → searchable p95 went past 60 s in some minutes. That is ADX's
  ingestion batching, not Event Hubs: the hub sent data out as fast as it came in.

### Delay of real Entra records

All real Entra records from 23 to 27 November 2026, with the outage window left out:

![Distribution of the end-to-end delay](images/delay-distribution.png)

| | Every row (what a SIEM receives) | First copy of each record |
|---|---:|---:|
| Rows or records | 69,184 | 64,154 |
| Median end to end | 4:05 | 4:00 |
| p95 end to end | **9:35** | **6:44** |
| p99 end to end | 15:31 | 10:16 |
| Within 5 minutes | 76.0% | 81.8% |
| Within 5 minutes, counted in whole minutes | 86.7% | 93.0% |

*Counted in whole minutes* means a delay of 5 minutes 59 seconds still counts as 5 minutes, as some SIEM queries count.

![Every row versus first copy](images/two-ways-to-count.png)

Where the time goes (every row):

| Step | p95 |
|---|---:|
| Entra's own export (event → Event Hubs) | 9:33 |
| Event Hubs → searchable in ADX | 0.79 s, at every load |

![Where the time goes](images/where-the-time-goes.png)

The end-to-end p95 per test window, every row:

| Window | p95 |
|---|---:|
| Light (test A) | 10:00 (599.9 s) |
| Real volume (test B) | 9:11 (550.9 s) |
| Side by side (test C) | 8:38 (517.7 s) |

Neither part grew with load: the end-to-end p95 was lowest in the two heavy windows, and Event Hubs → searchable stayed
at 0.79 s. The per-type, per-hour and per-day figures are in [`results/delay/`](../results/delay), and
[ENTRA-EXPORT-LATENCY.md](ENTRA-EXPORT-LATENCY.md) explains the export behaviour in depth.

## What the results mean

1. **Zero loss is proven**, record by record: 0 of 354,224,056 synthetic records missing, including a 36-minute SIEM
   outage and steps up to 228.2 MB/s.
2. **Standard carries the reference day, with caveats.** Its busiest minute used 67% of 32 TU and Entra's sends were
   never throttled, but reads saw short *server busy* episodes even below 70% load. They were retried and harmless, but
   they are throttling.
3. **Premium had no throttling and plenty of headroom.** 0 throttled requests side by side, and one processing unit
   carried 23.2 MB/s at 17% CPU. Premium doesn't auto-inflate, so alert at 70% CPU or memory and add units. Sizing and
   prices: [SIEM-INTEGRATION.md](SIEM-INTEGRATION.md#size-the-hub).
4. **The pipeline is not where the minutes go.** Event Hubs → searchable p95 was 0.79 s for real records at every
   load; Entra's own export accounted for a p95 of 9:33. A p95 under 5 minutes end to end can't be met on any delivery
   path, because the delay is created inside Entra before export. Commit to the part you control, and report Entra's
   export delay per log type.
