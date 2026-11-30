# Removes the demo completely. Run it only when you want to remove everything.
#   .\90-cleanup.ps1 -Yes
# Order: Entra diagnostic setting (needs Security Administrator active), demo users (needs User Administrator
# active), the canary and Demo Control Center app registrations, the custom role, then the whole resource group.
param([switch]$Yes, [switch]$KeepUsers)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\00-variables.ps1"
if (-not $Yes) { throw 'Nothing deleted. Re-run with -Yes to remove the demo.' }
Set-DemoSubscription

$tok = Get-FreshToken 'https://management.azure.com/.default'
try {
    Invoke-RestMethod -Method Delete -Uri "https://management.azure.com/providers/microsoft.aadiam/diagnosticSettings/$($DiagName)?api-version=2017-04-01-preview" `
        -Headers @{ Authorization = "Bearer $tok" } | Out-Null
    Write-Host "Deleted Entra diagnostic setting $DiagName"
}
catch { Write-Host "Diagnostic setting not deleted (activate Security Administrator?): $($_.Exception.Message)" }

if (-not $KeepUsers) {
    $g = Get-FreshToken 'https://graph.microsoft.com/.default'
    foreach ($u in $TestUsers) {
        try {
            Invoke-RestMethod -Method Delete -Uri "https://graph.microsoft.com/v1.0/users/$($u.Alias)@$TenantDomain" -Headers @{ Authorization = "Bearer $g" } | Out-Null
            Write-Host "Deleted user $($u.Alias)"
        }
        catch { Write-Host "User $($u.Alias) not deleted: $($_.Exception.Message)" }
    }
}
$appId = Get-CanaryAppId
if ($appId) { az ad app delete --id $appId; Write-Host "Deleted app registration $CanaryAppName" }
$controlId = az ad app list --display-name $ControlAppName --query "[0].appId" -o tsv
if ($controlId) { az ad app delete --id $controlId; Write-Host "Deleted app registration $ControlAppName" }

# The Demo Control Center's custom role outlives the resource group, so remove its assignment and definition first.
$roleName = "Entra SIEM demo operator ($Rg)"
$rgScope = "/subscriptions/$SubscriptionId/resourceGroups/$Rg"
$roleAssignments = @(az role assignment list --role $roleName --scope $rgScope --query "[].id" -o tsv 2>$null)
foreach ($ra in $roleAssignments) { if ($ra) { az role assignment delete --ids $ra -o none } }
if (az role definition list --name $roleName --scope $rgScope --query "[0].name" -o tsv 2>$null) {
    az role definition delete --name $roleName --scope $rgScope -o none
    Write-Host "Deleted custom role $roleName"
}

Write-Host "Deleting resource group $Rg (runs in the background)..."
az group delete -n $Rg --yes --no-wait
Write-Host "Done. ENVIRONMENT.txt and the evidence folder are kept."
