# AVD Host Manager — Design

Status: design agreed in a grilling session on 2026-12-08. Slice 1 (read-only quick-tier dashboard) and
slice 2 (remediation engine, 15 remediations, batches with waves, audit log, permission probe, credential
providers Prompt/KeyVault/SecretManagement) built, and slice 3 (deep tier: Run Command health
checks, deep-check cache, "Ready" state, disk cleanup, on-VM Intune sync), slice 4 (user lookup,
§8), slice 5 (reports, §9), slice 6 (agent update window, Q26) slice 7 (Intune through Graph,
§7) and slice 8 (Log Analytics, Q12). None tested against real Azure yet. Deferred by design:
third-party app installs, BeyondTrust provider, shared audit sink.
Decision numbers (Q1…Q37) refer to that session and are kept so later changes can cite them.

## 1. Purpose

A PowerShell GUI tool for operators who manage **personal (single-session, persistent) Azure Virtual
Desktop host pools**, where each VM is permanently assigned to one user. It finds every session host
that is not truly ready for its user, explains why, and offers remediation — per VM or in batches —
without opening an RDP session to the VM (Run Command and the AVD / Azure control plane only).

Target environment at time of design: 2 host pools — production (~300 VMs) and an image-test pool
(<10 VMs). The tool must not hard-code any tenant, subscription, pool or user: anyone with access to an
AVD environment can sign in and use it.

## 2. Platform and packaging

| Decision | Choice |
|---|---|
| Runtime (Q1) | **PowerShell 7.4+ only.** Launcher checks for PS 7 and required modules and offers a CurrentUser install. |
| GUI (Q2) | **WPF**, XAML loaded at runtime. Main view = sortable/filterable grid of session hosts + detail/remediation pane. |
| Distribution (Q27) | Module folder + `Start-AVDHostManager.ps1`, shipped as a zip; Authenticode-signed if a code-signing cert is available, otherwise README covers `Unblock-File` / execution policy. |
| Repo (Q34) | Private GitHub repo `AVDHostManager`; `main` = releases, `dev` = work in progress. |
| Two-machine workflow (Q35–Q37) | The Mac builds and runs mocked tests in a local Windows VM. The work laptop (Claude on Bedrock) runs live tests from a company enterprise GitHub copy, fixes small bugs, and sends sanitized changes back to the personal repo. See `docs/HANDOFF.md`. |

Required modules: `Az.Accounts`, `Az.Resources`, `Az.Compute`, `Az.DesktopVirtualization`,
`Az.ResourceGraph`, `Az.OperationalInsights`, `Az.KeyVault`. Optional: `Microsoft.Graph.Authentication`
+ `Microsoft.Graph.DeviceManagement` (Intune), `Microsoft.PowerShell.SecretManagement`. Tests: `Pester` 5.

## 3. Sign-in, discovery and permissions

- **Sign-in (Q4):** interactive browser by default, device-code option. Sign-in runs on a background
  thread so the window stays responsive, so it uses the system browser rather than WAM by default
  (`SignIn.UseWam` setting turns WAM on). Tenant picker when the account
  sees more than one tenant.
- **Discovery:** Azure Resource Graph across all accessible subscriptions → host pools → session hosts →
  VMs. Fast at hundreds of VMs.
- **Host pool scope (Q5):** personal pools only by default; a "show pooled pools" toggle lists pooled
  pools read-only.
- **Permissions (Q3):** at sign-in, read the operator's effective permissions per subscription / host
  pool. Actions the operator cannot perform are greyed out with a tooltip naming the missing permission
  (e.g. `Microsoft.Compute/virtualMachines/runCommand/action`,
  `Microsoft.DesktopVirtualization/hostpools/sessionhosts/write`). Read-only users still get the dashboard.

## 4. Health model

### 4.1 Two tiers (Q19)

- **Quick tier — all VMs, seconds, control plane only:** AVD session host status and health-check
  results, agent version, last heartbeat, `AllowNewSession` (drain), assigned user, user sessions and
  their states, VM power state, VM provisioning/extension status, host pool settings.
