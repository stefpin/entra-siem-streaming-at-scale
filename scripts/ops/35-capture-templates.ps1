# Captures one real record per Entra log type from ADX and turns them into generator templates
# (templates\templates.json): the eight log types the generator imitates. The next run of 10-deploy-core.ps1 /
# 40-set-load.ps1 uses them automatically.
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\00-variables.ps1"
Set-DemoSubscription

$q = @'
EntraEvents
| where EnqueuedTime > ago(7d)
| where Category in ("SignInLogs", "NonInteractiveUserSignInLogs", "ServicePrincipalSignInLogs", "ManagedIdentitySignInLogs", "AuditLogs",
    "MicrosoftServicePrincipalSignInLogs", "MicrosoftGraphActivityLogs", "AzureADGraphActivityLogs")
| summarize arg_max(EnqueuedTime, Record) by Category
| project Category, Record
'@
$rows = @(Invoke-Kql $q)
if (-not $rows) { throw 'No real Entra records yet - wait for Checkpoint 2.' }
$dir = Split-Path -Parent $TemplatesFileDefault
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$captured = Join-Path $dir 'captured-records.json'
ConvertTo-Json -InputObject @($rows) -Depth 50 | Set-Content -Path $captured -Encoding UTF8
python (Join-Path $ScriptsRoot 'app\make_templates.py') $captured $TemplatesFileDefault $TenantId $TenantDomain
Remove-Item $captured
Write-Host "Review $TemplatesFileDefault, then apply it with .\40-set-load.ps1 -Mode light"
