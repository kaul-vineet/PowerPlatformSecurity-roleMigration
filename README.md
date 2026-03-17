# Power Platform Governance Scripts
**For the Developer Community**

---

## Scripts in This Folder

| File | Description |
|---|---|
| `Migrate-SecurityRole.ps1` | Standard version — straightforward implementation, easier to read and debug |
| `Migrate-SecurityRole-Optimized.ps1` | Optimised version — significantly faster, recommended for production use |

Both scripts now include an **interactive menu** offering two options:
- **Option 1** — Migrate a security role between environments
- **Option 2** — View and download an agent usage report

---

## How the Scripts Start

### Tenant Check

On startup, both scripts verify the active Azure CLI login before doing anything:

```
Logged in as : admin@contoso.onmicrosoft.com
Tenant ID    : xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
Tenant Name  : Contoso

Is this the correct tenant? (Y/N):
```

If `N` is entered, the script exits and displays the correct `az login` command. If Azure CLI is not logged in at all, the script exits with an error.

### Menu

```
Power Platform Tools
====================
  [1] Migrate security role
  [2] View and download agent usage report

Enter choice (1 or 2):
```

Environment URLs are prompted **after** the menu selection. You only need to enter what is relevant to your choice.

### URL Input

The script accepts environment URLs with or without `https://` — it normalises the input automatically:

```
# Both of these work:
orge71ae48e.crm.dynamics.com
https://orge71ae48e.crm.dynamics.com
```

---

## Option 1 — Migrate Security Role

### What it does

Automates the migration of a **custom Dataverse security role definition** from one Power Platform environment to another — including all its privileges and their exact access depth levels.

**Key behaviours:**
- Copies the role structure and privileges exactly as configured in the source
- Preserves the depth (scope) of every privilege — `Basic`, `Local`, `Deep`, `Global`
- If the role already exists in the target, updates its privileges rather than creating a duplicate
- Skips privileges with `None` depth
- Skips privileges that do not exist in the target (e.g. custom tables not yet deployed there)
- Does **not** migrate user or team assignments — only the role definition itself
- Supports a **dry run mode** to validate what would happen before making any changes
- Outputs a table view of privileges grouped by entity for easy review

**What it does NOT do:**
- Does not migrate Business Unit-specific role variants
- Does not assign the role to any users or teams
- Does not remove privileges from the target that are not in the source

### Prompts (Option 1)

```
Enter source environment URL: https://orgsource.crm.dynamics.com
Enter target environment URL: https://orgtarget.crm.dynamics.com
```

### Standard vs Optimised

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

### API Calls Used (Optimised)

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

## Option 2 — Agent Usage Report

### What it does

Queries two Dataverse tables for AI/agent consumption data over a specified number of days and exports each to a timestamped CSV in the current directory.

### Prompts (Option 2)

```
Enter source environment URL: https://orge71ae48e.crm.dynamics.com
Enter number of days to report on (e.g. 7 for last 7 days): 30
```

Only the **source** environment is queried. No target environment is needed.

### Table 1 — `msdyn_aievents`

Contains AI event records generated when Copilot Studio agents and AI Builder features are invoked.

**Filter applied:** `createdon ge <since date> and msdyn_quicktest eq false`
(test runs are excluded)

**Output columns:**

| Column | Source | Notes |
|---|---|---|
| `CreatedOn` | `createdon` | Timestamp of the event |
| `CreditConsumed` | `msdyn_creditconsumed` | Credits consumed by this event |
| `AIModelId` | `msdyn_aimodelidname` | Name of the AI model used |
| `FeatureName` | `eventdata.messageConsumption.featureName` | Feature that consumed credits |
| `Units` | `eventdata.messageConsumption.units` | Unit count |
| `Consumption` | `eventdata.messageConsumption.consumption` | Consumption value |
| `ConsumptionSrc` | `eventdata.consumptionSource` | Source of consumption (e.g. `Api`) |
| `PartnerSource` | `eventdata.partnerSource` | Partner source (e.g. `MicrosoftCopilotStudio`) |
| `ResourceName` | `eventdata.resourceName` | Agent/resource name — present in Version 1 events only |
| `LLMModelName` | `eventdata.llmModelName` | LLM model name — present in Version 1 events only |

**Two event data formats are handled automatically:**

Version 1 (Copilot Studio agent invocations):
```json
{
  "messageConsumption": { "featureName": "", "units": 0, "consumption": 0 },
  "resourceName": "Fx Research Agent",
  "botSchemaName": "crf98_fedExResearchAgent",
  "consumptionSource": "Api",
  "partnerSource": "MicrosoftCopilotStudio",
  "llmModelName": "gpt-41-mini-2025-04-14"
}
```