- **Deep tier — Run Command, minutes:** disk space, pending reboot, Windows Update / Intune state, agent
  services and event-log errors, SxS listener (`qwinsta`), `quser` logons, join state (`dsregcmd /status`,
  `Test-ComputerSecureChannel`). Runs on selected VMs, on VMs the quick tier flags, or as a "scan all"
  job. Concurrency default 20–25, configurable. Results cached locally with a timestamp; staleness shown.
- **Refresh (Q11):** on open / Refresh button, plus auto-refresh of the quick tier while the GUI is open.
  Every check is a standalone function so an unattended (scheduled / runbook) mode can be added later.
- **Log Analytics (Q12):** if the host pool's diagnostic settings point at a workspace, query `WVDErrors`
  / `WVDConnections` for real connection-failure reasons. Otherwise fall back to on-VM checks.
  As built (slice 8, `LogAnalytics/LogAnalytics.ps1`): the workspace comes from the pool's diagnostic
  settings (`Connection` and `Error` categories, or `allLogs`). Queries run through ARM
  (`{workspace}/api/query`), so Log Analytics Reader on the workspace is enough; no extra sign-in.
  Every refresh (setting `LogAnalytics.Enabled`, window `LogAnalytics.Hours`, default 24) runs two KQL
  queries limited to the pool's host names and assigned users: `WVDErrors` (connection errors, plus any
  error of those users) joined to `WVDConnections` for the session host, and the last `Connected` per
  host. Errors without a session host (AVD had not picked one yet) count against the user's desktop.
  `ConnectionFailing` (Warning): the last attempt failed, with code, message and, for Azure-side
  errors, the correlation id for Microsoft. `ConnectionErrorsRecent` (Info): failures followed by a
  successful connection. Grid column "Last connection"; Connections section in the side panel; CSV and
  HTML columns. No workspace, logs off, or no permission: the side panel says so; failures never stop
  a refresh.

### 4.2 "Ready" definition

A VM is **Ready** only if all hold: running, or deallocated with Start VM on Connect enabled; status
`Available`; all AVD health checks pass; `AllowNewSession = true`; exactly one assigned user; at most one
session and it belongs to the assigned user; deep checks clean (or not yet run → shown as "quick-OK").

### 4.3 State catalogue and remediation (Q21)

Remediations are listed least-disruptive first; "Fix recommended" runs the first applicable one.

| # | State | Detection | Remediation ladder |
|---|---|---|---|
| 1 | Health unknown / NoHeartbeat / Unavailable | Status, last heartbeat | Restart RDAgent + BootLoader services → restart VM → reinstall agent |
| 2 | UpgradeFailed / stuck Upgrading | Status, agent version vs pool, MSI failures in event log | Reinstall agent in place → remove & re-register (manual) |
| 3 | SxSStackListenerNotReady | Health check, `qwinsta` | Reinstall SxS stack → restart VM |
| 4 | NotJoinedToDomain / DomainTrustRelationshipLost | Health check, `dsregcmd /status`, secure channel test | AD DS: repair secure channel (needs credential, §6). Entra ID: reinstall AADLoginForWindows extension + rejoin. Hybrid: both + trigger device sync |
| 5 | Multiple sessions on a single-session host | >1 session record | List with user/state; log off / remove extras |
| 6 | Stuck session (AVD record with no matching logon on VM) | AVD sessions vs `quser` | Remove AVD session record → logoff on VM → restart agent |
| 7 | Session from a non-assigned user | Session UPN vs assigned UPN | Log off with warning; flagged in audit log |
| 8 | Drain mode left on | `AllowNewSession = false` | Re-enable new sessions |
| 9 | No assigned user / assignment problem | Empty `AssignedUser`, user not in app group | Assign / reassign user, check app group |
| 10 | Low disk | Deep tier, C: free space | Safe cleanup (§4.4) |
| 11 | Pending reboot / WU failures / OS build behind | Registry flags, event log, build | Reboot (session rules apply) → trigger Intune sync |
| 12 | Deallocated without Start VM on Connect | Power state + pool setting | Start VM, or enable Start VM on Connect on the pool |
| 13 | VM provisioning / extension failures | VM instance view | Reapply → redeploy (last resort, warning) |
| 14 | VM not found (session host points to a deleted VM) | VM missing from Resource Graph | Remove session host record |
| 15 | VM stopped but not deallocated (still billed) | Power state `stopped` | Start VM (Start VM on Connect also works) |
| 16 | Agent heartbeat old | `LastHeartBeat` older than threshold while `Available` | Restart agent services → restart VM |
| 17 | Agent older than the rest of the pool (Info) | Version below the pool's most common version | Reinstall agent |

