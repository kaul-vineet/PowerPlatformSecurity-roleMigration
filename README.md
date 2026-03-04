# Dataverse Security Role Migration Script
**For the Developer Community**

---

## Scripts in This Folder

| File | Description |
|---|---|
| `Migrate-SecurityRole.ps1` | Standard version — straightforward implementation, easier to read and debug |
| `Migrate-SecurityRole-Optimized.ps1` | Optimised version — significantly faster, recommended for production use |

---

### Migrate-SecurityRole.ps1 — Standard Version

This is the baseline script. For each privilege on the role it makes **two individual API calls** — one to look up the privilege by name in the target environment, and one to apply it. This means a role with 182 privileges results in approximately **364 API calls**.

**When to use:**
- Learning how the migration works step by step
- Debugging — each privilege is processed and logged individually making it easy to trace failures
- Roles with a small number of privileges (under ~30)

**API call pattern:**
```
For each privilege (e.g. 182 times):
  GET  /privileges?$filter=name eq 'prvReadAccount'   ← look up in target
  POST /roles(id)/AddPrivilegesRole                    ← apply one privilege
                                             Total ≈ 364 API calls
```

---

### Migrate-SecurityRole-Optimized.ps1 — Optimised Version

This version introduces two key optimisations that reduce the total API calls from ~364 down to ~6, regardless of how many privileges the role has.

**Optimisation 1 — Pre-fetch all privileges into a hashtable**
Instead of querying the target for each privilege individually, the script fetches all privileges from the target in a single paginated call and stores them in an in-memory `name → id` hashtable. Each subsequent lookup is an O(1) in-memory operation with no API call.

**Optimisation 2 — Batch privilege assignment**
Instead of calling `AddPrivilegesRole` once per privilege, the script builds an array of all privileges and sends them all in a **single POST call**. The Dataverse API accepts an array, so the entire role is applied in one request.

**Additional features over the standard version:**
- Privilege table display grouped by entity (Create / Read / Write / Delete / Append / AppendTo / Assign / Share)
- Execution duration logged in the summary
- OData pagination handled automatically when pre-fetching privileges

**When to use:**
- Production migrations
- Roles with a large number of privileges
- Automated pipelines where speed matters

**API call pattern:**
```
GET  /roles                         ← find source role        (1 call)
GET  /RetrieveRolePrivilegesRole    ← get source privileges   (1 call)
GET  /privileges?$top=5000          ← cache all target privs  (1 call)
GET  /businessunits                 ← get root BU             (1 call)
GET  /roles                         ← check target role       (1 call)
POST /roles(id)/AddPrivilegesRole   ← apply ALL privileges    (1 call)
                                                     Total ≈ 6 API calls
```

---

### Side-by-Side Comparison

| | `Migrate-SecurityRole.ps1` | `Migrate-SecurityRole-Optimized.ps1` |
|---|---|---|
| API calls (182 privileges) | ~364 | ~6 |
| Privilege lookup | 1 GET per privilege | In-memory hashtable |
| Privilege assignment | 1 POST per privilege | 1 batch POST for all |
| OData pagination | No | Yes |
| Per-entity table display | No | Yes |
| Execution time | ~3-5 mins | ~5-10 secs |
| Error granularity | Per privilege | Whole batch fails or succeeds |
| Best for | Debugging / learning | Production / automation |

---

## 1. What It Does

This PowerShell script automates the migration of a **custom Dataverse security role definition** from one Power Platform environment to another — including all its privileges and their exact access depth levels.

### Key behaviours

- Copies the **role structure and privileges** exactly as configured in the source
- Preserves the **depth (scope)** of every privilege — `Basic`, `Local`, `Deep`, `Global`
- If the role **already exists** in the target, it updates its privileges rather than creating a duplicate
- Skips privileges with `None` depth (no-access entries carry no value when migrating)
- Skips privileges that do not exist in the target (e.g. custom tables not yet deployed there)
- Does **not** migrate user or team assignments — only the role definition itself
- Supports a **dry run mode** to validate what would happen before making any changes
- Outputs a **table view** of privileges grouped by entity for easy review

### What it does NOT do

- Does not migrate **Business Unit-specific** role variants (child BU roles are not solution-aware)
- Does not assign the role to any users or teams
- Does not remove privileges from the target that are not in the source

---

## 2. Concepts Behind Dataverse Security Roles and Privileges

### Security Roles

