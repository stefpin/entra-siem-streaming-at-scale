# Connects a Cortex XSIAM tenant to the demo hub (docs/SIEM-INTEGRATION.md). Creates the storage account for XSIAM's
# read positions, the managed identity XSIAM signs in as (a federated credential that trusts XSIAM's Google
# service account), the two role assignments, and allows XSIAM's IP addresses on the hub firewall.
# Run it only after you and Palo Alto Networks have agreed how much data XSIAM may ingest:
# XSIAM reads everything in the hub, including the synthetic load.
#   .\70-connect-xsiam.ps1 -XsiamSubject '<subject shown by the XSIAM data source wizard>' -XsiamIps '<xsiam-ip-1>','<xsiam-ip-2>'
param(
    [Parameter(Mandatory = $true)][string]$XsiamSubject,
    [Parameter(Mandatory = $true)][string[]]$XsiamIps
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\00-variables.ps1"
Set-DemoSubscription
$o = Get-CoreOutputs
$miName = "id-$Prefix-xsiam"

# 1. Storage account for XSIAM's read positions; its firewall allows only XSIAM's addresses.
$sa = Get-EnvValue 'XSIAM_STORAGE_ACCOUNT'
if (-not $sa) { $sa = 'st' + $Prefix + 'xsiam' + $o.adxName.Substring($o.adxName.Length - 5) }
$saTags = @(ConvertTo-AzTagArgs $Tags)
az storage account create -g $Rg -n $sa -l $LocCore --sku Standard_LRS --kind StorageV2 --min-tls-version TLS1_2 `
    --allow-shared-key-access false --allow-blob-public-access false --public-network-access Enabled --default-action Deny `
    --tags $saTags -o none
foreach ($ip in $XsiamIps) { az storage account network-rule add -g $Rg --account-name $sa --ip-address $ip -o none }
az storage container-rm create -g $Rg --storage-account $sa -n xsiam-checkpoints -o none
$saId = az storage account show -g $Rg -n $sa --query id -o tsv
Set-EnvValue 'XSIAM_STORAGE_ACCOUNT' $sa 'Storage account for Cortex XSIAM read positions (container xsiam-checkpoints)'

# 2. The identity XSIAM signs in as, trusting XSIAM's Google service account (no secret)
az identity create -g $Rg -n $miName -l $LocCore --tags (ConvertTo-AzTagArgs $Tags) -o none
az identity federated-credential create -g $Rg --identity-name $miName -n xsiam `
    --issuer 'https://accounts.google.com' --subject $XsiamSubject --audiences 'api://AzureADTokenExchange' -o none
$mi = az identity show -g $Rg -n $miName -o json | ConvertFrom-Json
Set-EnvValue 'XSIAM_CLIENT_ID' $mi.clientId "Managed identity $miName (federated credential trusts Cortex XSIAM)"

# 3. Roles: read the hub, keep read positions in the storage account
az role assignment create --assignee-object-id $mi.principalId --assignee-principal-type ServicePrincipal `
    --role 'Azure Event Hubs Data Receiver' --scope $o.eventHubId -o none
az role assignment create --assignee-object-id $mi.principalId --assignee-principal-type ServicePrincipal `
    --role 'Storage Blob Data Contributor' --scope $saId -o none

# 4. Hub firewall: the addresses live in ENVIRONMENT.txt, so every later deployment (40-set-load.ps1) keeps them
Set-EnvValue 'XSIAM_IPS' ($XsiamIps -join ',') 'Cortex XSIAM data-collection IP addresses allowed on the hub and the storage account'
$mode = Get-LiveLoadMode
& "$PSScriptRoot\10-deploy-core.ps1" -Mode $mode

Write-Host ''
Write-Host 'Values for the Cortex XSIAM Azure Event Hub data source:'
Write-Host "  Tenant ID             $TenantId"
Write-Host "  Client ID             $($mi.clientId)"
Write-Host "  Event Hubs namespace  $($o.eventHubsNamespace).servicebus.windows.net"
Write-Host '  Event hub             entra-logs'
Write-Host '  Consumer group        xsiam'
Write-Host "  Storage account       $sa (container xsiam-checkpoints)"
