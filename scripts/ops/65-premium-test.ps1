# Side-by-side test: an Event Hubs Premium namespace next to the Standard hub, carrying the same load
# at the same moment, read by the same ADX cluster into its own database (entra_siem_premium).
# Everything it creates is deleted with -Action stop, except the
# ADX database, which costs nothing extra and keeps the results queryable.
#   .\65-premium-test.ps1 -Action hub              # Premium namespace (4 PU), hub, consumer group, network rules, roles, error logs
#   .\65-premium-test.ps1 -Action adx              # + ADX database, its tables (setup.kql) and the data connection
#   .\65-premium-test.ps1 -Action gen -Mode light  # second generator (ca-esd-generator-prem) at a load mode, for the smoke test
#   .\65-premium-test.ps1 -Action capacity         # ADX 10 nodes, Standard 32/40 TU, Premium 4 PU (no load change)
#   .\65-premium-test.ps1 -Action load             # both generators at real with the same settings
#   .\65-premium-test.ps1 -Action start            # capacity, then load
#   .\65-premium-test.ps1 -Action status           # read-only view of both hubs, ADX and both generators
#   .\65-premium-test.ps1 -Action check -Minutes 15  # read-only completeness of both databases over the last minutes
#   .\65-premium-test.ps1 -Action stop             # delete the second generator, the data connection and the Premium namespace
param(
    [Parameter(Mandatory = $true)][ValidateSet('hub', 'adx', 'gen', 'capacity', 'load', 'start', 'status', 'check', 'stop')][string]$Action,
    [string]$Mode = 'light',
    [int]$ProcessingUnits = 4,
    [int]$AdxNodes = 10,
    [int]$Minutes = 15
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\00-variables.ps1"
Set-DemoSubscription
$o = Get-CoreOutputs
$PremDeployment = 'esd-premium-test'
$Gen2 = "ca-$Prefix-generator-prem"
$PremDb = 'entra_siem_premium'
$PremDc = 'dc-entra-logs-premium'
$ApiApp = '2024-03-01'; $ApiAdx = '2023-08-15'; $ApiEh = '2024-01-01'
$Arm = 'https://management.azure.com'
$base = "/subscriptions/$SubscriptionId/resourceGroups/$Rg/providers"
$genId = "$base/Microsoft.App/containerApps/$($o.generatorName)"
$gen2Id = "$base/Microsoft.App/containerApps/$Gen2"
$premNs = "evhns-$Prefix-prem-" + ($o.eventHubsNamespace -replace '^.*-', '')
$premNsId = "$base/Microsoft.EventHub/namespaces/$premNs"
$TestTags = [ordered]@{}; foreach ($k in $Tags.Keys) { $TestTags[$k] = $Tags[$k] }
$TestTags['Purpose'] = 'Entra-EventHub-ADX-demo premium side-by-side test'
$TestTags['DeleteAfter'] = (Get-Date).AddDays(2).ToString('yyyy-MM-dd')

function Write-JsonFile($Object) {
    $f = Join-Path $env:TEMP ("esd-{0}.json" -f [guid]::NewGuid())
    [IO.File]::WriteAllText($f, ($Object | ConvertTo-Json -Depth 40), (New-Object Text.UTF8Encoding($false)))
    $f
}

function Invoke-Arm([string]$Method, [string]$Id, [string]$Api, $Body = $null) {
    $url = "$Arm$Id" + "?api-version=$Api"
    if ($null -ne $Body) {
        $f = Write-JsonFile $Body
        try { $r = az rest --method $Method --url $url --body "@$f" --headers 'Content-Type=application/json' -o json }
        finally { Remove-Item $f -ErrorAction SilentlyContinue }
    }
    else { $r = az rest --method $Method --url $url -o json }
    if ($LASTEXITCODE -ne 0) { throw "$Method $Id failed" }
    if ($r) { ($r -join "`n") | ConvertFrom-Json }
}

function Test-ArmExists([string]$Id, [string]$Api) {
    # Windows PowerShell turns redirected stderr of a native command into an error; a 404 here is an expected answer.
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { az rest --method get --url ("$Arm$Id" + "?api-version=$Api") -o none 2>$null | Out-Null; $LASTEXITCODE -eq 0 }
    finally { $ErrorActionPreference = $old }
}

function Invoke-KqlDb([string]$Query, [string]$Database) {
    $tok = az account get-access-token --resource 'https://kusto.kusto.windows.net' --query accessToken -o tsv
    $body = @{ db = $Database; csl = $Query } | ConvertTo-Json -Depth 3
    $r = Invoke-RestMethod -Method Post -Uri "$($o.adxUri)/v1/rest/query" -Headers @{ Authorization = "Bearer $tok" } `
        -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body))
    $t = $r.Tables[0]
    $cols = @($t.Columns | ForEach-Object { $_.ColumnName })
    foreach ($row in $t.Rows) {
        $x = [ordered]@{}
        for ($i = 0; $i -lt $cols.Count; $i++) { $x[$cols[$i]] = $row[$i] }
        [pscustomobject]$x
    }
}

function Deploy-Premium([bool]$WithAdx) {
    $params = @{
        '$schema'      = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
        contentVersion = '1.0.0.0'
        parameters     = @{
            location        = @{ value = $LocCore }
            prefix          = @{ value = $Prefix }
            tags            = @{ value = $TestTags }
            processingUnits = @{ value = $ProcessingUnits }
            deployAdx       = @{ value = $WithAdx }
            tenantDomain    = @{ value = $TenantDomain }
        }
    }
    $pf = Write-JsonFile $params
    Write-Host "Deploying $PremDeployment (Premium $ProcessingUnits PU, ADX database: $WithAdx)..."
    try {
        az deployment group create -g $Rg -n $PremDeployment -f (Join-Path $ScriptsRoot 'infra\premium-test.bicep') -p "@$pf" `
            --query "properties.outputs" -o json | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Deployment $PremDeployment failed" }
    }
    finally { Remove-Item $pf -ErrorAction SilentlyContinue }
    $ns = Invoke-Arm GET $premNsId $ApiEh
    Write-Host ("Premium namespace {0}: {1} PU, {2}" -f $ns.name, $ns.sku.capacity, $ns.properties.status)
}

