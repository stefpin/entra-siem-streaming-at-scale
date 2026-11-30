# Stepped growth test. A Premium hub
# with 100 partitions (evhns-esd-grow-<suffix>) is fed by its own generator (ca-esd-generator-grow) at flat rates and
# read by the same ADX cluster into its own database (entra_siem_growth). Steps: 22 MB/s (the reference day's busiest burst
# minute) at 1 and 2 PU, 54 MB/s (5x the busiest hour), 108 MB/s (5x burst = 10x the busiest hour); 216 MB/s
# (10x burst) only if everything is stable. Everything it creates is deleted with -Action stop except the database.
#   .\66-growth-test.ps1 -Action hub -ProcessingUnits 1     # namespace, hub (100 partitions, 24 h), roles, error logs
#   .\66-growth-test.ps1 -Action adx                        # + ADX database, tables (setup.kql) and data connection
#   .\66-growth-test.ps1 -Action gen -RateMBps 22 -Replicas 8   # growth generator at a flat rate (MB/s of Entra records)
#   .\66-growth-test.ps1 -Action pu -ProcessingUnits 2      # scale the growth namespace
#   .\66-growth-test.ps1 -Action adxnodes -AdxNodes 20      # scale ADX (ingestion continues)
#   .\66-growth-test.ps1 -Action std-light                  # Standard side to Light without touching ADX
#   .\66-growth-test.ps1 -Action mark -Label S1 -FromWib '2026-11-27 22:20' -ToWib '2026-11-27 22:40'
#   .\66-growth-test.ps1 -Action status | report | stop
param(
    [Parameter(Mandatory = $true)][ValidateSet('hub', 'adx', 'gen', 'pu', 'adxnodes', 'std-light', 'mark', 'status', 'report', 'stop')][string]$Action,
    [double]$RateMBps = 0,
    [int]$Replicas = 8,
    [int]$Threads = 8,
    [int]$ProcessingUnits = 1,
    [int]$AdxNodes = 10,
    [string]$Label = '',
    [string]$FromWib = '',
    [string]$ToWib = '',
    [string]$Note = ''
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\00-variables.ps1"
Set-DemoSubscription
$o = Get-CoreOutputs
$Deployment = 'esd-growth-test'
$GenName = "ca-$Prefix-generator-grow"
$Db = 'entra_siem_growth'
$Dc = 'dc-entra-logs-growth'
$ApiApp = '2024-03-01'; $ApiAdx = '2023-08-15'; $ApiEh = '2024-01-01'
$Arm = 'https://management.azure.com'
$base = "/subscriptions/$SubscriptionId/resourceGroups/$Rg/providers"
$genId = "$base/Microsoft.App/containerApps/$($o.generatorName)"
$growGenId = "$base/Microsoft.App/containerApps/$GenName"
$ns = "evhns-$Prefix-grow-" + ($o.eventHubsNamespace -replace '^.*-', '')
$nsId = "$base/Microsoft.EventHub/namespaces/$ns"
$StepsFile = Join-Path $EvidenceRoot 'growth-steps.csv'
$TestTags = [ordered]@{}; foreach ($k in $Tags.Keys) { $TestTags[$k] = $Tags[$k] }
$TestTags['Purpose'] = 'Entra-EventHub-ADX-demo premium growth test'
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
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { az rest --method get --url ("$Arm$Id" + "?api-version=$Api") -o none 2>$null | Out-Null; $LASTEXITCODE -eq 0 }
    finally { $ErrorActionPreference = $old }
}