Version 2 (AI Builder / other AI tools):
```json
{
  "messageConsumption": { "featureName": "Text and generative AI tools (premium)", "units": 1, "consumption": 10 },
  "consumptionSource": "Api",
  "partnerSource": "DynamicCodeInterpreter"
}
```

`ResourceName` and `LLMModelName` are empty for Version 2 records.

**CSV output:** `aievents-report-YYYYMMDD-HHmmss.csv`

---

### Table 2 — `cat_agentusagehistories`

Contains aggregated daily agent usage data populated by the **Power CAT Copilot Studio Kit AgentInventoryUsage** solution.

**Filter applied:** `cat_usagedate ge <since date>`

**Output columns:**

| Column | Source field | Description |
|---|---|---|
| `AgentID` | `cat_agentid` | Unique identifier of the Copilot agent |
| `FeatureName` | `cat_featurename` | Feature that consumed credits |
| `UsageDate` | `cat_usagedate` | Date of the usage entry |
| `BilledCredits` | `cat_billedcopilotcredits` | Copilot credits that were billed |
| `NonBilledCredits` | `cat_nonbilledcopilotcredits` | Copilot credits consumed but not billed |

**Note:** This table is populated by the AgentInventoryUsage solution from the [Power CAT Copilot Studio Kit](https://github.com/microsoft/Power-CAT-Copilot-Studio-Kit). If the solution is not installed, the table will be empty.

**CSV output:** `usagehistory-report-YYYYMMDD-HHmmss.csv`

---

### Empty Results

If no records are found for the selected period, both tables display with column headers and an empty row — the script does not error. CSVs are still created (header row only).

---

## Prerequisites

**1. Azure CLI**
Download from: https://aka.ms/installazurecliwindows

Verify:
```powershell
az --version
```

**2. PowerShell 5.1 or later** (built into Windows 10/11)

Verify:
```powershell
$PSVersionTable.PSVersion
```

**3. Permissions**
- For role migration: **System Administrator** role in both source and target environments
- For usage report: **System Administrator** or read access to `msdyn_aievent` and `cat_agentusagehistory` tables

---

## How to Run

**Step 1: Set execution policy (one-time)**
```powershell
Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned
```

**Step 2: Log in to Azure CLI**
```powershell
az login --tenant <your-tenant-id>
```

**Step 3: Navigate to the script folder**
```powershell
cd "C:\path\to\script"
```

**Step 4: Run**
```powershell
.\Migrate-SecurityRole-Optimized.ps1
```

The script will prompt for tenant confirmation, menu choice, and environment URLs in sequence.

---

## Finding Your Environment URLs

```powershell
$token   = (az account get-access-token --resource "https://service.powerapps.com/" --query accessToken -o tsv).Trim()
$headers = @{ Authorization = "Bearer $token"; Accept = "application/json" }
(Invoke-RestMethod -Uri "https://api.bap.microsoft.com/providers/Microsoft.BusinessAppPlatform/environments?api-version=2023-06-01" -Headers $headers).value |
    Select-Object @{N="Name"; E={$_.properties.displayName}}, @{N="URL"; E={$_.properties.linkedEnvironmentMetadata.instanceUrl}} |
    Format-Table -AutoSize
```

---

## Log Levels

| Prefix | Meaning |
|---|---|
| `[INFO]` | Normal progress message |
| `[WARN]` | Non-fatal issue — record skipped |
| `[ERROR]` | Fatal error — script will stop |
| `Calling: GET/POST ...` | API call being made |
| `FAILED: ...` | API call failed with HTTP status and error detail |

---

## Common Errors

| Error | Cause | Fix |
|---|---|---|
| `401 Unauthorized` | Token empty or expired | Re-run `az login` |
| `403 Forbidden - missing prvCreateRole` | Account not System Admin in target | Assign System Administrator role |
| `Role not found` | Name mismatch (case-sensitive) | Run role list query to get exact name |
| `az not recognized` | Azure CLI not installed / PATH not updated | Restart PowerShell after install |
| `AADSTS70011 scope invalid` | Environment URL entered without `https://` | Script now normalises this automatically |
| `Resource not found for segment '...'` | Table does not exist in the environment | Verify the solution containing the table is installed |

---

## Automation Options

| Option | Trigger | Needs Local Machine | Auth Method | Cost | Best For |
|---|---|---|---|---|---|
| Power Automate Desktop | Manual / Schedule | Yes | az login | PAD licence | Quick on-demand |
| Azure DevOps Pipeline | Release / Manual | No | Service Principal | Azure DevOps licence | Enterprise ALM teams |
| GitHub Actions | Push / Manual | No | Service Principal | Free tier available | GitHub-based teams |
| Azure Automation | Schedule / Webhook | No | Managed Identity | 500 min/month free | Fully cloud, no machine |
| Task Scheduler | Schedule | Yes | Service Principal | Free | Simple, lightweight |