Deep-tier rows (slice 3) add: VM agent not ready, extension failed, disk low/critical, restart
pending, updates failing (failed in the last 30 days and not installed since), Windows build behind the
pool's most common build (Info), Intune not enrolled (Info) / extension stopped, agent services down,
agent not registered, agent installer errors (7 days), deep check failed. Stuck sessions (row 6) compare
AVD session ids with `quser` ids, only within 15 minutes of the check. Deep checks never start a VM.
Disk cleanup skips temp items touched in the last 2 days, and empties a Recycle Bin only when its SID
matches the assigned user (Entra identity cache or account name).

Status-based rules only apply while the VM is running; a deallocated VM is expected to report
`Shutdown`/`Unavailable`. Extension status is not in the quick tier (Resource Graph lacks it); it moves to
the deep tier.

Join type is detected per VM; the tool handles AD DS, hybrid and Entra ID joined hosts (Q6). Profiles
are local — no FSLogix (Q7).

### 4.4 Disk thresholds (Q24)

Warning < 15 % or < 20 GB free; critical < 10 % or < 10 GB. Cleanup touches only: Windows and SYSTEM
temp, `SoftwareDistribution\Download`, DISM component cleanup, CBS and agent logs > 30 days, the
assigned user's Recycle Bin. **Never** user data. Disk expansion is deferred.

### 4.5 Disconnected sessions (Q25)

A disconnected session is "stuck" only when it does not match the VM (row 6). Age is shown but is never
by itself a fault — logging off can lose unsaved work on a personal desktop.

## 5. Remediation rules

- **Session safety (Q9):** never restart / log off / re-register a VM with an **active** session unless
  the operator ticks *force*; a forced action first sends `Send-AzWvdUserSessionMessage` and waits
  (default 10 min). Disconnected and stuck sessions may be cleaned in batches without force.
- **Power state (Q10):** deallocated VMs in a batch are started, remediated, and returned to the power
  state they started in.
- **Agent reinstall (Q17, Q18):** installers come from Microsoft's current download links (VMs need
  outbound access to them). Level 1 = reinstall in place with a fresh registration token (assignment
  kept). Level 2 = remove & re-register, a separate manual action that saves and restores the user
  assignment and is audited. Never automatic escalation.
- **Agent update window (Q26):** host pool screen shows the scheduled agent update setting and lets an
  operator change it.
  As built (slice 6, `HostPool/AgentUpdate.ps1`, `UI/AgentUpdate.ps1`): "Agent updates…" in the toolbar
  reads `properties.agentUpdate` live (ARM GET, api-version 2024-04-03) and shows it in plain words.
  Choices: no schedule (`Default`), or `Scheduled` with one or two (day, hour) windows, each 2 hours, in
  one Windows time zone or each VM's local time. Checked before sending (1–2 windows, not identical,
  hour 0–23, a real time zone id). Save confirms "now → new", supports a dry run, PATCHes only
  `properties.agentUpdate`, reads the pool back to verify, and writes an `AgentUpdateWindow` audit entry
  with before/after. Read-only for pooled pools and for operators without `hostpools/write`. The
  dialog notes how many of the pool's VMs are not running (updates fail on VMs that are off).
- **Batches and waves (Q20):** app installs and agent version changes go out in waves — test pool →
  ~10 % of production → rest — stopping when failures exceed a threshold, with operator approval between
  waves. Single-VM health fixes run directly.
- **Dry run:** every batch supports `-WhatIf` / a GUI dry run that lists exactly what would happen.
- **Run Command:** use managed Run Command (`Set-AzVMRunCommand`) where protected parameters are needed
  (credentials); action Run Command (`Invoke-AzVMRunCommand`) otherwise. One run at a time per VM;
  honour subscription throttling with retry/back-off.