A **Security Role** in Dataverse is a collection of privileges that defines what a user can do in an environment. Every user must have at least one security role assigned to access Dataverse data.

Roles are **environment-specific** — a role in your Dev environment does not automatically exist in UAT or Production. This is the problem this script solves.

```
Environment: Dev                    Environment: Prod
┌─────────────────────┐             ┌─────────────────────┐
│ Security Role:      │  ─── ?───►  │ Security Role:      │
│ "AIB Roles"         │             │ "AIB Roles"         │
│  - Read Account     │             │  (does not exist)   │
│  - Write Contact    │             └─────────────────────┘
└─────────────────────┘
```

### Privileges

A **Privilege** is a specific permission on a specific action and entity. The naming convention is:

```
prv + Action + EntityName
e.g. prvReadAccount, prvCreateContact, prvDeleteOpportunity
```

The standard actions are:

| Action | Meaning |
|---|---|
| `Create` | Create new records |
| `Read` | View records |
| `Write` | Edit existing records |
| `Delete` | Delete records |
| `Append` | Associate this entity to another |
| `AppendTo` | Allow other entities to associate to this |
| `Assign` | Change the owner of a record |
| `Share` | Share a record with another user |

### Privilege Depth (Scope)

Every privilege on a role has a **Depth** — this controls *which records* the user can perform the action on. The depth is stored on the `RolePrivilege` junction record that links a Role to a Privilege.

```
Organisation
└── Business Unit: Sales HQ
    ├── User: John (john@contoso.com)
    │   └── John's records
    └── Business Unit: Sales North (child BU)
        └── User: Jane (jane@contoso.com)
            └── Jane's records
```

| Depth | UI Label | Scope |
|---|---|---|
| `None` | None | No access at all |
| `Basic` | User | Own records only |
| `Local` | Business Unit | Own BU records |
| `Deep` | Parent: Child Business Units | Own BU + all child BUs |
| `Global` | Organisation | All records in the org |

A single role can have **different depths per privilege**:

```
Table       Create    Read      Write     Delete
────────    ──────    ────      ─────     ──────
Account     Global    Global    Basic     None
Contact     Basic     Global    Basic     None
```

This means the user can read all Accounts (`Global`) but can only edit their own (`Basic`).

### Data Model

```
Role table                RolePrivilege (junction)       Privilege table
──────────                ────────────────────────       ───────────────
roleid (PK)  ──────────►  roleid (FK)                    privilegeid (PK)
name                      privilegeid (FK)  ◄──────────  name
businessunitid            depth  ← scope stored here     accessright
ismanaged                 roleid
```

### Business Units and Roles

Every security role belongs to a **Business Unit**. Roles at the **root (organisation-level) Business Unit** are available across the entire organisation and are the only ones that can be packaged into solutions.

Child Business Unit roles cannot be added to solutions and must be created manually in each environment.

---

## 3. How the Script Works

### Approach

Rather than using the Power Platform solution framework, this script uses the **Dataverse Web API** directly. This gives full control and works across tenants.

### API Calls Used

| Step | API Call | Purpose |
|---|---|---|
| 1 | `GET /roles?$filter=name eq '...'` | Find the role in source by name |
| 2 | `GET /RetrieveRolePrivilegesRole(RoleId=...)` | Get all privileges with exact depth |
| 3 | `GET /privileges?$top=5000` | Pre-fetch all target privileges into a hashtable |
| 4 | `GET /businessunits?$filter=_parentbusinessunitid_value eq null` | Get root BU in target |
| 5 | `GET /roles?$filter=name eq '...'` | Check if role exists in target |
| 6 | `POST /roles` | Create role in target (if it does not exist) |
| 7 | `POST /roles(id)/Microsoft.Dynamics.CRM.AddPrivilegesRole` | Apply all privileges in one batch |

### Key Design Decisions

**Why `RetrieveRolePrivilegesRole` instead of `roleprivileges_association`?**
The OData navigation property `roleprivileges_association` does not return the depth value. `RetrieveRolePrivilegesRole` is a Dataverse function that returns `PrivilegeName`, `PrivilegeId`, and `Depth` together — exactly what we need.

**Why look up privileges by name instead of ID?**
Privilege IDs (GUIDs) are environment-specific. The same privilege `prvReadAccount` will have a different GUID in Dev vs Prod. Names like `prvReadAccount` are consistent across all environments and are safe to use as a lookup key.

