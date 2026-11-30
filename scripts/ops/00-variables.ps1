# Entra-to-SIEM streaming demo - shared settings and helpers.
# Dot-source this file from the other scripts:  . "$PSScriptRoot\00-variables.ps1"
# Written for Windows PowerShell 5.1 and PowerShell 7 with the Azure CLI signed in to the target tenant.
# Set DEMO_SUBSCRIPTION_ID, DEMO_TENANT_ID and DEMO_TENANT_DOMAIN (and optionally DEMO_RESOURCE_GROUP, DEMO_LOCATION)
# in the session before running any script, or replace the placeholders below. See docs/SETUP.md.

function Get-Setting([string]$Name, [string]$Default) { $v = [Environment]::GetEnvironmentVariable($Name); if ($v) { $v } else { $Default } }
$SubscriptionId = Get-Setting 'DEMO_SUBSCRIPTION_ID' '<subscription-id>'
$TenantId       = Get-Setting 'DEMO_TENANT_ID' '<tenant-id>'
$TenantDomain   = Get-Setting 'DEMO_TENANT_DOMAIN' '<tenant>.onmicrosoft.com'
$Rg             = Get-Setting 'DEMO_RESOURCE_GROUP' 'rg-entra-siem-demo'
$LocCore        = Get-Setting 'DEMO_LOCATION' 'indonesiacentral'
$LocViewer      = Get-Setting 'DEMO_VIEWER_LOCATION' 'southeastasia'   # Bastion Developer is not offered in every region
$Prefix         = 'esd'
$CoreDeployment = 'esd-core'
$ViewerDeployment = 'esd-viewer'
$WebDeployment  = 'esd-webapp'
$CanaryAppName  = 'esd-latency-canary'
$ControlAppName = 'esd-demo-control'                    # sign-in app registration of the Demo Control Center
$DiagName       = 'ds-entra-to-eventhub'
$Tags = [ordered]@{
    Project     = 'Entra-SIEM-Streaming-Demo'
    Purpose     = 'Entra-EventHub-ADX-demo'
    DeleteAfter = 'on-request'
}

$ScriptsRoot = Split-Path -Parent $PSScriptRoot
$DemoFolder  = Split-Path -Parent $ScriptsRoot
$EnvFile     = Join-Path $DemoFolder 'ENVIRONMENT.txt'
$TemplatesFileDefault = Join-Path $DemoFolder 'templates\templates.json'
$EvidenceRoot = Join-Path $DemoFolder 'evidence'

# Azure CLI warnings (for example "a new Bicep release is available") go to stderr; Windows PowerShell can turn them
# into terminating errors. Show only real errors, for this PowerShell process only.
$env:AZURE_CORE_ONLY_SHOW_ERRORS = 'true'
$env:AZURE_BICEP_CHECK_VERSION = 'false'

$TestUsers = @(
    [pscustomobject]@{ Alias = 'staff01';    Name = 'Demo Staff 01';         Use = 'Live failed sign-ins (wrong password, no MFA needed)' },
    [pscustomobject]@{ Alias = 'manager01'; Name = 'Demo Manager 01'; Use = 'Live successful sign-in with MFA (Authenticator on the presenter''s phone)' },
    [pscustomobject]@{ Alias = 'itadmin01';   Name = 'Demo IT Admin 01';       Use = 'Spare persona' }
)

# Load modes: one table drives the generator, ADX node count and Event Hubs throughput units. It lives in
# config\load-modes.json so that the Demo Control Center web app uses exactly the same values.
# GB values are decimal GB of Entra-format records per day for all generator replicas together.
$ModesFile = Join-Path $ScriptsRoot 'config\load-modes.json'
$TrafficProfileFile = Join-Path $ScriptsRoot 'config\traffic-profile.json'   # the 24-hour reference day (shape 'profile')
$EntraLogTypesFile = Join-Path $ScriptsRoot 'config\entra-log-types.json'   # the Entra log types to export
$LoadModes = [ordered]@{}
$ModeAliases = @{}
foreach ($md in (Get-Content $ModesFile -Raw | ConvertFrom-Json).modes) {
    $LoadModes[$md.name] = @{ Label = $md.label; DailyGb = $md.dailyGb; Shape = $md.shape; Replicas = $md.replicas; Cpu = $md.cpu
        Memory = $md.memory; Threads = $md.threads; EventKb = $md.eventKb; AdxNodes = $md.adxNodes; EhBaseTu = $md.ehBaseTu
        EhMaxTu = $md.ehMaxTu; Burst = $md.burst; ExtraUsdPerHour = $md.extraUsdPerHour; Note = $md.note }
    foreach ($a in @($md.aliases)) { if ($a) { $ModeAliases[$a] = $md.name } }
}

