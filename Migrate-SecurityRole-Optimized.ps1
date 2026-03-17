# =============================================================================
# Migrate-SecurityRole.ps1
# Migrates custom Dataverse security role definition between environments.
# Does NOT migrate user assignments - role definition and privileges only.
# Optimised: pre-fetches all privileges + batches assignment in one API call.
#
# Author  : Vineet Kaul (vineetkaul@microsoft.com)
# =============================================================================

# -- Parameters ----------------------------------------------------------------
$RoleName  = "System Customizer - Custom"
$DryRun    = $false

# -- Helpers -------------------------------------------------------------------
function Normalize-Url {
    param([string]$Url)
    $Url = $Url.Trim().TrimEnd('/')
    if ($Url -notmatch '^https://') { $Url = "https://$Url" }
    return $Url
}

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    Write-Host "[$timestamp] [$Level] $Message"
}

function Get-Token {
    param([string]$ResourceUrl)
    Write-Log "Fetching access token for: $ResourceUrl"
    $token = az account get-access-token --resource $ResourceUrl --query accessToken -o tsv
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($token)) {
        Write-Log "Failed to get token. Run 'az login' first." "ERROR"
        exit 1
    }
    $token = $token.Trim()
    Write-Log "Token OK (length: $($token.Length))"
    return $token
}

function Build-Headers {
    param([string]$Token)
    return @{
        Authorization      = "Bearer $Token"
        "OData-MaxVersion" = "4.0"
        "OData-Version"    = "4.0"
        Accept             = "application/json"
        "Content-Type"     = "application/json"
    }
}

function Invoke-DataverseRequest {
    param(
        [string]$Uri,
        [string]$Method = "GET",
        [hashtable]$Headers,
        [string]$Body = $null
    )
    Write-Log "Calling: $Method $Uri"
    try {
        if ($Body) {
            return Invoke-RestMethod -Uri $Uri -Method $Method -Headers $Headers -Body $Body -ErrorAction Stop
        } else {
            return Invoke-RestMethod -Uri $Uri -Method $Method -Headers $Headers -ErrorAction Stop
        }
    } catch {
        $statusCode  = $_.Exception.Response.StatusCode.value__
        $errorDetail = $_.ErrorDetails.Message
        Write-Log "FAILED: $Method $Uri | Status: $statusCode | $errorDetail" "ERROR"
        throw
    }
}

# Fetches ALL privileges from an environment into a name->id hashtable
# Handles OData pagination automatically
function Get-AllPrivileges {
    param([string]$BaseUrl, [hashtable]$Headers)
    Write-Log "Pre-fetching all privileges from $BaseUrl ..."
    $lookup = @{}
    $uri    = "$BaseUrl/api/data/v9.2/privileges?`$select=privilegeid,name&`$top=5000"

    do {
        $resp = Invoke-DataverseRequest -Uri $uri -Headers $Headers
        foreach ($p in $resp.value) {
            $lookup[$p.name] = $p.privilegeid
        }
        $uri = $resp.'@odata.nextLink'
    } while ($uri)

    Write-Log "Cached $($lookup.Count) privileges from target."
    return $lookup
}

# Parses privilege name e.g. prvReadAccount -> Action: Read, Table: Account
function Get-PrivilegeParts {
    param([string]$PrivilegeName)
    $stripped = $PrivilegeName -replace '^prv', ''
    $actions  = @("AppendTo","Append","Create","Delete","Read","Reparent","Rollup","Share","Write","Assign")
    foreach ($action in $actions) {
        if ($stripped.StartsWith($action)) {
            return @{ Action = $action; Table = $stripped.Substring($action.Length) }
        }
    }
    return @{ Action = "Other"; Table = $stripped }
}

