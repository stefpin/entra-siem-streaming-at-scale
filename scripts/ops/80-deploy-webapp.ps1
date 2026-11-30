# Deploys the Demo Control Center (see docs/SETUP.md): a web app on Azure App Service that runs
# and shows the demo scenarios. Only users you assign can sign in (Microsoft Entra) and nothing uses a secret:
#  - sign-in: app registration esd-demo-control trusts the managed identity id-esd-control-signin (federated credential)
#  - operations: managed identity id-esd-control with a custom least-privilege role, ADX Viewer and Event Hubs Data Receiver
# Users of this tenant can't consent to apps, so the sign-in scopes (openid profile email) need an admin consent: activate
# Privileged Role Administrator in PIM first; without it the script warns and everything else still deploys.
# Run it again to update the code; -CodeOnly skips the infrastructure.
#   .\80-deploy-webapp.ps1
#   .\80-deploy-webapp.ps1 -CodeOnly
param([switch]$CodeOnly)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\00-variables.ps1"
Set-DemoSubscription
$o = Get-CoreOutputs
if (-not $o.appSubnetId) {
    throw 'The core deployment has no app subnet yet. Run .\40-set-load.ps1 -Mode 1x (or the current mode) once, then run this script again.'
}

if (-not $CodeOnly) {
    # 1. Sign-in app registration (single tenant, no secret); only assigned users may sign in, and the signed-in presenter is assigned
    $presenterId = az ad signed-in-user show --query id -o tsv
    $appId = az ad app list --display-name $ControlAppName --query "[0].appId" -o tsv
    if (-not $appId) {
        Write-Host "Creating app registration $ControlAppName..."
        $appId = az ad app create --display-name $ControlAppName --sign-in-audience AzureADMyOrg --enable-id-token-issuance true --query appId -o tsv
    }
    $spId = az ad sp list --filter "appId eq '$appId'" --query "[0].id" -o tsv
    if (-not $spId) { $spId = az ad sp create --id $appId --query id -o tsv }
    az ad sp update --id $spId --set appRoleAssignmentRequired=true -o none
    $g = Get-FreshToken 'https://graph.microsoft.com/.default'
    $h = @{ Authorization = "Bearer $g" }
    $assigned = @((Invoke-RestMethod -Uri "https://graph.microsoft.com/v1.0/servicePrincipals/$spId/appRoleAssignedTo" -Headers $h).value |
            Where-Object { $_.principalId -eq $presenterId })
    if (-not $assigned) {
        $body = @{ principalId = $presenterId; resourceId = $spId; appRoleId = '00000000-0000-0000-0000-000000000000' } | ConvertTo-Json
        Invoke-RestMethod -Method Post -Uri "https://graph.microsoft.com/v1.0/servicePrincipals/$spId/appRoleAssignedTo" -Headers $h `
            -ContentType 'application/json' -Body $body | Out-Null
        Write-Host "Assigned the signed-in user to $ControlAppName"
    }
    Set-EnvValue 'CONTROL_APP_ID' $appId "App registration $ControlAppName (sign-in to the Demo Control Center; no secret)"

    # 2. App Service plan, web app, identities, custom role and role assignments
    $params = @{
        '$schema'      = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
        contentVersion = '1.0.0.0'
        parameters     = @{
            location          = @{ value = $LocCore }
            prefix            = @{ value = $Prefix }
            tags              = @{ value = $Tags }
            signInClientId    = @{ value = $appId }
            presenterObjectId = @{ value = $presenterId }
            tenantDomain      = @{ value = $TenantDomain }
            ehNamespaceName   = @{ value = $o.eventHubsNamespace }
            adxName           = @{ value = $o.adxName }
            adxDatabaseName   = @{ value = $o.adxDatabase }
            generatorName     = @{ value = $o.generatorName }
            canaryJobName     = @{ value = $o.canaryJobName }
            appSubnetId       = @{ value = $o.appSubnetId }
            logAnalyticsId    = @{ value = $o.logAnalyticsId }
        }
    }
    $pf = Join-Path $env:TEMP 'esd-webapp.parameters.json'
    $params | ConvertTo-Json -Depth 8 | Set-Content -Path $pf -Encoding UTF8
    Write-Host "Deploying $WebDeployment (App Service B1 Linux, 3-6 minutes)..."
    try { az deployment group create -g $Rg -n $WebDeployment -f (Join-Path $ScriptsRoot 'infra\webapp.bicep') -p "@$pf" -o none }
    finally { Remove-Item $pf -ErrorAction SilentlyContinue }
    $w = Get-WebOutputs

    # 3. Redirect URI, and the federated credential that replaces a client secret
    az ad app update --id $appId --web-redirect-uris "https://$($w.hostName)/.auth/login/aad/callback" --enable-id-token-issuance true -o none
    $fic = @(az ad app federated-credential list --id $appId -o json | ConvertFrom-Json) | Where-Object { $_.name -eq 'app-service-signin' }
    if (-not $fic) {
        $ficFile = Join-Path $env:TEMP 'esd-control-fic.json'
        @{
            name        = 'app-service-signin'
            issuer      = "https://login.microsoftonline.com/$TenantId/v2.0"
            subject     = $w.signInIdentityPrincipalId
            audiences   = @('api://AzureADTokenExchange')
            description = 'App Service authentication of the Demo Control Center (managed identity id-esd-control-signin)'
        } | ConvertTo-Json | Set-Content -Path $ficFile -Encoding UTF8
        az ad app federated-credential create --id $appId --parameters "@$ficFile" -o none
        Remove-Item $ficFile
    }

    # 4. Declare the sign-in scopes and grant the admin consent for them (Privileged Role Administrator active)
    $graphAppId = '00000003-0000-0000-c000-000000000000'
    $graphSpId = az ad sp list --filter "appId eq '$graphAppId'" --query "[0].id" -o tsv
    $appObjectId = az ad app show --id $appId --query id -o tsv
    $scopes = @('37f7f235-527c-4136-accd-4a02d197296e', '14dad69e-099b-42c9-810b-d002981feec1', '64a6cdd6-aab1-4aaf-94b8-3cc8405e90d0')
    $rra = @(@{ resourceAppId = $graphAppId; resourceAccess = @($scopes | ForEach-Object { @{ id = $_; type = 'Scope' } }) })
    Invoke-RestMethod -Method Patch -Uri "https://graph.microsoft.com/v1.0/applications/$appObjectId" -Headers $h `
        -ContentType 'application/json' -Body (@{ requiredResourceAccess = $rra } | ConvertTo-Json -Depth 5) | Out-Null
    $grant = @((Invoke-RestMethod -Uri "https://graph.microsoft.com/v1.0/oauth2PermissionGrants?`$filter=clientId eq '$spId'" -Headers $h).value |
            Where-Object { $_.consentType -eq 'AllPrincipals' -and $_.resourceId -eq $graphSpId })
    if (-not $grant) {
        $body = @{ clientId = $spId; consentType = 'AllPrincipals'; resourceId = $graphSpId; scope = 'openid profile email' } | ConvertTo-Json
        try {
            Invoke-RestMethod -Method Post -Uri 'https://graph.microsoft.com/v1.0/oauth2PermissionGrants' -Headers $h `
                -ContentType 'application/json' -Body $body | Out-Null
            Write-Host "Granted the admin consent (openid profile email) for $ControlAppName"
        }
        catch {
            Write-Warning ("No admin consent for $ControlAppName yet, so sign-in shows 'Need admin approval'. Activate " +
                "Privileged Role Administrator in PIM and run this script again, or grant it in the Entra admin center " +
                "(Enterprise applications > $ControlAppName > Permissions > Grant admin consent).")
        }
    }
    Set-EnvValue 'WEBAPP_URL' "https://$($w.hostName)" 'Demo Control Center - sign in with the presenter account'
}

# 5. Code: app\web plus config\load-modes.json and config\traffic-profile.json. App Service installs requirements.txt during the deployment.
$w = Get-WebOutputs
$stage = Join-Path $env:TEMP 'esd-webapp'
$zip = Join-Path $env:TEMP 'esd-webapp.zip'
Remove-Item $stage, $zip -Recurse -Force -ErrorAction SilentlyContinue
Copy-Item (Join-Path $ScriptsRoot 'app\web') $stage -Recurse
Copy-Item (Join-Path $ScriptsRoot 'config\load-modes.json') $stage
Copy-Item (Join-Path $ScriptsRoot 'config\traffic-profile.json') $stage
Get-ChildItem $stage -Recurse -Directory -Include '__pycache__', '.data' | Remove-Item -Recurse -Force
# Zip entries need forward slashes for Linux; Compress-Archive and ZipFile.CreateFromDirectory in Windows PowerShell
# 5.1 write backslashes, so the entries are added one by one.
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
$fs = [IO.File]::Open($zip, [IO.FileMode]::Create)
$archive = New-Object IO.Compression.ZipArchive($fs, [IO.Compression.ZipArchiveMode]::Create)
try {
    Get-ChildItem $stage -Recurse -File | ForEach-Object {
        $entry = $_.FullName.Substring($stage.Length + 1).Replace('\', '/')
        [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $_.FullName, $entry)
    }
}
finally { $archive.Dispose(); $fs.Dispose() }
Write-Host "Deploying the code to $($w.siteName) (App Service installs the Python packages; 2-5 minutes)..."
az webapp deploy -g $Rg -n $w.siteName --src-path $zip --type zip -o none
Remove-Item $stage, $zip -Recurse -Force
Write-Host "Demo Control Center: https://$($w.hostName)  (sign in with the presenter account, with MFA)"
