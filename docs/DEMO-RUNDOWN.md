# Demo rundown

How to present a convincing 30–45-minute live demo with the **Demo Control Center**: what to prepare, what each screen
means, a timed script with talking points, likely questions with good answers, and what to do when something fails.
It assumes everything in [SETUP.md](SETUP.md) is deployed and healthy.

The demo answers four questions, each with a measured result:

| Question | Answer from the tests ([TESTING.md](TESTING.md)) |
|---|---|
| Can the pipeline carry the real volume, bursts included, without losing a record? | Yes. 354,224,056 synthetic records tracked one by one across the tests, **0 lost** |
| Will it throttle, and what size is needed? | Standard 32 TU carried the real day with its busiest minute at 67% and a few **retried** read throttles, never on Entra's sends. Premium showed **0** throttled requests |
| What happens when the SIEM is down? | The hub keeps everything. After a 36-minute reader outage the reader caught up at up to ~93 MB/s with **0 lost** |
| How fast is a record searchable? | Event Hubs → searchable in **0.79 s** (p95). Entra's own export takes minutes before that (median end to end **4:05**), so a p95 under 5 minutes can't be met on any delivery path |

## Choose the load mode

| Goal of the session | Mode | Notes |
|---|---|---|
| Show the volume story live: MB/s with hourly bursts, capacity used, 24-hour volume against the 413 GB reference day | `real` | About US$4 an hour on top of Light (the value in [`load-modes.json`](../scripts/config/load-modes.json)). The switch takes 15–25 minutes because ADX adds nodes. Switch a full day ahead if the 24-hour volume tile should show a whole day |
| Delay story and live sign-ins only | `light` | The 24×7 default. Entra's export delay doesn't depend on the synthetic load: the end-to-end p95 of real Entra records was between 8:38 and 10:00 in every test window, light or full volume |

