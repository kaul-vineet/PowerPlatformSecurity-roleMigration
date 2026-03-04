<#
.SYNOPSIS
    Imports Power Platform / Dataverse security role assignments into a target environment.

.DESCRIPTION
    Reads the SecurityRoleAssignments.csv produced by Export-SecurityRoles.ps1 and
    assigns those roles to the matching users (matched by e-mail address) in the
    target environment.

    Role definitions themselves should be deployed via a managed/unmanaged solution
    before running this script.  If a role name does not exist in the target
    environment the assignment is skipped with a warning.

.PARAMETER EnvironmentUrl
    The URL of the target Dataverse environment, e.g. https://org.crm.dynamics.com

.PARAMETER TenantId
    Azure AD tenant ID used for authentication.

.PARAMETER ClientId
    Azure AD application (client) ID with Dataverse access.

.PARAMETER ClientSecret
    Client secret for the Azure AD application.

.PARAMETER InputPath
    Directory that contains the export files produced by Export-SecurityRoles.ps1.
    Defaults to ./output.

.PARAMETER WhatIf
    When specified, the script reports what it would do without making any changes.

.EXAMPLE
    .\Import-SecurityRoles.ps1 `
        -EnvironmentUrl "https://target-org.crm.dynamics.com" `
        -TenantId       "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx" `
        -ClientId       "yyyyyyyy-yyyy-yyyy-yyyy-yyyyyyyyyyyy" `
        -ClientSecret   "secret" `
        -InputPath      "./output"
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $true)]
    [string]$EnvironmentUrl,

    [Parameter(Mandatory = $true)]
    [string]$TenantId,

    [Parameter(Mandatory = $true)]
    [string]$ClientId,

    [Parameter(Mandatory = $true)]
    [string]$ClientSecret,

    [Parameter(Mandatory = $false)]
    [string]$InputPath = "./output"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

#region ── Helpers ─────────────────────────────────────────────────────────────

function Get-DataverseToken {
    param(
        [string]$TenantId,
        [string]$ClientId,
        [string]$ClientSecret,
        [string]$Resource
    )
    $tokenUrl  = "https://login.microsoftonline.com/$TenantId/oauth2/token"
    $tokenBody = @{
        grant_type    = "client_credentials"
        client_id     = $ClientId
        client_secret = $ClientSecret
        resource      = $Resource
    }
    $response = Invoke-RestMethod -Uri $tokenUrl -Method Post -Body $tokenBody
    return $response.access_token
}

function Invoke-DataverseGet {
    param(
        [string]$BaseUrl,
        [string]$AccessToken,
        [string]$RelativeUrl
    )
    $uri     = "$BaseUrl/api/data/v9.2/$RelativeUrl"
    $headers = @{
        Authorization      = "Bearer $AccessToken"
        "OData-MaxVersion" = "4.0"
        "OData-Version"    = "4.0"
        Accept             = "application/json"
    }
    $results = [System.Collections.Generic.List[object]]::new()
    do {
        $response = Invoke-RestMethod -Uri $uri -Headers $headers -Method Get
        if ($response.value) {
            $results.AddRange($response.value)
        }
        $uri = $response.'@odata.nextLink'
    } while ($uri)
    return $results
}

function Invoke-DataversePost {
    param(
        [string]$BaseUrl,
        [string]$AccessToken,
        [string]$RelativeUrl,
        [hashtable]$Body
    )
    $uri     = "$BaseUrl/api/data/v9.2/$RelativeUrl"
    $headers = @{
        Authorization      = "Bearer $AccessToken"
        "OData-MaxVersion" = "4.0"
        "OData-Version"    = "4.0"
        "Content-Type"     = "application/json"
        Accept             = "application/json"
    }
    Invoke-RestMethod -Uri $uri -Headers $headers -Method Post -Body ($Body | ConvertTo-Json)
}

#endregion

#region ── Main ────────────────────────────────────────────────────────────────

Write-Host "=== Power Platform Security Role Import ===" -ForegroundColor Cyan
Write-Host "Target environment : $EnvironmentUrl"

# Normalise URL
$EnvironmentUrl = $EnvironmentUrl.TrimEnd('/')

# Validate input path
if (-not (Test-Path $InputPath)) {
    throw "Input path does not exist: $InputPath"
}
$InputPath = Resolve-Path $InputPath

$assignmentsFile = Join-Path $InputPath "SecurityRoleAssignments.csv"
if (-not (Test-Path $assignmentsFile)) {
    throw "Assignments file not found: $assignmentsFile"
}

# Obtain access token
Write-Host "`nAuthenticating ..."
$accessToken = Get-DataverseToken -TenantId $TenantId -ClientId $ClientId `
    -ClientSecret $ClientSecret -Resource $EnvironmentUrl

# ── Build lookup tables ───────────────────────────────────────────────────────
Write-Host "`nBuilding user lookup (by e-mail) ..."
$users = Invoke-DataverseGet -BaseUrl $EnvironmentUrl -AccessToken $accessToken `
    -RelativeUrl "systemusers?`$select=systemuserid,internalemailaddress&`$filter=isdisabled eq false"
$userLookup = @{}
foreach ($u in $users) {
    if ($u.internalemailaddress) {
        $userLookup[$u.internalemailaddress.ToLower()] = $u.systemuserid
    }
}
Write-Host "  Found $($userLookup.Count) active user(s)."

Write-Host "Building role lookup (by name) ..."
$roles = Invoke-DataverseGet -BaseUrl $EnvironmentUrl -AccessToken $accessToken `
    -RelativeUrl "roles?`$select=roleid,name"