# Displays privileges grouped by table as a formatted table
function Show-PrivilegeTable {
    param([array]$Privileges)
    $standardActions = @("Create","Read","Write","Delete","Append","AppendTo","Assign","Share")
    $tableMap        = @{}

    foreach ($rp in $Privileges) {
        $parts  = Get-PrivilegeParts -PrivilegeName $rp.PrivilegeName
        $table  = if ($parts.Table) { $parts.Table } else { "(misc)" }
        $action = $parts.Action

        if (-not $tableMap.ContainsKey($table)) {
            $tableMap[$table] = @{}
            foreach ($a in $standardActions) { $tableMap[$table][$a] = "-" }
        }
        if ($standardActions -contains $action) {
            $tableMap[$table][$action] = $rp.Depth
        }
    }

    $rows = $tableMap.GetEnumerator() | Sort-Object Name | ForEach-Object {
        [PSCustomObject]@{
            Table    = $_.Name
            Create   = $_.Value["Create"]
            Read     = $_.Value["Read"]
            Write    = $_.Value["Write"]
            Delete   = $_.Value["Delete"]
            Append   = $_.Value["Append"]
            AppendTo = $_.Value["AppendTo"]
            Assign   = $_.Value["Assign"]
            Share    = $_.Value["Share"]
        }
    }

    Write-Host ""
    Write-Host ($rows | Format-Table -AutoSize | Out-String)
}

# -- Tenant check --------------------------------------------------------------
Write-Host ""
$accountJson = az account show 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Host "[ERROR] Not logged in to Azure CLI. Run: az login --tenant <tenantId>" -ForegroundColor Red
    exit 1
}
$account = $accountJson | ConvertFrom-Json
Write-Host "Logged in as : $($account.user.name)"
Write-Host "Tenant ID    : $($account.tenantId)"
Write-Host "Tenant Name  : $($account.tenantDisplayName)"
Write-Host ""
$confirm = Read-Host "Is this the correct tenant? (Y/N)"
if ($confirm -notmatch '^[Yy]$') {
    Write-Host "Please run: az login --tenant <your-tenant-id>" -ForegroundColor Yellow
    exit 0
}

# -- Menu ----------------------------------------------------------------------
Write-Host ""
Write-Host "Power Platform Tools"
Write-Host "===================="
Write-Host "  [1] Migrate security role"
Write-Host "  [2] View and download agent usage report"
Write-Host ""
$choice = Read-Host "Enter choice (1 or 2)"