**Why pre-fetch all target privileges into a hashtable?**
Fetching privileges one by one (182 individual GET requests) is slow. Instead, the script fetches all privileges in a single paginated call, stores them in a `name → id` hashtable, and then does O(1) lookups in memory. This reduces ~182 API calls to 1.

**Why batch `AddPrivilegesRole`?**
The `AddPrivilegesRole` action accepts an array of privileges. Instead of calling it once per privilege (182 POSTs), the script sends all privileges in a single POST. This reduces ~182 API calls to 1.

**Total API calls: ~6 regardless of how many privileges the role has.**

### Authentication

The script uses **Azure CLI** (`az account get-access-token`) to obtain a Bearer token for the Dataverse Web API. The token is scoped to the specific environment URL (e.g. `https://orgxxxxxxxx.crm.dynamics.com`) and is refreshed automatically by Azure CLI on each call.

---

## 5. How to Run Locally

### Prerequisites

Install the following on your machine:

**1. Azure CLI**
Download from: https://aka.ms/installazurecliwindows
After installing, restart PowerShell to reload your PATH.

Verify installation:
```powershell
az --version
```

**2. PowerShell 5.1 or later** (built into Windows 10/11)

Verify:
```powershell
$PSVersionTable.PSVersion
```

**3. Your account must have the System Administrator security role** in both source and target environments.

Verify at: `https://admin.powerplatform.microsoft.com → Environments → Settings → Users + permissions → Users`

---

### Setup

**Step 1: Set script execution policy (one-time)**

Open PowerShell as Administrator and run:
```powershell
Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned
```
Type `Y` to confirm.

**Step 2: Log in to Azure CLI**

```powershell
az login
```
A browser window opens. Sign in with your Microsoft 365 / Power Platform account.

If your organisation has multiple tenants, specify yours explicitly:
```powershell
az login --tenant yourdomain.onmicrosoft.com
```

Verify you are logged in to the correct account and tenant:
```powershell
az account show
```
Check that `user.name` is your account and `tenantId` matches your Power Platform tenant.

**Step 3: Find your environment URLs**

Run this to list all environments in your tenant:
```powershell
$token   = (az account get-access-token --resource "https://service.powerapps.com/" --query accessToken -o tsv).Trim()
$headers = @{ Authorization = "Bearer $token"; Accept = "application/json" }

$envs = Invoke-RestMethod `
    -Uri     "https://api.bap.microsoft.com/providers/Microsoft.BusinessAppPlatform/environments?api-version=2023-06-01" `
    -Headers $headers

$envs.value | Select-Object `
    @{N="Name"; E={$_.properties.displayName}}, `
    @{N="URL";  E={$_.properties.linkedEnvironmentMetadata.instanceUrl}} `
| Format-Table -AutoSize
```

**Step 4: Find the exact role name**

```powershell
$SourceUrl = "https://yourorg.crm.dynamics.com"
$token     = (az account get-access-token --resource $SourceUrl --query accessToken -o tsv).Trim()
$headers   = @{
    Authorization      = "Bearer $token"
    "OData-MaxVersion" = "4.0"
    "OData-Version"    = "4.0"
    Accept             = "application/json"
}

$roles = Invoke-RestMethod `
    -Uri     "$SourceUrl/api/data/v9.2/roles?`$filter=_parentroleid_value eq null&`$select=name,ismanaged&`$orderby=name asc" `
    -Headers $headers

$roles.value | Select-Object name, ismanaged | Format-Table -AutoSize
```

Custom roles show `ismanaged = False`.

**Step 5: Update the script parameters**

Open `Migrate-SecurityRole.ps1` and update the top section:
```powershell
$SourceUrl = "https://yoursource.crm.dynamics.com"
$TargetUrl = "https://yourtarget.crm.dynamics.com"
$RoleName  = "Your Role Name Here"   # exact name, case-sensitive
$DryRun    = $true                   # always start with true
```

---

### Running the Script

**Step 1: Navigate to the script folder**
```powershell
cd "C:\path\to\your\script"
```

**Step 2: Dry run first**

Make sure `$DryRun = $true` then run:
```powershell
.\Migrate-SecurityRole.ps1
```

**Step 3: Review the output**

A successful dry run looks like:
```
[INFO] Authentication successful.
[INFO] Found role: 'AIB Roles' | ID: xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
[INFO] Found 182 privilege(s).
[INFO] Depth breakdown:
[INFO]   Global: 95 privilege(s)
[INFO]   Basic: 78 privilege(s)
[INFO]   None: 9 privilege(s)

