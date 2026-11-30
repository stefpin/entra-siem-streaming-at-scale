# Deploys the viewing VM in Southeast Asia (Windows 11, Bastion Developer, private endpoint to the hub).
# The VM password is created once and kept in ENVIRONMENT.txt; re-running reuses it.
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\00-variables.ps1"
Set-DemoSubscription
$o = Get-CoreOutputs

$pw = Get-EnvValue 'VIEWER_VM_PASSWORD'
if (-not $pw) {
    $pw = New-DemoPassword 18
    Set-EnvValue 'VIEWER_VM_USER' 'azadmin' 'Viewing VM vm-esd-viewer (Southeast Asia) - connect with Bastion Developer'
    Set-EnvValue 'VIEWER_VM_PASSWORD' $pw
}
$params = @{
    '$schema'      = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
    contentVersion = '1.0.0.0'
    parameters     = @{
        location             = @{ value = $LocViewer }
        prefix               = @{ value = $Prefix }
        tags                 = @{ value = $Tags }
        eventHubsNamespaceId = @{ value = $o.eventHubsNamespaceId }
        adminUsername        = @{ value = 'azadmin' }
        adminPassword        = @{ value = $pw }
    }
}
$pf = Join-Path $env:TEMP 'esd-viewer.parameters.json'
$params | ConvertTo-Json -Depth 6 | Set-Content -Path $pf -Encoding UTF8
Write-Host "Deploying $ViewerDeployment in $LocViewer (5-10 minutes)..."
try {
    az deployment group create -g $Rg -n $ViewerDeployment -f (Join-Path $ScriptsRoot 'infra\viewer.bicep') -p "@$pf" -o none
}
finally { Remove-Item $pf -ErrorAction SilentlyContinue }
$v = az deployment group show -g $Rg -n $ViewerDeployment --query properties.outputs -o json | ConvertFrom-Json
Set-EnvValue 'VIEWER_VM' $v.vmName.value
Write-Host "VM $($v.vmName.value) ready. Azure portal > Virtual machines > $($v.vmName.value) > Connect > Bastion."
