# Collects the evidence for one test window into evidence\<timestamp>\ : KQL results, Azure Monitor metrics of Event
# Hubs and ADX (hourly and per minute), and summary.txt with the pass marks. Run it at least 15 minutes after the
# window ends. The Demo Control Center's Evidence button produces the same files.
#   .\60-evidence.ps1 -StartWib '2026-11-30 18:00' -EndWib '2026-12-01 18:00'
# Optional: leave the outage test out of the delay figures (volume and completeness still cover the whole window):
#   ... -ExcludeFromWib '2026-12-01 14:00' -ExcludeToWib '2026-12-01 15:30'
# Another hub and database (the Premium side-by-side test, 65-premium-test.ps1); the folder name gets -<Label>:
#   ... -NamespaceId <resource ID of the namespace> -Database entra_siem_premium -Label dual-premium
param(
    [Parameter(Mandatory = $true)][string]$StartWib,
    [Parameter(Mandatory = $true)][string]$EndWib,
    [string]$ExcludeFromWib = '',
    [string]$ExcludeToWib = '',
    [double]$TargetGb = 413,       # the reference day; every meter must reach it in a 24-hour window
    [int]$ThroughputUnits = 0,     # units the hub had during the window; 0 = read the current value (collect before switching back)
    [string]$NamespaceId = '',     # Event Hubs namespace to report on; default = the core (Standard) hub
    [string]$Database = '',        # ADX database that reads it; default = the core database
    [string]$Label = ''            # appended to the evidence folder name
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\00-variables.ps1"
Set-DemoSubscription
$o = Get-CoreOutputs
$nsId = if ($NamespaceId) { $NamespaceId } else { $o.eventHubsNamespaceId }
$db = if ($Database) { $Database } else { $o.adxDatabase }
$nsInfo = az resource show --ids $nsId --query "{name:name,tier:sku.tier,capacity:sku.capacity}" -o json | ConvertFrom-Json
$isPremium = $nsInfo.tier -eq 'Premium'
$s = ConvertFrom-Wib $StartWib; $e = ConvertFrom-Wib $EndWib
$sK = $s.ToString('yyyy-MM-ddTHH:mm:ssZ'); $eK = $e.ToString('yyyy-MM-ddTHH:mm:ssZ')
if ((Get-Date).ToUniversalTime() -lt $e.AddMinutes(15)) {
    Write-Warning 'The window ended less than 15 minutes ago. Late records may still be arriving, so completeness can look worse than it is.'
}
$excl = ''; $exclNote = ''
if ($ExcludeFromWib -and $ExcludeToWib) {
    $xK = (ConvertFrom-Wib $ExcludeFromWib).ToString('yyyy-MM-ddTHH:mm:ssZ'); $yK = (ConvertFrom-Wib $ExcludeToWib).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $excl = "| where not(EventTime between (datetime($xK) .. datetime($yK))) "
    $exclNote = "Delay figures leave out $ExcludeFromWib to $ExcludeToWib WIB (outage test)."
}
$dir = Join-Path $EvidenceRoot (("{0:yyyyMMdd-HHmm}" -f (Get-Date)) + $(if ($Label) { "-$Label" } else { '' }))
New-Item -ItemType Directory -Force -Path $dir | Out-Null

$queries = [ordered]@{
    'volume_by_hour'  = "union (SynthEvents | where EventTime between (datetime($sK) .. datetime($eK)) | project EventTime, RecordBytes), (EntraEvents | where EventTime between (datetime($sK) .. datetime($eK)) | project EventTime, RecordBytes) | summarize GB = sum(RecordBytes) / 1e9 by HourWib = bin(EventTime + 7h, 1h) | extend MBps = GB * 1000 / 3600 | order by HourWib asc"
    'completeness'    = "Completeness(datetime($sK), datetime($eK))"
    'latency_real'    = "EntraEvents | where EventTime between (datetime($sK) .. datetime($eK)) $excl| where Identity in~ (DemoUpns()) or AppDisplayName =~ 'esd-latency-canary' | extend Searchable = ingestion_time() | extend EntraToHub = (EnqueuedTime - EventTime) / 1s, HubToAdx = (Searchable - EnqueuedTime) / 1s, Total = (Searchable - EventTime) / 1s | summarize Events = count(), p50 = percentile(Total, 50), p95 = percentile(Total, 95), p99 = percentile(Total, 99), Max = max(Total), EntraToHub_p95 = percentile(EntraToHub, 95), HubToAdx_p95 = percentile(HubToAdx, 95) by Category"
    'latency_buckets' = "LatencyByCategory(datetime($sK), datetime($eK))"
    'latency_synth'   = "SynthEvents | where EventTime between (datetime($sK) .. datetime($eK)) $excl| extend HubToAdx = (ingestion_time() - EnqueuedTime) / 1s | summarize Records = count(), p50 = percentile(HubToAdx, 50), p95 = percentile(HubToAdx, 95), p99 = percentile(HubToAdx, 99)"
    'pipeline_delay'  = "SynthEvents | where EnqueuedTime between (datetime($sK) .. datetime($eK)) $($excl.Replace('EventTime', 'EnqueuedTime'))| extend HubToAdx = (ingestion_time() - EnqueuedTime) / 1s | summarize P95 = percentile(HubToAdx, 95), MaxSec = max(HubToAdx) by T = bin(EnqueuedTime, 1m) | summarize Minutes = count(), MedianMinuteP95 = round(percentile(P95, 50), 1), WorstMinuteP95 = round(max(P95), 1), WorstMax = round(max(MaxSec), 1)"
    'peak_minute'     = "SynthEvents | where EventTime between (datetime($sK) .. datetime($eK)) | summarize MB = sum(RecordBytes) / 1e6 by bin(EventTime, 1m) | summarize PeakMBps = max(MB) / 60, AvgMBps = avg(MB) / 60"
    'bursts'          = "GeneratorLedger | where WindowStart between (datetime($sK) .. datetime($eK)) and column_ifexists('Phase', '') has 'catch-up' | summarize BurstStart = min(WindowStart), BurstEnd = max(WindowEnd), Generators = dcount(GeneratorId) by Burst = bin(WindowStart, 1h) | project BurstStartWib = BurstStart + 7h, BurstEndWib = BurstEnd + 7h, Generators | order by BurstStartWib asc"
    # Generator retries per minute; each is marked below against the minutes in which Event Hubs throttled requests
    'retries'         = "GeneratorLedger | where WindowStart >= datetime($sK) and WindowEnd <= datetime($eK) and Retries > 0 | summarize Retries = sum(Retries), Generators = dcount(GeneratorId) by MinuteUtc = bin(WindowStart, 1m), EndMinuteUtc = bin(WindowEnd, 1m) | order by MinuteUtc asc"
}
$results = @{}
foreach ($k in $queries.Keys) {
    $rows = @(Invoke-Kql $queries[$k] -Database $db); $results[$k] = $rows
    $rows | Export-Csv -Path (Join-Path $dir "$k.csv") -NoTypeInformation -Encoding UTF8
    Write-Host "$k : $($rows.Count) rows"
}

function Get-Metrics($id, $specs, $interval, $filter = '') {
    # $specs: metric name -> aggregation(s) it supports, so that no metric is dropped for an unsupported aggregation
    foreach ($name in $specs.Keys) {
        $extra = @(); if ($filter) { $extra = @('--filter', $filter) }
        $raw = az monitor metrics list --resource $id --metrics $name --interval $interval --aggregation @($specs[$name] -split ' ') `
            --start-time $sK --end-time $eK @extra -o json 2>$null
        if (-not $raw) { Write-Host "  metric $name not available - skipped"; continue }
        $j = $raw | ConvertFrom-Json
        foreach ($m in $j.value) { foreach ($ts in $m.timeseries) { foreach ($d in $ts.data) {
                    [pscustomobject]@{ Metric = $m.name.value; TimeUtc = $d.timeStamp; Total = $d.total; Average = $d.average; Maximum = $d.maximum } } } }
    }
}
$ehSpecs = [ordered]@{ IncomingBytes = 'Total'; OutgoingBytes = 'Total'; IncomingMessages = 'Total'; ThrottledRequests = 'Total'; ServerErrors = 'Total'; UserErrors = 'Total' }
$eh = @(Get-Metrics $nsId $ehSpecs 'PT1H')
$eh | Export-Csv -Path (Join-Path $dir 'eventhubs_metrics.csv') -NoTypeInformation -Encoding UTF8
$ehMin = @(Get-Metrics $nsId ([ordered]@{ IncomingBytes = 'Total'; OutgoingBytes = 'Total'; ThrottledRequests = 'Total' }) 'PT1M')
$ehMin | Export-Csv -Path (Join-Path $dir 'eventhubs_metrics_1min.csv') -NoTypeInformation -Encoding UTF8
# The ingestion volume is counted for this database only (the cluster can serve two hubs); the rest is the whole cluster.
$adxm = @(Get-Metrics $o.adxId ([ordered]@{ IngestionVolumeInMB = 'Total' }) 'PT1H' "Database eq '$db'") +
    @(Get-Metrics $o.adxId ([ordered]@{ IngestionUtilization = 'Average Maximum'; DiscoveryLatency = 'Average Maximum'; EventsProcessed = 'Total'; CPU = 'Average Maximum' }) 'PT1H')
$adxm | Export-Csv -Path (Join-Path $dir 'adx_metrics.csv') -NoTypeInformation -Encoding UTF8
# Premium has processing units instead of throughput units: its limit is the namespace's own CPU and memory.
$premCpu = $null; $premMem = $null
if ($isPremium) {
    $tu = 0
    $pm = @(Get-Metrics $nsId ([ordered]@{ NamespaceCpuUsage = 'Maximum Average'; NamespaceMemoryUsage = 'Maximum Average' }) 'PT1M')
    $pm | Export-Csv -Path (Join-Path $dir 'premium_cpu_memory_1min.csv') -NoTypeInformation -Encoding UTF8
    $premCpu = (($pm | Where-Object Metric -eq 'NamespaceCpuUsage') | Measure-Object -Property Maximum -Maximum).Maximum
    $premMem = (($pm | Where-Object Metric -eq 'NamespaceMemoryUsage') | Measure-Object -Property Maximum -Maximum).Maximum
}
else { $tu = if ($ThroughputUnits -gt 0) { $ThroughputUnits } else { [int]$nsInfo.capacity } }

# Event Hubs counts every request it throttles, so a generator retry is throttling only if Event Hubs throttled requests in
# the same minute. The others are reconnects of idle connections (after a burst pause or at low load).
function Get-MinuteKey($v) { if ($v -is [datetime]) { $v.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm') } else { ([string]$v).PadRight(16).Substring(0, 16) } }
$throttledMinutes = @{}
$ehMin | Where-Object { $_.Metric -eq 'ThrottledRequests' -and $_.Total -gt 0 } | ForEach-Object { $throttledMinutes[(Get-MinuteKey $_.TimeUtc)] = $true }
$retryRows = @($results['retries'] | ForEach-Object {
        $hit = $throttledMinutes.ContainsKey((Get-MinuteKey $_.MinuteUtc)) -or $throttledMinutes.ContainsKey((Get-MinuteKey $_.EndMinuteUtc))
        $_ | Select-Object *, @{ n = 'Kind'; e = { if ($hit) { 'in a minute with throttled requests' } else { 'no throttled request that minute' } } } })
$retryRows | Export-Csv -Path (Join-Path $dir 'retries.csv') -NoTypeInformation -Encoding UTF8
$retriesThrottled = [long](($retryRows | Where-Object { $_.Kind -eq 'in a minute with throttled requests' } | Measure-Object -Property Retries -Sum).Sum)
$retriesOther = [long](($retryRows | Where-Object { $_.Kind -ne 'in a minute with throttled requests' } | Measure-Object -Property Retries -Sum).Sum)

$recordsGb = ($results['volume_by_hour'] | Measure-Object -Property GB -Sum).Sum
$ehGb = (($eh | Where-Object Metric -eq 'IncomingBytes') | Measure-Object -Property Total -Sum).Sum / 1e9
$adxGb = (($adxm | Where-Object Metric -eq 'IngestionVolumeInMB') | Measure-Object -Property Total -Sum).Sum / 1e9   # reported in bytes despite its name
$ledgerGb = ($results['completeness'] | Measure-Object -Property LedgerGB -Sum).Sum
$missing = ($results['completeness'] | Measure-Object -Property Missing -Sum).Sum
$dups = ($results['completeness'] | Measure-Object -Property Duplicates -Sum).Sum
$retries = ($results['completeness'] | Measure-Object -Property Retries -Sum).Sum
$throttled = (($eh | Where-Object Metric -eq 'ThrottledRequests') | Measure-Object -Property Total -Sum).Sum
$serverErrors = (($eh | Where-Object Metric -eq 'ServerErrors') | Measure-Object -Property Total -Sum).Sum

# Throttled requests by operation. The hub's counter is the official number; the hub's error logs (DiagnosticErrorLogs in
# the core workspace, recorded only since they were switched on) label each throttled minute as sends, reads or other.
$errorLogsSince = 'the namespace was created'
$errRows = @()
try {
    $cid = az resource show --ids $o.logAnalyticsId --query properties.customerId -o tsv
    $laq = "union isfuzzy=true AZMSDiagnosticErrorLogs, (datatable(TimeGenerated: datetime, ActivityName: string, OperationResult: string, ErrorCount: int, EntityName: string, NamespaceName: string)[]) | where TimeGenerated between (datetime($sK) .. datetime($eK)) and OperationResult == 'ServerBusy' and NamespaceName =~ '$($nsInfo.name)' | project TimeGenerated, ActivityName, ErrorCount, EntityName"
    $errRows = @(az monitor log-analytics query -w $cid --analytics-query $laq --timespan "$sK/$eK" -o json 2>$null | ConvertFrom-Json | ForEach-Object { $_ })
    if ($LASTEXITCODE -ne 0) { Write-Host "  error-log query failed - throttled requests are not split by operation" }
} catch { Write-Host "  error logs not available - throttled requests are not split by operation" }
$thrRows = @($ehMin | Where-Object { $_.Metric -eq 'ThrottledRequests' -and $_.Total -gt 0 } | ForEach-Object {
        $m = ([datetime]$_.TimeUtc).ToUniversalTime()
        $near = @($errRows | Where-Object { [math]::Abs((([datetime]$_.TimeGenerated).ToUniversalTime() - $m).TotalMinutes) -le 1.5 })
        $kinds = @($near | ForEach-Object { if ($_.ActivityName -match 'receive') { 'reads' } elseif ($_.ActivityName -match 'send') { 'sends' } else { 'other' } } | Sort-Object -Unique)
        [pscustomobject]@{
            MinuteWib  = $m.AddHours(7).ToString('yyyy-MM-dd HH:mm')
            Throttled  = [long]$_.Total
            Kind       = if ($kinds.Count -eq 0) { 'not in the error logs' } elseif ($kinds.Count -eq 1) { $kinds[0] } else { 'mixed' }
            Operations = (($near | ForEach-Object { '{0} x{1}' -f $_.ActivityName, $_.ErrorCount }) -join '; ')
        } })
$thrRows | Export-Csv -Path (Join-Path $dir 'throttling_by_minute.csv') -NoTypeInformation -Encoding UTF8
$thrBy = @{}; foreach ($k in 'sends', 'reads', 'other', 'mixed', 'not in the error logs') { $thrBy[$k] = [long](($thrRows | Where-Object Kind -eq $k | Measure-Object -Property Throttled -Sum).Sum) }
$busiestMb = ((($ehMin | Where-Object Metric -eq 'IncomingBytes') | Measure-Object -Property Total -Maximum).Maximum) / 60e6
$capPct = if ($tu) { 100 * $busiestMb / $tu } else { 0 }
$util = (($adxm | Where-Object Metric -eq 'IngestionUtilization') | Measure-Object -Property Maximum -Maximum).Maximum
$peak = $results['peak_minute'] | Select-Object -First 1
$pipe = $results['pipeline_delay'] | Select-Object -First 1
$all = $results['latency_buckets'] | Where-Object { $_.Category -eq 'All log types' } | Select-Object -First 1
$hours = ($e - $s).TotalHours
$pf = { param($ok, $fail = 'FAIL') if ($ok) { 'PASS' } else { $fail } }

$rateLine = if ($isPremium) {
    'Rate: average {0:n2} MB/s, busiest minute of the synthetic load {1:n2} MB/s; busiest minute into Event Hubs {2:n2} MB/s; Premium {3} processing units: CPU max {4:n1}%, memory max {5:n1}% (per minute)' -f $peak.AvgMBps, $peak.PeakMBps, $busiestMb, $nsInfo.capacity, $premCpu, $premMem
}
else { 'Rate: average {0:n2} MB/s, busiest minute of the synthetic load {1:n2} MB/s; busiest minute into Event Hubs {2:n2} MB/s = {3:n0}% of {4} throughput units' -f $peak.AvgMBps, $peak.PeakMBps, $busiestMb, $capPct, $tu }
$capMark = if ($isPremium) { '  [{0}] Premium CPU at most 70% in every minute (sizing rule, same headroom as the throughput-unit mark)' -f (& $pf ($null -ne $premCpu -and $premCpu -le 70)) }
else { '  [{0}] Busiest minute at most 70% of the hub''s throughput units' -f (& $pf ($capPct -le 70)) }
$realLine = if ($all) { 'Real Entra records, all log types (whole-minute buckets): {0}% within 5 minutes, p95 {1} s end to end, of which Entra to Event Hubs p95 {2} s and Event Hubs to ADX p95 {3} s' -f $all.Within5MinPct, $all.EndToEndP95, $all.EntraToHubP95, $all.HubToAdxP95 }
else { 'Real Entra records: none in this database (only the core hub receives the Entra export)' }
$summary = @(
    "Entra-to-SIEM streaming demo - evidence $StartWib to $EndWib WIB ($hours hours)",
    ("Hub {0} ({1}), ADX database {2}" -f $nsInfo.name, $nsInfo.tier, $db),
    '',
    ('Volume (decimal GB): records in ADX {0:n1} | Event Hubs incoming bytes {1:n1} | ADX ingestion volume {2:n1} | generator ledger {3:n1}' -f $recordsGb, $ehGb, $adxGb, $ledgerGb),
    $rateLine,
    ('Completeness: missing records {0}, duplicates {1}; generator retries {2}' -f $missing, $dups, $retries),
    ('Generator retries by kind: {0} in minutes without any throttled request at Event Hubs (reconnects of idle connections after a burst pause or at low load; not throttling), {1} in minutes with throttled requests' -f $retriesOther, $retriesThrottled),
    ('Event Hubs throttled requests: {0}, server errors: {1}   ADX ingestion utilisation max: {2}%' -f $throttled, $serverErrors, $util),
    ('Throttled requests by operation (matched per minute with the hub''s error logs, kept since {0}): sends {1}, reads {2}, other or mixed {3}, not in the error logs {4}' -f $errorLogsSince, $thrBy['sends'], $thrBy['reads'], ($thrBy['other'] + $thrBy['mixed']), $thrBy['not in the error logs']),
    ('Event Hubs to searchable (synthetic load, per minute): median p95 {0} s, worst minute p95 {1} s, slowest record {2} s' -f $pipe.MedianMinuteP95, $pipe.WorstMinuteP95, $pipe.WorstMax),
    $realLine,
    '',
    'Pass marks:',
    ('  [{0}] At least {1} GB in 24 hours on every meter (the reference day)' -f (& $pf ($hours -ge 24 -and ($recordsGb, $ehGb, $adxGb, $ledgerGb | Measure-Object -Minimum).Minimum -ge $TargetGb) 'CHECK'), $TargetGb),
    ('  [{0}] Every sent record received (missing = 0)' -f (& $pf ($missing -eq 0))),
    ('  [{0}] No throttling: 0 throttled requests at Event Hubs and no generator retry in a minute with throttled requests' -f (& $pf ($throttled -eq 0 -and $retriesThrottled -eq 0))),
    $capMark,
    ('  [{0}] ADX ingestion utilisation under 70%' -f (& $pf ($util -lt 70))),
    ('  [{0}] Event Hubs to searchable p95 at most 60 s in every minute, bursts included' -f (& $pf ($pipe.WorstMinuteP95 -le 60))),
    ('  [REPORT] Entra''s own export delay (outside the pipeline): see latency_buckets.csv'),
    '',
    'Files: latency_real.csv (demo users and canary), latency_buckets.csv (every real record, whole-minute buckets), latency_synth.csv and',
    'pipeline_delay.csv (Event Hubs to ADX under load), bursts.csv, retries.csv (generator retries per minute by kind),',
    'eventhubs_metrics_1min.csv (throttling per minute), throttling_by_minute.csv (each throttled minute with its operations),',
    'premium_cpu_memory_1min.csv (Premium hubs only: CPU and memory of the namespace per minute).'
)
if ($exclNote) { $summary += $exclNote }
$summary | Set-Content -Path (Join-Path $dir 'summary.txt') -Encoding UTF8
$summary | ForEach-Object { Write-Host $_ }
Write-Host "Evidence written to $dir"
