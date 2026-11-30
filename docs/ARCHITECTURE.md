# Architecture

This document describes the reference environment in [`scripts/infra`](../scripts/infra), why it is built the way it
is, and how it maps to a production SIEM integration. For deployment steps see [SETUP.md](SETUP.md).

![Reference architecture](images/architecture.png)

*Editable source: [`diagrams/architecture.drawio`](../diagrams/architecture.drawio) (built by
[`tools/build_diagram.py`](../tools/build_diagram.py)).*

## Data flow and timestamps

| Step | Component | What happens | Timestamp |
|---|---|---|---|
| 1 | Microsoft Entra ID | Users, services and a latency canary sign in. Entra records each event | **T0**: event time in the record (`createdDateTime` / `activityDateTime`) |
| 2 | Entra diagnostic setting `ds-entra-to-eventhub` | Streams all 25 log categories to the hub `entra-logs` through Azure Monitor | — |
| 3 | Azure Event Hubs | Accepts each batch and stores it in one of 32 partitions | **T1**: enqueued time (`x-opt-enqueued-time`) |
| 3b | Load generators (Container Apps) | Add synthetic Entra-format records to the same hub, carrying a generator ID and sequence number | T0 and T1 |
| 4 | Azure Data Explorer | Reads consumer group `adx`, expands every message into one row per record | **T2**: ingestion time (`ingestion_time()`) |
| 5 | Monitoring | Azure Monitor metrics per minute, plus Event Hubs error logs in Log Analytics (which operation was throttled, and why) | — |
| 6 | Production SIEM | Reads its **own** consumer group (`xsiam` in this repo) from the same hub | — |

With three timestamps on every record, the delay splits into **Entra's export (T0→T1)** and **the pipeline
(T1→T2)**. That split is what proves where the time goes; see [ENTRA-EXPORT-LATENCY.md](ENTRA-EXPORT-LATENCY.md).

## Components

