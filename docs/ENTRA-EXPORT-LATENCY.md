# Entra export latency: where the minutes go

The question every SIEM team asks is: *how soon after a sign-in can I search for it?* This document answers it with
69,184 real Entra records measured at three points each, and explains what Microsoft documents and commits to, and what
you can and can't do about it.

## In short

| Measure (real Entra records, 23–27 Nov 2026) | Result |
|---|---|
| Event Hubs → searchable (the pipeline) | **0.79 s p95** at every load, from 18 GB/day to 460 GB/day |
| Entra's own export (event → Event Hubs) | **~4 min median**, p95 **9.5 min** counting every row |
| Same, counting each record once (first copy) | p95 **6.7 min**, because about 7% of rows are re-sent copies that arrive later |
| Fastest record | 88 s (no record arrived in under a minute) |
| Microsoft SLA for log export time | **None** (Entra's SLA covers sign-in availability, 99.99%) |
| p95 under 5 minutes end to end | **Not achievable on any delivery path today**, because the delay is created inside Entra |

## How it was measured

- **Real records.** A test tenant streamed all its Entra log categories (sign-ins of users, service principals and managed
  identities, Microsoft Graph activity, audit and more) through the diagnostic setting into the hub. A **latency canary**
  signed in for real once a minute, and people signed in live during demos.
- **Three timestamps per record:** **T0**, the event time in the record (`createdDateTime` or `activityDateTime`); **T1**,
  the Event Hubs enqueued time; **T2**, the Azure Data Explorer ingestion time. The KQL function `LatencyByCategory()` in
  [`scripts/adx/setup.kql`](../scripts/adx/setup.kql) computes them per log type. **Whole minutes** counts a record
  as "within 5 minutes" below 6 minutes, the way a SIEM query that buckets by minute counts it.
- **Outage excluded.** The 36-minute SIEM-outage drill (26 Nov, 13:40–15:15 UTC+7) is left out of every delay figure.
- Raw statistics: [`results/delay`](../results/delay).

## Results by test window (every row)

| Window | Rows | Within 5 min | Whole minutes | Median | p95 | p99 | Entra export p95 | Event Hubs → searchable p95 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Light load, 23–25 Nov (60 h) | 34,278 | 74.7% | 85.6% | 4:06 | 10:00 | 15:32 | 9:58 | 0.79 s |
| Real volume on Standard, 25–26 Nov (24 h) | 14,670 | 76.1% | 87.3% | 4:06 | 9:11 | 15:54 | 9:08 | 0.79 s |
| Standard vs Premium, 26–27 Nov (24 h) | 14,245 | 79.2% | 88.8% | 4:01 | 8:38 | 14:27 | 8:37 | 0.79 s |
| **All tests, 23–27 Nov** ¹ | **69,184** | **76.0%** | **86.7%** | **4:05** | **9:35** | **15:31** | **9:33** | **0.79 s** |

¹ Includes 5,991 records from the hours between the windows.

From light load to 460 GB a day the delay didn't move, and the lightest window had the slowest p95. **The delay is created
before the record reaches Event Hubs.**

![Where the time goes](images/where-the-time-goes.png)

![Delay distribution](images/delay-distribution.png)

## By log type

| Log type | Rows | p95, every row | p95, first copy | Within 5 min |
|---|---:|---:|---:|---:|
| Microsoft service principal sign-ins | 30,066 | 8.4 min | 5.3 min | 85.0% |
| Managed identity sign-ins | 15,103 | 9.6 min | 5.4 min | 81.6% |
| Non-interactive user sign-ins | 8,317 | 8.8 min | 5.9 min | 71.8% |
| Microsoft Graph activity | 7,935 | 12.3 min | 9.1 min | 38.8% |
| Service principal sign-ins | 7,433 | 9.1 min | 6.1 min | 71.9% |
| Interactive user sign-ins ² | 134 | 39.0 min | 9.4 min | 73.1% |
| Audit logs | 98 | 9.9 min | 9.9 min | 66.3% |
| Azure AD Graph activity | 69 | 4.4 min | 4.2 min | 98.6% |
| Graph notifications activity | 29 | 4.5 min | 4.0 min | 96.6% |

² Sign-ins interrupted by MFA, "stay signed in" or an expired password are logged when the flow completes, so a
few take tens of minutes (an expired password took 41.7 minutes in our data). Successful interactive sign-ins took about
4 minutes. Small sample.

## By hour of day

Entra's export p95 sat at 7.9–10.0 minutes in most hours. It was slowest between **20:00 and 23:00 UTC+7**
(13:00–16:00 UTC), when the p95 reached 10.3–14.6 minutes, and the pattern held when each record is counted once. These
were quiet hours for the load in the test, so the delay follows Entra's own processing load, not yours. We suspect
global demand, since those hours are morning in the Americas, but that isn't confirmed.

## Inside the export: two steps of about two minutes

For sign-in records sent once (53,273 rows), the record's own `time` stamp, which Entra sets when it publishes the record,
splits Entra's export into two steps:

| Step | Median | p95 |
|---|---:|---:|
| Entra processes, reviews and publishes the record | 2.0 min | 3.1 min |
| Azure Monitor delivers it to the event hub | 1.9 min | 3.0 min |
| Event Hubs → searchable | 0.7 s | 0.8 s |

Microsoft documents the stages without timings. Log processors read the event and put it on a queue, it is processed and
reviewed, and it is published to partner services such as Azure Monitor and Microsoft Graph. Microsoft adds that
"there are many more steps in this process". The split above is our reading of the data, not a documented figure.

## Re-sent batches make most of the long tail

Matching records by their ID showed that **4,173 of 64,154 records (6.5%) reached the hub two or more times**, which
added **5,030 rows (7.3% of rows, 7.0% of bytes)**:

- Each copy is identical apart from its time stamp, and **every copy arrived in a hub message that held only copies**,
  which means whole batches were sent again.
- The copies came a **median 5.5 minutes after the first copy** (10% within 2.3 minutes, 90% within 10.6 minutes).
- Copies are 0.2% of rows that arrive within 5 minutes, but **78% of rows taking 10–15 minutes and 75% of rows over
  15 minutes**.
- The share held at **6.4–7.6% of rows every day** from 23 to 30 November, at light load, full load and weekends.

Microsoft's monitoring FAQ describes this behaviour: *"If partner publishing for a sign-in event fails … an entire batch
of events is retried and published again, which might result in duplicates."* It also lists other legitimate
second records: a sign-in republished with risk included, MFA events aggregated to the original sign-in, and sign-ins
split across several Conditional Access policies.

**Counted once per record, at its first copy**, which is the moment a SIEM can first detect it:

| | Every row | Each record once |
|---|---:|---:|
| Records | 69,184 rows | 64,154 records |
| Median | 4:05 | 4:00 |
| **p95** | **9:35** | **6:44** |
| p99 | 15:31 | 10:16 |
| Within 5 min (whole minutes) | 76.0% (86.7%) | 81.8% (93.0%) |

Daily first-copy p95 from 24 to 30 November was 5.6–6.6 minutes. Either way the p95 is above 5 minutes. Counted once per
record, Entra's export would need about a quarter less time to reach it.

![Two ways to count](images/two-ways-to-count.png)

## What Microsoft documents and commits to

| Topic | What Microsoft says | Source |
|---|---|---|
| Stages of the export | Log processors → queue → processing and review → publishing to Azure Monitor and Microsoft Graph, "many more steps" | [Log latency in Microsoft Entra ID](https://learn.microsoft.com/entra/identity/monitoring-health/reference-log-latency) |
| Duplicates and MFA | Failed publishing retries the whole batch. MFA sign-ins can take up to 2 hours to aggregate, though rarely | [Monitoring and health FAQ](https://learn.microsoft.com/entra/identity/monitoring-health/reports-faq) |
| Azure platform logs | Resource logs are usually available within 3–10 minutes end to end | [Log data ingestion time in Azure Monitor](https://learn.microsoft.com/azure/azure-monitor/logs/data-ingestion-time) |
| Graph activity logs | Delivered within 30 minutes in most regions, up to 2 hours in less common cases | [Microsoft Graph activity logs](https://learn.microsoft.com/graph/microsoft-graph-activity-logs-overview) |
| New SIEM integration | Expect up to 24 hours before data appears | [Log latency in Microsoft Entra ID](https://learn.microsoft.com/entra/identity/monitoring-health/reference-log-latency) |
| ID Protection | Real-time detections surface in reports in 5–10 minutes, offline detections in up to 48 hours | [Risk detection types](https://learn.microsoft.com/entra/id-protection/concept-risk-detection-types) |
| **SLA** | Entra ID's SLA is **99.99% monthly availability of user authentication** (signing in and getting tokens). Tenants with 5,000+ monthly active users see their own figure under *Monitoring & health › Health*. Event Hubs' SLA covers availability (up to 99.99% by tier). **No SLA covers how fast logs are exported or delivered**, so there are no service credits for log delay | [SLA performance for Microsoft Entra ID](https://learn.microsoft.com/entra/identity/monitoring-health/reference-sla-performance) |

The measurements here sit well inside these documented figures.

## What you can and can't do

**Can't:** shorten Entra's own processing. No setting changes it: not the Event Hubs tier, size, partitions or region, the
diagnostic setting, licences or the number of log categories. Every other delivery path (Graph API polling, Log Analytics or
Sentinel then forward, storage export) starts from the same exported records, so it can only be as fast or slower.

**Can:**

1. **Add nothing after Entra.** Stream from the diagnostic setting straight to Event Hubs (0.8 s to searchable), size
   Premium for bursts, and give the SIEM its own consumer group.
2. **Count each record once.** Deduplicate on the record ID in queries, rules and delay reports, and report the
   first-copy delay. The copies are still delivered and ingested (about 7% of bytes here), so check how your SIEM
   licenses and handles repeats.
3. **Detect as data lands.** Prefer streaming or real-time detection rules. Scheduled rules add their interval (in
   Cortex XSIAM at least 10 minutes), and their time windows must overlap enough to catch late records: tens of minutes
   for interrupted sign-ins, and up to 2 hours for Graph activity logs or MFA aggregation.
4. **Commit to what the pipeline controls.** For example: Event Hubs → searchable p95 ≤ 60 s, zero loss, and 3–7 days of
   replay. Report Entra's delay per log type as it is: share within 5 minutes, p50 and p95.
5. **Monitor and escalate.** Track the first-copy p95 per log type daily, watch the Azure status history, and open a
   Microsoft support case with record IDs and times if it drifts.
6. **Block in real time in Entra, not in the SIEM.** Logs can't stop a sign-in that has already happened:
   - **Conditional Access** (Entra ID P1) decides at sign-in.
   - **ID Protection** risk-based policies (Entra ID P2) act on real-time sign-in risk.
   - **Continuous access evaluation**, on by default for supporting apps, ends open sessions in near real time (up to
     15 minutes) and applies IP-location changes instantly.

   The SIEM then detects, correlates and responds on the complete record, and Entra enforces its response, for example a
   session revoke through Microsoft Graph.

## Measure it yourself

Per log type, every row (in this repo's ADX database):

```kusto
LatencyByCategory(ago(1d), ago(2h))
```

Each record once, at its first copy:

```kusto
EntraEvents
| where EventTime between (ago(1d) .. ago(2h))
| extend Key = iff(isnotempty(RecordId), strcat(Category, "|", RecordId),
                   strcat(Category, "|h|", hash_sha256(tostring(Record.properties))))
| summarize FirstToHub = min((EnqueuedTime - EventTime) / 1s), Copies = count() by Key, Category
| summarize Records = count(), Resent = countif(Copies > 1),
            P50 = percentile(FirstToHub, 50), P95 = percentile(FirstToHub, 95),
            Within5Pct = round(100.0 * countif(FirstToHub <= 300) / count(), 1) by Category
| order by Records desc
```

In a SIEM, use the same idea: per record ID, take the earliest ingestion time minus the event time.

## Caveats

One test tenant over 5–8 days. Your share of re-sent copies, your log-type mix and Entra's load may differ. The step
split relies on the record's own time stamp, which is our interpretation. Azure Data Explorer stands in for the SIEM,
whose own ingestion time comes on top.
