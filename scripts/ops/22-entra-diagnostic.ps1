# Creates the Entra ID diagnostic setting that streams Entra logs to the event hub entra-logs.
# Needs the Security Administrator role ACTIVE (PIM) - activate it first, then run this script.
# By default it sends the 25 log types in config\entra-log-types.json; -AllOffered sends
# every type this tenant offers (26 at the time of writing; the extra one is B2CRequestLogs). Running it again replaces the list.
# Log types that this tenant cannot export are removed automatically and listed at the end.
param([switch]$AllOffered)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\00-variables.ps1"
Set-DemoSubscription
$o = Get-CoreOutputs

$tok = Get-FreshToken 'https://management.azure.com/.default'
$h = @{ Authorization = "Bearer $tok" }
$base = 'https://management.azure.com/providers/microsoft.aadiam'
$api = 'api-version=2017-04-01-preview'

$offered = @()
try { $offered = @((Invoke-RestMethod -Uri "$base/diagnosticSettingsCategories?$api" -Headers $h).value |
        Where-Object { $_.properties.categoryType -eq 'Logs' } | ForEach-Object { $_.name }) } catch { }
if (-not $offered) { $offered = $EntraCategoriesFallback }
Write-Host "Log types offered by this tenant: $($offered.Count)"
if ($AllOffered) { $cats = $offered }
else {
    $wanted = @((Get-Content $EntraLogTypesFile -Raw | ConvertFrom-Json).logTypes)
    $cats = @($wanted | Where-Object { $offered -contains $_ })
    $notOffered = @($wanted | Where-Object { $offered -notcontains $_ })
    Write-Host "Log types selected: $($wanted.Count); offered here: $($cats.Count)"
    if ($notOffered) { Write-Host "Not offered by this tenant: $($notOffered -join ', ')" }
}

$removed = @()
for ($attempt = 1; $attempt -le 10; $attempt++) {
    $body = @{ properties = @{
            eventHubAuthorizationRuleId = $o.eventHubAuthRuleId
            eventHubName                = 'entra-logs'
            logs                        = @($cats | ForEach-Object { @{ category = $_; enabled = $true } })
        } } | ConvertTo-Json -Depth 5
    try {
        Invoke-RestMethod -Method Put -Uri "$base/diagnosticSettings/$($DiagName)?$api" -Headers $h `
            -ContentType 'application/json' -Body $body | Out-Null
        break
    }
    catch {
        $msg = "$($_.ErrorDetails.Message) $($_.Exception.Message)"
        $bad = $cats | Sort-Object Length -Descending | Where-Object { $msg -match ('\b' + [regex]::Escape($_) + '\b') } | Select-Object -First 1
        if ($bad) { Write-Host "Removing unsupported log type: $bad"; $removed += $bad; $cats = @($cats | Where-Object { $_ -ne $bad }) }
        else { throw "Diagnostic setting failed: $msg" }
    }
}
$check = Invoke-RestMethod -Uri "$base/diagnosticSettings/$($DiagName)?$api" -Headers $h
$enabled = @($check.properties.logs | Where-Object enabled | ForEach-Object { $_.category })
Set-EnvValue 'ENTRA_DIAGNOSTIC_SETTING' $DiagName "Entra ID diagnostic setting -> $($o.eventHubsNamespace)/entra-logs"
Set-EnvValue 'ENTRA_LOG_TYPES' ($enabled -join ',')
Write-Host "Diagnostic setting $DiagName streams $($enabled.Count) log types to $($o.eventHubsNamespace)/entra-logs."
if ($removed) { Write-Host "Not exportable in this tenant: $($removed -join ', ')" }
Write-Host "Checkpoint 2: the first real events should appear in ADX (DemoEvents) within about 15 minutes."
