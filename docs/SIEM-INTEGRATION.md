# SIEM integration

How to connect a real SIEM to the hub, and what the tests taught about doing it safely. In this reference
implementation Azure Data Explorer (ADX) stands in for the SIEM so that every record can be counted; in production the
SIEM's collector takes ADX's place as a reader of the same hub. The overall design is in
[ARCHITECTURE.md](ARCHITECTURE.md), the measured results in [TESTING.md](TESTING.md).

## Contents

- [The production pattern](#the-production-pattern)
- [Size the hub](#size-the-hub)
- [Connect Cortex XSIAM](#connect-cortex-xsiam)
- [Connect another SIEM](#connect-another-siem)
- [Lessons from the tests](#lessons-from-the-tests)
- [Monitor the integration](#monitor-the-integration)
- [What to keep for production](#what-to-keep-for-production)

## The production pattern

```mermaid
flowchart LR
    E["Microsoft Entra ID<br/>diagnostic setting"] -->|"trusted service, no key"| H["Event Hubs namespace<br/>hub entra-logs, 32 partitions"]
    H -->|"consumer group: siem"| S["SIEM collector"]
    H -->|"consumer group: other reader"| O["Other reader<br/>(data lake, second tool)"]
    S --- C[("Checkpoint storage")]
```

1. **One Entra diagnostic setting** sends the log categories you need to one event hub. Entra writes each batch as one
   event whose body holds a JSON `records` array; every element is one log record with its `category`.
2. **The hub is sized for bursts and catch-up, not the average.** A reader returning from an outage reads several times
   faster than normal. Premium is the recommended tier ([Size the hub](#size-the-hub)).
3. **Every reader has its own consumer group**, and only one reader application uses it. The SIEM keeps its read
   position (checkpoints) in its own storage.
4. **No keys.** Local (SAS) authentication is disabled on the namespace; readers sign in with Microsoft Entra ID (a
   managed identity, or a federated credential that trusts the reader's own identity) and hold *Azure Event Hubs Data
   Receiver* on the hub only.
5. **A firewall allow-list.** The namespace denies by default and admits only the reader's documented addresses,
   trusted Microsoft services (Entra's export) and your own subnets.
6. **Monitoring** of throttling, reader lag and errors ([Monitor the integration](#monitor-the-integration)).

> [!NOTE]
> Microsoft Sentinel doesn't need the hub for Entra logs: its Microsoft Entra ID data connector sends the diagnostic
> setting straight to the Log Analytics workspace. One diagnostic setting can send to a workspace and an event hub at
> the same time, so an estate with Sentinel and another SIEM can serve both.

## Size the hub

List prices at the time of the tests (Azure Indonesia Central, USD per month, 730 hours):

| Option | Price | When |
|---|---:|---|
| Standard, 32 throughput units with auto-inflate | about US$711 | Carried the reference volume without losing a record, but showed short *server busy* read throttling (code 50011) even below 70% load |
| **Premium, 2 processing units** | about **US$1,756** | **Recommended for the reference volume** (about 413 GB/day, busiest 15 minutes about 10.3 MB/s) |
| Premium, 4 processing units | about US$3,511 | 5–10 times growth |
| Dedicated | from about US$5,256 | Very large or multi-tenant estates |

Why Premium: in the 24-hour side-by-side test it had no throttled requests at all while Standard had 14 server-busy
reads, and in the growth test one processing unit carried 23.2 MB/s (more than twice the reference peak) at 17% CPU
and 27% memory. Details in [TESTING.md](TESTING.md#results).

> [!IMPORTANT]
> Premium does not auto-inflate. Alert at 70% CPU or memory (metrics *CPU* and *Memory usage*, maximum per minute) and
> add processing units; a change took about 30 seconds in the tests. On Standard, set the auto-inflate maximum high
> enough for a catch-up after a SIEM outage.

Keep the hub's retention longer than the longest SIEM outage you plan to survive: 7 days is the maximum on Standard,
Premium allows up to 90. A Standard hub's partition count can't be changed after creation; this design uses 32.

## Connect Cortex XSIAM

`scripts\ops\70-connect-xsiam.ps1` connects a Cortex XSIAM tenant to the hub `entra-logs` through the consumer group
`xsiam`, which the core deployment reserves for a real SIEM.

### Before you start

1. **Agree the ingestion volume with Palo Alto Networks.** XSIAM reads everything in the hub, including the synthetic
   load, which looks like real Entra records. Switch the generator off first unless the synthetic load is meant to be
   ingested:

   ```powershell
   .\40-set-load.ps1 -Mode off
   ```

2. **Get XSIAM's data-collection IP addresses for your region** (see Palo Alto Networks' documentation).
3. **Start adding an Azure Event Hub data source in XSIAM**, choose the authentication option that uses identity
   federation (no secret), and copy the **subject** of XSIAM's service account that the wizard displays. Keep the
   wizard open.

### Run the script

```powershell
.\70-connect-xsiam.ps1 -XsiamSubject '<subject shown by the XSIAM wizard>' -XsiamIps '<xsiam-ip-1>','<xsiam-ip-2>'
```

| Parameter | Meaning |
|---|---|
| `-XsiamSubject` (required) | The subject of XSIAM's service account, from the data-source wizard |
| `-XsiamIps` (required) | XSIAM's data-collection addresses for your region, one string per address |

What it creates:

| Item | Detail |
|---|---|
| Storage account `stesdxsiam<suffix>` | Holds XSIAM's read positions in container `xsiam-checkpoints`. StorageV2, Standard_LRS, TLS 1.2, shared-key access and public blob access disabled, firewall default *Deny* with only the XSIAM addresses |
| Managed identity `id-esd-xsiam` | Federated credential `xsiam` with issuer `https://accounts.google.com`, audience `api://AzureADTokenExchange` and the subject you passed. XSIAM signs in as this identity with its own Google service account, so no secret is created |
| Role assignments | *Azure Event Hubs Data Receiver* on the hub `entra-logs`; *Storage Blob Data Contributor* on the storage account |
| Hub firewall | The XSIAM addresses are saved as `XSIAM_IPS` in the local `ENVIRONMENT.txt` (excluded from Git), then the core is redeployed with the current load mode. Every later deployment (`40-set-load.ps1`) keeps them |

The script ends by printing the values for the wizard: **Tenant ID**, **Client ID** (of `id-esd-xsiam`), the
**Event Hubs namespace** (`evhns-esd-entra-<suffix>.servicebus.windows.net`), the **event hub** `entra-logs`, the
**consumer group** `xsiam`, and the **storage account** with container `xsiam-checkpoints`.

### Finish and verify

1. Enter the printed values in the XSIAM wizard and set the log type and format as Palo Alto Networks' documentation
   describes for Microsoft Entra ID logs. Check the start position before you save
   ([lesson 1](#lessons-from-the-tests)).
2. Sign in once as `staff01` with a wrong password. Compare when the record becomes searchable in ADX (the Present
   page stopwatch) and in XSIAM; the difference is the collector's own delay.
3. In the namespace metrics, **Outgoing Bytes** should rise by about the **Incoming Bytes**, because a second full
   reader now reads every event.
4. Watch **Throttled Requests** and **User Errors** for the first hour.

### Disconnect

1. Delete the data source in XSIAM.
2. Remove the `XSIAM_IPS` line from `ENVIRONMENT.txt` and select the current load mode again (for example
   `.\40-set-load.ps1 -Mode light`); the redeployment drops the addresses from the hub firewall.
3. Delete the identity `id-esd-xsiam` (its federated credential still trusts XSIAM) and the storage account, or let
   `90-cleanup.ps1` remove them with the resource group.

## Connect another SIEM

Splunk, IBM QRadar, Elastic and most other SIEMs ship an Event Hubs input. Whatever the product, it needs the same
items; check in its documentation which of them it supports.

| Item | In this implementation | Notes |
|---|---|---|
| Namespace | `evhns-esd-entra-<suffix>.servicebus.windows.net` | `EVENTHUBS_NAMESPACE` in `ENVIRONMENT.txt` |
| Event hub | `entra-logs` | 32 partitions, 7-day retention |
| Consumer group | `xsiam`, reserved for a real SIEM | Use it for whichever SIEM you connect, or add one next to it in `infra/main.bicep`. Never share one with another reader |
| Protocol | AMQP 1.0 (TCP 5671, or WebSockets on 443) or the Kafka endpoint (TCP 9093) | Allow the chosen port outbound on the collector's side |
| Authentication | Microsoft Entra ID | A managed identity if the collector runs in Azure; a federated credential if its platform issues identity tokens; a certificate-based app registration as the last resort |
| Role | *Azure Event Hubs Data Receiver* on the hub | Not the namespace, not *Owner* |
| Checkpoints | A blob container with *Storage Blob Data Contributor* | AMQP processors keep positions in blob storage; Kafka consumers commit offsets to Event Hubs |
| Start position | *Earliest* for the first run if the export started before the connection | Many collectors default to *latest* |
| Firewall | The collector's egress addresses on the namespace (and on the checkpoint storage account) | Add them the way `70-connect-xsiam.ps1` does, so redeployments keep them |

> [!WARNING]
> Local (SAS) authentication is disabled on the namespace. A collector that only accepts a connection string can't
> connect; enabling local authentication for it weakens the whole design. Prefer a collector version that supports
> Microsoft Entra ID.

## Lessons from the tests

1. **Connect the collector before you enable the export, or set its start position.** Collectors commonly start at the
   newest event, so anything already in the hub is skipped. If you connect after the export started, choose the
   earliest position for the first run.
2. **Never delete and re-create a data source on a hub that holds data.** The new data source has no read position: it
   either skips everything up to now, or re-reads up to seven days of history (duplicates that count against the
   licence). Edit the existing data source instead.
3. **Give every reader its own consumer group.** Readers on one group compete for partitions, and every change of
   owner shows up as user errors. Even a single reader's restart hands partitions over: in the 24-hour test it caused 19
   user errors and lost nothing.
4. **Deduplicate on the record ID.** Entra re-sends about 7% of rows as whole batches, a median 5.5 minutes after the
   first copy, and Event Hubs delivers at least once. Use `category` plus `properties.id` (`properties.requestId` where
   a type has no `id`), exactly as the stand-in builds `RecordId` in [`adx/setup.kql`](../scripts/adx/setup.kql).
5. **Prefer real-time (streaming) detection rules.** XSIAM's scheduled correlation rules run at most every 10 minutes,
   which adds up to 10 minutes on top of Entra's export delay.
6. **Size for the catch-up.** After a 36-minute reader outage the stand-in caught up at up to about 93 MB/s; on
   Standard that meant 251 throttled reads (code 50002) and auto-inflate from 32 to 40 units. All were retried, none
   lost.
7. **Agree the ingestion volume with the SIEM vendor.** Re-sent batches and any re-read count too.
8. **Real-time blocking belongs in Entra.** Logs describe sign-ins that already happened. Stop risky sign-ins with
   Conditional Access, Microsoft Entra ID Protection risk policies and continuous access evaluation; use the SIEM to
   detect, correlate and respond.
9. **Don't promise a 5-minute end-to-end p95.** The delay is created inside Entra before export (p95 9:35 over every
   row); Event Hubs adds under a second. See [ENTRA-EXPORT-LATENCY.md](ENTRA-EXPORT-LATENCY.md).

## Monitor the integration

| Signal | Where | Alert when |
|---|---|---|
| Throttled Requests, by operation and code | Namespace metric; `AZMSDiagnosticErrorLogs` for the operation and code ([query](OPERATIONS.md#throttling-by-error-code)) | Any throttled **send**; throttled reads for more than a few minutes |
| Incoming vs Outgoing Bytes | Namespace metrics (Sum, 1 minute) | Outgoing per reader stays below Incoming: the reader is falling behind |
| Server Errors, User Errors | Namespace metrics | Non-zero for more than a few minutes |
| CPU and Memory usage (Premium) | Namespace metrics (Max, 1 minute) | 70% |
| Freshness per log type | A query in the SIEM | No new sign-in record for, say, 30 minutes during working hours |
| Volume per day | SIEM ingestion figures vs Incoming Bytes | A gap that grows from day to day |

A latency canary like `caj-esd-canary` (a sign-in every minute) is cheap and gives every day a delay measurement and a
heartbeat. The service-level objectives that the tests support:

| Objective | Target | Measured |
|---|---|---|
| Event Hubs → searchable | p95 at most 60 s | p95 0.79 s for real Entra records at every load |
| Completeness | Zero loss | 0 of 354,224,056 synthetic records lost |
| Replay | At least 3 days | 7 days retention |
| Entra's own export delay | Report daily per log type, don't promise | End to end over every row: median 4:05, p95 9:35; counting each record's first copy: median 4:00, p95 6:44 |

## What to keep for production

| Keep | Leave out |
|---|---|
| The diagnostic setting with only the categories you need (sign-in and Graph activity logs are usually the largest; some categories need extra licences) | The synthetic load generator |
| The namespace: Premium, local authentication disabled, firewall allow-list, error logs to Log Analytics | ADX, unless you want it as an analytics store next to the SIEM |
| One consumer group per reader, identity-based access, checkpoint storage with a firewall | The viewing VM and its private endpoint |
| Alerts from [Monitor the integration](#monitor-the-integration) | The Demo Control Center and the demo users |
| Optionally the latency canary | |

The 25 categories the demo exports are listed in
[`config/entra-log-types.json`](../scripts/config/entra-log-types.json): the 26 an Entra ID tenant offers, minus
`B2CRequestLogs`, which exists only in Azure AD B2C tenants.