function Get-ArmRetry([string]$Id, [string]$Api) {
    for ($i = 0; $i -lt 6; $i++) { try { return (Invoke-Arm GET $Id $Api) } catch { Start-Sleep -Seconds 10 } }
    throw "GET $Id kept failing"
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

function Wait-AppReady([string]$Id, [string]$Label) {
    for ($i = 0; $i -lt 60; $i++) {
        Start-Sleep -Seconds 10
        try { $p = (Invoke-Arm GET $Id $ApiApp).properties } catch { Write-Host '  (transient error while polling, retrying)'; continue }
        if ($p.provisioningState -eq 'Succeeded' -and $p.latestReadyRevisionName -eq $p.latestRevisionName) {
            Write-Host "  $Label running revision $($p.latestRevisionName)"; return
        }
    }
    throw "$Label did not become ready within 10 minutes"
}

function Set-EnvValues($Container, $Values) {
    foreach ($item in $Container.env) { if ($Values.Contains($item.name)) { $item.value = [string]$Values[$item.name]; $Values.Remove($item.name) } }
    $extra = @($Values.Keys | ForEach-Object { [pscustomobject]@{ name = $_; value = [string]$Values[$_] } })
    if ($extra.Count) { $Container.env = @($Container.env) + $extra }
}

function Deploy-Growth([bool]$WithAdx) {
    $params = @{
        '$schema'      = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
        contentVersion = '1.0.0.0'
        parameters     = @{
            location = @{ value = $LocCore }; prefix = @{ value = $Prefix }; tags = @{ value = $TestTags }
            processingUnits = @{ value = $ProcessingUnits }; deployAdx = @{ value = $WithAdx }; tenantDomain = @{ value = $TenantDomain }
            nameTag = @{ value = 'grow' }; partitionCount = @{ value = 100 }; retentionHours = @{ value = 24 }
            databaseName = @{ value = $Db }; dataConnectionName = @{ value = $Dc }
        }
    }
    $pf = Write-JsonFile $params
    Write-Host "Deploying $Deployment (namespace $ns, $ProcessingUnits PU, 100 partitions; ADX database: $WithAdx)..."
    try {
        az deployment group create -g $Rg -n $Deployment -f (Join-Path $ScriptsRoot 'infra\premium-test.bicep') -p "@$pf" --query "properties.outputs" -o json | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Deployment $Deployment failed" }
    }
    finally { Remove-Item $pf -ErrorAction SilentlyContinue }
    $n = Invoke-Arm GET $nsId $ApiEh
    Write-Host ("Growth namespace {0}: {1} PU, {2}" -f $n.name, $n.sku.capacity, $n.properties.status)
}

# Growth generator: the main generator's code, identity and environment, at a flat rate into the growth hub.
function Set-GrowthGenerator([double]$Rate, [int]$Repl, [int]$Thr) {
    $main = Invoke-Arm GET $genId $ApiApp
    $tpl = $main.properties.template
    $c = $tpl.containers[0]
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $values = [ordered]@{
        EH_NAMESPACE = "$ns.servicebus.windows.net"; DAILY_GB = ([math]::Round($Rate * 86.4, 1)).ToString($inv); SHAPE = 'flat'
        REPLICAS = [string]$Repl; LOAD_MODE = ('growth-{0}' -f $Rate.ToString($inv)); THREADS = [string]$Thr; MESSAGE_BYTES = '73000'
        BURST_EVERY_MIN = '0'; BURST_OFFSET_MIN = '20'; BURST_PAUSE_SEC = '180'; BURST_FACTOR = '2.0'
    }
    Set-EnvValues $c $values
    $c.resources = [pscustomobject]@{ cpu = 1.0; memory = '2Gi' }
    $tpl.scale = [pscustomobject]@{ minReplicas = $Repl; maxReplicas = $Repl }
    Write-Host ("Growth generator {0}: {1} MB/s flat ({2} GB/day), {3} replica(s) x 1 vCPU, {4} threads -> {5}" -f $GenName, $Rate, ([math]::Round($Rate * 86.4, 1)), $Repl, $Thr, $ns)
    if (Test-ArmExists $growGenId $ApiApp) {
        Invoke-Arm PATCH $growGenId $ApiApp @{ properties = @{ template = $tpl } } | Out-Null
    }
    else {
        $ids = @{}; foreach ($p in $main.identity.userAssignedIdentities.PSObject.Properties) { $ids[$p.Name] = @{} }
        $body = @{ location = $main.location; tags = $TestTags; identity = @{ type = 'UserAssigned'; userAssignedIdentities = $ids }
            properties = @{ environmentId = $main.properties.environmentId; workloadProfileName = $main.properties.workloadProfileName
                configuration = @{ activeRevisionsMode = 'Single' }; template = $tpl } }
        Invoke-Arm PUT $growGenId $ApiApp $body | Out-Null
    }
    Wait-AppReady $growGenId $GenName
}

function Set-Pu([int]$Pu) {
    $n = Invoke-Arm GET $nsId $ApiEh
    if ($n.sku.capacity -eq $Pu) { Write-Host "Growth namespace already at $Pu PU."; return }
    Write-Host ("Growth namespace {0}: {1} -> {2} PU" -f $ns, $n.sku.capacity, $Pu)
    $t0 = Get-Date
    Invoke-Arm PATCH $nsId $ApiEh @{ sku = @{ name = 'Premium'; tier = 'Premium'; capacity = $Pu } } | Out-Null
    for ($i = 0; $i -lt 120; $i++) {
        Start-Sleep -Seconds 10
        $n = Get-ArmRetry $nsId $ApiEh
        if ($n.properties.provisioningState -eq 'Succeeded' -and $n.sku.capacity -eq $Pu) { Write-Host ("  done after {0:n1} min" -f ((Get-Date) - $t0).TotalMinutes); return }
    }
    throw "Growth namespace did not finish scaling within 20 minutes"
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
        $c = Get-ArmRetry $o.adxId $ApiAdx
        if ($c.properties.state -eq 'Running' -and $c.properties.provisioningState -eq 'Succeeded' -and $c.sku.capacity -eq $Nodes) {
            Write-Host ("  ADX has {0} nodes after {1:n0} min" -f $Nodes, ((Get-Date) - $t0).TotalMinutes); return
        }
        if ($c.properties.provisioningState -eq 'Failed') { throw "ADX scaling failed: $($c.properties | ConvertTo-Json -Compress -Depth 3)" }
    }
    throw "ADX did not finish scaling within 45 minutes"
}

