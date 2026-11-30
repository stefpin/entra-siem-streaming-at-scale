# Creates the latency canary app registration "esd-latency-canary" without any secret, then deploys the
# canary job. The app trusts the canary's managed identity through a federated identity credential.
# No directory role is needed: users in this tenant may register applications.
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\00-variables.ps1"
Set-DemoSubscription
$o = Get-CoreOutputs

$appId = Get-CanaryAppId
if (-not $appId) {
    Write-Host "Creating app registration $CanaryAppName..."
    $appId = az ad app create --display-name $CanaryAppName --sign-in-audience AzureADMyOrg --query appId -o tsv
}
$spId = az ad sp list --filter "appId eq '$appId'" --query "[0].id" -o tsv
if (-not $spId) { $spId = az ad sp create --id $appId --query id -o tsv }

$fic = @(az ad app federated-credential list --id $appId -o json | ConvertFrom-Json) | Where-Object { $_.name -eq 'container-apps-canary' }
if (-not $fic) {
    $ficFile = Join-Path $env:TEMP 'esd-canary-fic.json'
    @{
        name        = 'container-apps-canary'
        issuer      = "https://login.microsoftonline.com/$TenantId/v2.0"
        subject     = $o.canaryIdentityPrincipalId
        audiences   = @('api://AzureADTokenExchange')
        description = 'Canary Container Apps job (managed identity id-esd-canary) signs in once a minute'
    } | ConvertTo-Json | Set-Content -Path $ficFile -Encoding UTF8
    az ad app federated-credential create --id $appId --parameters "@$ficFile" -o none
    Remove-Item $ficFile
}
Set-EnvValue 'CANARY_APP_ID' $appId 'App registration esd-latency-canary (no secret; trusts managed identity id-esd-canary)'

Write-Host "Deploying the canary job (redeploys the core with the load mode that is live now)..."
$mode = Get-LiveLoadMode
& "$PSScriptRoot\10-deploy-core.ps1" -Mode $mode
Write-Host "Canary job deployed. Check executions: az containerapp job execution list -g $Rg -n caj-$Prefix-canary -o table"