Table          Create    Read      Write     Delete    Append    AppendTo  Assign    Share
─────────────  ──────    ────      ─────     ──────    ──────    ────────  ──────    ─────
Account        Global    Global    Basic     None      Basic     Basic     -         -
Contact        Basic     Global    Basic     None      Basic     Basic     -         -

[INFO] Batch ready: 173 privilege(s) to apply.
[INFO] [DRY RUN] Would apply 173 privilege(s) in a single batch call.
[INFO] Applied  : 173
[INFO] Skipped  : 9
[INFO] Duration : 4.2 seconds
[INFO] ** DRY RUN - no changes were made to target **
```

**Step 4: Live run**

Change `$DryRun = $false` and run again:
```powershell
.\Migrate-SecurityRole.ps1
```

**Step 5: Verify in Power Platform**

1. Go to `https://make.powerapps.com`
2. Switch to the **target environment**
3. Settings → Advanced Settings → Security → Security Roles
4. Open your role and verify privileges match the source

---

### Reading the Logs

| Log prefix | Meaning |
|---|---|
| `[INFO]` | Normal progress message |
| `[WARN]` | Non-fatal issue — privilege skipped (e.g. table missing in target) |
| `[ERROR]` | Fatal error — script will stop |
| `Calling: GET/POST ...` | API call being made |
| `FAILED: ...` | API call failed with HTTP status and error detail |

---

### Common Errors

| Error | Cause | Fix |
|---|---|---|
| `401 Unauthorized` | Token empty or expired | Re-run `az login` |
| `403 Forbidden - missing prvCreateRole` | Account not System Admin in target | Assign System Administrator role |
| `Role not found` | Name mismatch (case-sensitive) | Run role list query to get exact name |
| `az not recognized` | Azure CLI not installed / PATH not updated | Restart PowerShell after install |

---

## 6. Options to Automate

### Option A: Power Automate Desktop

Best for: **on-demand manual runs with no infrastructure setup needed.**

**Setup:**
1. Install Power Automate Desktop from https://aka.ms/pad
2. Open PAD → New Flow
3. Add a **"Run PowerShell script"** action
4. Replace the `$SourceUrl`, `$TargetUrl`, `$RoleName` lines with PAD variables:
   ```powershell
   $SourceUrl = "%SourceUrl%"
   $TargetUrl = "%TargetUrl%"
   $RoleName  = "%RoleName%"
   $DryRun    = $false
   ```
5. Add **Set Variable** actions before the script for each parameter
6. Set the timeout to at least `120` seconds
7. Add an **If** action after to check `%ScriptError%` and display results

**Important:** Azure CLI must be installed on the machine and `az login` must have been run at least once.

---

### Option B: Azure DevOps Pipeline

Best for: **teams deploying across environments as part of a release pipeline.**

**Setup:**
1. Store `Migrate-SecurityRole.ps1` in your Azure DevOps repository
2. Create a **Service Principal** in Azure AD with access to both environments
3. Add the service principal as **System Administrator** in both Dataverse environments
4. Create a Service Connection in Azure DevOps (Project Settings → Service Connections → Azure Resource Manager)
5. Create a pipeline file:

```yaml
# azure-pipelines.yml
trigger: none

parameters:
  - name: RoleName
    type: string
    default: 'AIB Roles'
  - name: DryRun
    type: boolean
    default: true

jobs:
- job: MigrateRole
  pool:
    vmImage: windows-latest
  steps:
  - task: AzureCLI@2
    displayName: 'Migrate Security Role'
    inputs:
      azureSubscription: 'your-service-connection'
      scriptType: ps
      scriptLocation: scriptPath
      scriptPath: '$(Build.SourcesDirectory)/Migrate-SecurityRole.ps1'
    env:
      ROLE_NAME: ${{ parameters.RoleName }}
      DRY_RUN:   ${{ parameters.DryRun }}
```

6. Update the script to read from environment variables:
   ```powershell
   $RoleName = if ($env:ROLE_NAME) { $env:ROLE_NAME } else { "AIB Roles" }
   $DryRun   = if ($env:DRY_RUN -eq "true") { $true } else { $false }
   ```

---

### Option C: GitHub Actions

Best for: **teams using GitHub for source control who want migration triggered on a release.**

**Setup:**
1. Store the script in your GitHub repository
2. Create a Service Principal:
   ```bash
   az ad sp create-for-rbac --name "role-migration-sp" --sdk-auth
   ```