# ==============================================================================
# Option 2: Agent Usage Report
# ==============================================================================
if ($choice -eq "2") {

    $SourceUrl = Normalize-Url (Read-Host "Enter source environment URL (e.g. https://orgXXXXX.crm.dynamics.com)")
    $daysInput = Read-Host "Enter number of days to report on (e.g. 7 for last 7 days)"
    $days      = [int]$daysInput

    $startTime = Get-Date
    Write-Log "========================================================"
    Write-Log "Agent Usage Report"
    Write-Log "Environment : $SourceUrl"
    Write-Log "Period      : Last $days day(s) from today"
    Write-Log "========================================================"

    # -- Authenticate to source ------------------------------------------------
    $sourceToken = Get-Token -ResourceUrl $SourceUrl
    $srcHeaders  = Build-Headers -Token $sourceToken
    Write-Log "Authentication successful."

    $since = (Get-Date).AddDays(-$days).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    $timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'

    # ==========================================================================
    # Table 1: msdyn_aievents
    # ==========================================================================
    Write-Log "--- Table 1: msdyn_aievents ---"
    $aiRecords = [System.Collections.Generic.List[object]]::new()
    $uri = "$SourceUrl/api/data/v9.2/msdyn_aievents?`$filter=createdon ge $since and msdyn_quicktest eq false&`$select=msdyn_creditconsumed,_msdyn_aimodelid_value,msdyn_eventdata,createdon&`$orderby=createdon desc"
    do {
        $resp = Invoke-DataverseRequest -Uri $uri -Headers $srcHeaders
        foreach ($r in $resp.value) { $aiRecords.Add($r) }
        $uri = $resp.'@odata.nextLink'
    } while ($uri)
    Write-Log "Retrieved $($aiRecords.Count) record(s)."

    $aiDisplay = $aiRecords | ForEach-Object {
        $ev = $null
        if ($_.msdyn_eventdata) { try { $ev = $_.msdyn_eventdata | ConvertFrom-Json } catch {} }
        [PSCustomObject]@{
            CreatedOn      = $_.createdon
            CreditConsumed = $_.msdyn_creditconsumed
            AIModelId      = $_.msdyn_aimodelidname
            FeatureName    = $ev.messageConsumption.featureName
            Units          = $ev.messageConsumption.units
            Consumption    = $ev.messageConsumption.consumption
            ConsumptionSrc = $ev.consumptionSource
            PartnerSource  = $ev.partnerSource
            ResourceName   = if ($ev.resourceName)  { $ev.resourceName }  else { "" }
            LLMModelName   = if ($ev.llmModelName)  { $ev.llmModelName }  else { "" }
        }
    }
    $aiTable = if ($aiDisplay) { $aiDisplay } else {
        [PSCustomObject]@{ CreatedOn = ""; CreditConsumed = ""; AIModelId = ""; FeatureName = ""; Units = ""; Consumption = ""; ConsumptionSrc = ""; PartnerSource = ""; ResourceName = ""; LLMModelName = "" }
    }
    Write-Host ""
    Write-Host "=== AI Events (msdyn_aievents) ==="
    Write-Host ($aiTable | Format-Table -AutoSize | Out-String)

    $aiCsvPath = ".\aievents-report-$timestamp.csv"
    $aiDisplay | Export-Csv -Path $aiCsvPath -NoTypeInformation -Encoding UTF8
    Write-Log "AI Events report saved to: $aiCsvPath"

    # ==========================================================================
    # Table 2: cat_agentusagehistories
    # ==========================================================================
    Write-Log "--- Table 2: cat_agentusagehistories ---"
    $usageRecords = [System.Collections.Generic.List[object]]::new()
    $uri = "$SourceUrl/api/data/v9.2/cat_agentusagehistories?`$filter=cat_usagedate ge $since&`$select=cat_agentid,cat_featurename,cat_usagedate,cat_billedcopilotcredits,cat_nonbilledcopilotcredits&`$orderby=cat_usagedate desc"
    do {
        $resp = Invoke-DataverseRequest -Uri $uri -Headers $srcHeaders
        foreach ($r in $resp.value) { $usageRecords.Add($r) }
        $uri = $resp.'@odata.nextLink'
    } while ($uri)
    Write-Log "Retrieved $($usageRecords.Count) record(s)."

    $usageDisplay = $usageRecords | Select-Object `
        @{N="AgentID";          E={$_.cat_agentid}},
        @{N="FeatureName";      E={$_.cat_featurename}},
        @{N="UsageDate";        E={$_.cat_usagedate}},
        @{N="BilledCredits";    E={$_.cat_billedcopilotcredits}},
        @{N="NonBilledCredits"; E={$_.cat_nonbilledcopilotcredits}}

    $usageTable = if ($usageDisplay) { $usageDisplay } else {
        [PSCustomObject]@{ AgentID = ""; FeatureName = ""; UsageDate = ""; BilledCredits = ""; NonBilledCredits = "" }
    }
    Write-Host "=== Agent Usage History (cat_agentusagehistories) ==="
    Write-Host ($usageTable | Format-Table -AutoSize | Out-String)

    $usageCsvPath = ".\usagehistory-report-$timestamp.csv"
    $usageDisplay | Export-Csv -Path $usageCsvPath -NoTypeInformation -Encoding UTF8
    Write-Log "Agent Usage History report saved to: $usageCsvPath"

    $elapsed = (Get-Date) - $startTime
    Write-Log "========================================================"
    Write-Log "Done. Duration: $([math]::Round($elapsed.TotalSeconds, 1)) seconds"
    Write-Log "========================================================"

# ==============================================================================
# Option 1: Migrate Security Role
# ==============================================================================
} else {

    $SourceUrl = Normalize-Url (Read-Host "Enter source environment URL (e.g. https://orgXXXXX.crm.dynamics.com)")
    $TargetUrl = Normalize-Url (Read-Host "Enter target environment URL (e.g. https://orgXXXXX.crm.dynamics.com)")

    $startTime = Get-Date
    Write-Log "========================================================"
    Write-Log "Security Role Migration"
    Write-Log "Source : $SourceUrl"
    Write-Log "Target : $TargetUrl"
    Write-Log "Role   : $RoleName"
    Write-Log "DryRun : $DryRun"
    Write-Log "========================================================"

    # -- Step 1: Authenticate --------------------------------------------------
    $sourceToken = Get-Token -ResourceUrl $SourceUrl
    $targetToken = Get-Token -ResourceUrl $TargetUrl
    $srcHeaders  = Build-Headers -Token $sourceToken
    $tgtHeaders  = Build-Headers -Token $targetToken
    Write-Log "Authentication successful."

    # -- Step 2: Fetch role from source ----------------------------------------
    Write-Log "Looking up role '$RoleName' in source..."
    $encodedName = [Uri]::EscapeDataString($RoleName)

    $roleResp = Invoke-DataverseRequest `
        -Uri     "$SourceUrl/api/data/v9.2/roles?`$filter=name eq '$encodedName' and _parentroleid_value eq null&`$select=roleid,name&`$top=1" `
        -Headers $srcHeaders

    if ($roleResp.value.Count -eq 0) {
        Write-Log "Role '$RoleName' not found in source. Check the name is exact (case-sensitive)." "ERROR"
        exit 1
    }

    $sourceRoleId = $roleResp.value[0].roleid
    Write-Log "Found role: '$($roleResp.value[0].name)' | ID: $sourceRoleId"

    # -- Step 3: Fetch privileges with depth from source -----------------------
    Write-Log "Fetching privileges from source role..."

    $retrieveResp   = Invoke-DataverseRequest `
        -Uri     "$SourceUrl/api/data/v9.2/RetrieveRolePrivilegesRole(RoleId=$sourceRoleId)" `
        -Headers $srcHeaders

    $rolePrivileges = $retrieveResp.RolePrivileges
    Write-Log "Found $($rolePrivileges.Count) privilege(s)."

    $depthSummary = $rolePrivileges | Group-Object -Property Depth | Select-Object Name, Count
    Write-Log "Depth breakdown:"
    $depthSummary | ForEach-Object { Write-Log "  $($_.Name): $($_.Count) privilege(s)" }

    Write-Log "Source privileges (grouped by table):"
    Show-PrivilegeTable -Privileges $rolePrivileges

    # -- Step 4: Pre-fetch ALL privileges from target into hashtable -----------
    # ✅ Optimisation 1: 1 API call instead of 1 per privilege
    $targetPrivLookup = Get-AllPrivileges -BaseUrl $TargetUrl -Headers $tgtHeaders

    # -- Step 5: Get root Business Unit in target ------------------------------
    Write-Log "Fetching root Business Unit in target..."

    $buResp     = Invoke-DataverseRequest `
        -Uri     "$TargetUrl/api/data/v9.2/businessunits?`$filter=_parentbusinessunitid_value eq null&`$select=businessunitid,name" `
        -Headers $tgtHeaders

    $rootBuId   = $buResp.value[0].businessunitid
    $rootBuName = $buResp.value[0].name
    Write-Log "Root BU: '$rootBuName' | ID: $rootBuId"

    # -- Step 6: Create or reuse role in target --------------------------------
    Write-Log "Checking if role '$RoleName' already exists in target..."

    $existingResp = Invoke-DataverseRequest `
        -Uri     "$TargetUrl/api/data/v9.2/roles?`$filter=name eq '$encodedName' and _parentroleid_value eq null&`$select=roleid&`$top=1" `
        -Headers $tgtHeaders

    if ($existingResp.value.Count -gt 0) {
        $newRoleId = $existingResp.value[0].roleid
        Write-Log "Role already exists in target (ID: $newRoleId). Privileges will be updated."
    } else {
        if ($DryRun) {
            Write-Log "[DRY RUN] Would create role '$RoleName' in target."
            $newRoleId = "dry-run-id"
        } else {
            Write-Log "Creating role '$RoleName' in target..."
            $roleBody   = @{
                name                        = $RoleName
                "businessunitid@odata.bind" = "/businessunits($rootBuId)"
            } | ConvertTo-Json

            Invoke-DataverseRequest `
                -Uri     "$TargetUrl/api/data/v9.2/roles" `
                -Method  POST `
                -Headers $tgtHeaders `
                -Body    $roleBody | Out-Null

            # POST returns 204 No Content - re-query to get the new role ID
            $createdResp = Invoke-DataverseRequest `
                -Uri     "$TargetUrl/api/data/v9.2/roles?`$filter=name eq '$encodedName' and _parentroleid_value eq null&`$select=roleid&`$top=1" `
                -Headers $tgtHeaders

            if ($createdResp.value.Count -eq 0) {
                Write-Log "Role creation appeared to succeed but role not found in target. Aborting." "ERROR"
                exit 1
            }

            $newRoleId = $createdResp.value[0].roleid
            Write-Log "Role created in target. ID: $newRoleId"
        }
    }

    # -- Step 7: Build privilege batch using cached lookup ---------------------
    Write-Log "Building privilege batch from cache..."

    $batchPrivileges = @()
    $skippedNames    = @()
    $skipCount       = 0
    $appliedPrivs    = @()

    foreach ($rp in $rolePrivileges) {
        $depthStr = $rp.Depth

        if ($depthStr -eq "None") {
            $skipCount++
            continue
        }

        # ✅ Optimisation 1: hashtable lookup - no API call
        $targetPrivId = $targetPrivLookup[$rp.PrivilegeName]

        if (-not $targetPrivId) {
            Write-Log "Privilege '$($rp.PrivilegeName)' not found in target. Skipping." "WARN"
            $skippedNames += $rp.PrivilegeName
            $skipCount++
            continue
        }

        $batchPrivileges += @{ PrivilegeId = $targetPrivId; Depth = $depthStr }
        $appliedPrivs    += $rp
    }

    Write-Log "Batch ready: $($batchPrivileges.Count) privilege(s) to apply."

    # -- Step 8: Apply all privileges in ONE API call --------------------------
    # ✅ Optimisation 2: single POST instead of 1 per privilege
    if ($DryRun) {
        Write-Log "[DRY RUN] Would apply $($batchPrivileges.Count) privilege(s) in a single batch call."
    } else {
        if ($batchPrivileges.Count -gt 0) {
            Write-Log "Applying all privileges in one batch call..."

            $privBody = @{ Privileges = $batchPrivileges } | ConvertTo-Json -Depth 5

            Invoke-DataverseRequest `
                -Uri     "$TargetUrl/api/data/v9.2/roles($newRoleId)/Microsoft.Dynamics.CRM.AddPrivilegesRole" `
                -Method  POST `
                -Headers $tgtHeaders `
                -Body    $privBody | Out-Null

            Write-Log "Batch applied successfully."
        }
    }

    # -- Summary ---------------------------------------------------------------
    $elapsed = (Get-Date) - $startTime

    Write-Log "========================================================"
    Write-Log "Migration complete."
    Write-Log "  Applied  : $($appliedPrivs.Count)"
    Write-Log "  Skipped  : $skipCount (None depth or not found in target)"
    Write-Log "  Errors   : 0"
    Write-Log "  Duration : $([math]::Round($elapsed.TotalSeconds, 1)) seconds"

    if ($skippedNames.Count -gt 0) {
        Write-Log "Privileges not found in target (table may not exist there):"
        $skippedNames | ForEach-Object { Write-Log "  - $_" }
    }

    if ($appliedPrivs.Count -gt 0) {
        $label = if ($DryRun) { "Privileges that WOULD be applied (grouped by table):" } else { "Privileges applied (grouped by table):" }
        Write-Log $label
        Show-PrivilegeTable -Privileges $appliedPrivs
    }

    if ($DryRun) {
        Write-Log ""
        Write-Log "** DRY RUN - no changes were made to target **"
        Write-Log "** Set DryRun = false to run the live migration **"
    }
    Write-Log "========================================================"

}