## 6. Credentials (Q22, Q28, Q29)

Pluggable credential providers, chosen per purpose (first purpose: AD DS secure-channel repair):

1. **Prompt** (default fallback).
2. **Azure Key Vault** — vault + secret names.
3. **PowerShell SecretManagement** — any registered vault.
4. **BeyondTrust Password Safe** — **deferred to a later version** (auth method and tenancy unknown).

A credential is fetched once per batch, never written to disk or logs, and passed to the VM only as a
protected Run Command parameter.

## 7. Patching (Q8, Q15, Q16)

- **Windows updates:** owned by Intune. The tool reports patch state from the VM (deep tier) and, when the
  operator has Graph access (`DeviceManagementManagedDevices.Read.All`, `…PrivilegedOperations.All`),
  reads Intune status and triggers device Sync.
  As built (slice 7, `Intune/Intune.ps1`): on every refresh (setting `Intune.Enabled`), each session
  host's computer name (first label of its FQDN) is looked up in `/deviceManagement/managedDevices`
  with `$filter=deviceName eq '…'`, 20 per Graph `$batch` call, 429s retried. Several records with the
  name: the newest check-in is shown and `IntuneDuplicate` (Info) raised. Findings: `IntuneNoncompliant`
  (noncompliant / conflict / error, Warning), `IntuneSyncStale` (no check-in for
  `Thresholds.IntuneSyncStaleDays`, default 7, Warning; notes when the VM is off), `IntuneNotFound`
  (Info), `IntunePrimaryUser` (Intune primary user ≠ assigned user, Info). They count like quick
  findings, so deep results merge with them. Fix `SyncIntuneCloud` ("Ask Intune to sync") POSTs
  `managedDevices/{id}/syncDevice`; the existing Run Command sync stays as the on-VM option.
  Graph access: the Az sign-in's Graph token is tried first; if Graph refuses (401/403) the status line
  says so and "Connect Intune…" signs in with `Connect-MgGraph` (Microsoft.Graph.Authentication; scopes
  `DeviceManagementManagedDevices.Read.All` + `.PrivilegedOperations.All`). Once a Graph SDK session
  exists, every Intune call uses it. Failures never stop the refresh. Reports gain Intune columns.
- **AVD stack (RDAgent, BootLoader, SxS):** in scope — detection and reinstall per §4.3 / §5.
- **Third-party app installs:** deferred to a later version (planned: JSON package catalog, MSI/EXE in
  storage, per-batch SAS).

## 8. User lookup (Q23, Q30)

One search box accepts a **full name, email/UPN or VM name**. Full names are resolved through Entra ID
(`Get-AzADUser`); multiple matches → picker with name, email, department; if directory read is blocked,
the tool says so and falls back to UPN / VM name. The result walks the "resource not available" causes:
no host assigned, host in drain, host unavailable, deallocated without Start VM on Connect, user not in
app group, user assigned in both pools — plus matching Log Analytics connection errors.
Slice 8 adds, per pool the user has a desktop in, one check from Log Analytics: "Last connection
attempt failed" (Warning), "Earlier connection errors" (Info), "No connection errors" (OK, with the
last successful connection) or "No connection logs" (Info). Feed errors for the user are included.

As built (slice 4, `Lookup/UserLookup.ps1`, read-only):

- **Search order.** Text without `@` is first matched against VM / host names in every personal pool
  (exact, then a unique prefix); a VM hit looks up its assigned user. Otherwise Entra ID is searched
  through Microsoft Graph with the Az sign-in (`Invoke-AzRestMethod -Uri https://graph.microsoft.com/...`):
  email → `userPrincipalName eq` or `mail eq`; name → `startswith` on display name, UPN and mail, plus
  first name + surname in either order ("Anna Smith", "Smith, Anna"). Up to 25 matches; more than one →
  picker (name, UPN, mail, department). If Graph refuses (401/403) or finds nobody, an email is still
  checked as a UPN, and other text is matched against the start of the assigned users' UPNs.
