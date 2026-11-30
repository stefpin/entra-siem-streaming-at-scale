# Daily health check: load mode, ADX, Event Hubs, canary job, Entra export and the freshness of every source.
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\00-variables.ps1"
Set-DemoSubscription
$o = Get-CoreOutputs

$adx = az resource show --ids $o.adxId --query "{state:properties.state,sku:sku.name,nodes:sku.capacity}" -o json | ConvertFrom-Json
$ns = az eventhubs namespace show -g $Rg -n $o.eventHubsNamespace --query "{tu:sku.capacity,maxTu:maximumThroughputUnits,localAuthDisabled:disableLocalAuth}" -o json | ConvertFrom-Json
$genEnv = @((az containerapp show -g $Rg -n "ca-$Prefix-generator" -o json | ConvertFrom-Json).properties.template.containers[0].env |
        Where-Object { $_.name -in @('LOAD_MODE', 'DAILY_GB', 'SHAPE', 'REPLICAS', 'BURST_EVERY_MIN') } | ForEach-Object { [pscustomobject]@{ n = $_.name; v = $_.value } })
Write-Host "Load mode (ENVIRONMENT.txt): $(Get-EnvValue 'LOAD_MODE') | generator: $(($genEnv | ForEach-Object { "$($_.n)=$($_.v)" }) -join ', ')"
Write-Host "ADX $($o.adxName): $($adx.state), $($adx.nodes) x $($adx.sku)"
Write-Host "Event Hubs $($o.eventHubsNamespace): $($ns.tu) TU now (max $($ns.maxTu)), local auth disabled: $($ns.localAuthDisabled)"
$runs = az containerapp job execution list -g $Rg -n "caj-$Prefix-canary" --query "[0:5].{start:properties.startTime,status:properties.status}" -o json 2>$null | ConvertFrom-Json
if ($runs) { Write-Host "Canary job, last runs: $(($runs | ForEach-Object { "$($_.start) $($_.status)" }) -join ' | ')" } else { Write-Host "Canary job: not deployed or no runs yet" }
$url = Get-EnvValue 'WEBAPP_URL'
if ($url) { Write-Host "Demo Control Center: $url" }

Write-Host "`nFreshness of each source:"
Invoke-Kql @'
union
    (EntraEvents | where EnqueuedTime > ago(1d) | summarize Last = max(EnqueuedTime) by Source = strcat("Entra: ", Category)),
    (SynthEvents | where EnqueuedTime > ago(1d) | summarize Last = max(EnqueuedTime) by Source = "Synthetic load"),
    (GeneratorLedger | where WindowEnd > ago(1d) | summarize Last = max(WindowEnd) by Source = "Generator ledger")
| extend MinutesAgo = round((now() - Last) / 1m, 1)
| order by MinutesAgo asc
'@ | Format-Table -AutoSize | Out-String | Write-Host

Write-Host "Delay of real demo events, last 6 hours (seconds):"
Invoke-Kql @'
DemoEvents(6h)
| summarize Events = count(), p50 = round(percentile(EndToEndSec, 50), 0), p95 = round(percentile(EndToEndSec, 95), 0),
            EntraToHub_p95 = round(percentile(EntraToHubSec, 95), 0), HubToAdx_p95 = round(percentile(HubToAdxSec, 95), 1) by Category
'@ | Format-Table -AutoSize | Out-String | Write-Host

Write-Host "Event Hubs to searchable for the synthetic load, last 15 minutes (seconds):"
Invoke-Kql 'PipelineDelay(15m) | summarize Minutes = count(), WorstP95 = max(P95), WorstMax = max(MaxSec)' | Format-Table -AutoSize | Out-String | Write-Host