# The generator settings of a load mode, exactly as the Demo Control Center sets them (demo_backend.py _set_generator).
function Set-ModeOnTemplate($Template, [string]$ModeName, [string]$EhFqdn = '') {
    $ModeName = Resolve-LoadMode $ModeName
    $m = $LoadModes[$ModeName]; $b = $m.Burst
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $values = [ordered]@{
        DAILY_GB = [string]$m.DailyGb; SHAPE = $m.Shape; REPLICAS = [string]$m.Replicas; LOAD_MODE = $ModeName
        THREADS = [string]$m.Threads; MESSAGE_BYTES = [string][int]($m.EventKb * 1000); PROFILE = (Get-TrafficProfile)
        BURST_EVERY_MIN = $(if ($b) { [string]$b.everyMin } else { '0' }); BURST_OFFSET_MIN = $(if ($b) { [string]$b.offsetMin } else { '20' })
        BURST_PAUSE_SEC = $(if ($b) { [string]$b.pauseSec } else { '180' })
        BURST_FACTOR = $(if ($b) { ([double]$b.factor).ToString('0.0##', $inv) } else { '2.0' })
    }
    if ($EhFqdn) { $values['EH_NAMESPACE'] = $EhFqdn }
    $burstNote = $values['BURST_EVERY_MIN']
    $c = $Template.containers[0]
    foreach ($item in $c.env) { if ($values.Contains($item.name)) { $item.value = $values[$item.name]; $values.Remove($item.name) } }
    $extra = @($values.Keys | ForEach-Object { [pscustomobject]@{ name = $_; value = $values[$_] } })
    if ($extra.Count) { $c.env = @($c.env) + $extra }
    $c.resources = [pscustomobject]@{ cpu = [double]::Parse($m.Cpu, $inv); memory = $m.Memory }
    $Template.scale = [pscustomobject]@{ minReplicas = [int]$m.Replicas; maxReplicas = [int]$m.Replicas }
    Write-Host ("  {0}: {1} GB/day, {2} replica(s) x {3} vCPU, {4} threads, bursts every {5} min (0 = none)" -f $ModeName, $m.DailyGb, $m.Replicas, $m.Cpu, $m.Threads, $burstNote)
    $Template
}