# Standard side to Light with targeted changes (main generator and throughput units); ADX stays as it is.
function Set-StandardLight {
    $m = $LoadModes['light']
    $app = Invoke-Arm GET $genId $ApiApp
    $c = $app.properties.template.containers[0]
    $values = [ordered]@{ DAILY_GB = [string]$m.DailyGb; SHAPE = $m.Shape; REPLICAS = [string]$m.Replicas; LOAD_MODE = 'light'
        THREADS = [string]$m.Threads; MESSAGE_BYTES = [string][int]($m.EventKb * 1000); PROFILE = (Get-TrafficProfile)
        BURST_EVERY_MIN = '0'; BURST_OFFSET_MIN = '20'; BURST_PAUSE_SEC = '180'; BURST_FACTOR = '2.0' }
    Set-EnvValues $c $values
    $c.resources = [pscustomobject]@{ cpu = [double]::Parse($m.Cpu, [Globalization.CultureInfo]::InvariantCulture); memory = $m.Memory }
    $app.properties.template.scale = [pscustomobject]@{ minReplicas = [int]$m.Replicas; maxReplicas = [int]$m.Replicas }
    Write-Host "Main generator $($o.generatorName) -> light"
    Invoke-Arm PATCH $genId $ApiApp @{ properties = @{ template = $app.properties.template } } | Out-Null
    Wait-AppReady $genId $o.generatorName
    Write-Host "Standard hub $($o.eventHubsNamespace) -> 2 TU (auto-inflate to 10)"
    Invoke-Arm PATCH $o.eventHubsNamespaceId $ApiEh @{ sku = @{ name = 'Standard'; tier = 'Standard'; capacity = 2 }
        properties = @{ isAutoInflateEnabled = $true; maximumThroughputUnits = 10 } } | Out-Null
    for ($i = 0; $i -lt 60; $i++) {
        $n = Get-ArmRetry $o.eventHubsNamespaceId $ApiEh
        if ($n.properties.provisioningState -eq 'Succeeded' -and $n.properties.maximumThroughputUnits -eq 10) { Write-Host "  Standard hub at $($n.sku.capacity) TU (max 10)"; return }
        Start-Sleep -Seconds 10
    }
}

