<#
.SYNOPSIS
    Exports Power Platform / Dataverse security roles and their assignments from a source environment.

.DESCRIPTION
    Connects to a source Power Platform environment and exports:
      - Security role definitions (privileges and access levels) via the Dataverse Web API
      - Security role assignments (user-to-role mappings)

    Output files:
      - <OutputPath>/SecurityRoles.json         : role definitions with privileges
      - <OutputPath>/SecurityRoleAssignments.csv: user-to-role mapping

.PARAMETER EnvironmentUrl
    The URL of the source Dataverse environment, e.g. https://org.crm.dynamics.com

.PARAMETER TenantId
    Azure AD tenant ID used for authentication.

.PARAMETER ClientId
    Azure AD application (client) ID with Dataverse access.

.PARAMETER ClientSecret
    Client secret for the Azure AD application.

.PARAMETER OutputPath
    Directory where export files are written. Created if it does not exist.
    Defaults to ./output.

.EXAMPLE
    .\Export-SecurityRoles.ps1 `
        -EnvironmentUrl "https://source-org.crm.dynamics.com" `
        -TenantId       "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx" `
        -ClientId       "yyyyyyyy-yyyy-yyyy-yyyy-yyyyyyyyyyyy" `
        -ClientSecret   "secret" `
        -OutputPath     "./output"
#>
[CmdletBinding()]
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
    [string]$OutputPath = "./output"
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

function Invoke-DataverseRequest {
    param(
        [string]$BaseUrl,
        [string]$AccessToken,
        [string]$RelativeUrl
    )
    $uri     = "$BaseUrl/api/data/v9.2/$RelativeUrl"
    $headers = @{
        Authorization  = "Bearer $AccessToken"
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

#endregion

#region ── Main ────────────────────────────────────────────────────────────────

Write-Host "=== Power Platform Security Role Export ===" -ForegroundColor Cyan
Write-Host "Source environment : $EnvironmentUrl"

# Normalise URL
$EnvironmentUrl = $EnvironmentUrl.TrimEnd('/')

# Obtain access token
Write-Host "`nAuthenticating ..."
$accessToken = Get-DataverseToken -TenantId $TenantId -ClientId $ClientId `
    -ClientSecret $ClientSecret -Resource $EnvironmentUrl

# Ensure output directory exists
if (-not (Test-Path $OutputPath)) {
    New-Item -ItemType Directory -Path $OutputPath | Out-Null
}
$OutputPath = Resolve-Path $OutputPath

# ── 1. Export security role definitions ──────────────────────────────────────
Write-Host "`nFetching security roles ..."
$roles = Invoke-DataverseRequest -BaseUrl $EnvironmentUrl -AccessToken $accessToken `
    -RelativeUrl "roles?`$select=roleid,name,description,businessunitid,ismanaged,iscustomizable&`$filter=ismanaged eq false or ismanaged eq true&`$orderby=name asc"

Write-Host "  Found $($roles.Count) role(s)."

# For each role, fetch its privileges
$rolesWithPrivileges = [System.Collections.Generic.List[object]]::new()
$total = $roles.Count
$i     = 0
foreach ($role in $roles) {
    $i++
    Write-Progress -Activity "Exporting role privileges" `
        -Status "$i / $total : $($role.name)" `
        -PercentComplete ([int]($i / $total * 100))

    $privs = Invoke-DataverseRequest -BaseUrl $EnvironmentUrl -AccessToken $accessToken `
        -RelativeUrl "roleprivileges(roleid=$($role.roleid))"

    $roleObj = [PSCustomObject]@{
        roleid        = $role.roleid
        name          = $role.name
        description   = $role.description
        businessunitid= $role.businessunitid
        ismanaged     = $role.ismanaged
        iscustomizable= $role.iscustomizable
        privileges    = $privs
    }
    $rolesWithPrivileges.Add($roleObj)
}
Write-Progress -Activity "Exporting role privileges" -Completed

$rolesFile = Join-Path $OutputPath "SecurityRoles.json"
$rolesWithPrivileges | ConvertTo-Json -Depth 10 | Set-Content -Path $rolesFile -Encoding UTF8
Write-Host "  Saved role definitions to: $rolesFile"

# ── 2. Export role assignments ────────────────────────────────────────────────
Write-Host "`nFetching role assignments ..."
$assignments = Invoke-DataverseRequest -BaseUrl $EnvironmentUrl -AccessToken $accessToken `
    -RelativeUrl "systemuserroles?`$select=systemuserid,roleid&`$expand=systemuserid(`$select=fullname,internalemailaddress),roleid(`$select=name)"

Write-Host "  Found $($assignments.Count) assignment(s)."

$assignmentRows = $assignments | ForEach-Object {
    [PSCustomObject]@{
        UserEmail = $_.systemuserid.internalemailaddress
        UserName  = $_.systemuserid.fullname
        RoleName  = $_.roleid.name
        RoleId    = $_.roleid.roleid
        UserId    = $_.systemuserid.systemuserid
    }
}

$assignmentsFile = Join-Path $OutputPath "SecurityRoleAssignments.csv"
$assignmentRows | Export-Csv -Path $assignmentsFile -NoTypeInformation -Encoding UTF8
Write-Host "  Saved role assignments to: $assignmentsFile"

Write-Host "`n=== Export complete ===" -ForegroundColor Green
Write-Host "Output directory: $OutputPath"

#endregion
