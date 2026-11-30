# Setup

This guide deploys the complete reference implementation into one Azure subscription and one Microsoft Entra tenant,
and verifies every step before you move on. It assumes no prior knowledge of the project. For the design rationale,
read [ARCHITECTURE.md](ARCHITECTURE.md) first; for day-to-day running, see [OPERATIONS.md](OPERATIONS.md).

> [!IMPORTANT]
> The deployment creates billable resources. In the default **Light** mode it costs about **US$33–38 a day** at list
> price, and Azure Data Explorer (ADX) is about 75% of that. The test modes cost more. Stop what you don't need between
> demos ([cost control](OPERATIONS.md#cost-control)) and remove everything with `90-cleanup.ps1` when you're done
> ([clean up](OPERATIONS.md#clean-up)).

## Contents

- [What gets deployed](#what-gets-deployed)
- [Prerequisites](#prerequisites)
- [Step 0: Get the code and set the environment](#step-0-get-the-code-and-set-the-environment)
- [Step 1: Deploy the core](#step-1-deploy-the-core-10-deploy-coreps1)
- [Step 2: Latency canary](#step-2-latency-canary-20-canary-appps1)
- [Step 3: Demo users](#step-3-demo-users-21-entra-usersps1)
- [Step 4: Entra diagnostic setting](#step-4-entra-diagnostic-setting-22-entra-diagnosticps1)
- [Step 5: Viewing VM (optional)](#step-5-viewing-vm-optional-30-deploy-viewerps1)
- [Step 6: Realistic record templates (recommended)](#step-6-realistic-record-templates-recommended-35-capture-templatesps1)
- [Step 7: Choose the load mode](#step-7-choose-the-load-mode-40-set-loadps1)
- [Step 8: Demo Control Center](#step-8-demo-control-center-80-deploy-webappps1)
- [Verification checklist](#verification-checklist)
- [Security design](#security-design)
- [Troubleshooting the setup](#troubleshooting-the-setup)

## What gets deployed

All scripts live in [`scripts/ops`](../scripts/ops) and are numbered in run order. Every script is idempotent: if one
stops halfway, fix the cause and run it again.

| Step | Script | What it does | Typical time |
|---|---|---|---|
| 1 | `10-deploy-core.ps1` | Network, Event Hubs, ADX (the SIEM stand-in), Container Apps (load generator and canary job), monitoring | 15–25 min the first time, 5–15 min after |
| 2 | `20-canary-app.ps1` | Secret-less app registration for the latency canary, then a core redeployment that adds the canary job | 5–15 min |
| 3 | `21-entra-users.ps1` | Three demo users for live sign-ins | a few minutes |
| 4 | `22-entra-diagnostic.ps1` | Entra diagnostic setting that streams 25 log categories to the hub | a minute; first records after ~15 min |
| 5 | `30-deploy-viewer.ps1` | *Optional.* Windows VM behind Bastion Developer with a private endpoint, to look inside the hub | 5–10 min |
| 6 | `35-capture-templates.ps1` | *Recommended.* Turns real records from your tenant into templates for the synthetic load | a few minutes |
| 7 | `40-set-load.ps1` | Selects a load mode (generator, ADX nodes and Event Hubs throughput units together) | 5–25 min |
| 8 | `80-deploy-webapp.ps1` | Demo Control Center web app with Entra sign-in | 3–6 min infrastructure, 2–5 min code |

![Reference architecture](images/architecture.png)

## Prerequisites

### Azure

- **A subscription where you are Owner** (or Contributor plus User Access Administrator). The templates create role
  assignments for managed identities and one custom role.
- **Resource providers.** `10-deploy-core.ps1` registers `Microsoft.Kusto` itself (one to three minutes). Azure
  normally registers the other providers on the first deployment; if a deployment reports an unregistered provider,
  register it, for example `az provider register -n Microsoft.App --wait`.
- **Compute quota for ADX** in the chosen region. The default SKU `Standard_E2ads_v5` has 2 vCPUs per node; Light runs
  2 nodes, Real volume 8, and the side-by-side and growth tests 10 (the template accepts 2–16). Check
  *Subscriptions › Usage + quotas* before the tests.
- **Event Hubs Premium** must be available in the region if you plan to run tests C and D ([TESTING.md](TESTING.md)).

### Microsoft Entra roles

Activate each role just in time (for example with Privileged Identity Management) **before** you run the script that
needs it.

| Script | Role | Why |
|---|---|---|
| `20-canary-app.ps1`, `80-deploy-webapp.ps1` | Application Developer, or none if users may register applications | Create the app registrations `esd-latency-canary` and `esd-demo-control` |
| `21-entra-users.ps1` | User Administrator | Create the demo users and assign licences |
| `22-entra-diagnostic.ps1` | Security Administrator | Create the tenant-level diagnostic setting `ds-entra-to-eventhub` |
| `80-deploy-webapp.ps1` | Privileged Role Administrator | Grant the admin consent for the sign-in scopes `openid profile email` |
| `90-cleanup.ps1` | Security Administrator and User Administrator | Remove the diagnostic setting and the demo users |

### Licences

- **Microsoft Entra ID P1 or P2** in the tenant: exporting sign-in logs through a diagnostic setting requires it, and the
  risk-related categories need P2. Categories that depend on a product the tenant doesn't use (for example Global
  Secure Access network logs or AD FS sign-ins) stay empty; that is expected.
- **Three licences for the demo users.** `21-entra-users.ps1` assigns *Microsoft 365 E5 (no Teams)* when the tenant has
  it, otherwise the first licence that includes Entra ID P2.

### Workstation

- **Windows PowerShell 5.1 or PowerShell 7.** Run every script from `scripts\ops`.
- **Azure CLI**, a recent version, with **Bicep** (`az bicep install` or `az bicep upgrade`) and the `containerapp`
  extension (`az extension add --name containerapp`; the CLI also offers to install it on first use).
- **Python 3.12** on the `PATH`, for `35-capture-templates.ps1` and for previewing the Control Center locally.
  No Docker or container registry is needed: the containers use the public image
  `mcr.microsoft.com/azurelinux/base/python:3.12` and the deployment ships the Python code with it.
- **A phone with Microsoft Authenticator** for the MFA demo user `manager01`.
- A browser that can open **private (InPrivate or Incognito) windows**, so demo sign-ins don't mix with your own session.

### Region

| Setting | Default | Notes |
|---|---|---|
| `DEMO_LOCATION` | `indonesiacentral` | Everything except the viewing VM. Pick a region with Event Hubs Premium, ADX, Container Apps with virtual network integration, App Service on Linux and NAT Gateway |
| `DEMO_VIEWER_LOCATION` | `southeastasia` | Only the optional viewing VM. Bastion Developer is not offered in every region |

All prices quoted in this repository are list prices in Azure Indonesia Central at the time of the tests.

## Step 0: Get the code and set the environment

```powershell
git clone https://github.com/<owner>/entra-siem-streaming-at-scale.git
cd .\entra-siem-streaming-at-scale\scripts\ops

az login --tenant <tenant-id>

$env:DEMO_SUBSCRIPTION_ID = '<subscription-id>'
$env:DEMO_TENANT_ID       = '<tenant-id>'
$env:DEMO_TENANT_DOMAIN   = 'contoso.onmicrosoft.com'     # your <tenant>.onmicrosoft.com or a verified domain

# Optional overrides (defaults shown)
$env:DEMO_RESOURCE_GROUP  = 'rg-entra-siem-demo'
$env:DEMO_LOCATION        = 'indonesiacentral'
$env:DEMO_VIEWER_LOCATION = 'southeastasia'
```

The variables live only in the current PowerShell session, so set them again in every new window (or add them to your
PowerShell profile). All scripts read them through [`00-variables.ps1`](../scripts/ops/00-variables.ps1), which also
defines the naming: prefix `esd`, resource group `rg-entra-siem-demo`, and a short unique `<suffix>` for names that must
be globally unique.

Pre-flight check:

```powershell
. .\00-variables.ps1
Set-DemoSubscription        # prints the signed-in account and subscription; stops if the CLI is in another tenant
az bicep version
az provider show -n Microsoft.Kusto --query registrationState -o tsv
```

`Set-DemoSubscription` stops with *"Set DEMO_SUBSCRIPTION_ID, DEMO_TENANT_ID and DEMO_TENANT_DOMAIN first"* if the
variables are missing, and with *"Azure CLI is signed in to tenant …"* if `az` is signed in to a different tenant.

> [!WARNING]
> The scripts record every name, ID and **generated password** they create in `ENVIRONMENT.txt` in the repository root
> (simple `KEY=value` lines). The file is local and excluded from Git, like the `evidence\` and `templates\` folders. Never
> commit it, attach it to an email, paste it into a chat or show it on screen.

## Step 1: Deploy the core (`10-deploy-core.ps1`)

```powershell
.\10-deploy-core.ps1 -Mode light
```

| Parameter | Default | Meaning |
|---|---|---|
| `-Mode` | `light` | Load mode from [`config/load-modes.json`](../scripts/config/load-modes.json) (see [OPERATIONS.md](OPERATIONS.md#load-modes)) |
| `-TemplatesFile` | `templates\templates.json` when it exists | Record templates captured in [step 6](#step-6-realistic-record-templates-recommended-35-capture-templatesps1) |
| `-AdxSku` | `Standard_E2ads_v5` | ADX node size |

The script registers `Microsoft.Kusto` if needed, creates the resource group, deploys
[`infra/main.bicep`](../scripts/infra/main.bicep) as deployment `esd-core`, and writes the resulting names to
`ENVIRONMENT.txt`. It ends with `Done. Mode light is active.` and the ADX and hub names. On the very first run it also
prints *"Canary job not deployed yet - run 20-canary-app.ps1 next."*, which is expected. The script is safe to run
again; because `-Mode` defaults to `light`, pass the mode you want to keep (or use `40-set-load.ps1`, which calls it).

What it creates:

| Area | Resources |
|---|---|
| Network | `vnet-esd-core` (10.250.0.0/24) with `snet-aca` for Container Apps and `snet-app` for the Control Center; NAT gateway `nat-esd-core` with public IP `pip-esd-nat` for a fixed outbound address; a service endpoint for Event Hubs on both subnets; network security groups |
| Event Hubs | Standard namespace `evhns-esd-entra-<suffix>` with auto-inflate, local (SAS key) authentication disabled, TLS 1.2, firewall default *Deny* with rules for the two subnets and trusted Microsoft services. Hub `entra-logs`: **32 partitions**, **7-day retention**, consumer groups `adx` (the SIEM stand-in), `xsiam` (reserved for a real SIEM) and `viewer` (the Control Center) |
| ADX | Cluster `adxesd<suffix>` with streaming ingestion and auto-stop off, database `entra_siem`, tables, update policies and functions from [`adx/setup.kql`](../scripts/adx/setup.kql), and the Event Hubs data connection `dc-entra-logs` that reads consumer group `adx` with the cluster's managed identity |
| Compute | Container Apps environment `cae-esd-core` (internal), generator app `ca-esd-generator` (identity `id-esd-generator`, *Azure Event Hubs Data Sender*) and, once the canary app exists, job `caj-esd-canary` (identity `id-esd-canary`, runs every minute) |
| Monitoring | Log Analytics workspace `log-esd-core` (30-day retention, 1 GB/day cap) and diagnostic setting `diag-evhns-errors`, which sends the namespace's error logs (with the throttling error codes) to the workspace |
| Your account | *AllDatabasesAdmin* on ADX and *Azure Event Hubs Data Receiver* on the hub for the account that runs the script (the "presenter") |

> [!NOTE]
> The first run sometimes fails at the data connection because the ADX identity's role on the hub is still
> propagating. Wait five minutes and run the same command again.

How the data lands in ADX: the data connection routes each event by its properties. Real Entra events go to `EntraRaw`
and are expanded into one row per record in `EntraEvents`; synthetic events carry the property `Table=SynthRaw` and end
up in `SynthEvents`; the generator's own bookkeeping goes to `GeneratorLedger`. Real records use streaming ingestion
(they're few), synthetic records are batched for up to 10 seconds. [ARCHITECTURE.md](ARCHITECTURE.md) has the details.

**Checkpoint 1: synthetic load arrives.** Open the cluster URI (`ADX_URI` in `ENVIRONMENT.txt`) in
[Azure Data Explorer](https://dataexplorer.azure.com), select database `entra_siem` and run:

```kusto
SynthEvents
| where EnqueuedTime > ago(15m)
| summarize Records = count(), MB = sum(RecordBytes) / 1e6, Newest = max(EnqueuedTime)

GeneratorLedger
| where WindowEnd > ago(15m)
| summarize Records = sum(Records), MB = sum(Bytes) / 1e6, Retries = sum(Retries), Errors = sum(Errors)
```

The two record counts should agree within one 10-second ledger window, and `Errors` should be 0. You can run the same
queries from PowerShell: `. .\00-variables.ps1; Invoke-Kql 'SynthEvents | where EnqueuedTime > ago(15m) | count'`.

## Step 2: Latency canary (`20-canary-app.ps1`)

```powershell
.\20-canary-app.ps1
```

The canary makes one real Entra sign-in every minute, so the delay of Entra's export is measured continuously even when
nobody signs in. The script creates the app registration `esd-latency-canary` **without any secret**: it adds a
federated identity credential that trusts the managed identity `id-esd-canary` (issuer
`https://login.microsoftonline.com/<tenant-id>/v2.0`, audience `api://AzureADTokenExchange`). The canary job gets a
token from its managed identity and presents it as the client assertion for the app, so Entra writes a record to
`ServicePrincipalSignInLogs`. The script then redeploys the core, which adds the job `caj-esd-canary`.

Check that runs succeed (the first ones can take a minute longer while the job's container starts):

```powershell
az containerapp job execution list -g rg-entra-siem-demo -n caj-esd-canary --query "[0:5].{name:name,status:properties.status}" -o table
```

## Step 3: Demo users (`21-entra-users.ps1`)

Activate **User Administrator**, then:

```powershell
.\21-entra-users.ps1                    # add -ResetPasswords to generate new passwords for existing users
```

| User | Purpose |
|---|---|
| `staff01@<tenant domain>` | Live **failed** sign-ins with a wrong password. No MFA registration needed: a wrong password fails before MFA |
| `manager01@<tenant domain>` | Live **successful sign-in with MFA** (Microsoft Authenticator on the presenter's phone) |
| `itadmin01@<tenant domain>` | Spare persona |

The users get a usage location and a licence (see [Licences](#licences)); their generated passwords go to
`ENVIRONMENT.txt`. Then register Authenticator for `manager01`:

1. Open a private browser window and go to `https://myapps.microsoft.com`.
2. Sign in as `manager01` with the password from `ENVIRONMENT.txt`.
3. At *More information required*, choose **Microsoft Authenticator**, scan the QR code with the phone and approve the
   test notification.
4. Make sure a policy in your tenant actually requires MFA for this user (security defaults or a Conditional Access
   policy); otherwise the demo sign-in succeeds without the MFA prompt.

> [!NOTE]
> Keep live wrong-password attempts for `staff01` to a few in a row, well below the smart lockout threshold, so the
> account stays usable for the next demo.

## Step 4: Entra diagnostic setting (`22-entra-diagnostic.ps1`)

Activate **Security Administrator**, then:

```powershell
.\22-entra-diagnostic.ps1               # the 25 categories in config\entra-log-types.json
.\22-entra-diagnostic.ps1 -AllOffered   # alternative: every category this tenant offers
```

The script creates (or replaces) the tenant diagnostic setting `ds-entra-to-eventhub`, which sends the selected log
categories to the hub `entra-logs`. The default list in
[`config/entra-log-types.json`](../scripts/config/entra-log-types.json) holds 25 categories: the 26 that the test tenant
offered, minus `B2CRequestLogs`, which only carries data in Azure AD B2C tenants. `-AllOffered` sends whatever your
tenant offers. Categories the tenant refuses are removed automatically and listed at the end, so the setting is always
created.

The export works although the namespace has local authentication disabled: Entra delivers as a trusted Microsoft
service. The diagnostic setting API still expects the ID of the namespace's `RootManageSharedAccessKey` rule as a
reference; no key is read or stored.

**Checkpoint 2: real Entra records arrive** (allow about 15 minutes; sign in once as `staff01` to create traffic):

```kusto
EntraEvents
| where EnqueuedTime > ago(30m)
| summarize Records = count(), Last = max(EnqueuedTime) by Category

DemoEvents(1h)
| top 10 by EnqueuedTime desc
| project EventTime, Category, Identity, AppDisplayName, EntraToHubSec, HubToAdxSec, EndToEndSec
```

`DemoEvents` shows only the demo users and the canary, with the delay of each step in seconds. Expect the canary's
`ServicePrincipalSignInLogs` records every minute, a few minutes after each sign-in.

## Step 5: Viewing VM (optional, `30-deploy-viewer.ps1`)

```powershell
.\30-deploy-viewer.ps1
```

Use this when you want to show raw events inside the hub with the Azure portal's Event Hubs Data Explorer. It deploys,
in `DEMO_VIEWER_LOCATION`:

- `vm-esd-viewer`: Windows 11, user `azadmin`, generated password in `ENVIRONMENT.txt`, **no inbound ports**.
- `bas-esd-viewer`: Bastion **Developer** (free, one session at a time; copy and paste through its clipboard panel).
- A separate virtual network (10.251.0.0/24) with the **private endpoint** `pe-esd-evhns` to the namespace and the
  private DNS zone `privatelink.servicebus.windows.net`, so the VM reaches the hub privately.

Connect from *Azure portal › Virtual machines › vm-esd-viewer › Connect › Bastion*. Inside the VM, check
`Resolve-DnsName <namespace>.servicebus.windows.net` returns an address in 10.251.0.64/27, then open the hub in the
portal and use **Data Explorer** with consumer group `$Default`. Never use `adx` or `xsiam` for viewing, because a second
reader on the same consumer group disturbs the real reader. Synthetic events carry the property `Table=SynthRaw`;
real Entra events have no such property.

> [!TIP]
> The Control Center's *Inside the hub* panel shows the latest events without a VM. The VM is the fallback and the
> way to show the private endpoint.

## Step 6: Realistic record templates (recommended, `35-capture-templates.ps1`)

The generator ships with built-in templates for the eight log types it imitates (sign-ins of all kinds, audit, and
Graph activity). Once your tenant has exported real records (Checkpoint 2, ideally after a day of activity), make the
synthetic records look exactly like yours:

```powershell
.\35-capture-templates.ps1
# review templates\templates.json, then apply it:
.\40-set-load.ps1 -Mode light
```

The script captures the newest real record per type from the last seven days and runs
[`app/make_templates.py`](../scripts/app/make_templates.py), which replaces every value that could identify a person,
tenant, device or address with a generator token (`@@UPN@@`, `@@IP@@`, `@@TENANT@@`, `@@ID@@` and more), and replaces
your tenant ID and domain everywhere. **Review the file before use.** Types without a real record keep the built-in
template. The generator log then shows `templates: custom for [...]`.

About 30 minutes after applying, run the parity check **E6** in [`adx/queries.kql`](../scripts/adx/queries.kql): it
lists field names that exist only in real or only in synthetic records per type. Empty lists mean the synthetic load has
the same shape as your real logs.

## Step 7: Choose the load mode (`40-set-load.ps1`)

```powershell
.\40-set-load.ps1 -Mode light           # off | light | step-50 | real-peak | step-200 | real | undersized
```

Each mode sets the generator, the ADX node count and the Event Hubs throughput units together. **Light** (18 GB/day on
the reference curve) is the 24×7 default; **Real volume** (435 GB/day: the reference day of about 413 GB plus 5%, with
an hourly catch-up burst) is for the 24-hour test and for demos. The full
table, costs and timings are in [OPERATIONS.md](OPERATIONS.md#load-modes). Allow five minutes after a switch before you
read any dashboard.

## Step 8: Demo Control Center (`80-deploy-webapp.ps1`)

Activate **Privileged Role Administrator** (for the admin consent), then:

```powershell
.\80-deploy-webapp.ps1                  # infrastructure and code
.\80-deploy-webapp.ps1 -CodeOnly        # later: redeploy only the code in scripts\app\web
```

It creates:

- App registration `esd-demo-control` for sign-in: single tenant, **assignment required**, the signed-in presenter
  assigned, and a federated credential that trusts the managed identity `id-esd-control-signin`, so App Service
  authentication works **without a client secret**.
- App Service plan `asp-esd-control` (B1, Linux, Python 3.12) and web app `app-esd-control-<suffix>`: HTTPS only, FTP
  and basic publishing credentials off, integrated into `snet-app` so it leaves through the NAT gateway and reaches the
  hub through the subnet rule. Only the presenter's object ID is allowed in; `/healthz` stays open for health checks.
- Managed identity `id-esd-control` for operations, with a **custom least-privilege role** *Entra SIEM demo operator
  (rg-entra-siem-demo)* that can change the generator, ADX size and start/stop, and Event Hubs throughput units and read
  metrics, but **cannot delete anything**; plus *Azure Event Hubs Data Receiver* (for *Inside the hub*) and ADX
  *Viewer*.

The URL is printed at the end and saved as `WEBAPP_URL`. Sign in with the presenter account. Role assignments can take
up to five minutes to apply, so tiles may show errors for the first minutes.

If the script warns that there is no admin consent yet, sign-in shows *Need admin approval*. Run it again with
Privileged Role Administrator active, or grant it in the Entra admin center: *Enterprise applications ›
esd-demo-control › Permissions › Grant admin consent*.

To let another person present, assign them to the enterprise application `esd-demo-control` **and** add their object
ID to the allowed principals in [`infra/webapp.bicep`](../scripts/infra/webapp.bicep), then rerun the script.

### Preview the Control Center locally (no Azure needed)

```powershell
cd ..\app\web
pip install flask
$env:DEMO_MOCK = '1'
python app.py                           # then open http://localhost:8000
```

A yellow *Preview with sample data* bar marks the mode. The sample values are illustrative, not test results.

## Verification checklist

Run `.\45-status.ps1` at the end; it prints several of the items below in one go.

| Check | How | Healthy |
|---|---|---|
| Load mode and capacity | `45-status.ps1` | The mode you chose; ADX *Running* with the mode's node count; Event Hubs throughput units and auto-inflate ceiling as in the mode table; local auth disabled |
| Synthetic load | Checkpoint 1 | Newest `SynthEvents` row under 2 minutes old; ledger and table counts agree; 0 errors |
| Real Entra records | Checkpoint 2 | Rows in `EntraEvents` from several categories within the last 30 minutes |
| Canary | `45-status.ps1` (last 5 runs) | Runs *Succeeded* every minute; canary rows in `DemoEvents(1h)` |
| Completeness | `Completeness(ago(2h), ago(15m))` in ADX | `Missing` 0 for every generator ID (duplicates are allowed, losses are not) |
| Pipeline delay | `PipelineDelay(15m)` | Event Hubs → searchable p95 well under 60 s in every minute |
| Throttling | Event Hubs metric *Throttled Requests* (Sum, 1 minute) | 0 at light load most of the time; see [known behaviours](OPERATIONS.md#known-behaviours) |
| Ingestion failures | `.show ingestion failures \| where FailedOn > ago(1h)` | No rows |
| Control Center | `WEBAPP_URL` | Sign-in works; all three pages show data; the flow strip is green |

The ADX objects you should see: `.show tables` lists `EntraRaw`, `EntraEvents`, `SynthRaw`, `SynthEvents` and
`GeneratorLedger`; `.show functions` lists `DemoUpns`, `DemoEvents`, `VolumeByMinute`, `Completeness`,
`LatencyByCategory` and `PipelineDelay`.

## Security design

The design avoids every long-lived credential on the data path. In short:

| Principle | Implementation |
|---|---|
| **Managed identities only** | Generator: *Azure Event Hubs Data Sender*. ADX data connection: the cluster's system identity with *Data Receiver*. Control Center: *Data Receiver*, ADX *Viewer* and the custom operator role. SIEM connector: a user-assigned identity per reader ([SIEM-INTEGRATION.md](SIEM-INTEGRATION.md)) |
| **No Event Hubs keys or connection strings** | Local (SAS) authentication is disabled on every namespace, so a key couldn't be used even if one leaked. Entra's export is a trusted Microsoft service and needs no key |
| **No client secrets** | The canary app and the Control Center sign-in use federated identity credentials that trust managed identities; the Cortex XSIAM connector uses one that trusts XSIAM's own identity |
| **Network** | Hub firewall default *Deny*; access only from the two subnets (service endpoint and network rules), trusted Microsoft services and, if configured, the SIEM's documented IP addresses. The only private endpoint belongs to the optional viewing VM. Container Apps and the web app leave through a NAT gateway, so the outbound address is fixed and known |
| **Least privilege** | The Control Center's custom role can scale and start or stop, but not delete. The viewing VM has no inbound ports and uses Bastion. Only assigned users can sign in to the Control Center, and only the presenter's object ID is allowed |
| **Secrets on your workstation** | Generated passwords (demo users, viewing VM) live only in `ENVIRONMENT.txt`, a local file excluded from Git |

> [!NOTE]
> Two platform integrations still reference keys behind the scenes: the Container Apps environment ships console logs to
> Log Analytics with the workspace key (set by the template, never stored by the scripts), and the Entra diagnostic
> setting API needs the ID of the namespace's `RootManageSharedAccessKey` rule as a reference. Neither gives anyone a
> usable Event Hubs key, because local authentication is disabled.

## Troubleshooting the setup

| Symptom | Likely cause | Fix |
|---|---|---|
| `Set DEMO_SUBSCRIPTION_ID, DEMO_TENANT_ID and DEMO_TENANT_DOMAIN first` | Environment variables not set in this window | Set them ([step 0](#step-0-get-the-code-and-set-the-environment)) |
| `Azure CLI is signed in to tenant …, expected …` | `az` signed in to another tenant | `az login --tenant <tenant-id>` |
| `10-deploy-core.ps1` fails at the data connection with an authorization error | ADX identity's role on the hub still propagating | Wait 5 minutes and rerun |
| `10-deploy-core.ps1` fails with another error | A resource in the template failed | *Resource group › Deployments › esd-core* shows the failing resource and message |
| Fails at the database setup script (managed identity policy) | The presenter's ADX admin assignment wasn't ready | Rerun; the assignment is created first and is in place on the second run |
| Deployment rejects the load mode | A value outside the template limits (TU 1–40, ADX nodes 2–16, replicas 1–12, threads 1–16) | Fix `config\load-modes.json` |
| Generator log shows HTTP 403 | Its *Data Sender* role is still propagating | Wait a few minutes; it retries by itself |
| Repeated send errors that are not 403 | The hub firewall doesn't allow `snet-aca` | Check the namespace's network rules and the subnet's `Microsoft.EventHub` service endpoint, then rerun `10-deploy-core.ps1` |
| Generator container never starts | No outbound path (new virtual networks have no default outbound access) | Check the NAT gateway on the subnet; `az containerapp logs show -g rg-entra-siem-demo -n ca-esd-generator --type system` |
| Generator runs but `SynthEvents` stays empty | Ingestion failure or wrong routing | `.show ingestion failures \| where FailedOn > ago(1h)` in ADX; check the data connection is healthy |
| Canary runs fail with `AADSTS700213`, `AADSTS70021` or `AADSTS700016` | Federated credential or app registration missing or mismatched | Rerun `20-canary-app.ps1` |
| Canary runs time out | Container cold start | Usually resolves after a few runs (each run has a 110-second limit) |
| `21-entra-users.ps1` or `22-entra-diagnostic.ps1` returns 403 | Role not active yet, or the CLI token predates the activation | Activate the role, wait a minute and rerun; `az login` again if needed |
| Diagnostic setting created, but no real records after 30 minutes | Export not flowing yet, or nothing happened in the tenant | Sign in as `staff01`, wait 15 minutes; confirm the setting exists in *Entra admin center › Monitoring & health › Diagnostic settings*; rerun `22-entra-diagnostic.ps1` |
| Control Center sign-in shows *Need admin approval* | No admin consent for `openid profile email` | Rerun `80-deploy-webapp.ps1` with Privileged Role Administrator active, or grant consent in the admin center |
| Sign-in fails with `AADSTS50105` | Your account isn't assigned to `esd-demo-control` | Rerun `80-deploy-webapp.ps1` signed in as the presenter, or assign the user to the enterprise application |
| Sign-in fails with `AADSTS700213` or `AADSTS70021` | Federated credential for the sign-in identity missing | Rerun `80-deploy-webapp.ps1` |
| Control Center returns HTTP 403 after sign-in | Your object ID isn't in the allowed principals | Sign in as the presenter, or add your object ID ([step 8](#step-8-demo-control-center-80-deploy-webappps1)) |
| `80-deploy-webapp.ps1` stops because the core has no app subnet | The core deployment predates `snet-app` | Rerun `10-deploy-core.ps1`, then `80-deploy-webapp.ps1` |
| Web app shows *Application Error* | Startup failure | `az webapp log tail -g rg-entra-siem-demo -n <web app name>`, then `.\80-deploy-webapp.ps1 -CodeOnly` |

Operational problems after setup (stale sources, throttling, Control Center job errors) are covered in
[OPERATIONS.md](OPERATIONS.md#troubleshooting).