function Get-MetricRows([string]$Id, [string[]]$Names, [string]$Agg, [string]$Interval, [string]$Start, [string]$End) {
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $raw = az monitor metrics list --resource $Id --metrics $Names --interval $Interval --aggregation ($Agg -split ' ') --start-time $Start --end-time $End -o json 2>$null }
    finally { $ErrorActionPreference = $old }
    if (-not $raw) { return @() }
    foreach ($v in (($raw -join "`n") | ConvertFrom-Json).value) {
        foreach ($d in ($v.timeseries | ForEach-Object { $_.data })) {
            [pscustomobject]@{ Metric = $v.name.value; Time = [datetime]$d.timeStamp; Total = $d.total; Average = $d.average; Maximum = $d.maximum }
        }
    }
}

function Show-Status {
    $end = (Get-Date).ToUniversalTime(); $e = $end.ToString('yyyy-MM-ddTHH:mm:00Z'); $s = $end.AddMinutes(-6).ToString('yyyy-MM-ddTHH:mm:00Z')
    Write-Host ("== Growth test status {0} WIB ==" -f (Get-Date -Format 'HH:mm'))
    $adx = Get-ArmRetry $o.adxId $ApiAdx
    $u = @(Get-MetricRows $o.adxId @('IngestionUtilization') 'Maximum' 'PT5M' $end.AddMinutes(-15).ToString('yyyy-MM-ddTHH:mm:00Z') $e | ForEach-Object { $_.Maximum })
    Write-Host ("ADX: {0}, {1} nodes, ingestion utilisation (15 min max) {2}%" -f $adx.properties.state, $adx.sku.capacity, $(if ($u.Count) { ($u | Measure-Object -Maximum).Maximum } else { '-' }))
    if (Test-ArmExists $nsId $ApiEh) {
        $n = Get-ArmRetry $nsId $ApiEh
        $m = @(Get-MetricRows $nsId @('IncomingBytes', 'OutgoingBytes', 'ThrottledRequests', 'NamespaceCpuUsage', 'NamespaceMemoryUsage') 'Total Maximum' 'PT1M' $s $e)
        $inb = @($m | Where-Object { $_.Metric -eq 'IncomingBytes' } | Select-Object -SkipLast 1 | ForEach-Object { [double]$_.Total })
        $out = @($m | Where-Object { $_.Metric -eq 'OutgoingBytes' } | Select-Object -SkipLast 1 | ForEach-Object { [double]$_.Total })
        Write-Host ("Growth hub {0}: {1} PU, last 5 min in {2:n1} MB/s, out {3:n1} MB/s, throttled {4}, CPU max {5}%, memory max {6}%" -f $ns, $n.sku.capacity,
            $(if ($inb.Count) { ($inb | Measure-Object -Average).Average / 60e6 } else { 0 }), $(if ($out.Count) { ($out | Measure-Object -Average).Average / 60e6 } else { 0 }),
            (($m | Where-Object { $_.Metric -eq 'ThrottledRequests' } | Measure-Object -Property Total -Sum).Sum),
            (($m | Where-Object { $_.Metric -eq 'NamespaceCpuUsage' } | Measure-Object -Property Maximum -Maximum).Maximum),
            (($m | Where-Object { $_.Metric -eq 'NamespaceMemoryUsage' } | Measure-Object -Property Maximum -Maximum).Maximum))
    }
    else { Write-Host "Growth hub $ns : not found" }
    if (Test-ArmExists $growGenId $ApiApp) {
        $p = (Get-ArmRetry $growGenId $ApiApp).properties
        $envs = @{}; foreach ($x in $p.template.containers[0].env) { $envs[$x.name] = $x.value }
        Write-Host ("Growth generator: {0} replica(s), {1} threads, {2} GB/day ({3}), rev ready {4}" -f $p.template.scale.minReplicas, $envs['THREADS'], $envs['DAILY_GB'], $envs['LOAD_MODE'], ($p.latestRevisionName -eq $p.latestReadyRevisionName))
        try {
            $l = @(Invoke-KqlDb 'GeneratorLedger | where WindowEnd > ago(5m) | summarize MBps = round(sum(Bytes) / 1e6 / 300, 2), Generators = dcount(GeneratorId), Retries = sum(Retries), Errors = sum(Errors)' $Db)[0]
            $d = @(Invoke-KqlDb 'SynthEvents | where EnqueuedTime between (ago(8m) .. ago(2m)) | extend D = (ingestion_time() - EnqueuedTime) / 1s | summarize Records = count(), P95 = round(percentile(D, 95), 1), Lag = round((now() - max(EnqueuedTime)) / 1s)' $Db)[0]
            Write-Host ("  ledger last 5 min: {0} MB/s sent by {1} generator(s), retries {2}, errors {3}; ADX Event Hubs -> searchable p95 {4} s ({5} records)" -f $l.MBps, $l.Generators, $l.Retries, $l.Errors, $d.P95, $d.Records)
        }
        catch { Write-Host "  ADX query failed: $($_.Exception.Message)" }
    }
    else { Write-Host "Growth generator: not found" }
}

