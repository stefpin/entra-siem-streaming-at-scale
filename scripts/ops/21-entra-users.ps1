# Creates the three demo users and gives them a Microsoft 365 E5 licence. Passwords go to ENVIRONMENT.txt.
# Needs the User Administrator role ACTIVE (PIM) - activate it first, then run this script.
param([switch]$ResetPasswords)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\00-variables.ps1"
Set-DemoSubscription

$tok = Get-FreshToken 'https://graph.microsoft.com/.default'
$h = @{ Authorization = "Bearer $tok" }
$graph = 'https://graph.microsoft.com/v1.0'

$skus = (Invoke-RestMethod -Uri "$graph/subscribedSkus" -Headers $h).value
$sku = $skus | Where-Object { $_.skuPartNumber -eq 'Microsoft_365_E5_(no_Teams)' } | Select-Object -First 1
if (-not $sku) { $sku = $skus | Where-Object { $_.servicePlans.servicePlanName -contains 'AAD_PREMIUM_P2' } | Select-Object -First 1 }
Write-Host "Licence: $($sku.skuPartNumber) ($($sku.consumedUnits) of $($sku.prepaidUnits.enabled) used)"

foreach ($u in $TestUsers) {
    $upn = "$($u.Alias)@$TenantDomain"
    $existing = $null
    try { $existing = Invoke-RestMethod -Uri "$graph/users/$upn" -Headers $h } catch { }
    $key = ('USER_' + $u.Alias.ToUpper())
    if (-not $existing) {
        $pw = New-DemoPassword 16
        $body = @{
            accountEnabled    = $true
            displayName       = $u.Name
            mailNickname      = $u.Alias
            userPrincipalName = $upn
            usageLocation     = 'ID'
            jobTitle          = 'Demo persona - Entra-to-SIEM streaming demo'
            passwordProfile   = @{ forceChangePasswordNextSignIn = $false; password = $pw }
        } | ConvertTo-Json -Depth 4
        $existing = Invoke-RestMethod -Method Post -Uri "$graph/users" -Headers $h -ContentType 'application/json' -Body $body
        Set-EnvValue "$($key)_UPN" $upn "$($u.Name): $($u.Use)"
        Set-EnvValue "$($key)_PASSWORD" $pw
        Write-Host "Created $upn"
    }
    elseif ($ResetPasswords -or -not (Get-EnvValue "$($key)_PASSWORD")) {
        $pw = New-DemoPassword 16
        $body = @{ passwordProfile = @{ forceChangePasswordNextSignIn = $false; password = $pw } } | ConvertTo-Json -Depth 3
        Invoke-RestMethod -Method Patch -Uri "$graph/users/$($existing.id)" -Headers $h -ContentType 'application/json' -Body $body | Out-Null
        Set-EnvValue "$($key)_UPN" $upn "$($u.Name): $($u.Use)"
        Set-EnvValue "$($key)_PASSWORD" $pw
        Write-Host "Reset the password of $upn"
    }
    else { Write-Host "$upn already exists (password kept)" }

    $lic = (Invoke-RestMethod -Uri "$graph/users/$($existing.id)/licenseDetails" -Headers $h).value
    if ($sku -and -not ($lic.skuId -contains $sku.skuId)) {
        $body = @{ addLicenses = @(@{ skuId = $sku.skuId; disabledPlans = @() }); removeLicenses = @() } | ConvertTo-Json -Depth 4
        Invoke-RestMethod -Method Post -Uri "$graph/users/$($existing.id)/assignLicense" -Headers $h -ContentType 'application/json' -Body $body | Out-Null
        Write-Host "  licence assigned"
    }
}
Write-Host "Done. Passwords are in $EnvFile. Next: register Authenticator for manager01 (docs/SETUP.md)."
