# Entra Logs to SIEM at Scale

### Zero-loss, throttle-free, sub-second streaming of Microsoft Entra ID logs to any SIEM with Azure Event Hubs

[![Azure Event Hubs](https://img.shields.io/badge/Azure-Event%20Hubs-0078D4?logo=microsoftazure&logoColor=white)](https://learn.microsoft.com/azure/event-hubs/)
[![Microsoft Entra ID](https://img.shields.io/badge/Microsoft-Entra%20ID-0078D4?logo=microsoft&logoColor=white)](https://learn.microsoft.com/entra/identity/monitoring-health/howto-stream-logs-to-event-hub)
[![Azure Data Explorer](https://img.shields.io/badge/Azure-Data%20Explorer-0078D4?logo=microsoftazure&logoColor=white)](https://learn.microsoft.com/azure/data-explorer/)
![Bicep](https://img.shields.io/badge/IaC-Bicep-1F6FEB)
![PowerShell](https://img.shields.io/badge/ops-PowerShell-5391FE?logo=powershell&logoColor=white)
![Python](https://img.shields.io/badge/app-Python%203.12-3776AB?logo=python&logoColor=white)

A tested reference architecture and complete toolkit for streaming **every Microsoft Entra ID log category** into a SIEM
through **Azure Event Hubs**. It was run for five days in a load lab that replayed a large enterprise tenant's real daily
log volume (**~460 GB/day, with catch-up bursts**), pushed to **more than 10× that peak**, and measured **every record
one by one**.

| | Result |
|---|---|
| **Records tracked one by one** | **354,224,056**, with **0 lost**, including a deliberate 36-minute SIEM outage |
| **Real enterprise volume, 24 h** | **459.9 GB/day** into Event Hubs Standard (busiest minute at 67% of 32 TU) |
| **Throttling on Premium** | **0** throttled requests in 24 h side by side with Standard, and 0 in the growth test |
| **Growth headroom** | **228 MB/s** (>10× the busiest minute) on Premium 4 PU at **21% CPU**, 0 errors |
| **Pipeline latency** | Event Hubs → searchable in **0.8 s** (p95) for real Entra records, at every load |
| **The honest part** | Entra's own export takes **~4 min** (median) before any pipeline sees a record, and no SIEM path can avoid it ([why](docs/ENTRA-EXPORT-LATENCY.md)) |

![Reference architecture](docs/images/architecture.png)

## Why this exists

Security teams want their Entra sign-in, audit and Graph activity logs in the SIEM: complete, at any volume and as fast as
possible. At hundreds of GB a day, four questions decide the design:

1. **Can the pipeline carry the real volume, bursts included, without losing a record?**
2. **Will it throttle, and which tier and size are needed today and for growth?**
3. **What happens when the SIEM is down for maintenance or an incident?**
4. **How fast can a record really be searchable, and which part of that delay can anyone control?**

This repository answers all four with measurements, not assumptions, and gives you everything to reproduce them:
infrastructure as code, a realistic Entra log generator, a latency canary, a live **Demo Control Center**, KQL for
record-level forensics, and the published evidence.

## How it works

1. **Microsoft Entra ID** streams all 25 diagnostic log categories through a **diagnostic setting** (event time **T0**).
2. **Azure Event Hubs** (one hub with 32 partitions, 7-day retention on Standard or up to 90 days on Premium) accepts each
   batch (enqueued time **T1**). Every reader has **its own consumer group**.
3. **Load generators** in Azure Container Apps add a realistic replay of a large enterprise day, with hourly catch-up
   bursts, and give every record a generator ID and sequence number so that completeness is proven record by record.
4. **Azure Data Explorer** stands in for the SIEM: it reads its own consumer group, the way Cortex XSIAM, Splunk, QRadar
   or Microsoft Sentinel would, and stamps the moment each record becomes searchable (**T2**).
5. **Azure Monitor and Log Analytics** capture throughput, throttling (with the error code), CPU and memory per minute.
   A **latency canary** signs in for real once a minute, and the **Demo Control Center** shows everything live.
6. In production your **SIEM reads its own consumer group** from the same hub. Nothing else changes.

Security by design: apps and readers use **managed identities and Microsoft Entra ID only**. Local (SAS) authentication is
disabled on the Event Hubs namespace, and no keys, connection strings or client secrets are stored or used by the apps.
Federated credentials cover the canary and the web app sign-in, a private endpoint serves read-only viewing, and a NAT
gateway gives a fixed outbound IP. Details are in [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Key findings

- **Event Hubs is not the bottleneck.** Light load or 460 GB/day, Standard or Premium: Event Hubs to searchable stayed at
  **0.8 s p95** for real Entra records.
- **Zero loss, including during a SIEM outage.** During a 36-minute reader outage the hub kept everything, and the reader caught up
  at ~93 MB/s. Retention is the safety net.
- **Premium removes throttling.** Standard carried the real day at 67% of 32 TU, with a few *retried* read throttles
  (server busy, code 50011, 14 in 24 h, never on Entra's sends). Premium showed **0**, and its reserved capacity gives
  the headroom for growth.
- **Room for 10× growth.** One Premium namespace with 4 processing units carried 228 MB/s at 21% CPU and 0 errors.
- **The delay is created inside Entra.** Over 99.7% of the end-to-end time passes before Event Hubs receives the record:
  ~2 minutes of processing in Entra and ~2 minutes of Azure Monitor delivery. A **p95 under 5 minutes end to end
  can't be met on any delivery path** today, and **no Microsoft SLA covers log export time**.
- **About 7% of the rows Entra sends are re-sent copies**, whole batches published again a median 5.5 minutes later,
  and they make up most of the long tail. Counted once per record, the p95 drops from **9.6 to 6.7 minutes**.
- **Real-time blocking belongs in Entra, not the SIEM.** Conditional Access, ID Protection and continuous access
  evaluation act at sign-in and during the session. The SIEM detects, correlates and responds on the complete record.

| Growth on Premium | Where the time goes |
|---|---|
| ![Growth](docs/images/growth-throughput.png) | ![Where the time goes](docs/images/where-the-time-goes.png) |
| **Delay distribution of real Entra records** | **Every row vs each record once** |
| ![Distribution](docs/images/delay-distribution.png) | ![Two ways to count](docs/images/two-ways-to-count.png) |

## Sizing guidance (from the tests)

| Option | Fits | Notes (list prices, Azure Indonesia Central, Nov 2026, USD per month) |
|---|---|---|
| **Event Hubs Premium, 2 PU** (recommended) | The ~460 GB/day reference day with bursts | ~US$1,756. The busiest minute ran at 9% CPU. No throttling, reserved capacity, retention up to 90 days |
| **Event Hubs Premium, 4 PU** | 5–10× growth | ~US$3,511. Ran 228 MB/s at 21% CPU |
| Event Hubs Standard, 32 TU (auto-inflate to 40) | Today's volume, if retried throttling is acceptable | ~US$711. Ceiling ~40 MB/s in. Expect occasional server-busy reads and throughput-limit throttling during catch-ups |

Premium doesn't auto-inflate, so alert at 70% CPU or memory and add processing units (a change took about 30 seconds).
Always check current prices and your own volume per log type.

## Repository layout

| Path | What it is |
|---|---|
| [`scripts/infra`](scripts/infra) | Bicep: core (Event Hubs, ADX, Container Apps, monitoring, network), Premium side-by-side test, viewing VM, Control Center web app |
| [`scripts/ops`](scripts/ops) | PowerShell, numbered in run order: deploy, Entra users and diagnostic setting, load modes, status, outage drill, evidence, tests, SIEM connection, cleanup |
| [`scripts/app`](scripts/app) | Python: Entra log generator (realistic records from captured templates), latency canary, Demo Control Center (Flask) |
| [`scripts/adx`](scripts/adx) | KQL: tables, update policies, functions (completeness, latency by log type, pipeline delay) and dashboard queries |
| [`scripts/config`](scripts/config) | Load modes, the 24-hour reference profile (synthetic) and the 25 Entra log categories |
| [`results`](results) | Published evidence of the tests: summaries, per-minute metrics, delay statistics |
| [`docs`](docs) | Architecture, setup, demo rundown, operations, testing, SIEM integration, Entra export latency |
| [`diagrams`](diagrams) · [`tools`](tools) | Editable draw.io architecture and the scripts that build the diagram and the charts |

## Quick start

> [!IMPORTANT]
> This deploys billable Azure resources (Light mode costs about US$33–38 a day at list price, and test modes cost more).
> Use a subscription and an Entra tenant where you may create diagnostic settings, app registrations and test users.

```powershell
# Azure CLI signed in (az login), Bicep available (az bicep install), PowerShell 5.1 or 7
$env:DEMO_SUBSCRIPTION_ID = '<subscription-id>'
$env:DEMO_TENANT_ID       = '<tenant-id>'
$env:DEMO_TENANT_DOMAIN   = '<tenant>.onmicrosoft.com'
cd scripts/ops
.\10-deploy-core.ps1 -Mode light      # Event Hubs, Azure Data Explorer, generator, monitoring
.\20-canary-app.ps1                   # latency canary (secret-less app registration)
.\21-entra-users.ps1                  # demo users for live sign-ins
.\22-entra-diagnostic.ps1             # Entra diagnostic setting -> the hub
.\80-deploy-webapp.ps1                # Demo Control Center
.\45-status.ps1                       # health: volume, throttling, completeness, delay
```

The full walkthrough is in [docs/SETUP.md](docs/SETUP.md).

## Documentation

- [Architecture](docs/ARCHITECTURE.md): components, identities, network, and the alternatives we rejected
- [Setup](docs/SETUP.md): deploy everything step by step and verify it
- [Demo rundown](docs/DEMO-RUNDOWN.md): run a convincing live demo, with a timed script and Q&A
- [Operations](docs/OPERATIONS.md): load modes, daily health, evidence, cost control, troubleshooting, cleanup
- [Testing](docs/TESTING.md): methodology, pass marks, how to run tests A–D, and their results
- [SIEM integration](docs/SIEM-INTEGRATION.md): connecting Cortex XSIAM or any Event Hubs–capable SIEM, and the lessons learned
- [Entra export latency](docs/ENTRA-EXPORT-LATENCY.md): where the minutes go, what Microsoft commits to, and what you can do

## Caveats

- Azure Data Explorer **stands in** for the SIEM, so your SIEM's own ingestion time comes on top. Confirm it with your
  SIEM vendor.
- The volume is a synthetic replay of a measured enterprise day. The curve shipped here is synthetic, with the same
  volume and peak. Real Entra records measured the delay in one test tenant over five to eight days, and your mix of log
  types and timings will differ.
- Prices are list prices from November 2026 in one region, so check current pricing.
- This is a community reference implementation, **not an official Microsoft product or sample**, and it comes with no
  warranty or support.

## License

See [LICENSE](LICENSE).