function Add-Step {
    if (-not ($Label -and $FromWib -and $ToWib)) { throw '-Label, -FromWib and -ToWib are required' }
    $n = Get-ArmRetry $nsId $ApiEh; $adx = Get-ArmRetry $o.adxId $ApiAdx
    $p = (Get-ArmRetry $growGenId $ApiApp).properties
    $envs = @{}; foreach ($x in $p.template.containers[0].env) { $envs[$x.name] = $x.value }
    $row = [pscustomobject]@{ Label = $Label; FromWib = $FromWib; ToWib = $ToWib; TargetMBps = [math]::Round([double]::Parse($envs['DAILY_GB'], [Globalization.CultureInfo]::InvariantCulture) / 86.4, 1)
        ProcessingUnits = $n.sku.capacity; Replicas = $p.template.scale.minReplicas; Threads = $envs['THREADS']; AdxNodes = $adx.sku.capacity; Note = $Note }
    $row | Export-Csv -Path $StepsFile -NoTypeInformation -Encoding UTF8 -Append
    Write-Host ("Step {0} recorded: {1} -> {2} WIB, target {3} MB/s, {4} PU, {5} replicas, ADX {6} nodes" -f $row.Label, $row.FromWib, $row.ToWib, $row.TargetMBps, $row.ProcessingUnits, $row.Replicas, $row.AdxNodes)
}