function Wait-AppReady([string]$Id, [string]$Label) {
    for ($i = 0; $i -lt 60; $i++) {
        Start-Sleep -Seconds 10
        try { $p = (Invoke-Arm GET $Id $ApiApp).properties } catch { Write-Host "  (transient error while polling, retrying)"; continue }
        if ($p.provisioningState -eq 'Succeeded' -and $p.latestReadyRevisionName -eq $p.latestRevisionName) {
            Write-Host "  $Label running revision $($p.latestRevisionName)"; return
        }
    }
    throw "$Label did not become ready within 10 minutes"
}

# Second generator: a copy of the main generator (same code, identity, environment and settings) that sends to the Premium hub.
function Set-SecondGenerator([string]$ModeName) {
    $main = Invoke-Arm GET $genId $ApiApp
    $tpl = Set-ModeOnTemplate $main.properties.template $ModeName "$premNs.servicebus.windows.net"
    $ids = @{}; foreach ($p in $main.identity.userAssignedIdentities.PSObject.Properties) { $ids[$p.Name] = @{} }
    $body = @{
        location   = $main.location
        tags       = $TestTags
        identity   = @{ type = 'UserAssigned'; userAssignedIdentities = $ids }
        properties = @{
            environmentId       = $main.properties.environmentId
            workloadProfileName = $main.properties.workloadProfileName
            configuration       = @{ activeRevisionsMode = 'Single' }
            template            = $tpl
        }
    }
    Write-Host "Second generator $Gen2 -> $premNs ($ModeName)"
    Invoke-Arm PUT $gen2Id $ApiApp $body | Out-Null
    Wait-AppReady $gen2Id $Gen2
}

function Set-MainGenerator([string]$ModeName) {
    $app = Invoke-Arm GET $genId $ApiApp
    $tpl = Set-ModeOnTemplate $app.properties.template $ModeName
    Write-Host "Main generator $($o.generatorName) -> $($o.eventHubsNamespace) ($ModeName)"
    Invoke-Arm PATCH $genId $ApiApp @{ properties = @{ template = $tpl } } | Out-Null
    Wait-AppReady $genId $o.generatorName
}

function Set-AdxNodes([int]$Nodes) {
    $c = Invoke-Arm GET $o.adxId $ApiAdx
    if ($c.properties.state -ne 'Running') { throw "ADX is $($c.properties.state); it must be Running" }
    if ($c.sku.capacity -eq $Nodes) { Write-Host "ADX already has $Nodes nodes."; return }
    Write-Host "ADX: $($c.sku.capacity) -> $Nodes nodes (10-20 minutes; ingestion continues)"
    Invoke-Arm PATCH $o.adxId $ApiAdx @{ sku = @{ name = $c.sku.name; tier = $c.sku.tier; capacity = $Nodes } } | Out-Null
    $t0 = Get-Date
    while (((Get-Date) - $t0).TotalMinutes -lt 45) {
        Start-Sleep -Seconds 30
        $c = Invoke-Arm GET $o.adxId $ApiAdx
        if ($c.properties.state -eq 'Running' -and $c.properties.provisioningState -eq 'Succeeded' -and $c.sku.capacity -eq $Nodes) {
            Write-Host ("  ADX has {0} nodes after {1:n0} min" -f $Nodes, ((Get-Date) - $t0).TotalMinutes); return
        }
    }
    throw "ADX did not finish scaling within 45 minutes"
}

function Set-StandardTu([int]$Tu, [int]$MaxTu) {
    Write-Host "Standard hub $($o.eventHubsNamespace): $Tu TU (auto-inflate to $MaxTu)"
    Invoke-Arm PATCH $o.eventHubsNamespaceId $ApiEh @{ sku = @{ name = 'Standard'; tier = 'Standard'; capacity = $Tu }
        properties = @{ isAutoInflateEnabled = $true; maximumThroughputUnits = $MaxTu } } | Out-Null
    for ($i = 0; $i -lt 60; $i++) {
        $ns = Invoke-Arm GET $o.eventHubsNamespaceId $ApiEh
        if ($ns.properties.provisioningState -eq 'Succeeded' -and $ns.sku.capacity -eq $Tu -and $ns.properties.maximumThroughputUnits -eq $MaxTu) { Write-Host '  done'; return }
        Start-Sleep -Seconds 10
    }
    throw "Event Hubs did not finish updating within 10 minutes"
}

