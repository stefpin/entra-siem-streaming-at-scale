# Deploys (or updates) the core demo resources in Indonesia Central with main.bicep and sets the load mode.
# Safe to run again: every resource is idempotent. Re-running with another -Mode is how the load changes.
#   .\10-deploy-core.ps1                    # first deployment, light load (24x7)
#   .\10-deploy-core.ps1 -Mode real         # the reference day at full volume (normally through 40-set-load.ps1 or the Control Center)
# Modes are listed in config\load-modes.json (off, light, step-50, real-peak, step-200, real, undersized).
param(
    [string]$Mode = 'light',
    [string]$TemplatesFile = '',
    [string]$AdxSku = 'Standard_E2ads_v5'
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\00-variables.ps1"
$Mode = Resolve-LoadMode $Mode
Set-DemoSubscription

# 1. ADX resource provider (one-time subscription change)
$state = az provider show -n Microsoft.Kusto --query registrationState -o tsv
if ($state -ne 'Registered') {
    Write-Host "Registering Microsoft.Kusto (takes 1-3 minutes)..."
    az provider register -n Microsoft.Kusto --wait | Out-Null
}

# 2. Resource group with tags
az group create -n $Rg -l $LocCore --tags (ConvertTo-AzTagArgs $Tags) -o none

# 3. Code and templates for the containers (gzip + base64, no container registry needed)
$gen = ConvertTo-GzB64 (Join-Path $ScriptsRoot 'app\generator.py')
$can = ConvertTo-GzB64 (Join-Path $ScriptsRoot 'app\canary.py')
if (-not $TemplatesFile -and (Test-Path $TemplatesFileDefault)) { $TemplatesFile = $TemplatesFileDefault }
$tpl = if ($TemplatesFile) { Write-Host "Using templates: $TemplatesFile"; ConvertTo-GzB64 $TemplatesFile } else { '' }

# 4. Presenter (read access to the hub, ADX admin) and canary app (deploys the canary job once it exists)
$presenter = az ad signed-in-user show --query "{id:id,upn:userPrincipalName}" -o json | ConvertFrom-Json
$presenterId = $presenter.id
$canaryAppId = Get-CanaryAppId
$m = $LoadModes[$Mode]
$b = $m.Burst

$params = @{
    '$schema'      = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
    contentVersion = '1.0.0.0'
    parameters     = @{
        location            = @{ value = $LocCore }
        prefix              = @{ value = $Prefix }
        tags                = @{ value = $Tags }
        presenterObjectId   = @{ value = $presenterId }
        presenterUpn        = @{ value = $presenter.upn }
        tenantDomain        = @{ value = $TenantDomain }
        canaryAppId         = @{ value = $canaryAppId }
        generatorCodeGz     = @{ value = $gen }
        canaryCodeGz        = @{ value = $can }
        templatesGz         = @{ value = $tpl }
        generatorDailyGb    = @{ value = [int]$m.DailyGb }
        generatorShape      = @{ value = $m.Shape }
        trafficProfile      = @{ value = (Get-TrafficProfile) }
        burstEveryMin       = @{ value = $(if ($b) { [int]$b.everyMin } else { 0 }) }
        burstOffsetMin      = @{ value = $(if ($b) { [int]$b.offsetMin } else { 20 }) }
        burstPauseSec       = @{ value = $(if ($b) { [int]$b.pauseSec } else { 180 }) }
        burstFactor         = @{ value = $(if ($b) { ([double]$b.factor).ToString([Globalization.CultureInfo]::InvariantCulture) } else { '2.0' }) }
        generatorEventBytes = @{ value = [int]($m.EventKb * 1000) }
        generatorThreads    = @{ value = [int]$m.Threads }
        generatorReplicas   = @{ value = [int]$m.Replicas }
        generatorCpu        = @{ value = $m.Cpu }
        generatorMemory     = @{ value = $m.Memory }
        loadMode            = @{ value = $Mode }
        adxSku              = @{ value = $AdxSku }
        adxNodes            = @{ value = [int]$m.AdxNodes }
        ehBaseTu            = @{ value = [int]$m.EhBaseTu }
        ehMaxTu             = @{ value = [int]$m.EhMaxTu }
        ehAllowedIps        = @{ value = @((Get-EnvValue 'XSIAM_IPS') -split ',' | Where-Object { $_ }) }
    }
}
$pf = Join-Path $env:TEMP 'esd-core.parameters.json'
$params | ConvertTo-Json -Depth 8 | Set-Content -Path $pf -Encoding UTF8
Write-Host "Deploying $CoreDeployment (mode ${Mode}: $($m.Note)) - 15-25 minutes the first time, 5-15 minutes after..."
try {
    az deployment group create -g $Rg -n $CoreDeployment -f (Join-Path $ScriptsRoot 'infra\main.bicep') -p "@$pf" `
        --query "properties.outputs" -o json | Out-Null
}
finally { Remove-Item $pf -ErrorAction SilentlyContinue }

$o = Get-CoreOutputs
Set-EnvValue 'RESOURCE_GROUP' $Rg 'Resource group (Indonesia Central; the viewing VM lives in Southeast Asia in the same group)'
Set-EnvValue 'EVENTHUBS_NAMESPACE' $o.eventHubsNamespace 'Event Hubs namespace (Standard, local auth disabled)'
Set-EnvValue 'EVENTHUB' 'entra-logs' 'Event hub: 32 partitions, 7-day retention, consumer groups adx and xsiam (reserved)'
Set-EnvValue 'ADX_CLUSTER' $o.adxName 'Azure Data Explorer cluster'
Set-EnvValue 'ADX_URI' $o.adxUri 'Open https://dataexplorer.azure.com and add this cluster'
Set-EnvValue 'ADX_DATABASE' $o.adxDatabase
Set-EnvValue 'NAT_PUBLIC_IP' $o.natPublicIp 'Outbound IP of the generator and canary'
Set-EnvValue 'LOAD_MODE' $Mode 'Current generator load mode'
Write-Host "Done. Mode $Mode is active. ADX: $($o.adxUri)  Hub: $($o.eventHubsNamespace)/entra-logs"
if (-not $canaryAppId) { Write-Host "Canary job not deployed yet - run 20-canary-app.ps1 next." }