function New-Report {
    if (-not (Test-Path $StepsFile)) { throw "No steps recorded ($StepsFile)" }
    $steps = @(Import-Csv $StepsFile)
    $dir = Join-Path $EvidenceRoot ("{0:yyyyMMdd-HHmm}-growth" -f (Get-Date)); New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Copy-Item $StepsFile (Join-Path $dir 'steps.csv')
    $cid = az resource show --ids $o.logAnalyticsId --query properties.customerId -o tsv
    $rows = foreach ($st in $steps) {
        $s = ConvertFrom-Wib $st.FromWib; $e = ConvertFrom-Wib $st.ToWib
        $sK = $s.ToString('yyyy-MM-ddTHH:mm:ssZ'); $eK = $e.ToString('yyyy-MM-ddTHH:mm:ssZ')
        $m = @(Get-MetricRows $nsId @('IncomingBytes', 'OutgoingBytes', 'IncomingMessages', 'ThrottledRequests', 'ServerErrors', 'UserErrors') 'Total' 'PT1M' $sK $eK)
        $m | Export-Csv -Path (Join-Path $dir ("eventhubs_1min_{0}.csv" -f $st.Label)) -NoTypeInformation -Encoding UTF8
        $pm = @(Get-MetricRows $nsId @('NamespaceCpuUsage', 'NamespaceMemoryUsage') 'Maximum Average' 'PT1M' $sK $eK)
        $pm | Export-Csv -Path (Join-Path $dir ("premium_cpu_memory_1min_{0}.csv" -f $st.Label)) -NoTypeInformation -Encoding UTF8
        $au = @(Get-MetricRows $o.adxId @('IngestionUtilization') 'Maximum' 'PT5M' $sK $eK | ForEach-Object { $_.Maximum })
        $in = @($m | Where-Object Metric -eq 'IncomingBytes' | ForEach-Object { [double]$_.Total })
        $outb = @($m | Where-Object Metric -eq 'OutgoingBytes' | ForEach-Object { [double]$_.Total })
        $laq = "union isfuzzy=true AZMSDiagnosticErrorLogs, (datatable(TimeGenerated: datetime, ActivityName: string, OperationResult: string, ErrorCount: int, NamespaceName: string, ErrorMessage: string)[]) | where TimeGenerated between (datetime($sK) .. datetime($eK)) and NamespaceName =~ '$ns' | summarize Errors = sum(ErrorCount) by OperationResult, ActivityName, Code = extract('error code : (500[0-9][0-9])', 1, ErrorMessage)"
        $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try { $errs = @(az monitor log-analytics query -w $cid --analytics-query $laq --timespan "$sK/$eK" -o json 2>$null | ConvertFrom-Json | ForEach-Object { $_ }) } finally { $ErrorActionPreference = $old }
        $pipe = @(Invoke-KqlDb "SynthEvents | where EnqueuedTime between (datetime($sK) .. datetime($eK)) | extend D = (ingestion_time() - EnqueuedTime) / 1s | summarize P95 = percentile(D, 95), Mx = max(D) by bin(EnqueuedTime, 1m) | summarize Minutes = count(), MedianMinuteP95 = round(percentile(P95, 50), 1), WorstMinuteP95 = round(max(P95), 1), Slowest = round(max(Mx), 1)" $Db)[0]
        $comp = @(Invoke-KqlDb "Completeness(datetime($sK), datetime($eK)) | summarize Expected = sum(Expected), Missing = sum(Missing), Duplicates = sum(Duplicates), Retries = sum(Retries), Errors = sum(Errors)" $Db)[0]
        [pscustomobject]@{
            Step = $st.Label; FromWib = $st.FromWib; ToWib = $st.ToWib; TargetMBps = $st.TargetMBps; PU = $st.ProcessingUnits; Replicas = $st.Replicas; AdxNodes = $st.AdxNodes
            InAvgMBps = [math]::Round((($in | Measure-Object -Average).Average) / 60e6, 1); InMaxMBps = [math]::Round((($in | Measure-Object -Maximum).Maximum) / 60e6, 1)
            OutAvgMBps = [math]::Round((($outb | Measure-Object -Average).Average) / 60e6, 1)
            Throttled = [long](($m | Where-Object Metric -eq 'ThrottledRequests' | Measure-Object -Property Total -Sum).Sum)
            ServerErrors = [long](($m | Where-Object Metric -eq 'ServerErrors' | Measure-Object -Property Total -Sum).Sum)
            UserErrors = [long](($m | Where-Object Metric -eq 'UserErrors' | Measure-Object -Property Total -Sum).Sum)
            ErrorLog = (($errs | ForEach-Object { '{0} {1} {2} x{3}' -f $_.OperationResult, $_.ActivityName, $_.Code, $_.Errors }) -join '; ')
            CpuMaxPct = (($pm | Where-Object Metric -eq 'NamespaceCpuUsage' | Measure-Object -Property Maximum -Maximum).Maximum)
            CpuAvgPct = [math]::Round((($pm | Where-Object Metric -eq 'NamespaceCpuUsage' | Measure-Object -Property Average -Average).Average), 1)
            MemMaxPct = (($pm | Where-Object Metric -eq 'NamespaceMemoryUsage' | Measure-Object -Property Maximum -Maximum).Maximum)
            AdxUtilMaxPct = $(if ($au.Count) { ($au | Measure-Object -Maximum).Maximum } else { $null })
            PipelineMedianP95s = $pipe.MedianMinuteP95; PipelineWorstP95s = $pipe.WorstMinuteP95; SlowestRecordS = $pipe.Slowest
            Records = $comp.Expected; Missing = $comp.Missing; Duplicates = $comp.Duplicates; GenRetries = $comp.Retries; GenErrors = $comp.Errors; Note = $st.Note
        }
    }
    $rows | Export-Csv -Path (Join-Path $dir 'steps_report.csv') -NoTypeInformation -Encoding UTF8
    $lines = @("Entra-to-SIEM streaming demo - Premium growth test (stepped), hub $ns (100 partitions), ADX database $Db", '')
    foreach ($r in $rows) {
        $lines += ("{0} {1}-{2} WIB | target {3} MB/s on {4} PU ({5} generator replicas, ADX {6} nodes)" -f $r.Step, $r.FromWib.Substring(11), $r.ToWib.Substring(11), $r.TargetMBps, $r.PU, $r.Replicas, $r.AdxNodes)
        $lines += ("   in {0} MB/s avg (busiest minute {1}), out {2} MB/s | throttled {3}, server errors {4}, user errors {5}{6}" -f $r.InAvgMBps, $r.InMaxMBps, $r.OutAvgMBps, $r.Throttled, $r.ServerErrors, $r.UserErrors, $(if ($r.ErrorLog) { " ($($r.ErrorLog))" } else { '' }))
        $lines += ("   Premium CPU max {0}% (avg {1}%), memory max {2}% | ADX utilisation max {3}%" -f $r.CpuMaxPct, $r.CpuAvgPct, $r.MemMaxPct, $r.AdxUtilMaxPct)
        $lines += ("   records {0:n0}, missing {1}, duplicates {2}; Event Hubs -> searchable p95 median {3} s, worst minute {4} s; generator retries {5}, errors {6}" -f $r.Records, $r.Missing, $r.Duplicates, $r.PipelineMedianP95s, $r.PipelineWorstP95s, $r.GenRetries, $r.GenErrors)
        if ($r.Note) { $lines += "   note: $($r.Note)" }
    }
    $lines | Set-Content -Path (Join-Path $dir 'summary.txt') -Encoding UTF8
    $lines | ForEach-Object { Write-Host $_ }
    Write-Host "Report written to $dir"
}