Switch with `.\40-set-load.ps1 -Mode real` or *Operate › Load mode* ([OPERATIONS.md](OPERATIONS.md#load-modes)), and
switch back to `light` after the demo.

## Preparation checklist

### The day before

- [ ] Start ADX and the viewing VM if you stopped them to save cost ([OPERATIONS.md](OPERATIONS.md#cost-control)), then
      switch to the chosen load mode.
- [ ] Run `.\45-status.ps1`: every source fresh, canary runs succeeding, ADX *Running* with the mode's node count, and
      the expected throughput units.
- [ ] Rehearse both live sign-ins with the stopwatch (`staff01` wrong password, `manager01` with Authenticator) and
      confirm the rows appear.
- [ ] Collect evidence for a recent window (*Operate › Evidence* or `60-evidence.ps1`) and keep `summary.txt` ready.
      Keep the published charts in [`../results/`](../results/) and [`images/`](images/) at hand.
- [ ] Record a short screen video of a successful stopwatch run as a backup.
- [ ] Check that the presenter account can sign in to the Control Center (assignment and MFA).
- [ ] If you want to show your own outage drill, run it in advance (see [segment 6](#segment-6-the-siem-outage)).

### One hour before

- [ ] `.\45-status.ps1` again; *Operate › Health*: everything fresh; *Jobs*: nothing running, nothing *interrupted*.
- [ ] *Present*: the flow strip is green, *Records lost* shows 0, *Throttled requests* shows 0 or a case you can explain.
- [ ] Note the clock. In Real volume mode a catch-up burst starts at **20 minutes past every hour** (a 3-minute pause,
      then double rate until the pause is made up, about 3 minutes). Plan to show the volume chart just after one.
- [ ] Phone charged, Authenticator opens and notifications are on; venue Wi-Fi and a phone hotspot tested.
- [ ] No load switches or outage tests from now on unless they're part of the plan.

### Ten minutes before

- [ ] Sign in to the Control Center and open the tabs: **Present** (full screen, F11), **Where the time goes** (24 hours),
      **Operate**, the [architecture diagram](images/architecture.png), the evidence `summary.txt`, and as fallbacks the
      ADX web UI with [`queries.kql`](../scripts/adx/queries.kql) and the namespace's metrics in the Azure portal.
- [ ] A private browser window at `https://myapps.microsoft.com` for the sign-ins (or use the phone's browser).
- [ ] Close `ENVIRONMENT.txt` and anything else that shows passwords; keep the demo passwords off screen.
- [ ] Mute notifications on the presenting screen and press *Reset* on the stopwatch.

## The Control Center at a glance

All times on screen are in UTC+7 (WIB), the time zone of the reference region.

### Present (`/`)

The **flow strip** shows the three stages and refreshes every 20 seconds. *Microsoft Entra ID* turns amber when no real
Entra record has arrived for 15 minutes and red after 30. *Azure Event Hubs* shows MB/s, throughput units and the
busiest minute as a percentage of capacity; it turns red when anything was throttled in the last 15 minutes and amber
above 70%. *Azure Data Explorer (SIEM stand-in)* shows how fresh the newest record is and turns amber when the
synthetic load is more than 2 minutes old. Below it, a headline states how much of the p95 delay happens inside
Microsoft Entra and links to the delay page.

| Tile | What it shows | How to read it |
|---|---|---|
| Real Entra records within 5 minutes (24 h) | Share of real Entra rows searchable within 5 minutes of the event; footer: p95 end to end against the 5-minute target | Red while the p95 exceeds 5 minutes. That's expected, and it's the point of the delay page: the minutes pass before Event Hubs |
| Event Hubs → searchable, under load (p95) | Synthetic load, last 15 minutes; footer: median, slowest record and the real records' p95 | Green up to 60 s |
| Throttled requests (last 15 min) | The namespace's *Throttled Requests* metric; footer: busiest minute as % of the throughput units, generator retries in 5 minutes | Green at 0. If not, find the error code ([OPERATIONS.md](OPERATIONS.md#daily-health-check)) |
| Volume in the last 24 hours | GB in ADX, as a multiple of the 413 GB reference day, and MB/s now | Fills up over 24 hours after a switch |
| Records lost | Missing synthetic records in the hour that ended 15 minutes ago, and duplicates | 0 lost. Duplicates can occur (at-least-once delivery) and are not losses |
| Demo users and canary, end to end (24 h) | p95 for the demo users and the canary, with median, p99, Event Hubs → searchable p95 and the count | The live sign-ins add to this |

The three charts show the median and p95 delay of real Entra records over 3 days (with a 5-minute line), MB/s per
minute over 2 hours (with the reference day's average of 4.8 MB/s and busiest 15 minutes of 10.3 MB/s), and the
per-minute Event Hubs → searchable p95 (with a 60-second line).

The **live sign-in stopwatch** starts with *Start* and checks for new demo sign-ins every 5 seconds. Each row shows the
sign-in time, user, result, *Entra → Event Hubs*, *Event Hubs → ADX*, the total and a bar of where the time went.

### Where the time goes (`/delay`)

Every real Entra record in the window (last hour, 24 hours or 3 days), timed at three points: **T0** the event time in
Entra, **T1** when Event Hubs accepted it, **T2** when it became searchable. The journey bar compares T0→T1 with T1→T2
(the magnifier enlarges the sub-second part). The histogram shows the distribution with a running total, and
*Count in whole minutes* switches to the way many SIEM checks count (5 min 59 s counts as 5 minutes). The per-type list
gives each log type's p95 and median, its pipeline p95, the share within 5 minutes, and a ✓ or ✗ against the target;
*few* marks types with fewer than 100 records, and a click shows the trend. The sign-in detail splits by result code:
interrupted sign-ins are written when the flow completes, so they arrive later.

### Operate (`/operate`)

*Health* and *Freshness of each source*; *Load mode* buttons that show the extra cost per hour and ask for confirmation;
*Outage test* (10, 15 or 30 minutes); *Evidence* (a window of up to 49 hours that ended at least 15 minutes ago, with an
optional excluded period, downloaded as a ZIP); *Jobs* (one at a time); and *Inside the hub*, the latest 20 events read
through consumer group `viewer`, shown without identities or IP addresses.

## Timed script (40 minutes plus questions)

| Time | Segment | Screen |
|---|---|---|
| 0:00 | 1. Opening: the four questions | Present |
| 0:03 | 2. Architecture | Diagram, then the Present flow strip |
| 0:08 | 3. Live sign-ins | Present › stopwatch, private browser window, phone |
| 0:11 | 4. Volume and throttling | Present charts and tiles |
| 0:18 | 5. Where the time goes | Present › stopwatch rows, then Where the time goes |
| 0:24 | 6. The SIEM outage | Operate › Jobs, evidence, ADX query E5 |
| 0:30 | 7. Growth and sizing | Growth chart, sizing table |
| 0:35 | 8. Production pattern and close | Diagram |
| 0:40 | Questions | Any |

### Segment 1: Opening

- "At hundreds of GB a day, four questions decide the design." Show the table at the top of this page, answers hidden.
- "Everything you'll see is measured, record by record, not estimated."

### Segment 2: Architecture

- Entra's diagnostic setting streams all 25 log categories to one event hub with 32 partitions.
- Each reader has **its own consumer group**: ADX reads `adx`, a real SIEM would read `xsiam` (or its own).
- ADX stands in for the SIEM so that every record can be measured: when it happened (T0), when Event Hubs accepted it
  (T1) and when it became searchable (T2).
- A generator replays a large enterprise day with hourly catch-up bursts; every synthetic record carries a generator ID
  and a sequence number, so a single missing record would show.
- Managed identities everywhere, local authentication disabled on the hub, no client secrets.

### Segment 3: Live sign-ins

1. Press **Start** on the stopwatch.
2. In the private window, sign in as `staff01` with a wrong password, twice. Entra rejects it (error 50126).
3. Sign in as `manager01` with the correct password and approve the Authenticator prompt on the phone.
4. Say: "Entra exports its logs in batches. These rows will appear in a few minutes; let's use the time."

### Segment 4: Volume and throttling (while you wait)

- Volume chart: the reference day's average (4.8 MB/s) and busiest 15 minutes (10.3 MB/s); point at a catch-up burst.
- Results of the 24-hour real-volume test on Standard (32 TU, auto-inflate to 40): **459.9 GB** in 24 hours,
  **85,061,635** records tracked, **0 missing**; the busiest minute used **67%** of the 32 TU.
- Throttling, honestly: that test logged **269** throttled requests, every logged one a **read** by the SIEM stand-in,
  never a send from Entra; most came from catching up after the outage. In the 24-hour side-by-side test, Standard had
  **14** throttled reads in five short episodes with code 50011 (*server busy*), each retried within seconds, at no more
  than 67% load, so not a shortage of throughput units. **Premium had 0.**
- Glance at the stopwatch; the first rows usually arrive during this segment.

### Segment 5: Where the time goes

- Read the stopwatch rows: *Entra → Event Hubs* takes minutes, *Event Hubs → ADX* takes about a second.
- Open **Where the time goes** (24 hours or 3 days). Across all tests, counting every row: median **4:05**, p95
  **9:35**, p99 **15:31**, **76.0%** within 5 minutes. Entra's own export accounts for a p95 of **9:33**; Event Hubs →
  searchable has a p95 of **0.79 s** at every load.
- Toggle *Count in whole minutes* (86.7% within 5 minutes) to show why different tools report different shares.
- About 7% of the rows are whole batches that Entra sends again a median 5.5 minutes later. Counted once per record at
  its first copy: p95 **6:44**, 81.8% within 5 minutes.
- Suggested wording: *"The pipeline adds under a second. The minutes are created inside Entra before export, so no
  SIEM and no delivery path can reach a p95 under 5 minutes end to end. What we can commit to is the part we control."*
  Details: [ENTRA-EXPORT-LATENCY.md](ENTRA-EXPORT-LATENCY.md).

### Segment 6: The SIEM outage

ADX is the SIEM stand-in, so while it's stopped the live tiles and the stopwatch can't update. Don't combine a live
outage with the live sign-ins. Choose one of these:

- **Recommended: show a drill you ran earlier.** Run `.\50-outage-drill.ps1 -Minutes 15` (or *Operate › Outage test*)
  a few hours before the session. In the demo, show its log in *Operate › Jobs* or `evidence\outage-test-<time>.txt`,
  the catch-up per 5 minutes with query **E5** in `queries.kql`, and `Completeness(...)` with **0 missing** for the
  window.
- **Live, in a longer technical session:** start a 10-minute outage test at the very beginning. ADX takes a few
  minutes to stop and about 12 minutes to start again before it catches up, so the result is ready well after the
  outage itself.

Then tell the measured story: during the 24-hour test the reader was stopped for **36 minutes**. Event Hubs kept every
record, the reader caught up at up to **~93 MB/s**, auto-inflate raised the namespace from **32 to 40 TU**, **251** reads
were throttled during the catch-up (code 50002, above the read allowance) and all of them were retried, and **0
records were lost**. When the reader restarted, **19** user errors appeared while partitions changed owner; nothing was
lost. Retention (7 days on Standard) is the safety net.

### Segment 7: Growth and sizing

- Growth test on one Premium namespace with 100 partitions, 20 minutes per step: **23.2 MB/s** on 1 PU at 17% CPU,
  **57 MB/s** on 4 PU at 6%, **228.2 MB/s** on 4 PU at **21% CPU**, about ten times the real day's busiest minute.
  **99,023,221** records, 0 missing, 0 throttled, 0 errors. Show [the chart](images/growth-throughput.png).
- Be precise about the stand-in: from 57 MB/s, ADX's own batching pushed *its* Event Hubs → searchable p95 past 60 s.
  That's ADX, not Event Hubs, which delivered the data as fast as it came in.
- Sizing at list prices (Azure Indonesia Central, USD per month, 730 hours): **Premium 2 PU ~US$1,756** (recommended for
  the reference volume), Premium 4 PU ~US$3,511 (5–10× growth), Standard 32 TU with auto-inflate ~US$711 (if retried
  throttling is acceptable), Dedicated from ~US$5,256. Premium doesn't auto-inflate: alert at 70% CPU or memory and add
  processing units (a change took about 30 seconds).

### Segment 8: Production pattern and close

- In production, only the diagnostic setting, the hub and the SIEM's own consumer group remain. ADX, the generator,
  the canary and the Control Center are test tooling. See [SIEM-INTEGRATION.md](SIEM-INTEGRATION.md).
- Three lessons: connect the SIEM collector **before** enabling the export (collectors often start at the newest event);
  give every reader its own consumer group; deduplicate on the record ID.
- Close: *"Real-time blocking belongs in Entra: Conditional Access, ID Protection and continuous access evaluation act at
  sign-in. The SIEM gets the complete record within minutes, with nothing lost."*

## Questions and good answers

| Question | Answer |
|---|---|
| Is this real-time? | Not end to end. Event Hubs → searchable is sub-second (p95 0.79 s), but Entra's export takes minutes before any pipeline sees the record (median 4:05 end to end) |
| Can you guarantee 95% within 5 minutes? | No. The delay is created inside Entra before export, and no published service level covers export time. Commit to what the pipeline controls: Event Hubs → searchable p95 ≤ 60 s, zero loss, 3–7 days of replay, and report Entra's export delay per log type every day |
| Why did Standard throttle at 67%? | Those were code 50011 *server busy* reads: transient, retried within seconds, and not caused by too few throughput units. Premium had none |
| What if the SIEM is down for hours? | The hub keeps the data for its retention period (up to 7 days on Standard, up to 90 on Premium) and the SIEM catches up from its checkpoint. The 36-minute outage lost nothing |
| Can records be lost or duplicated? | Delivery is at least once. 0 of 354,224,056 records were lost; duplicates can occur, and Entra itself re-sends about 7% of rows, so deduplicate on the record ID |
| Why 32 partitions? | 32 is the maximum per hub on Standard, a Standard hub can't change its partition count later, and partitions set how many readers can work in parallel |
| Standard or Premium? | Premium 2 PU for the reference volume: no throttling and reserved capacity. Standard 32 TU works if retried throttling is acceptable. 4 PU for 5–10× growth |
| Which log types are slowest? | It varies by type; the per-type list on *Where the time goes* shows it live, and [ENTRA-EXPORT-LATENCY.md](ENTRA-EXPORT-LATENCY.md) explains why |
| What licences are needed? | Exporting sign-in logs requires Microsoft Entra ID P1 or P2; risk-related categories need P2 |
| Any keys or secrets? | No Event Hubs keys or connection strings (local authentication is disabled) and no client secrets; managed identities and federated credentials only |
| Do we need ADX and this web app in production? | No. They exist to measure. Keep them only if you want a second, independent consumer for verification |
| How do we stop an attacker in real time, then? | At sign-in, with Conditional Access, ID Protection and continuous access evaluation. Logs describe a sign-in that has already happened |

## When something goes wrong

| Situation | What to do |
|---|---|
| A live sign-in hasn't appeared after 10 minutes | Keep going; that's Entra's export, and the canary rows show the same pattern. Come back to the stopwatch later, or play the backup video |
| No Authenticator prompt | Show `staff01` only. An MFA sign-in can appear as more than one row (an interrupted step, then the success) |
| *Throttled requests* turns red | Check the code ([OPERATIONS.md](OPERATIONS.md#daily-health-check)). Server-busy reads are retried and lose nothing; say so |
| No burst on the volume chart | Bursts start at 20 past the hour in Real volume mode only; show `bursts.csv` from the evidence instead |
| Tiles show dashes | Normal for about a minute after the web app restarts; wait and refresh |
| Data is stale everywhere | ADX may be stopped: start it (about 12 minutes) and present from the evidence meanwhile |
| Control Center unavailable | Use the ADX web UI with tiles 1–9 of [`queries.kql`](../scripts/adx/queries.kql), the namespace metrics in the Azure portal and `.\45-status.ps1` in a terminal |
| Bastion or the viewing VM fails | Use *Operate › Inside the hub* |
| Venue network fails | Switch to the phone hotspot. If Azure is unreachable, walk through the pages in the local preview with sample data (below) and the published charts |

### Local preview with sample data

```powershell
cd .\scripts\app\web
pip install flask
$env:DEMO_MOCK = '1'
python app.py                     # open http://localhost:8000
```

A yellow *Preview with sample data* bar marks this mode. The values are illustrative, not measurements: say so, and
quote results only from [TESTING.md](TESTING.md) and [`../results/`](../results/).

## After the demo

- Switch back to `light` (`.\40-set-load.ps1 -Mode light`); returning also scales ADX back to 2 nodes and the hub back to
  2 throughput units.
- Stop ADX and the viewing VM if no demo follows soon ([OPERATIONS.md](OPERATIONS.md#cost-control)).
- Collect evidence for the demo window if you promised numbers ([OPERATIONS.md](OPERATIONS.md#collect-evidence)).