function Set-PremiumPu([int]$Pu) {
    $ns = Invoke-Arm GET $premNsId $ApiEh
    if ($ns.sku.capacity -eq $Pu) { Write-Host "Premium namespace already at $Pu PU."; return }
    Write-Host "Premium namespace $premNs : $($ns.sku.capacity) -> $Pu PU"
    Invoke-Arm PATCH $premNsId $ApiEh @{ sku = @{ name = 'Premium'; tier = 'Premium'; capacity = $Pu } } | Out-Null
    for ($i = 0; $i -lt 90; $i++) {
        Start-Sleep -Seconds 10
        $ns = Invoke-Arm GET $premNsId $ApiEh
        if ($ns.properties.provisioningState -eq 'Succeeded' -and $ns.sku.capacity -eq $Pu) { Write-Host '  done'; return }
    }
    throw "Premium namespace did not finish scaling within 15 minutes"
}

function Get-Metric([string]$Id, [string]$Name, [string]$Agg, [int]$Mins) {
    $end = (Get-Date).ToUniversalTime(); $st = $end.AddMinutes(-$Mins)
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $raw = az monitor metrics list --resource $Id --metrics $Name --interval PT1M --aggregation $Agg `
            --start-time $st.ToString('yyyy-MM-ddTHH:mm:ssZ') --end-time $end.ToString('yyyy-MM-ddTHH:mm:ssZ') -o json 2>$null
    }
    finally { $ErrorActionPreference = $old }
    if (-not $raw) { return @() }
    @(($raw -join "`n") | ConvertFrom-Json).value | ForEach-Object { $_.timeseries } | ForEach-Object { $_.data }
}

function Show-Status {
    $now = Get-Date -Format 'yyyy-MM-dd HH:mm'
    Write-Host "== Status $now WIB =="
    $adx = Invoke-Arm GET $o.adxId $ApiAdx
    $util = @(Get-Metric $o.adxId 'IngestionUtilization' 'Maximum' 30 | ForEach-Object { $_.maximum } | Where-Object { $_ -ne $null })
    Write-Host ("ADX {0}: {1}, {2} nodes, ingestion utilisation max (30 min) {3}%" -f $adx.name, $adx.properties.state, $adx.sku.capacity, $(if ($util.Count) { [math]::Round(($util | Measure-Object -Maximum).Maximum, 1) } else { '-' }))
    foreach ($pair in @(@($o.eventHubsNamespaceId, 'Standard'), @($premNsId, 'Premium'))) {
        if (-not (Test-ArmExists $pair[0] $ApiEh)) { Write-Host "$($pair[1]) hub: not found"; continue }
        $ns = Invoke-Arm GET $pair[0] $ApiEh
        $in = @(Get-Metric $pair[0] 'IncomingBytes' 'Total' 16 | Select-Object -SkipLast 1 | ForEach-Object { [double]$_.total })
        $thr = @(Get-Metric $pair[0] 'ThrottledRequests' 'Total' 60 | ForEach-Object { [double]$_.total })
        $line = "{0} hub {1}: {2} {3}, in last 15 min {4:n2} MB/s avg, busiest minute {5:n2} MB/s, throttled (60 min) {6}" -f $pair[1], $ns.name, $ns.sku.capacity,
            $(if ($pair[1] -eq 'Premium') { 'PU' } else { "TU (max $($ns.properties.maximumThroughputUnits))" }),
            $(if ($in.Count) { ($in | Measure-Object -Average).Average / 60e6 } else { 0 }), $(if ($in.Count) { ($in | Measure-Object -Maximum).Maximum / 60e6 } else { 0 }),
            ($thr | Measure-Object -Sum).Sum
        Write-Host $line
        if ($pair[1] -eq 'Premium') {
            $cpu = @(Get-Metric $pair[0] 'NamespaceCpuUsage' 'Maximum' 60 | ForEach-Object { $_.maximum } | Where-Object { $_ -ne $null })
            $mem = @(Get-Metric $pair[0] 'NamespaceMemoryUsage' 'Maximum' 60 | ForEach-Object { $_.maximum } | Where-Object { $_ -ne $null })
            Write-Host ("  Premium CPU max (60 min) {0}%, memory max {1}%" -f $(if ($cpu.Count) { [math]::Round(($cpu | Measure-Object -Maximum).Maximum, 1) } else { '-' }), $(if ($mem.Count) { [math]::Round(($mem | Measure-Object -Maximum).Maximum, 1) } else { '-' }))
        }
    }
    foreach ($pair in @(@($genId, $o.generatorName, $o.adxDatabase), @($gen2Id, $Gen2, $PremDb))) {
        if (-not (Test-ArmExists $pair[0] $ApiApp)) { Write-Host "Generator $($pair[1]): not found"; continue }
        $p = (Invoke-Arm GET $pair[0] $ApiApp).properties
        $envs = @{}; foreach ($e in $p.template.containers[0].env) { $envs[$e.name] = $e.value }
        Write-Host ("Generator {0}: mode {1}, {2} replica(s), rev {3} ready {4}, sends to {5}" -f $pair[1], $envs['LOAD_MODE'], $p.template.scale.minReplicas, $p.latestRevisionName, ($p.latestRevisionName -eq $p.latestReadyRevisionName), $envs['EH_NAMESPACE'])
        try {
            $l = @(Invoke-KqlDb 'GeneratorLedger | where WindowEnd > ago(5m) | summarize MBps = round(sum(Bytes) / 1e6 / 300, 2), Target = round(avg(TargetMBps) * dcount(GeneratorId), 2), Generators = dcount(GeneratorId), Retries = sum(Retries), Errors = sum(Errors)' $pair[2])[0]
            Write-Host ("  ledger last 5 min ({0}): {1} MB/s sent, {2} generator(s), retries {3}, errors {4}" -f $pair[2], $l.MBps, $l.Generators, $l.Retries, $l.Errors)
        }
        catch { Write-Host "  ledger query failed: $($_.Exception.Message)" }
    }
}