$roleLookup = @{}
foreach ($r in $roles) {
    $roleLookup[$r.name.ToLower()] = $r.roleid
}
Write-Host "  Found $($roleLookup.Count) role(s)."

# ── Fetch existing assignments to avoid duplicates ────────────────────────────
Write-Host "Fetching existing role assignments ..."
$existing = Invoke-DataverseGet -BaseUrl $EnvironmentUrl -AccessToken $accessToken `
    -RelativeUrl "systemuserroles?`$select=systemuserid,roleid"
$existingSet = [System.Collections.Generic.HashSet[string]]::new()
foreach ($e in $existing) {
    $null = $existingSet.Add("$($e.systemuserid)|$($e.roleid)")
}
Write-Host "  Found $($existingSet.Count) existing assignment(s)."

# ── Process assignments CSV ───────────────────────────────────────────────────
Write-Host "`nProcessing assignments from: $assignmentsFile"
$assignments = Import-Csv -Path $assignmentsFile

$stats = @{ Assigned = 0; Skipped = 0; Warnings = 0 }

foreach ($row in $assignments) {
    $email    = $row.UserEmail.Trim().ToLower()
    $roleName = $row.RoleName.Trim().ToLower()

    if (-not $userLookup.ContainsKey($email)) {
        Write-Warning "User not found in target environment (skipping): $($row.UserEmail)"
        $stats.Warnings++
        continue
    }
    if (-not $roleLookup.ContainsKey($roleName)) {
        Write-Warning "Role not found in target environment (skipping): $($row.RoleName)"
        $stats.Warnings++
        continue
    }

    $userId = $userLookup[$email]
    $roleId = $roleLookup[$roleName]
    $key    = "$userId|$roleId"

    if ($existingSet.Contains($key)) {
        Write-Verbose "Assignment already exists: $($row.UserEmail) -> $($row.RoleName)"
        $stats.Skipped++
        continue
    }

    if ($PSCmdlet.ShouldProcess("$($row.UserEmail) -> $($row.RoleName)", "Assign security role")) {
        try {
            Invoke-DataversePost -BaseUrl $EnvironmentUrl -AccessToken $accessToken `
                -RelativeUrl "systemusers($userId)/systemuserroles_association/`$ref" `
                -Body @{ "@odata.id" = "$EnvironmentUrl/api/data/v9.2/roles($roleId)" }
            Write-Host "  Assigned: $($row.UserEmail) -> $($row.RoleName)" -ForegroundColor Green
            $stats.Assigned++
        }
        catch {
            Write-Warning "Failed to assign $($row.UserEmail) -> $($row.RoleName): $_"
            $stats.Warnings++
        }
    }
}

Write-Host "`n=== Import complete ===" -ForegroundColor Green
Write-Host "  Assigned : $($stats.Assigned)"
Write-Host "  Skipped  : $($stats.Skipped) (already existed)"
Write-Host "  Warnings : $($stats.Warnings)"

#endregion
