# PowerPlatformSecurity-roleMigration

Automate the migration of **Power Platform / Dataverse security roles and role assignments** between environments using PowerShell scripts and a GitHub Actions workflow.

---

## Overview

This repository provides:

| File | Purpose |
|------|---------|
| `scripts/Export-SecurityRoles.ps1` | Export security role definitions and user-to-role assignments from a **source** Dataverse environment |
| `scripts/Import-SecurityRoles.ps1` | Import role assignments into a **target** Dataverse environment |
| `.github/workflows/migrate-security-roles.yml` | GitHub Actions workflow that orchestrates the full migration end-to-end |

---

## Prerequisites

- **PowerShell 7+** (cross-platform; available on Windows, macOS, and Linux)
- An **Azure AD app registration** with:
  - The *Dataverse user* application role granted in both source and target environments
  - `client_credentials` grant type enabled (client secret)
- The service principal must have the **System Administrator** security role in both environments so it can read/write role assignments

### GitHub Secrets

Configure the following secrets in your repository (**Settings → Secrets and variables → Actions**):

| Secret | Description |
|--------|-------------|
| `TENANT_ID` | Azure AD tenant ID |
| `CLIENT_ID` | Azure AD application (client) ID |
| `CLIENT_SECRET` | Client secret for the Azure AD application |

---

## Usage

### Option A — GitHub Actions (recommended)

1. Navigate to **Actions → Migrate Power Platform Security Roles**.
2. Click **Run workflow** and provide:
   - **Source environment URL** – the Dataverse org you want to copy roles *from*
   - **Target environment URL** – the Dataverse org you want to copy roles *into*
   - **What-If mode** – set to `true` to preview changes without applying them
3. The exported role data is uploaded as a workflow artifact (`security-role-export`) for audit purposes.

### Option B — Run scripts locally

**Export from source:**

```powershell
./scripts/Export-SecurityRoles.ps1 `
    -EnvironmentUrl "https://source-org.crm.dynamics.com" `
    -TenantId       "<tenant-id>" `
    -ClientId       "<client-id>" `
    -ClientSecret   "<client-secret>" `
    -OutputPath     "./output"
```

**Import into target:**

```powershell
./scripts/Import-SecurityRoles.ps1 `
    -EnvironmentUrl "https://target-org.crm.dynamics.com" `
    -TenantId       "<tenant-id>" `
    -ClientId       "<client-id>" `
    -ClientSecret   "<client-secret>" `
    -InputPath      "./output"
```

Add `-WhatIf` to the import command to preview assignments without applying them:

```powershell
./scripts/Import-SecurityRoles.ps1 ... -WhatIf
```

---

## Output files

| File | Description |
|------|-------------|
| `output/SecurityRoles.json` | Full role definitions with privileges from the source environment |
| `output/SecurityRoleAssignments.csv` | User-to-role mapping (columns: `UserEmail`, `UserName`, `RoleName`, `RoleId`, `UserId`) |

---

## How it works

```
Export-SecurityRoles.ps1                Import-SecurityRoles.ps1
─────────────────────────────           ─────────────────────────────────────
1. Authenticate via client credentials  1. Authenticate via client credentials
2. Fetch all security roles             2. Build user lookup  (by e-mail)
3. Fetch privileges per role            3. Build role lookup  (by name)
4. Write SecurityRoles.json             4. Load SecurityRoleAssignments.csv
5. Fetch user-role assignments          5. For each row:
6. Write SecurityRoleAssignments.csv       a. Resolve user & role in target
                                           b. Skip if assignment already exists
                                           c. POST association via Web API
```

Users are matched by **e-mail address** so the mapping is independent of internal GUIDs.  
Roles are matched by **name**. Deploy role definitions to the target environment (via solution import) *before* running the import script.

---

## Security considerations

- Store credentials exclusively in GitHub Secrets or a secrets manager — never hard-code them.
- The service principal only needs the **System Administrator** role scoped to the environments being migrated.
- Export artifacts contain user e-mail addresses; handle them according to your organisation's data-handling policy.