| Component | Configuration in this repo | Why |
|---|---|---|
| **Event Hubs namespace** (`main.bicep`) | Standard, TUs and auto-inflate ceiling set per load mode (2/10 at light, 32/40 at full volume). Hub `entra-logs`: 32 partitions, 7-day retention | Partitions can't be changed later on Standard, so 32 leaves room for growth. The units are sized for the **burst**, not the average |
| **Consumer groups** | `adx` (the SIEM stand-in), `xsiam` (production SIEM), `viewer` (short reads from the Control Center or the VM) | One reader per consumer group. Readers sharing a group fight over partition leases, and that shows up as user errors |
| **Network rules** | Default deny. Allowed: the two VNet subnets (Container Apps and the web app), trusted Microsoft services and listed IPs (for example the SIEM's data-collection IPs). The viewing VM reads through a private endpoint | The diagnostic setting and ADX connect as trusted services with managed identities |
| **Event Hubs error logs** (`diag-evhns-errors`) | `DiagnosticErrorLogs` to Log Analytics | Distinguishes server busy (50011) from too few units (50002), and reads from sends |
| **Azure Data Explorer** | `Standard_E2ads_v5`, 2 nodes at light load and up to 32 in the growth test, streaming ingestion enabled | Per-record ingestion time, KQL forensics, and ingestion fast enough to keep up with 228 MB/s |
| **ADX data connection** `dc-entra-logs` | Consumer group `adx`, table `EntraRaw`, format `MULTIJSON`, system-assigned managed identity | An update policy (`ExpandEntra()`) turns each message into one `EntraEvents` row per record. Synthetic records go to `SynthEvents` |
| **Container Apps** (Consumption profile, in the VNet) | Generator app (replicas and threads per load mode) and a canary job that runs every minute | Generator: realistic Entra records from captured templates, with a ledger of everything sent. Canary: a real sign-in a minute with no secret (federated credential) |
| **Log Analytics** | PerGB2018, 30 days | Error logs, Container Apps logs |
| **Network** | VNet `10.250.0.0/24`: one subnet for Container Apps and one for the web app's VNet integration. NAT gateway for a fixed outbound IP | Predictable egress for allow-lists. No public inbound endpoints except the web app's authenticated front end |
| **Demo Control Center** (`webapp.bicep`) | App Service (Python), Entra sign-in through a federated credential (no client secret), a least-privilege custom role, ADX Viewer and Event Hubs Data Receiver | Live results, load-mode changes, outage drill and evidence export for presenters |
| **Viewing VM** (`viewer.bicep`, optional) | Small VM with Bastion Developer and a private endpoint to the hub (read-only) | Shows the raw events inside the hub during a demo |
| **Test-only Premium namespaces** (`premium-test.bicep`, `66-growth-test.ps1`) | Premium 4 PU side by side with Standard, and a 100-partition Premium namespace for stepped growth | Each writes to its own ADX database (`entra_siem_premium`, `entra_siem_growth`) so results never mix |

## Identity and access

Apps and readers authenticate with **Microsoft Entra ID**. Local (SAS) authentication is disabled on the namespace
(`disableLocalAuth`), and no keys, connection strings or client secrets are stored or used by the apps. Two
platform-level references remain:
- the Entra diagnostic setting points at the namespace's authorization rule ID, because the Azure Monitor API requires
  one;
- the Container Apps environment links its logs to Log Analytics with the workspace key at deployment.

| Identity | Type | Rights |
|---|---|---|
| Generator (`id-esd-generator`) | User-assigned managed identity | Azure Event Hubs Data Sender on the namespace |
| ADX cluster | System-assigned managed identity | Azure Event Hubs Data Receiver on the namespace (data connection) |
| Canary (`id-esd-canary`) | User-assigned managed identity + app registration `esd-latency-canary` with a **federated credential** | Signs in to Entra once a minute. Nothing else |
| Control Center (`id-esd-control`) | User-assigned managed identity | Custom least-privilege role (change the generator, read metrics), ADX Viewer, Event Hubs Data Receiver |
| Control Center sign-in (`id-esd-control-signin`) | User-assigned managed identity used as the app registration's credential | App Service authentication, with only assigned users allowed to sign in |
| SIEM (`id-esd-xsiam`, `70-connect-xsiam.ps1`) | User-assigned managed identity with a federated credential that trusts the SIEM's identity provider | Azure Event Hubs Data Receiver on the hub, and Storage Blob Data Contributor on the checkpoint store |

## Load modes

One table ([`scripts/config/load-modes.json`](../scripts/config/load-modes.json)) drives the generator, the ADX node count
and the Event Hubs units, so that the scripts and the Control Center always agree. From **light** (18 GB/day, the 24x7
background) to **real** (435 GB/day on the reference curve with an hourly catch-up burst at 2×) and calibration steps
held flat. See [OPERATIONS.md](OPERATIONS.md#load-modes).

## Design decisions

1. **Event Hubs between Entra and the SIEM.** Entra's diagnostic setting supports Event Hubs, Log Analytics and Storage
   as destinations. Event Hubs is the only one that is a streaming buffer: every reader keeps its own position, the SIEM
   can be down for days within retention, and replay is possible.
2. **Size for the burst.** Entra delivers in batches and catches up after delays. On Standard each TU allows 1 MB/s in
   and 2 MB/s out. Readers catching up after an outage need the read allowance too, which is what auto-inflate is for.
3. **Premium for production.** Reserved compute and memory removed the server-busy read throttling seen on Standard,
   allow up to 90 days of retention, and scale to more than 10× with headroom.
4. **One consumer group per reader**, and nothing else reads the SIEM's group.
5. **Measure, don't assume.** A generator ledger, sequence numbers and three timestamps per record turn "no loss" and
   "low latency" into evidence ([TESTING.md](TESTING.md)).

## Alternatives considered

| Option | Verdict |
|---|---|
| Bigger hub (more TU or PU, more partitions) | No effect on the delay. Event Hubs adds under a second |
| Microsoft Graph API polling (SIEM API collectors) | Slower: the same Entra processing plus a polling interval and reporting-API limits. Graph activity logs aren't available this way |
| Microsoft Graph change notifications | Not available for sign-in or audit logs |
| Microsoft Defender XDR streaming API | Streams Defender tables, not Entra's sign-in logs |
| Log Analytics / Microsoft Sentinel, then forward | Slower and costlier: workspace ingestion plus a second export |
| Storage account export | Slower: files are written and collected in batches |
| **Diagnostic setting → Event Hubs** | **The earliest point at which anyone outside Entra can receive the logs** |