# Accepts a mode name or an old name (1x -> light) and returns the mode name, or stops with the list of modes.
function Resolve-LoadMode([string]$Name) {
    if ($ModeAliases.ContainsKey($Name)) { $Name = $ModeAliases[$Name] }
    if (-not $LoadModes.Contains($Name)) { throw "Unknown load mode '$Name'. Modes: $($LoadModes.Keys -join ', ')" }
    $Name
}

# The reference day as comma-separated values (one per 15 minutes from 00:00 local time) for the generator's PROFILE setting.
function Get-TrafficProfile {
    ((Get-Content $TrafficProfileFile -Raw | ConvertFrom-Json).gbPer15Min | ForEach-Object { ([double]$_).ToString([Globalization.CultureInfo]::InvariantCulture) }) -join ','
}

$EntraCategoriesFallback = @(
    'AuditLogs', 'SignInLogs', 'NonInteractiveUserSignInLogs', 'ServicePrincipalSignInLogs', 'ManagedIdentitySignInLogs',
    'ProvisioningLogs', 'ADFSSignInLogs', 'RiskyUsers', 'UserRiskEvents', 'NetworkAccessTrafficLogs', 'RiskyServicePrincipals',
    'ServicePrincipalRiskEvents', 'B2CRequestLogs', 'EnrichedOffice365AuditLogs', 'MicrosoftGraphActivityLogs',
    'RemoteNetworkHealthLogs', 'NetworkAccessAlerts', 'NetworkAccessConnectionEvents', 'MicrosoftServicePrincipalSignInLogs',
    'AzureADGraphActivityLogs', 'NetworkAccessGenerativeAIInsights', 'GraphNotificationsActivityLogs', 'RiskyAgents',
    'AgentRiskEvents', 'MicrosoftGraphPolicyLogs', 'PreAuthenticationDiscoveryLogs')

function Set-DemoSubscription {
    if ($SubscriptionId -like '<*' -or $TenantId -like '<*') {
        throw 'Set DEMO_SUBSCRIPTION_ID, DEMO_TENANT_ID and DEMO_TENANT_DOMAIN first (docs/SETUP.md).'
    }
    az account set --subscription $SubscriptionId | Out-Null
    $acct = az account show --query "{user:user.name,sub:name,tenant:tenantId}" -o json | ConvertFrom-Json
    if ($acct.tenant -ne $TenantId) { throw "Azure CLI is signed in to tenant $($acct.tenant), expected $TenantId" }
    Write-Host "Azure CLI: $($acct.user) | $($acct.sub)"
}

function ConvertTo-AzTagArgs($Hashtable) { $Hashtable.Keys | ForEach-Object { "$_=$($Hashtable[$_])" } }

function ConvertTo-GzB64([string]$Path) {
    $bytes = [IO.File]::ReadAllBytes($Path)
    $ms = New-Object IO.MemoryStream
    $gz = New-Object IO.Compression.GZipStream($ms, [IO.Compression.CompressionMode]::Compress)
    $gz.Write($bytes, 0, $bytes.Length); $gz.Close()
    [Convert]::ToBase64String($ms.ToArray())
}

# A token for a scope that the Azure CLI has not cached yet. After a PIM activation this returns a token
# that already carries the newly activated directory role (the CLI's cached tokens do not).
function Get-FreshToken([string]$Scope) {
    $tok = az account get-access-token --scope $Scope --query accessToken -o tsv
    if (-not $tok) { throw "Could not get a token for $Scope" }
    $tok
}

function New-DemoPassword([int]$Length = 16) {
    $sets = @('ABCDEFGHJKLMNPQRSTUVWXYZ', 'abcdefghijkmnpqrstuvwxyz', '23456789', '!@%*-_+=?')
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    $pick = { param($s) $b = New-Object byte[] 4; $rng.GetBytes($b); $s[[BitConverter]::ToUInt32($b, 0) % $s.Length] }
    $chars = @(); foreach ($s in $sets) { $chars += & $pick $s }
    $all = -join $sets
    while ($chars.Count -lt $Length) { $chars += & $pick $all }
    -join ($chars | Sort-Object { $b = New-Object byte[] 4; $rng.GetBytes($b); [BitConverter]::ToUInt32($b, 0) })
}