function Show-Check([int]$Mins) {
    $to = (Get-Date).ToUniversalTime().AddMinutes(-5); $from = $to.AddMinutes(-$Mins)
    $f = $from.ToString('yyyy-MM-ddTHH:mm:ssZ'); $t = $to.ToString('yyyy-MM-ddTHH:mm:ssZ')
    foreach ($db in @($o.adxDatabase, $PremDb)) {
        $rows = @(Invoke-KqlDb "Completeness(datetime($f), datetime($t))" $db)
        $miss = ($rows | Measure-Object -Property Missing -Sum).Sum; $exp = ($rows | Measure-Object -Property Expected -Sum).Sum
        $dly = @(Invoke-KqlDb "SynthEvents | where EnqueuedTime between (datetime($f) .. datetime($t)) | extend D = (ingestion_time() - EnqueuedTime) / 1s | summarize Records = count(), P95 = round(percentile(D, 95), 1)" $db)[0]
        Write-Host ("{0}: {1} generator(s), {2} records expected, missing {3}; Event Hubs -> searchable p95 {4} s ({5} records)" -f $db, $rows.Count, $exp, $miss, $dly.P95, $dly.Records)
    }
}

switch ($Action) {
    'hub' { Deploy-Premium $false }
    'adx' { Deploy-Premium $true }
    'gen' { Set-SecondGenerator $Mode }
    'capacity' {
        # More capacity first (the same order as the Demo Control Center), the load afterwards with -Action load.
        Set-AdxNodes $AdxNodes
        Set-StandardTu 32 40
        Set-PremiumPu $ProcessingUnits
    }
    'load' {
        Set-MainGenerator 'real'
        Set-SecondGenerator 'real'
        Show-Status
    }
    'start' {
        Set-AdxNodes $AdxNodes
        Set-StandardTu 32 40
        Set-PremiumPu $ProcessingUnits
        Set-MainGenerator 'real'
        Set-SecondGenerator 'real'
        Show-Status
    }
    'status' { Show-Status }
    'check' { Show-Check $Minutes }
    'stop' {
        if (Test-ArmExists $gen2Id $ApiApp) { Write-Host "Deleting $Gen2"; az containerapp delete -g $Rg -n $Gen2 --yes -o none }
        $dcId = "$($o.adxId)/databases/$PremDb/dataConnections/$PremDc"
        if (Test-ArmExists $dcId $ApiAdx) { Write-Host "Deleting data connection $PremDc"; Invoke-Arm DELETE $dcId $ApiAdx | Out-Null }
        if (Test-ArmExists $premNsId $ApiEh) { Write-Host "Deleting $premNs"; az eventhubs namespace delete -g $Rg -n $premNs -o none }
        Write-Host ("Premium namespace present: {0}; second generator present: {1}. The ADX database {2} is kept (no extra cost)." -f (Test-ArmExists $premNsId $ApiEh), (Test-ArmExists $gen2Id $ApiApp), $PremDb)
    }
}