switch ($Action) {
    'hub' { Deploy-Growth $false }
    'adx' { Deploy-Growth $true }
    'gen' { if ($RateMBps -le 0) { throw '-RateMBps is required' }; Set-GrowthGenerator $RateMBps $Replicas $Threads }
    'pu' { Set-Pu $ProcessingUnits }
    'adxnodes' { Set-AdxNodes $AdxNodes }
    'std-light' { Set-StandardLight }
    'mark' { Add-Step }
    'status' { Show-Status }
    'report' { New-Report }
    'stop' {
        if (Test-ArmExists $growGenId $ApiApp) { Write-Host "Deleting $GenName"; az containerapp delete -g $Rg -n $GenName --yes -o none }
        $dcId = "$($o.adxId)/databases/$Db/dataConnections/$Dc"
        if (Test-ArmExists $dcId $ApiAdx) { Write-Host "Deleting data connection $Dc"; Invoke-Arm DELETE $dcId $ApiAdx | Out-Null }
        if (Test-ArmExists $nsId $ApiEh) { Write-Host "Deleting $ns"; az eventhubs namespace delete -g $Rg -n $ns -o none }
        Write-Host ("Growth namespace present: {0}; growth generator present: {1}. The ADX database {2} is kept." -f (Test-ArmExists $nsId $ApiEh), (Test-ArmExists $growGenId $ApiApp), $Db)
    }
}