# ENVIRONMENT.txt holds names, IDs and passwords as KEY=value lines. Never share or email it.
function Get-EnvValue([string]$Key) {
    if (-not (Test-Path $EnvFile)) { return $null }
    $line = Get-Content $EnvFile | Where-Object { $_ -like "$Key=*" } | Select-Object -First 1
    if ($line) { $line.Substring($Key.Length + 1) } else { $null }
}

function Set-EnvValue([string]$Key, [string]$Value, [string]$Comment = '') {
    if (-not (Test-Path $EnvFile)) {
        Set-Content -Path $EnvFile -Encoding UTF8 -Value @(
            '# Entra-to-SIEM streaming demo - environment file',
            '# Contains passwords. Never share it, attach it to an email or paste it into a chat.', '')
    }
    $lines = New-Object 'Collections.Generic.List[string]'
    foreach ($l in @(Get-Content $EnvFile)) { $lines.Add([string]$l) }
    $idx = -1
    for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -like "$Key=*") { $idx = $i; break } }
    if ($idx -ge 0) { $lines[$idx] = "$Key=$Value" }
    else {
        if ($Comment) { $lines.Add("# $Comment") }
        $lines.Add("$Key=$Value")
    }
    Set-Content -Path $EnvFile -Value $lines -Encoding UTF8
}

function Get-CoreOutputs {
    $o = az deployment group show -g $Rg -n $CoreDeployment --query properties.outputs -o json 2>$null | ConvertFrom-Json
    if (-not $o) { throw "Deployment $CoreDeployment not found in $Rg - run 10-deploy-core.ps1 first" }
    $h = @{}; foreach ($p in $o.PSObject.Properties) { $h[$p.Name] = $p.Value.value }; [pscustomobject]$h
}

function Get-WebOutputs {
    $o = az deployment group show -g $Rg -n $WebDeployment --query properties.outputs -o json 2>$null | ConvertFrom-Json
    if (-not $o) { throw "Deployment $WebDeployment not found in $Rg - run 80-deploy-webapp.ps1 first" }
    $h = @{}; foreach ($p in $o.PSObject.Properties) { $h[$p.Name] = $p.Value.value }; [pscustomobject]$h
}

function Get-CanaryAppId {
    $id = az ad app list --display-name $CanaryAppName --query "[0].appId" -o tsv 2>$null
    if ($id) { $id } else { '' }
}

# The load mode that is live now. The Demo Control Center can change it without the scripts, so read it from the
# generator itself; fall back to ENVIRONMENT.txt, then light. Old names (1x) map to the current ones.
function Get-LiveLoadMode {
    $vars = (az containerapp show -g $Rg -n "ca-$Prefix-generator" -o json 2>$null | ConvertFrom-Json).properties.template.containers[0].env
    $v = ($vars | Where-Object { $_.name -eq 'LOAD_MODE' } | Select-Object -First 1).value
    if (-not $v) { $v = Get-EnvValue 'LOAD_MODE' }
    if (-not $v) { $v = 'light' }
    if ($ModeAliases.ContainsKey($v)) { $v = $ModeAliases[$v] }
    $v
}

# Runs a KQL query against the demo database (or another database on the same cluster) and returns PowerShell objects.
function Invoke-Kql([string]$Query, [string]$Database = '') {
    $core = Get-CoreOutputs
    $tok = az account get-access-token --resource 'https://kusto.kusto.windows.net' --query accessToken -o tsv
    $db = if ($Database) { $Database } else { $core.adxDatabase }
    $body = @{ db = $db; csl = $Query } | ConvertTo-Json -Depth 3
    $r = Invoke-RestMethod -Method Post -Uri "$($core.adxUri)/v1/rest/query" -Headers @{ Authorization = "Bearer $tok" } `
        -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body))
    $t = $r.Tables[0]
    $cols = @($t.Columns | ForEach-Object { $_.ColumnName })
    foreach ($row in $t.Rows) {
        $o = [ordered]@{}
        for ($i = 0; $i -lt $cols.Count; $i++) { $o[$cols[$i]] = $row[$i] }
        [pscustomobject]$o
    }
}

function ConvertFrom-Wib([string]$Wib) {
    ([datetime]::ParseExact($Wib, 'yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture)).AddHours(-7)
}
