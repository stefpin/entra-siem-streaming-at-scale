# Operations

Day-to-day running of the reference implementation: load modes, the daily health check, evidence, cost control,
retention, known behaviours, troubleshooting and clean-up. Deployment is covered in [SETUP.md](SETUP.md), the tests in
[TESTING.md](TESTING.md).

All commands run from `scripts\ops` in a PowerShell session where the `DEMO_*` variables are set
([SETUP.md](SETUP.md#step-0-get-the-code-and-set-the-environment)). Times passed to the scripts and shown in the Control
Center are local time in **UTC+7 (WIB)**, the time zone of the reference region.

## Contents

- [Load modes](#load-modes)
- [Switch the load mode](#switch-the-load-mode)
- [Daily health check](#daily-health-check)
- [Collect evidence](#collect-evidence)
- [Cost control](#cost-control)
- [Data retention](#data-retention)
- [Known behaviours](#known-behaviours)
- [Troubleshooting](#troubleshooting)
- [Clean up](#clean-up)

## Load modes

One table, [`config/load-modes.json`](../scripts/config/load-modes.json), drives the generator, the ADX node count and
the Event Hubs throughput units (TU). The scripts and the Control Center read the same file.

| Mode | Label | GB/day | Shape | Generator replicas (vCPU, memory, threads) | ADX nodes | TU base → max | Extra US$/hour | Purpose |
|---|---|---:|---|---|---:|---|---:|---|
| `off` | Off | 0 | flat | 1 (0.25, 0.5 GiB, 2) | 2 | 1 → 10 | 0.0 | Generator idle; real Entra logs and the canary keep flowing |
| `light` (alias `1x`) | Light | 18 | profile | 1 (0.5, 1 GiB, 4) | 2 | 2 → 10 | 0.0 | 24×7 background load on the reference curve |
| `step-50` | Step 50% | 475 | flat | 3 (1.0, 2 GiB, 8) | 4 | 16 → 40 | 1.5 | Calibration: half the busiest 15 minutes of the reference day, held flat (5.5 MB/s) |
| `real-peak` | Real peak | 950 | flat | 6 (1.0, 2 GiB, 8) | 8 | 32 → 40 | 3.8 | The busiest 15 minutes plus 5%, held flat (11 MB/s): calibration and a 2-hour peak soak |
| `step-200` | Step 200% | 1,900 | flat | 8 (1.0, 2 GiB, 8) | 10 | 32 → 40 | 4.8 | Twice the busiest rate (22 MB/s), the level of a catch-up burst at the peak hour; 20 minutes only |
| `real` | Real volume | 435 | profile + bursts | 8 (1.0, 2 GiB, 8) | 8 | 32 → 40 | 4.0 | 24-hour test and demo: the reference day (413 GB) plus 5%, with an hourly catch-up burst |
| `undersized` | Undersized hub | 950 | flat | 6 (1.0, 2 GiB, 8) | 8 | 2 → 10 | 3.1 | Before/after demonstration only: the real peak against a small hub. Throttling is expected; hold 20 minutes, then switch to `real-peak` |

- **GB/day** is decimal GB of Entra-format records per day for all replicas together; for flat modes it is the steady
  rate expressed per day. Each Event Hubs event carries about 73 KB (around 14 records), so every send stays under 1 MB.
- **profile** replays [`config/traffic-profile.json`](../scripts/config/traffic-profile.json), 96 values of 15 minutes.
  The shipped curve is **synthetic**: a smooth business day of about 413 GB, with the busiest 15 minutes at about
  10.3 MB/s and the quietest at about 1.3 MB/s. The tests replayed a measured enterprise day of the same volume and peak,
  which is not published. Light scales the same curve down to 18 GB/day.
- **Bursts** (Real volume only): at 20 minutes past every hour all replicas pause for 180 seconds, then send at twice
  the rate until the pause is made up (about 3 minutes). The hour's volume stays the same. This imitates Entra
  delivering a late export batch.
- **Extra US$/hour** is the approximate list-price cost above Light.
- The calibration modes and `undersized` are optional procedures; the published results don't include them.
- The template accepts 1–40 TU, 2–16 ADX nodes, 1–12 replicas and 1–16 threads. To change a mode, edit the JSON file.

## Switch the load mode

**With the script** (a full redeployment of the core with the mode's settings):

```powershell
.\40-set-load.ps1 -Mode real                 # any mode name from the table
.\40-set-load.ps1 -Mode light                # back to the 24x7 default
.\40-set-load.ps1 -Mode light -TemplatesFile (Resolve-Path .\my-templates.json).Path   # other templates (default: templates\templates.json)
```

**With the Control Center**: *Operate › Load mode* shows each mode's extra cost per hour, asks for confirmation and runs
the change as a job. It raises capacity first (ADX nodes, throughput units), then changes the generator; when going
down it changes the generator first, then lowers capacity.

| What changes | Typical time |
|---|---|
| Generator only | about 2 minutes |
| ADX node count | 10–20 minutes (ingestion continues meanwhile) |
| Switch from `light` to `real` | 15–25 minutes in total |

Allow five minutes after a switch before you read any dashboard. Auto-inflate only ever adds throughput units and never
removes them, so switching back to `light` is what brings the hub back to 2 TU and ADX back to 2 nodes.

Check the generator's own view. It logs one line per minute with `mode=… phase=… achieved=… target=… retries=…
errors=…`:

```powershell
az containerapp logs show -g rg-entra-siem-demo -n ca-esd-generator --tail 50
az containerapp logs show -g rg-entra-siem-demo -n ca-esd-generator --type system   # start-up problems
```

## Daily health check

```powershell
.\45-status.ps1
```

| Section of the output | Healthy |
|---|---|
| Load mode and generator settings | The mode you expect (`LOAD_MODE`, `DAILY_GB`, `SHAPE`, `REPLICAS`, `BURST_EVERY_MIN`) |
| ADX | *Running*, with the mode's node count |
| Event Hubs | The mode's base TU or more, the mode's maximum, `local auth disabled: True` |
| Canary job, last runs | *Succeeded*, one per minute |
| Freshness of each source | Synthetic load and generator ledger under 5 minutes; frequent Entra categories (the canary's `ServicePrincipalSignInLogs`, interactive and non-interactive sign-ins) within about 15–20 minutes. Rare categories can be hours old in a quiet tenant |
| Delay of real demo events (6 h) | `EntraToHub_p95` makes up nearly all of `p95`; `HubToAdx_p95` around a second |
| Event Hubs to searchable (15 min) | `WorstP95` well under 60 s |

The script doesn't cover everything. Check these as well, daily during tests and weekly otherwise.

### Throttling, by error code

The namespace metric **Throttled Requests** is the official count. The diagnostic setting `diag-evhns-errors` sends the
namespace's error logs to the Log Analytics workspace `log-esd-core`, where each throttled request is labelled with its
operation (send or receive) and its code:

| Code | Meaning | What to do |
|---|---|---|
| **50002** | The request is above the namespace's allowance: more ingress or egress than the throughput units allow | Expected while a reader catches up after an outage; auto-inflate adds units on Standard. On **sends**, raise the base TU or move to Premium |
| **50011** | *Server busy*: a transient condition on the service side, **not** caused by too few units | Clients retry within seconds. Seen on Standard even at light load; Premium avoided it in the tests |

```kusto
// Log Analytics workspace log-esd-core
AZMSDiagnosticErrorLogs
| where TimeGenerated > ago(3d) and OperationResult == "ServerBusy"
| extend Code = extract(@"error code : (\d+)", 1, ErrorMessage)
| summarize Requests = sum(ErrorCount) by Minute = bin(TimeGenerated, 1m), ActivityName, Code
```

Throttled **sends** are the ones that matter most, because they push back on Entra's export. Throttled **reads** only
slow the reader, which retries. A few throttled requests per day may not appear in the error logs at all; the metric
remains the count to report.

### Errors, completeness and delay

| Check | Where | Healthy |
|---|---|---|
| Server Errors, User Errors | Namespace metrics (Sum, 1 minute) | 0 most of the time. User errors appear when readers hand partitions over (a reader restarts, or two readers share a consumer group) |
| Incoming vs Outgoing Bytes | Namespace metrics | Outgoing tracks incoming for each reader; a growing gap means a reader is falling behind |
| Completeness | ADX: `Completeness(ago(25h), ago(1h))` | `Missing` 0 for every generator ID. Duplicates are allowed (delivery is at least once); losses are not |
| Pipeline delay | ADX: `PipelineDelay(1h)` | `P95` at most 60 s in every minute |
| Real Entra delay per log type | ADX: `LatencyByCategory(ago(24h), now())` | For information: compare with [ENTRA-EXPORT-LATENCY.md](ENTRA-EXPORT-LATENCY.md). Columns: `Records`, `EndToEndP50/P95/P99`, `EntraToHubP95`, `HubToAdxP95`, `Within5MinPct` and the 5–15, 15–60 and over-60-minute shares, plus an *All log types* row |
| ADX ingestion | ADX metrics *Ingestion utilization* (Avg, Max), *Discovery latency*, *Ingestion volume*; `.show ingestion failures \| where FailedOn > ago(1d)` | Utilization under 70%; no ingestion failures |
| Premium namespaces | Metrics *CPU* and *Memory usage* (Max, 1 minute) | Under 70%; Premium doesn't auto-inflate, so add processing units before that |

Pin these Azure Monitor charts to a dashboard for live use: Incoming Bytes, Outgoing Bytes, Throttled Requests, Server
Errors, User Errors, Incoming Requests and Incoming Messages (Sum, 1 minute) for the namespace, and Ingestion
utilization, Discovery latency and Ingestion volume for ADX. The fallback ADX dashboard queries (tiles 1–9) and the
evidence queries (E1–E10) are in [`adx/queries.kql`](../scripts/adx/queries.kql).

## Collect evidence

`60-evidence.ps1` collects everything needed to prove a test window into `evidence\<yyyyMMdd-HHmm>[-Label]\` (local,
excluded from Git). *Operate › Evidence* in the Control Center produces the same files as a ZIP (window up to 49 hours).

| Parameter | Default | Meaning |
|---|---|---|
| `-StartWib`, `-EndWib` | *(required)* | Window as `'yyyy-MM-dd HH:mm'` in UTC+7. Run at least 15 minutes after the end, or late records make completeness look worse than it is |
| `-ExcludeFromWib`, `-ExcludeToWib` | none | A period (for example an outage drill) left out of `latency_real`, `latency_synth` and `pipeline_delay`; volume, completeness and `latency_buckets` still cover the whole window |
| `-TargetGb` | 413 | Volume pass mark per 24 hours |
| `-ThroughputUnits` | 0 (the current value) | Units the hub had during the window, for *busiest minute as % of capacity*. Collect before you switch back to Light, or pass the value (for example 32) |
| `-NamespaceId` | the core namespace | Report on another namespace (side-by-side and growth tests) |
| `-Database` | `entra_siem` | The ADX database that read that namespace |
| `-Label` | none | Appended to the folder name |

```powershell
.\60-evidence.ps1 -StartWib '2026-12-01 18:00' -EndWib '2026-12-02 18:00' `
    -ExcludeFromWib '2026-12-02 14:00' -ExcludeToWib '2026-12-02 15:00' -ThroughputUnits 32 -Label real-volume
```

| File | Content |
|---|---|
| `summary.txt` | The four volume meters, rate and capacity, completeness, throttling by operation, pipeline delay, real Entra delay, and the pass marks as `[PASS]`, `[FAIL]`, `[CHECK]` or `[REPORT]` |
| `volume_by_hour.csv` | GB and MB/s per hour (synthetic and real records) |
| `completeness.csv` | Per generator ID: expected, unique, missing, duplicates, delivered %, GB, ledger records and GB, retries, errors |
| `latency_real.csv` | Demo users and canary per log type: p50, p95, p99, maximum, and the p95 of each step |
| `latency_buckets.csv` | Every real Entra record per log type: percentiles and the shares within 5, 5–15, 15–60 and over 60 minutes |
| `latency_synth.csv`, `pipeline_delay.csv` | Event Hubs → searchable for the synthetic load, overall and per minute (median and worst minute) |
| `peak_minute.csv`, `bursts.csv` | Busiest and average MB/s; every catch-up burst with its start and end |
| `retries.csv` | Generator retries per minute, marked as *in a minute with throttled requests* or not |
| `eventhubs_metrics.csv`, `eventhubs_metrics_1min.csv` | Namespace metrics per hour and per minute |
| `adx_metrics.csv` | Ingestion volume (for this database), ingestion utilization, discovery latency, events processed, CPU |
| `throttling_by_minute.csv` | Every throttled minute, labelled sends, reads, other or *not in the error logs* |
| `premium_cpu_memory_1min.csv` | Premium namespaces only: CPU and memory per minute |

The outage drill (`50-outage-drill.ps1`) writes its own log to `evidence\outage-test-<yyyyMMdd-HHmm>.txt`; see
[TESTING.md](TESTING.md#test-b-24-hours-at-real-volume-with-a-siem-outage).

## Cost control

| Item | Figure (list price) |
|---|---|
| Light mode, everything running | about **US$33–38 a day**; ADX is about 75% of it |
| Stopping ADX and the viewing VM between demos | saves about **US$25 a day** |
| ADX restart | about **12 minutes** until it's running again |
| Other modes | the *Extra US$/hour* column in [Load modes](#load-modes) |

Stop between demos (switch the generator off first, so no backlog builds up while ADX is stopped):

```powershell
. .\00-variables.ps1; Set-DemoSubscription
$o = Get-CoreOutputs
.\40-set-load.ps1 -Mode off
az rest --method post --url "https://management.azure.com$($o.adxId)/stop?api-version=2023-08-15"
az vm deallocate -g $Rg -n vm-esd-viewer
```

Start again at least 15 minutes before you need it:

```powershell
. .\00-variables.ps1; Set-DemoSubscription
$o = Get-CoreOutputs
az rest --method post --url "https://management.azure.com$($o.adxId)/start?api-version=2023-08-15"
az vm start -g $Rg -n vm-esd-viewer
.\40-set-load.ps1 -Mode light               # once ADX shows Running in .\45-status.ps1
```

While ADX is stopped, Entra keeps exporting and the hub keeps every event for 7 days; ADX catches up from its checkpoint
when it starts. Other savings: delete the test namespaces as soon as a test ends (`65-premium-test.ps1 -Action stop`,
`66-growth-test.ps1 -Action stop`), and remove the viewing VM if you never use it (the Control Center's *Inside the hub*
covers most needs).

## Data retention

| Store | Retention | Set in |
|---|---|---|
| Event hub `entra-logs` | 7 days (168 hours) | `infra/main.bicep` |
| ADX `EntraRaw` (raw export batches) | 7 days | `adx/setup.kql` |
| ADX `EntraEvents` (one row per real record) | 90 days | `adx/setup.kql` |
| ADX `SynthRaw` | 0 days (expanded straight into `SynthEvents`) | `adx/setup.kql` |
| ADX `SynthEvents` | 7 days | `adx/setup.kql` |
| ADX `GeneratorLedger` | 90 days | `adx/setup.kql` |
| ADX test databases `entra_siem_premium`, `entra_siem_growth` | 30-day database default; the table policies above still apply, so synthetic rows expire after 7 days | `infra/premium-test.bicep`, `adx/setup.kql` |
| Growth-test hub | 24 hours | `66-growth-test.ps1` |
| Log Analytics `log-esd-core` | 30 days, with a 1 GB/day ingestion cap | `infra/main.bicep` |
| `evidence\`, `ENVIRONMENT.txt` | Until you delete them (local, excluded from Git) | |

Collect evidence within 7 days of a test: after that, the synthetic records it needs are gone.

## Known behaviours

These are expected, measured and harmless unless stated otherwise.

1. **Server-busy read throttling on Standard, even at light load.** Short episodes of code 50011 on reads, retried
   within seconds, not caused by too few units. In the 24-hour side-by-side test, Standard had 14 such reads in five
   short episodes at no more than 67% load; Premium had none.
2. **Read throttling during a catch-up.** A reader catching up asks for more than the egress allowance (code 50002).
   Auto-inflate adds units on Standard, the reader retries, nothing is lost. After a 36-minute outage the tests saw 251
   such reads, all retried.
3. **User errors when partitions change owner.** When a reader restarts, partitions move between its instances and the
   namespace counts user errors (19 in the 24-hour test). Two readers on one consumer group cause the same, continually,
   which is why every reader gets its own consumer group.
4. **Idle connections are closed by the service.** A send on a connection that sat idle failed once (`EOF occurred in
   violation of protocol`) and was retried. The generator now reconnects any connection idle for more than 30 seconds
   (`IDLE_RECONNECT_SEC`). Retries in minutes without throttled requests are such reconnects, not throttling;
   `60-evidence.ps1` reports them separately.
5. **ADX batches the synthetic load.** Synthetic records are batched for up to 10 seconds, so their Event Hubs →
   searchable delay is tens of seconds, and it grows at very high rates (the growth test's per-minute p95 was 49 s at
   57 MB/s and 109 s at 228 MB/s). Real Entra records use streaming ingestion: p95 0.79 s. This is the stand-in's
   behaviour, not Event Hubs'.
6. **Entra re-sends whole batches.** About 7% of the real rows are copies of batches Entra already delivered, a median
   5.5 minutes later. `EntraEvents` keeps them; count first copies for latency and deduplicate in the SIEM.
7. **Auto-inflate never scales down.** Switch modes with `40-set-load.ps1` or the Control Center to reset the units.
8. **The Log Analytics cap.** At 1 GB/day, container and app logs stop for the rest of the day once the cap is hit.
   The test evidence lives in ADX and Azure Monitor metrics, so nothing essential is lost.
9. **The ADX metric `IngestionVolumeInMB` reports bytes** despite its name; `60-evidence.ps1` converts it correctly.

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| Entra sources stale, synthetic load fresh | Diagnostic setting removed or changed | Check *Entra admin center › Monitoring & health › Diagnostic settings*; rerun `22-entra-diagnostic.ps1` |
| Everything stale (synthetic, ledger and Entra) | ADX stopped, or the data connection is broken | `45-status.ps1` shows the ADX state; start it ([cost control](#cost-control)); check the data connection and `.show ingestion failures` |
| Only the synthetic load is stale | Generator stopped or failing | Generator logs (see [Switch the load mode](#switch-the-load-mode)); select the mode again |
| Throttled requests at light load | Usually code 50011 server-busy reads | Known behaviour 1. If the code is 50002 or the operation is a send, check the TU settings and select the mode again to reset them |
| Generator retries without throttled requests | Reconnects of idle connections | Known behaviour 4; otherwise look for send errors in the generator log |
| Canary runs fail (`AADSTS700213`, `AADSTS70021`, `AADSTS700016`) | Federated credential or app registration missing | Rerun `20-canary-app.ps1` |
| Real volume shows only 10 TU | The auto-inflate ceiling wasn't raised | Switch again, or `.\40-set-load.ps1 -Mode real` |
| `Completeness` shows missing records | Window too recent, ADX still catching up, or records past retention | Use a window that ended 15+ minutes ago, wait for catch-up, stay within 7 days; then check `.show ingestion failures` |
| Pipeline p95 above 60 s at normal rates | ADX under-sized for the mode, or catching up | Check ADX *Ingestion utilization*; select the mode again (it sets the node count) |
| Control Center: *Could not refresh … 403* | Roles for the web app's identity still propagating | Wait 5 minutes |
| Control Center: load job fails with `AuthorizationFailed` | The custom operator role is still propagating | Wait and retry, or use `40-set-load.ps1` |
| Control Center: job shows *interrupted* | The web app restarted during the job | Run it again. After an interrupted outage test, check that ADX is running and start it if not |
| Control Center: *Inside the hub* fails | Consumer group `viewer`, the *Data Receiver* role or the `snet-app` network rule missing | Select the current mode again with `40-set-load.ps1` (it redeploys the core), then rerun `80-deploy-webapp.ps1` |
| Control Center: *Kafka read failed, using AMQP* | The Kafka endpoint wasn't reachable | Harmless: it falls back to AMQP |
| Control Center: tiles show dashes | First minute after a restart | Wait about a minute |
| Delay page: *No real Entra records…* | Quiet hour | Choose 24 hours or 3 days |
| Evidence `summary.txt`: volume shows `[CHECK]` | Window shorter than 24 hours, or a meter below the target | Expected for short windows; otherwise compare the four meters in `summary.txt` |
| Container logs missing in Log Analytics | Daily 1 GB cap reached | Known behaviour 8; resets the next day |

Deployment problems are covered in [SETUP.md](SETUP.md#troubleshooting-the-setup).

## Clean up

> [!WARNING]
> This deletes everything, including all data in ADX. Collect the evidence you need first.

Activate **Security Administrator** and **User Administrator**, then:

```powershell
.\90-cleanup.ps1 -Yes                 # everything
.\90-cleanup.ps1 -Yes -KeepUsers      # keep the demo users
```

Without `-Yes` the script deletes nothing. In order, it removes the Entra diagnostic setting `ds-entra-to-eventhub`, the
demo users (unless `-KeepUsers`), the app registrations `esd-latency-canary` and `esd-demo-control`, the custom role and
its assignments, and finally the resource group, which deletes in the background (about 15 minutes). Test namespaces
and databases from tests C and D live in the same resource group and go with it.

What stays:

- `ENVIRONMENT.txt` and `evidence\` on your workstation. Delete `ENVIRONMENT.txt` yourself; it holds passwords.
- Deleted users and app registrations can be restored in Entra for 30 days.
- The `Microsoft.Kusto` resource provider registration in the subscription.