3. Add the service principal as System Administrator in both Dataverse environments
4. Add secrets to your GitHub repository (Settings → Secrets → Actions):
   - `AZURE_CLIENT_ID`
   - `AZURE_CLIENT_SECRET`
   - `AZURE_TENANT_ID`
   - `SOURCE_URL`
   - `TARGET_URL`

5. Create the workflow file:

```yaml
# .github/workflows/migrate-role.yml
name: Migrate Security Role

on:
  workflow_dispatch:
    inputs:
      role_name:
        description: 'Exact name of the role to migrate'
        required: true
        default: 'AIB Roles'
      dry_run:
        description: 'Dry run only (true/false)'
        required: true
        default: 'true'

jobs:
  migrate:
    runs-on: windows-latest
    steps:
      - uses: actions/checkout@v3

      - name: Login to Azure
        run: |
          az login --service-principal `
            -u ${{ secrets.AZURE_CLIENT_ID }} `
            -p ${{ secrets.AZURE_CLIENT_SECRET }} `
            --tenant ${{ secrets.AZURE_TENANT_ID }}

      - name: Run Migration
        shell: pwsh
        run: .\Migrate-SecurityRole.ps1
        env:
          SOURCE_URL: ${{ secrets.SOURCE_URL }}
          TARGET_URL: ${{ secrets.TARGET_URL }}
          ROLE_NAME:  ${{ github.event.inputs.role_name }}
          DRY_RUN:    ${{ github.event.inputs.dry_run }}
```

---

### Option D: Azure Automation Runbook

Best for: **fully cloud-hosted, scheduled or event-driven execution with no local machine needed.**

**Setup:**
1. Create an **Azure Automation Account** in the Azure Portal
2. Enable a **System-assigned Managed Identity** on the Automation Account
3. Grant the Managed Identity **System Administrator** in both Dataverse environments
4. Replace Azure CLI token fetch in the script with Managed Identity token fetch:

```powershell
# Replace Get-Token function with this for Managed Identity:
function Get-Token {
    param([string]$ResourceUrl)
    $tokenResp = Invoke-RestMethod `
        -Uri     "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=$ResourceUrl" `
        -Headers @{ Metadata = "true" }
    return $tokenResp.access_token
}
```

5. Upload the script as a **PowerShell Runbook**
6. Publish the runbook
7. Add a **Schedule** (daily / on-demand) or trigger via webhook from Power Automate

**Cost:** Azure Automation gives 500 free job-minutes per month.

---

### Option E: Windows Task Scheduler

Best for: **simple scheduled runs on an always-on machine (e.g. a build server).**

**Setup:**
1. Ensure `az login` has been run on the machine with a service principal:
   ```powershell
   az login --service-principal `
     -u <clientId> -p <clientSecret> --tenant <tenantId>
   ```
2. Open **Task Scheduler** → Create Task
3. Configure:
   - **General:** Run whether user is logged on or not
   - **Trigger:** Set your schedule (daily, weekly, on release event)
   - **Action:** Start a program
     - Program: `powershell.exe`
     - Arguments: `-NonInteractive -File "C:\Scripts\Migrate-SecurityRole.ps1"`
4. Test by running the task manually first

---

### Automation Options Comparison

| Option | Trigger | Needs Local Machine | Auth Method | Cost | Best For |
|---|---|---|---|---|---|
| Power Automate Desktop | Manual / Schedule | Yes | az login | PAD licence | Quick on-demand |
| Azure DevOps Pipeline | Release / Manual | No | Service Principal | Azure DevOps licence | Enterprise ALM teams |
| GitHub Actions | Push / Manual | No | Service Principal | Free tier available | GitHub-based teams |
| Azure Automation | Schedule / Webhook | No | Managed Identity | 500 min/month free | Fully cloud, no machine |
| Task Scheduler | Schedule | Yes | Service Principal | Free | Simple, lightweight |

---

### Recommended Architecture for Enterprise

```
Developer makes role changes in Dev
            │
            ▼
Commits to feature branch in Git repo
            │
            ▼
Pull Request merged to main
            │
            ▼
Azure DevOps / GitHub Actions pipeline triggers
            │
            ├──► Migrate role Dev → UAT   (DryRun = false)
            │
            └──► After UAT sign-off:
                 Migrate role UAT → Prod  (DryRun = false)
```

This gives you a full audit trail (git history), approvals (PR reviews), and repeatable automated deployments.