- **Desktops** are found by listing session hosts in every personal pool (`Get-AzWvdSessionHost`, not
  Resource Graph, so the assignment is authoritative) and comparing `AssignedUser` with the UPN. Each
  desktop gets the normal quick-tier row (its own sessions and VM state) plus cached deep results.
- **Application group access:** the pool's desktop application groups come from Resource Graph
  (`properties.hostPoolArmPath`); role assignments at each group (`atScope()`, so inherited ones count)
  are filtered to Desktop Virtualization User (`1d18fff3-…`); the user matches directly or through a
  group (`checkMemberObjects`, transitive). Custom roles with the same data action are not recognised.
  An application group with no `workspaceArmPath` is reported, as its desktop shows in no client.
- **Checks** (Critical / Warning / Info / OK): no desktop assigned — but in a pool with automatic
  assignment that the user can reach, a Warning if it has a free host (unassigned, accepting sessions),
  Critical if not; desktops in more than one pool (Warning); more than one in a pool (Info); not in the
  desktop application group / pool has none / group in no workspace (Critical); access not confirmed
  (Info); every health finding of each desktop; an unassigned VM searched by name (Critical).
- A result window lists the checks worst first, the desktops with "Show in grid" (switches pool if
  needed and selects the host, where the fixes are) and "Copy as text".

## 9. Audit, settings, reports

- **Audit (Q13):** every action writes a structured local log (operator, VM, action, parameters, result,
  Run Command output). Optional shared sink (storage table / share) later.
- **Settings (Q31):** per operator only — `%APPDATA%\AVDHostManager\settings.json` (thresholds,
  concurrency, credential providers, waves, user-message text, layout, last pool).
- **Reports (Q32):** export the current filtered grid to CSV and to a self-contained HTML report (pool
  summary, counts by state, problem VMs, recent remediations).
  As built (slice 5, `Reporting/Reports.ps1`): "Export…" → Save dialog; the extension picks the format.
  The exported rows are the ones the grid shows; the summary tiles and "Issues by type" always cover the
  whole pool, and the report says "N of M (filter)". HTML: one file, inline CSS, no scripts or external
  links, all text HTML-encoded, prints cleanly; sections: header (pool, RG, subscription, time, operator),
  summary tiles, issues by type with host counts, problem hosts with every finding and its detail, all
  exported hosts, recent fixes from this computer's audit log for this pool (last `Reports.RemediationDays`,
  default 30; deep checks left out; dry runs marked). CSV: one row per host, UTF-8 with BOM for Excel,
  UTC ISO dates, issue ids and details, free GB from the deep check; cells starting with = + - @ are
  prefixed with ' (CSV injection). Reports hold company data and are written only where the operator
  chooses; demo mode reads no audit log.

## 10. Source layout

```
Start-AVDHostManager.ps1          launcher: PS7 + module checks, then loads the module and window
src/AVDHostManager/
  AVDHostManager.psd1 / .psm1
  Auth/            sign-in, tenant picker
  Azure/           ARM REST calls, long-running operations, VM actions, Run Command
  Discovery/       Resource Graph queries, host pool / session host / VM model
  Health/          state catalogue + quick (control-plane) checks; deep checks to come
  Permissions/     permission probe, greying of fix buttons
  Lookup/          user lookup: Entra (Graph) search, application group access, diagnosis
  Remediation/     catalogue, engine (dry run, session safety, power restore), batches and waves
  Credentials/     provider interface + Prompt, KeyVault, SecretManagement
  Audit/  Settings/  Demo/
  HostPool/        agent update window (read, validate, change)
  Intune/          Intune devices through Graph: lookup, findings, cloud sync
  LogAnalytics/    workspace discovery, WVDErrors / WVDConnections queries, connection findings
  Reporting/       CSV and HTML reports
  RemoteScripts/   scripts executed on VMs via Run Command (self-contained, return JSON)
  UI/              XAML + code-behind
tests/Unit/        Pester, Az cmdlets mocked
tests/Integration/ live tests, test pool only (see HANDOFF.md)
docs/
```

## 11. Deferred (later versions)

BeyondTrust provider · third-party app installs · OS disk expansion · unattended / scheduled mode with
history and alerting · shared audit sink · shared team settings.
