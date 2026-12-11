# Handoff — testing and development on the work laptop (Claude via AWS Bedrock)

This file is for the Claude Code instance that runs on the company work laptop. That instance was not
part of the design session, so read this file and `docs/DESIGN.md` before doing anything.
Keep the **Current state** section up to date at the end of every working session, on either side.

## Why there are two Claude instances

| Where | What it does | What it cannot do |
|---|---|---|
| Personal Mac (Claude Code desktop) | Design, most implementation, Pester unit tests with Az mocked | Reach the company Azure tenant |
| Work laptop (Claude Code on AWS Bedrock) | Everything needing the real tenant: live discovery, health checks, remediation tests on the test pool, fixes found during testing | — |

## Current state

- 2026-12-11 — Work laptop — **Agent reinstall/upgrade now restarts the VM; Operations window now
  tracks every operation (not just fixes/deep checks) with persisted history; grid right-click (copy
  cell, copy machine summary, refresh status); "Last checked" timestamp.** 258 tests + smoke test
  pass (244 → 258). Feedback from a real run: clicking "Reinstall agent" on a host flagged
  AgentUpdateAvailable left it "not responding, older" afterward — the reinstall reported success but
  nothing on the host actually changed. Also: "operations" means any button that acts on a machine,
  not just fixes/deep checks; the Operations window from two rounds ago (below) didn't cover those,
  had no history once a run finished, and the status bar still looked like nothing was queued behind
  whatever was actively running.
  1. **Agent reinstall/upgrade bug.** Read Microsoft's own troubleshooting steps
     (learn.microsoft.com/azure/virtual-desktop/troubleshoot-agent, "Step 4: Reinstall the agent and
     boot loader"): install the agent and boot loader MSIs, **then restart the VM** — the agent is not
     reliably running until the VM comes back up. `RemoteScripts/Reinstall-Agent.ps1` never did the
     restart; it only polled the `IsRegistered` registry flag for 5 minutes, which uninstalling the old
     agent does not reliably clear — so a stale `IsRegistered=1` left over from the *old* install could
     report "registered" immediately, before the freshly-installed agent had done anything, with no
     reboot ever happening. Fixed in two places: `Reinstall-Agent.ps1` now just confirms the install
     itself worked (MSI exit codes, the boot loader service exists) and explicitly resets
     `IsRegistered` to 0 (Microsoft's own fix for a stuck registration) rather than trusting it;
     `Invoke-AhmAgentInstall` (Remediation.ps1) now restarts the VM itself afterward and verifies it
     comes back to `running` (reusing `Invoke-AhmVmAction`/`Assert-AhmVmPowerState`, the same pattern
     `RestartVm` already used) — a restart mid-Run-Command would cut the command off before it could
     report back, so it has to happen here, not inside the remote script. Catalogue descriptions for
     ReinstallAgent/UpgradeAgent/ReRegisterHost updated to say so; their `VmActions` now also need
     `.../virtualMachines/restart/action`. `Complete-AhmFixRun`'s post-fix re-check (30 seconds) is now
     180 seconds for any fix in `$script:AhmVmRebootRemediationIds` (RestartVm, ReinstallAgent,
     UpgradeAgent, ReRegisterHost) — a reboot needs real minutes before the OS, the agent, and then
     Azure's own status all catch up, not the few seconds an in-place control-plane change needs.
     Unit-tested (a mocked restart happens and is asserted on; a VM that doesn't come back to `running`
     fails the whole reinstall instead of reporting success; a dry run does neither). **Not yet
     confirmed against the real tenant** — the next real "Reinstall agent"/"Upgrade agent" run on the
     test pool should end with the host actually showing the new version and Available, not stuck.
  2. **Operations window, generalized.** Every single-VM action (power buttons, reinstall agent, log
     off, …) already goes through the same `Start-AhmFix` → `$ui.FixRuns` path as a multi-host batch
     fix (there is no separate "quick action" path), so the window already covered them; what it
     didn't do was persist anything once a run finished (`Complete-AhmFixRun` removes the `FixRuns`
     entry) or show what was queued *behind* whatever was running. `UI/Operations.ps1` rewritten:
     - Live rows (still in `$ui.FixRuns`/`$ui.DeepRuns`) now say **Queued** vs **Running — N of M** by
       checking whether `$ui.Current` (the one job `Invoke-AhmBackground`'s queue is actually running)
       matches that run's own id — so a second fix started while the first is still going now visibly
       waits, instead of just not updating the status bar.
     - Finished operations come from the **local audit log** (`Audit/Audit.ps1`, already written once
       per host per operation — nothing new to keep in sync) instead of disappearing: this is the
       "keep history on local device" ask, essentially for free, since that trail already existed.
       `Write-AhmAudit` gained a `-StartedAt` (defaults to now, for the one pool-wide, non-per-VM
       caller) so history has both ends; `Invoke-AhmRemediation` now captures and passes its own.
       Read back by the new `Get-AhmOperationsHistory` (exported, unit-tested) + `Get-AhmAuditActionName`
       (friendly names for the non-remediation audit actions too: `DeepCheck`, `AgentUpdateWindow`).
       Re-read from disk only every ~3 seconds while the window is open (every tick would mean parsing
       however many months of JSONL files 2x/second), not live rows, which are cheap and still refresh
       every 500ms.
     - Table is now Started | Target | Operation | Status | Finished | Result — "Target" for a live
       run reads the VM names straight off its current batch's items (or deep scan's own row list,
       `VmNames` added to its tracking hashtable), truncated past 3 (`Get-AhmOperationsTargetText`).
     - **Still genuinely sequential by design** (round 3's explicit choice, "non-blocking queue, same
       engine", not true parallel runspaces) — this round makes that visible (queued items show as
       queued) rather than changing it. Within *one* fix across several hosts, `Invoke-AhmRemediationBatch`
       already runs them with real `ForEach-Object -Parallel` concurrency; it's only a *second*,
       separate operation (fix, deep check, refresh) that waits its turn. If, now that it's visible,
       this still isn't enough, that's a bigger architecture conversation (actual parallel runspaces),
       not a bug fix — ask before building that.
  3. **Grid right-click**, three items: "Copy cell" reads the clicked `DataGridCell`'s own rendered
     text (a visual-tree walk to the first `TextBlock`, not the column's binding path, so it works the
     same for the templated State column as a plain one) — `Get-AhmDataGridCellText`. "Copy machine
     summary" copies name/issues/user/status/power/sessions/agent version as plain text
     (`Get-AhmMachineSummaryText`, exported, unit-tested). "Refresh status" re-checks the selected
     host: a full pool refresh (status/power/sessions come from pool-wide discovery calls, so there's
     no cheaper single-host read) plus a fresh deep check of just that host if it already had one —
     meant for right after an operation finishes. A `PreviewMouseRightButtonDown` handler on `HostGrid`
     tracks which cell was actually under the cursor (`$ui.RightClickedCell`), since right-clicking
     doesn't otherwise move the grid's current cell or selection.
  4. **"Last checked"** added as the first `DetailFields` entry (detail pane, the right-hand side):
     every row gets one from `New-AhmHostRows` (`$Now`, the refresh's own timestamp) regardless of
     whether it has a deep check; `Add-AhmDeepResult` bumps it to the deep check's own `CheckedAt` if
     that's more recent (a deep check reads the VM itself, so it's a fresher "last checked" than the
     pool-wide refresh that ran before it).
  Clipboard-touching functions (`Copy-AhmCellToClipboard`, `Copy-AhmMachineSummaryToClipboard`) use
  `Set-Clipboard` wrapped in a silent `try/catch`, matching the existing pattern (device-code sign-in,
  "Find user"'s own Copy button) — not asserted on in the smoke test either, same reason: clipboard
  access is not reliable in a headless/CI run. Found and fixed, in passing: the smoke test did not set
  `$env:AHM_AUDIT_PATH`, so it was reading (and, from the "parallel batch path" section, writing) the
  real `%LOCALAPPDATA%` audit folder — harmless before this round (nothing read it back), but would
  have made `Get-AhmOperationsHistory`'s smoke coverage see real/stale history instead of a clean
  slate. Now isolated to a temp folder, cleaned up at the end, same as `AHM_SETTINGS_PATH` already was.

- 2026-12-11 — Work laptop — **Persistent "Operations" window.** 241 tests + smoke test pass (238 →
  241: three new `Format-AhmDuration` unit tests).
  Third item from the same round of feedback as the two entries below it: "Operations have their
  own persistent popup window showing progress or all currently running tasks" — the status bar only
  ever shows whichever single job `Invoke-AhmBackground`'s queue is actively running, not every fix/
  deep-check run that is queued or in progress (several can be, since round 3's `$ui.FixRuns`/
  `$ui.DeepRuns` change).
  New toolbar button "Operations…" opens a non-modal window (`src/AVDHostManager/UI/Operations.ps1`,
  picked up automatically — it's in `UI/`, already in the module's loaded-folders list) listing every
  run in `$ui.FixRuns`/`$ui.DeepRuns`: kind, what it is, per-run progress, elapsed time
  (`Format-AhmDuration`, exported and unit-tested). It refreshes on its own `DispatcherTimer` (500ms)
  while visible, same pattern as the existing "Find user" window — one window, not one per run, since
  Azure calls still go out one at a time regardless of how many runs are tracked. Singleton: a second
  click activates the existing window instead of opening another. `StartedAt`/`TotalHosts` added to
  the `$ui.FixRuns[...]` hashtable in `Start-AhmFix` and `StartedAt` to `$ui.DeepRuns[...]` in
  `Start-AhmDeepScan`, both needed for the window's "elapsed" column. Its timer is stopped both when
  the window itself closes and from `Close-AhmMainWindow`, matching the existing
  `AgentVersionCheckTimer`/`DelayedDeepTimers` cleanup pattern.
  Smoke-tested by injecting two fake entries directly into `$ui.FixRuns`/`$ui.DeepRuns` (the real
  per-test runs earlier in the smoke test have already completed and removed themselves by the time
  this section runs), opening the window, and asserting the grid reflects both with the right
  progress text, then closing it via its own Close button and asserting the tracked state clears.
  **Not yet confirmed against the real tenant** — same caveat as the other two items in this round.

- 2026-12-11 — Work laptop — **"Open in Azure portal" button; one of two stray smoke-test "True"/
  "False" lines tracked down and fixed.** 238 tests + smoke test pass.
  1. The detail pane's header now has an "Open in Azure portal" button next to the VM name, opening
     the VM's Overview page in the default browser (`Get-AhmPortalUrl`, exported and unit-tested;
     `#@<tenant>/resource<id>/overview`, the portal's own deep-link shape).
  2. `Invoke-UiSmokeTest.ps1` has printed two bare `True`/`False` lines on every run for a while now,
     pre-dating today (confirmed: already there right after pulling the Mac side's last round).
     Tracked one down: `Show-AhmUserLookupWindow`'s last statement in two of its paths was a bare
     `$lookup.QueryBox.Focus()` — `UIElement.Focus()` returns `bool`, and an unsuppressed last
     statement becomes a function's own implicit output, which a bare (uncaptured)
     `& $module { Show-AhmUserLookupWindow }` then prints. Fixed with `$null =`. **The second stray
     line is still there** (confirmed cosmetic only — 238/238 still pass; it has never caused a test
     to fail) — somewhere between the same lines 215–235 of the smoke test (the "Find user" section),
     most likely the same `Focus()`-returns-bool shape somewhere in `Start-AhmUserLookup`'s call
     chain, not yet pinned down. **Next on the work laptop (or Mac side):** if picking this back up,
     bisect with a temporary `Write-Host "X"; exit 0` inserted at successive lines in a copy of the
     smoke test (what found the first one) rather than guessing from the source.

- 2026-12-11 — Work laptop — **Bug: every real fix failed with "Start-AhmNextFixBatch is not
  recognized."** Reported from a real run (screenshot of the error dialog); 235 tests pass.
  The concurrency change two rounds ago (`$ui.FixRuns`/`$ui.DeepRuns`, round 3) used
  `.GetNewClosure()` so each run's `OnTick`/`OnComplete` scriptblock would carry its own `$RunId`.
  That closure's `OnComplete` calls `Start-AhmNextFixBatch` (a private, non-exported function) to
  continue to the next batch — and that specific call is what failed to resolve. **I could not
  reproduce this in isolation** despite about ten attempts, each adding more fidelity: a plain
  closure capturing a free variable and calling a private function, the same through a typed
  `[scriptblock]` parameter, through a real `DispatcherTimer` tick, after a real background runspace
  was created and disposed, recursively, and chained inline exactly as the real code does
  (`-OnComplete { ... }.GetNewClosure()`) — every one of them resolved the private function
  correctly. So the exact mechanism is unconfirmed; what is confirmed is that this whole path
  (`Invoke-AhmBackground`'s queue → a real background runspace → `Update-AhmBackgroundJob`'s
  `OnComplete`) is completely untested by `Invoke-Tests.ps1`, since demo-mode fixes call
  `Start-AhmNextFixBatch` directly and never reach `Invoke-AhmBackground` at all — and the error is
  squarely inside that untested closure.
  **Fix:** removed `.GetNewClosure()` from both `Start-AhmNextFixBatch` and `Start-AhmDeepScan`.
  `Invoke-AhmBackground` now takes a `-Tag` (anything — here, the run id), stored on the job;
  `Update-AhmBackgroundJob` passes `$job.Tag` as `OnTick`'s own argument and as `OnComplete`'s 4th
  argument. Each handler now reads `$RunId` from its own `param()` instead of closing over a
  variable from the function that created it. This sidesteps the question rather than answering it,
  but needs no closure semantics to reason about, which the rest of this file already avoids for
  the same reason.
  **I also tried to add a real (non-demo) integration test** — a second, non-demo `$ui`, a second
  background runspace with `Invoke-AhmRemediationBatch` overridden so no live Azure call is needed,
  driving the actual `Start-AhmNextFixBatch` → `Invoke-AhmBackground` → `Update-AhmBackgroundJob`
  path end to end. It hung indefinitely — logging showed it got past starting the real job
  (`Current=True`) and then never completed even one `Update-AhmBackgroundJob` tick, which smells
  like the *override* not actually taking effect in that runspace (the real, module-exported
  `Invoke-AhmRemediationBatch` winning over the one added to `InitialSessionState.Commands`, so the
  fake never returns) rather than anything about the fix itself. Given the time already spent, I
  removed that attempt rather than land a test that hangs; the `Invoke-AhmBackground` → real
  background runspace → `OnComplete` path remains genuinely untested by anything in
  `Invoke-Tests.ps1`.
  **Next on the work laptop — this is the one to actually confirm, not just build:** run a real fix
  (dry run first, then for real on the test pool with approval) and confirm it completes without
  this error. If it still happens, the fix didn't address the real cause and this needs to be looked
  at completely differently — report the exact text again, and whether it's still always every task
  or only some.

- 2026-12-09 — Mac — **Review findings 9 and 6 fixed.** 235 mocked tests + smoke test pass; nothing
  run against real Azure.
  1. (9) The 30 s post-fix re-check timers are kept in `$ui.DelayedDeepTimers`; `Close-AhmMainWindow`
     sets `$ui.Closed` and stops and clears them, and the tick does nothing once the window is closed,
     so no Run Command starts after the window is gone. The smoke test checks this.
  2. (6) `Get-AhmWindowsUpdateErrorText` (Health/DeepHealth.ps1) gives plain words for about 30 common
     Windows Update and servicing codes. Unknown codes keep the VM's own description unless it is the
     generic "Exception from HRESULT" text, then fall back to a broad description by code range
     (server/network, download, installer). Used in the `UpdatesFailing` finding, and
     `Add-AhmWindowsUpdateErrorText` adds the words after each code in the Install updates result.
     `Install-WindowsUpdates.ps1` now lists each failed update as "Title (0xHRESULT)".
  **Unverified:** which codes real hosts actually report; the remote script's per-update `HResult`.
  **Next on the work laptop:** after a deep check on a host with failed updates, report the codes and
  whether the descriptions read well (send codes only, no host names), so the table can grow.

- 2026-12-09 — Mac — **`RestartAgentServices` needs Force again with an active session**
  (`Disruptive = $true`), reversing round 2 item 7 at the person's decision: the claim that the restart
  never drops a session is untested. To relax it again, first show it on the test pool (one host, a
  connected test session, run approved in chat) and record the result here. 233 tests + smoke pass.

- 2026-12-09 — Mac — **Review of today's three work-laptop rounds; five fixes.** 233 mocked tests +
  smoke test pass; none of it run against real Azure.
  1. `UpdatesPending` is Info, as the round-2 entry said (the catalogue had Warning, which would have
     kept nearly every deep-checked host out of Ready). The pending count and `InstallWindowsUpdates`
     now both use `Type='Software'` and skip `BrowseOnly` (optional) updates: no drivers.
  2. Elapsed time used `[int]`, which rounds (90 s showed "2m 30s"); now floors.
  3. Column filters hold display text. `Update-AhmColumnFilters` (on every new snapshot and deep
     result) drops a filter the new values left behind, so the grid can't go silently empty: age
     columns (Deep check, Uptime, Last connection) as soon as one ticked value is gone, others when
     none is left. The report header now names column filters.
  4. Stop VM is offered for a VM that is stopped but not deallocated (still billed), and is listed
     under `VmStoppedNotDeallocated`.
  **Not changed, for the person to decide:** `RestartAgentServices` with `Disruptive = $false` skips
  the active-session check altogether, on an untested claim. Recommend restoring Force until one
  approved run on the test pool shows a connected session survives.
  **Noted, not fixed:** `GetExceptionForHR` will likely give only a generic message for Windows Update
  codes (0x8024…); `AgentUpdateAvailable` may show on every host during Microsoft's gradual rollout,
  and a reinstall may not land on the listed version; the 30 s re-check timer can fire after the
  window closes.
  **Next on the work laptop:** after a deep check, confirm the pending count looks sane and report
  what real failure descriptions look like; test pool only, approved first: Install updates on one host.

- 2026-12-09 — Mac — **Column sorting verified with real mouse clicks; numeric sort keys added.**
  `tests/Smoke/Invoke-RealClickSortTest.ps1` (new, not part of `Invoke-Tests.ps1`; needs an interactive
  desktop and takes over the mouse for ~20 s) opens the demo window on screen and uses
  `SetCursorPos` + `mouse_event`: all 14 column headers sort ascending then descending, a real click
  on a ▾ button opens the popup without changing the sort, and a sorted grid stays sorted after a
  column filter is applied. That closes the "not fully verified" item from round 3. It also showed
  six columns sorting by display text ("10 GB" before "9 GB", agent 1.0.10 before 1.0.9): Sessions,
  C: free, Uptime, Deep check, Last connection and Agent now use `SortMemberPath` with numeric row
  keys (`SessionCount`, `DiskSort`, `UptimeSort`, `DeepSort`, `ConnectionSort`, `AgentSort`; unknown
  = -1, so blank rows group at one end). Filters still use the display text. 232 mocked tests + smoke
  test pass. Nothing to re-test on the work laptop beyond normal use.

- 2026-12-09 — Work laptop — **Third round of real-use feedback: concurrency, sort+filter, two
  real bugs.** None of this re-verified against real Azure yet (mocked Pester suite + WPF smoke test
  only: 230 tests + smoke test pass).
  1. **Design change — multiple fixes/deep checks without waiting.** The person chose the safer of two
     options offered: no new runspaces, same single shared background queue (still one Azure call at a
     time, in the order started — no change to the "one registration token per host pool" or Run
     Command safety rules). `$ui.FixRun`/`$ui.DeepRun` (one shared run each) became
     `$ui.FixRuns`/`$ui.DeepRuns` (dictionaries keyed by a GUID per run); `Start-AhmFix`/
     `Start-AhmDeepScan` no longer refuse to start a second one. Each run still gets its own Results
     window (`Show-AhmResultsWindow` was already non-modal, so this needed no change). Smoke-tested by
     starting two demo fixes without closing the first and checking both results windows show the
     right, non-overlapping host counts.
     **Gotcha worth remembering**: a plain PowerShell scriptblock passed as `-OnTick`/`-OnComplete`
     does **not** close over the enclosing function's local variables (e.g. a `-RunId` parameter) the
     way it would in most languages — it resolves them dynamically at the call site when it finally
     runs (here, from the shared `JobTimer`'s tick, long after `Start-AhmNextFixBatch` has returned),
     so a bare `$RunId` inside one would resolve against the wrong scope entirely. `.GetNewClosure()`
     on the scriptblock literal snapshots the variable's current value at creation time and fixes this;
     every other deferred handler in this file sidesteps the issue by only reading from `$script:Ui`,
     which doesn't need a closure. Mentioned here because it is easy to reach for `$script:Ui.FixRuns`
     and forget the run still needs its own id threaded through somehow.
  2. **Column sort restored alongside the filter ▾ buttons** (`CanUserSort` was `False` on all of them
     after last round, to dodge a routing conflict). The actual fix: each filter button now marks its
     own click `Handled` directly (an instance `Add_Click`, not the ancestor-level `AddHandler` from
     last round), which stops the bubbling event before it ever reaches `DataGridColumnHeader`'s own
     class handler. **Not fully verified**: simulating a real click-to-sort in the smoke test proved
     unreliable — `DataGridColumnHeader`'s sort trigger appears to live in its own low-level mouse
     handling rather than purely the `Click` routed event, so `RaiseEvent` alone didn't trigger it, and
     wiring up a `UIElementAutomationPeer` correctly from PowerShell didn't pan out either in the time
     available. What the smoke test does check: `CanUserSort` is back on, and clicking a filter button
     does not itself leave a stray sort applied. **Next on the work laptop:** click a column header
     away from its ▾ button for real and confirm it still sorts.
  3. **Selected-row text was hard to read**: the default WPF selection highlight is a bright blue with
     white text, low-contrast against this grid's dark status colors (red "UpgradeFailed" on bright
     blue, especially). Fixed by overriding `SystemColors.HighlightBrushKey`/`ControlBrushKey` (and
     their …TextBrushKey pairs) scoped to just the main grid, to a light blue background with dark
     text — confirmed by screenshot before/after.
  4. **VM uptime column added** (`UptimeText`, from the deep check's `os.bootUtc`; blank until one has
     run, same as the other deep-tier columns).
  5. **Bug, confirmed against this machine: Windows 11 was showing as "Windows 10".** `ProductName` in
     the registry is not reliable — many Windows 11 builds still literally say "Windows 10 \<edition\>"
     (both are NT 10.0; Microsoft didn't update this string everywhere). This machine itself reproduces
     it: `ProductName` says "Windows 10 Enterprise" on build 26300. Fixed by using the build number
     (≥22000 → 11) and `DisplayVersion` (already "26H2"-style) instead of trusting `ProductName`
     outright; only overrides when `ProductName` actually said "Windows 10/11" to begin with, so an
     unexpected OS is left alone. Live-verified on this machine: now correctly reports "Windows 11
     Enterprise 26H2".
  6. **Dry Run checkbox replaced with two buttons** ("Dry run" / "Run now — changes N host(s)") in the
     fix confirmation dialog, so which one runs is never a matter of noticing a checkbox's state.
  7. **Post-fix auto deep-check now waits 30 seconds** before re-checking hosts a real (non-dry-run)
     fix just touched, rather than immediately — a VM just restarted or reinstalled needs a moment
     before Run Command and the AVD agent can answer. Not automatically tested (a real 30-second wait
     inside the test suite was not worth it); the delay itself is a one-shot `DispatcherTimer`, the
     same pattern as the agent-version check's background job from last round.
  **Next on the work laptop, test pool only, approved in chat first:** start a Fix on one host and a
  Deep check on a different host without waiting for the first to finish, confirm both finish correctly
  with their own results, and that Azure calls are still visibly sequential in the audit log (not
  actually simultaneous) — that is the whole point of the "non-blocking queue" choice.

- 2026-12-09 — Work laptop — **Second round of real-use feedback: grid UX, Windows Update detail,
  two new remediations.** None of this re-verified against real Azure yet (mocked Pester suite + WPF
  smoke test only: 230 tests + smoke test pass).
  1. **Multi-select already worked** (`SelectionMode="Extended"`, Fix selected/Deep check already use
     `SelectedItems`) — nothing to build there, just confirmed.
  2. **Horizontal scroll was missing** because the "Issues" column used `Width="*"`: a WPF DataGrid
     star column always shrinks to fit the viewport instead of overflowing it, which suppresses the
     horizontal scrollbar regardless of `ScrollViewer.HorizontalScrollBarVisibility`. Fixed by making
     Issues a fixed width (320) and setting `HorizontalScrollBarVisibility="Auto"` explicitly.
  3. **Column filters**: every grid column header now has a ▾ button opening a shared popup listing
     that column's distinct values (checkboxes, Select all, Apply/Clear), AND-ed with the search box
     and the state filter. `New-AhmFixPlan` falls back to a row's `PowerActions` when no finding offers
     the requested remediation — the same mechanism the Power buttons from last round needed, now
     shared. Gotcha worth remembering if this pattern comes up again: `DataGridColumnHeader` is itself
     a `ButtonBase`, so a nested button's Click bubbles into it first; its own class handler marks the
     event `Handled` as part of its own sort bookkeeping even with `CanUserSort="False"`, so a handler
     registered higher up needs `AddHandler(..., $true)` (handledEventsToo) to see it at all — and by
     then `RoutedEventArgs.Source` has been rewritten to the ancestor's own identity, so use
     `OriginalSource` (never rewritten) to find out what was actually clicked.
  4. **AVD status / Power / Sessions columns are colorized** (green/amber/red by value) and the Sessions
     column always leads with the count ("0", "1 (Active)", "2 (Active, Disconnected)").
  5. **Hibernation's exact detection is still unverified** (see the Slice-8-adjacent entry below it);
     everything else in this round is independent of that.
  6. **Heartbeat threshold raised 30 min → 24 h** (`Thresholds.HeartbeatStaleMinutes`).
  7. **`RestartAgentServices` no longer waits for Force on an active session**: restarting the AVD agent
     services does not log the user off or drop their session, so `Disruptive` was dropped to `$false`
     and it now just runs. If real-world testing ever shows a user actually getting disconnected by
     this, that is a safety-rule regression — report it immediately, don't just note it.
  8. **VM power actions (Start/Stop/Restart/Reapply/Redeploy) now read the VM back afterward** and fail
     the remediation if it is not in the expected state, rather than trusting the ARM operation's own
     "succeeded". `Get-AhmVmLiveState` also returns `ProvisioningState` now (Reapply checks that; the
     others check `PowerState`).
  9. **Design change — latest AVD agent version.** `Get-AhmLatestAgentVersion` (new
     `AgentVersion/AgentVersion.ps1`) scrapes the dedicated "Latest available versions" table on
     Microsoft's `whats-new-agent` docs page (`<td>Production</td><td>1.0.x.y</td>`, confirmed against
     the live page while building this) once per launch, off the UI thread, outside the shared job
     queue (so it can never delay Sign in/Refresh). When it succeeds, a host behind that version gets
     `AgentUpdateAvailable` (Info) instead of the pool-relative `AgentVersionBehind`, with the same
     `ReinstallAgent` mechanics under a new id, `UpgradeAgent`, so the button reads "Upgrade agent".
     Fails safe on anything (no internet, page structure changes): falls back to the pool-relative
     check, confirmed by deliberately pointing it at a bad URL. **Next on the work laptop:** turn
     `Settings.AgentDownload.VersionCheckEnabled` off if this machine has no path to
     learn.microsoft.com; otherwise just confirm the status line/row text reads sensibly once a real
     pool has a host genuinely behind Microsoft's current release.
  10. **Design change — Windows Update detail and a direct install.** The deep check's update-history
      read now reports each recent failure as structured fields (KB number parsed from the title,
      name, hex HRESULT, and an OS-derived description via
      `[Runtime.InteropServices.Marshal]::GetExceptionForHR`) instead of one pre-joined string, and
      separately counts updates that are pending but not failing (`IsInstalled=0 and IsHidden=0`,
      `Online=$false` so this local-only check cannot be held up by a live catalog scan) as a new Info
      finding, `UpdatesPending`. New remediation `InstallWindowsUpdates`
      (`RemoteScripts/Install-WindowsUpdates.ps1`): searches Windows Update **online** this time,
      downloads and installs, reports whether a restart is needed, never restarts the VM itself. Kept
      `Disruptive = $true` on purpose — unlike `RestartAgentServices`, there is no confident basis for
      assuming an update install never affects an active session, so it still asks for Force. This
      bypasses whatever Intune/WSUS deployment-ring timing otherwise applies; the person chose this
      over extending Intune Sync, aware of that trade-off. **Next on the work laptop — test pool only,
      one host, approved in chat first:** confirm the WUA COM calls actually work running as SYSTEM
      through Run Command (untested outside Pester mocks), that `rebootRequired` is accurate, and that
      a genuinely up-to-date VM reports "No pending updates were found" rather than erroring.

- 2026-12-09 — Work laptop — **Fixes from the first round of real use**, none yet re-verified against
  real Azure (mocked Pester suite + WPF smoke test only: 221 tests + smoke test pass). Two of these are
  design changes (Q36 would normally send them to the Mac side as a proposal); the person asked for them
  to be built directly this round instead.
  1. **Bug: the Fix Results window and the Find user window could only be closed with the title bar X.**
     Both show a `Close` button with `IsCancel="True"`, but `IsCancel`'s "set DialogResult and close" only
     fires for a window shown with `.ShowDialog()`; both windows use `.Show()` (non-modal, so the grid
     stays usable), so the click silently did nothing. Fixed with an explicit `Add_Click` that calls
     `.Close()`. The smoke test used to call `Window.Close()` directly, which never exercised the bug —
     it now raises the button's own Click event, and was confirmed to fail against the old code.
  2. **Status bar now shows elapsed time for every background operation**, not only the two (fix batches,
     deep scan) that already counted "N of M hosts done". A new `ElapsedText` control next to the busy
     spinner ticks every 200 ms from when a job starts.
  3. **Design change — hibernation.** Personal pools can have Azure VM hibernation enabled; a hibernated
     VM is deallocated by Azure's design, so the existing rule ("deallocated + Start VM on Connect off" →
     Critical `NoStartOnConnect`) wrongly flagged a hibernated host as broken. `Get-AhmVmState` (Discovery)
     now also reads `properties.additionalCapabilities.hibernationEnabled` and the power state's
     `displayStatus` from Resource Graph; when `displayStatus` contains "hibernat" on a deallocated VM, the
     grid/detail pane/user lookup show "hibernated" instead of "deallocated" (`PowerStateLabel`, raw
     `PowerState` is untouched for everything that compares against it) and a new Info finding
     `VmHibernated` replaces `NoStartOnConnect`. **Unverified: the exact `displayStatus` text Azure uses
     for a hibernated VM.** Microsoft's docs confirm the *portal* shows "Hibernated (Deallocated)" but do
     not give the raw instance-view string, and I could not find one via public docs. This fails safe: if
     the real text does not contain "hibernat", the host just keeps showing as plain "deallocated" (no
     crash, no wrong Critical). **Next on the work laptop:** on a VM you know is currently hibernated, run
     `& (Get-Module AVDHostManager) { (Get-AhmVmState -VmResourceId '<vm-resource-id>').PowerStateDisplay }`
     and report the exact string back (sanitized if it contains anything host-specific), so the match can
     be corrected if needed.
  4. **Design change — manual VM power control.** The detail pane has a new "Power" section with Start VM /
     Stop VM / Restart VM for the selected host, always offered (not tied to a finding), enabled only when
     the current power state allows it and the permission probe agrees. `StopVm` is a new remediation
     (deallocates; `Microsoft.Compute/virtualMachines/deallocate/action`). All three go through the normal
     engine: confirm dialog, dry run, the same active-session Force rule as every other disruptive fix, and
     an audit entry. `New-AhmFixPlan` now falls back to a row's `PowerActions` when no finding offers the
     requested remediation, so the existing generic button-click handler needed no changes. **Next on the
     work laptop — test pool only, approved in chat first, same class of risk as the existing RestartVm:**
     one host, Stop VM then Start VM, confirm it returns with its session intact; Restart VM on a host with
     no session.
  5. **Answered, not built: Microsoft Graph admin consent for Intune.** `Connect-AhmIntuneGraph` requests
     two delegated scopes (`Intune/Intune.ps1`): `DeviceManagementManagedDevices.Read.All` and
     `DeviceManagementManagedDevices.PrivilegedOperations.All`. Two separate approvals are usually needed:
     (a) **tenant-wide admin consent** for those scopes on the app `Connect-MgGraph` signs in as (by
     default the first-party "Microsoft Graph Command Line Tools" app, unless the tenant requires its own
     registration) — a Global Administrator, Privileged Role Administrator, Cloud Application
     Administrator, or Application Administrator can grant this once, in Entra ID → Enterprise applications
     → that app → Permissions → "Grant admin consent for \<tenant\>"; (b) **the operator's own Intune RBAC
     role**, separate from the Graph scope — granting the scope only lets the *token* ask for device data,
     Intune's own RBAC still decides whether *this operator* may read it or call Sync. Simplest: assign the
     built-in **Intune Administrator** Entra role. Least-privilege alternative: a custom role in the Intune
     admin center (Tenant administration → Roles) scoped to "Managed devices" with Read plus "Remote tasks:
     Sync devices", assigned to the operator. **Next:** confirm which of these your tenant is missing (401
     vs 403 in the status line distinguishes "not signed in" from "signed in but RBAC refuses").

- 2026-12-08 — Mac — **Slice 8 built: Log Analytics.** Every refresh finds the host pool's workspace in
  its diagnostic settings and reads the last 24 h of `WVDErrors` / `WVDConnections` through ARM
  (`{workspace}/api/query`, api-version 2017-01-01-preview): new "Last connection" column, a
  Connections section in the side panel, `ConnectionFailing` (Warning) and `ConnectionErrorsRecent`
  (Info). The user lookup adds one connection check per pool. Reports have connection columns.
  210 mocked tests + smoke test pass. Every design feature is now built; nothing has met real Azure.
  **Unknowns:** whether the ARM query endpoint and api-version work in this tenant (fallback would be
  `Invoke-AzOperationalInsightsQuery`); whether connection errors carry `ActivityType == 'Connection'`
  and a session host through the `WVDConnections` join; query time on a busy workspace.
  **Next on the work laptop (read-only, production allowed):**
  1. `./tests/Invoke-Tests.ps1` passes.
  2. Refresh the production pool. Does the side panel say which workspace was used, or why none?
  3. Compare one host's "Last connection" and last error with the same KQL run in the portal
     (`& (Get-Module AVDHostManager) { Get-AhmConnectionQuery -HostNames '<fqdn>' -Users '<upn>' }` prints it). Report mismatches in shape only, no names or ids.
  4. Find user on someone with a known recent failure: does "Last connection attempt failed" show the
     right code?
  5. Note how much longer a refresh takes with `LogAnalytics.Enabled` on.

- 2026-12-08 — Mac — **Slice 7 built: Intune status through Graph.** Every refresh looks up each VM's
  Intune device by computer name (Graph `$batch`, 20 at a time): new "Intune" grid column
  (compliance · last check-in), an Intune section in the side panel, findings `IntuneNoncompliant`,
  `IntuneSyncStale` (7 days), `IntuneNotFound`, `IntuneDuplicate`, `IntunePrimaryUser`, and a new fix
  "Ask Intune to sync" (Graph `syncDevice`). Graph is tried with the Az token first; if refused, the
  status line says so and "Connect Intune…" (header) signs in with `Connect-MgGraph`. Reports have
  Intune columns. 200 mocked tests + smoke test pass. Demo has 53 hosts now.
  **Unknowns to settle on the work laptop:** whether the Az token may read Intune at all (expect 403);
  whether a `Connect-MgGraph` session made in the background worker is seen by later background jobs
  (the tool assumes the Graph SDK session is process-wide); whether the device-code message from
  `Connect-MgGraph` reaches the GUI (use browser sign-in if not); whether Intune device names match the
  VMs' computer names in this tenant.
  **Next on the work laptop (read-only, production allowed):**
  1. `./tests/Invoke-Tests.ps1` passes.
  2. Refresh the production pool. Note what the status line says about Intune. If refused, check that
     `Microsoft.Graph.Authentication` is installed, click "Connect Intune…", refresh again.
  3. Spot-check 3 VMs against the Intune admin center: compliance, last check-in, primary user. Count
     how many show "Not found" and whether their names differ from the Intune device names (report the
     pattern only, not the names).
  4. "Ask Intune to sync" as a **dry run** on production. A real sync only on the image-test pool and
     only after the person approves in chat (it is harmless, but it is still a change).
  5. Report timings for a full-pool refresh with Intune on vs off (`Intune.Enabled = false`).

- 2026-12-08 — Mac — **Slice 6 built: agent update window.** "Agent updates…" in the toolbar reads the
  pool's scheduled agent update setting from Azure, shows it in plain words, and lets the operator pick
  no schedule or one or two weekly 2-hour windows in a time zone (or each VM's local time). Save asks to
  confirm, can be a dry run, sends only `properties.agentUpdate` (PATCH, api-version 2024-04-03), reads
  the pool back to check, and audits before/after as `AgentUpdateWindow`. Pooled pools and operators
  without `hostpools/write` see it read-only. 186 mocked tests + smoke test pass.
  **Next on the work laptop:**
  1. `./tests/Invoke-Tests.ps1` passes.
  2. Production pool (read-only): open "Agent updates…" and check it matches the portal's *Scheduled
     Agent Updates* page; then a **dry run** only — the audit log gets a DryRun entry, the portal is
     unchanged.
  3. Image-test pool, **only after the person approves in chat**: note the current setting, change it,
     confirm the portal shows the new windows, then put the original back. Also try "no schedule" and
     "each VM's local time", since the PATCH body for those has not been seen by Azure yet.
  4. If Azure refuses a body, report the sanitized error message (no IDs or names).

- 2026-12-08 — Mac — **Slice 5 built: reports.** "Export…" (next to Audit log) saves the hosts the grid
  shows — after its filter and search — as an HTML report or a CSV for Excel (pick the type in the Save
  dialog). HTML: pool summary tiles and issue counts for the whole pool, problem hosts with every
  finding, all exported hosts, and fixes from this computer's audit log for this pool in the last 30 days
  (`Reports.RemediationDays`). CSV: one row per host with issue ids, details, free GB, UTC dates; cells
  that Excel would treat as formulas are prefixed with '. 176 mocked tests + smoke test pass.
  `docs/sample-report.html` is a demo-data example. **Reports contain company data (user and VM
  names): never commit one, attach one to a report back, or paste one into chat.**
  **Next on the work laptop (read-only, production allowed):**
  1. `./tests/Invoke-Tests.ps1` passes.
  2. Export the production pool as HTML with no filter; check the counts match the grid's badges and the
     page opens without warnings in Edge. Print preview: does it fit on A4/Letter landscape?
  3. Filter to "Not ready", export CSV, open in Excel: names and accents correct, dates readable, no
     cell turned into a formula.
  4. After a fix run on the test pool, export again: the fix appears under "Recent fixes".
  5. Report back only what was wrong (sanitized), not the files.

- 2026-12-08 — Mac — **Slice 4 built: user lookup.** "Find user…" (toolbar) opens a window: type a full
  name, an email address or a VM name. Every personal host pool is searched (a VM name first, then Entra
  ID through Microsoft Graph with the Az sign-in; several matches → pick one). The result lists, worst
  first: no desktop assigned (with automatic assignment: is there a free host?), desktops in more than
  one pool, not in the desktop application group (direct or through a group, Desktop Virtualization User
  role only), pool without a desktop application group, application group in no workspace, and every
  health finding on each desktop. Desktops have "Show in grid"; "Copy as text" copies the diagnosis.
  Read-only. Log Analytics connection errors are not read yet. If Graph refuses, an email is still
  checked as a UPN and other text is matched against the start of assigned UPNs. 166 mocked tests +
  smoke test pass. Demo: `user003@contoso.example` (not in the app group), `user002@contoso.example`
  (two pools), `Nora` (no desktop yet, automatic assignment), `Anna` (several matches).
  **Next on the work laptop (all read-only, production allowed):**
  1. `./tests/Invoke-Tests.ps1` passes.
  2. Look up yourself by email, by full name and by your VM name; the three must give the same result.
  3. Look up a few people with a known complaint and compare with what was actually wrong.
  4. Directory access: does the name search work for your account? If it reports "not allowed to read
     users", record that (and whether `Get-AzADUser -First 1` works in the same session).
  5. App group check: for a user you know is assigned through a group, the result must say "through a
     group". If it says "Not in the desktop application group" for someone who can connect, record how
     they are assigned (custom role? assignment at the host pool or workspace?), sanitized.
  6. Time a lookup in production (~300 hosts are listed per search) and note it.
- 2026-12-08 — Mac — **Slice 3 built: deep health checks.** "Deep check…" runs a read-only script
  (`RemoteScripts/Get-DeepHealth.ps1`) on the selected hosts, the hosts with issues, or every running host,
  20 at a time (`Concurrency.DeepScan`). It reads the VM's instance view first (Azure VM agent status,
  failed extensions) and skips VMs that are off (it never starts them). New findings: disk low/critical
  (thresholds §4.4), restart pending, Windows updates failing (update history, last 30 days), Windows
  build behind the pool, not Intune-enrolled / Intune extension stopped, agent services down, agent not
  registered, agent installer (MSI) errors, SxS listener not listening (`qwinsta`), join broken
  (`dsregcmd`, `Test-ComputerSecureChannel`), stuck sessions (AVD session id with no matching `quser`
  logon, only judged within 15 minutes of the check), VM agent not ready, extension failed. A host is
  **Ready** only after a clean deep check younger than `DeepScan.StaleHours` (24); Info findings don't
  block it. Results are cached per pool in `%LOCALAPPDATA%\AVDHostManager\cache\deep-*.json` (company
  data: never copy it into the repo) and merged on every refresh; grid has "C: free" and "Deep check"
  columns, detail pane a "Deep check" section. Two new fixes: **Clean up disk** (`Clear-DiskSpace.ps1`:
  temp files untouched 2+ days, update download cache, DISM StartComponentCleanup, CBS/agent logs > 30
  days, the assigned user's Recycle Bin only if its SID can be matched to the user) and **Start Intune
  sync** (`Sync-Intune.ps1`: PushLaunch tasks + restart IME). After a real fix run, fixed hosts that had
  a deep result are re-checked. Azure 429s are retried with back-off. 132 mocked tests + smoke test pass;
  `Get-DeepHealth.ps1` was also run for real under Windows PowerShell 5.1 in the Windows 11 VM (not as
  SYSTEM, not on an AVD host) and its output stays under the 4 KB Run Command limit.
  **Next on the work laptop:**
  1. `./tests/Invoke-Tests.ps1` passes.
  2. **Deep check, production allowed (read-only):** select 3–5 hosts you know well, "Deep check…" →
     selected. Compare every field in the detail pane with the VM (disk, restart pending, last update,
     join, logons). Report anything wrong or empty, and the `Not read` line if one appears.
  3. Check that session ids match: on a host with a known disconnected session, the AVD session id must
     equal the `quser` id (`Logons on VM` field). If they don't match, stuck-session detection is wrong:
     report it, don't fix by guessing.
  4. Time a deep check of the whole test pool, then of ~30 production hosts; note any 429/409 errors and
     whether the Run Command output was cut (that would show as "did not report a result").
  5. Look for false alarms across production: `ExtensionFailed` from old provisioning extensions,
     `IntuneNotEnrolled` (is MDM enrollment visible to SYSTEM on your images?), `AgentInstallErrors`.
     Report which ones are noise; thresholds and rules are design questions, so propose changes back.
  6. **Clean up disk and Start Intune sync — test pool only, one host, approved in chat first:** dry run,
     then real; confirm free space went up and the user's files are untouched.
- 2026-12-08 — Mac — **Slice 2 built: remediations, batches, audit, permissions.** The fix buttons in
  the detail pane now work, and "Fix selected…" runs one remediation (or each host's recommended fix)
  on many hosts. 15 remediations: restart agent services, restart / start / reapply / redeploy VM,
  reinstall agent in place, remove and re-register (keeps the assignment), reinstall SxS stack, repair
  domain join (Detect / RepairDomain / LeaveEntra, credential from Prompt, Key Vault or
  SecretManagement), log off / remove session record, turn off drain mode, assign user, turn on Start VM
  on Connect (pool-wide), remove session host record. Engine rules: **dry run is ticked by default**
  and lists the steps it would take; a host with an active session is skipped unless Force is ticked
  (then the user gets a message and `ForceWaitMinutes`, default 10); a deallocated VM is started for
  Run Command work and put back afterwards; one registration token per batch; agent-touching fixes run
  in waves (first 10%, stop if more than 20% fail, you approve each next wave); every action goes to
  `%LOCALAPPDATA%\AVDHostManager\audit\*.jsonl` ("Audit log" button opens the folder). Buttons are greyed
  with a tooltip when the permission probe says your role lacks the needed action. Remote scripts run
  under Windows PowerShell 5.1 as SYSTEM and print `AHM-RESULT:{json}`. 95 mocked Pester tests and the
  WPF smoke test (including a demo fix run and a parallel dry-run batch) pass in the Windows 11 VM.
  **Nothing has run against real Azure.**
  **Next on the work laptop — run in this order, stop and report at the first surprise:**
  1. `./tests/Invoke-Tests.ps1` passes on the laptop.
  2. Read-only checks from slice 1 below, if not done yet.
  3. Permission probe: sign in, open each pool, confirm the fix buttons you expect are enabled for your
     role and greyed ones show a sensible reason. Report any action string the probe got wrong.
  4. **Dry runs (production allowed):** pick several problem hosts in production, "Fix selected…" with
     dry run ticked. Nothing may change in Azure. Check the "Would: …" steps make sense and the audit
     file has `DryRun` entries.
  5. **Real fixes — image-test pool only, one host at a time, the person approves each run in chat
     first, never on a host with an active session:** restart agent services → reapply VM → restart VM
     → turn off drain mode → reinstall agent (watch the host return to Available and the agent version)
     → remove and re-register (check the assigned user is the same afterwards). Then a batch of 2–3 test
     hosts with reinstall agent to see waves and the token reuse.
  6. Repair domain join: Detect mode first; only try RepairDomain/LeaveEntra on a test host that is
     really broken, with the credential provider your team uses (Key Vault or SecretManagement if
     possible; BeyondTrust is not built).
  Known assumptions to confirm: Run Command output format on your images (the `AHM-RESULT` line must
  reach the output); the agent/bootloader download links (`AgentDownload` in settings) are reachable
  from the VMs, or set them to an internal share; `Send-AzWvdUserSessionMessage` shows on the user's
  desktop; managed Run Command cleanup leaves no `ahm-*` run commands on the VM (check in the portal);
  how long reinstall agent takes before the host reports `IsRegistered`.
- 2026-12-08 — Mac — **Slice 1 built: read-only quick-tier dashboard.** Launcher, sign-in (browser or
  device code) with tenant picker, host pool discovery through Resource Graph, quick-tier health rules,
  WPF grid with filter/search/detail pane, auto-refresh, per-operator settings, demo mode. No remediation
  yet: the fix buttons are shown but disabled. 52 mocked Pester tests and the WPF smoke test pass in a
  local Windows 11 VM (PowerShell 7.6, Az.DesktopVirtualization 6.0.0, Pester 6.3).
  **Next on the work laptop — first live test, all read-only (production allowed):**
  1. `./Start-AVDHostManager.ps1 -Demo` — the window opens with sample data (no sign-in).
  2. `./tests/Invoke-Tests.ps1` — unit tests + smoke test pass on the laptop too.
  3. `./Start-AVDHostManager.ps1` — sign in, pick the tenant, confirm both host pools are listed and the
     grid fills for each. Try device-code sign-in as well.
  4. Compare the grid with the Azure portal for a few hosts you know are stuck: does each get the right
     state and issue? Record any status value or health-check name the rules did not expect.
  5. Note how long a refresh of the ~300-host production pool takes.
  6. Check whether browser sign-in works with your Conditional Access policies. If they need WAM
     (Windows sign-in broker), set `SignIn.UseWam` to `true` in `%APPDATA%\AVDHostManager\settings.json` and report
     whether sign-in still works from the background thread.
  Known assumptions to confirm: Az.DesktopVirtualization 6.x property names (checked offline in the VM,
  not against live data); `LastHeartBeat` may be empty on current agents (the heartbeat rule then never
  fires); Resource Graph power state can lag the portal by a few minutes.
- 2026-12-08 — Design agreed (`docs/DESIGN.md`).

<!-- Append newest entries at the top of this list:
- YYYY-MM-DD — <who: Mac | Work laptop> — what changed, what was tested, what is broken, what is next. -->

## First-time setup on the work laptop

1. Windows, PowerShell 7.4+ (`pwsh`), Git.
2. Get the code (see *Moving code between the machines* below) and check out `dev`.
3. Install modules for the current user:
   ```powershell
   Install-Module Az.Accounts, Az.Resources, Az.Compute, Az.DesktopVirtualization, Az.ResourceGraph,
       Az.OperationalInsights, Az.KeyVault, Pester -Scope CurrentUser
   # optional
   Install-Module Microsoft.Graph.Authentication, Microsoft.Graph.DeviceManagement,
       Microsoft.PowerShell.SecretManagement -Scope CurrentUser
   ```
4. Create `tests/Integration/local.settings.json` (git-ignored) from
   `tests/Integration/local.settings.example.json` once it exists. It names the tenant, the subscription,
   the **test** host pool and the production host pool, plus test users. These values are
   company-specific: they stay on the work laptop.
5. The person signs in with `Connect-AzAccount` themselves. Claude never types or stores passwords,
   secrets or tokens.

## Testing rules — these are hard limits

1. **Production host pool: read-only.** Discovery, quick tier, deep tier checks that only read
   (disk, pending reboot, `quser`, `dsregcmd /status`, event logs), user lookup, reports, and `-WhatIf`
   dry runs of batches. Nothing that changes a VM, a session, an assignment or a host pool setting.
2. **Remediation and batch actions run only against the image-test host pool**, and only after the
   person approves that specific run in chat (which VMs, which action).
3. **Never** log off, message, restart or remediate a VM with an active user session, in any pool,
   unless the person explicitly asks for that exact action.
4. Agent reinstall and remove/re-register: test pool only, one VM first, confirm it returns to
   `Available` with its user assignment intact before trying a batch.
5. Check every remediation's `-WhatIf` output before running it for real.
6. If the integration tests cannot tell which pool is test, stop — do not guess from names.

## Keeping company data out of the repo

The repo lives in a personal private GitHub account. Do **not** commit: tenant or subscription IDs,
host pool / resource group / VM names, user names or UPNs, IP addresses, Log Analytics output, audit
logs, screenshots of the real grid, or Run Command output from real VMs. Put them in git-ignored files
(`local.settings.json`, `logs/`, `out/`). Bug reports in commits and in this file describe the problem in
generic terms ("a host in UpgradeFailed with agent 1.0.x returns …") and use placeholders like
`<test-vm-01>`.

## Moving code between the machines (Q35)

There are two repos:

- **Personal private GitHub repo** (`AVDHostManager`): the clean source of truth. The Mac works here.
  The work laptop can read it.
- **Company enterprise GitHub repo**: the work laptop's working copy. Company-specific commits,
  settings and test results may live here.

Flow:

1. **Personal → enterprise:** on the work laptop, add the personal repo as a second remote
   (`git remote add personal <url>`), fetch, and merge `personal/dev` into the enterprise `dev`.
2. **Enterprise → personal:** the work-laptop Claude prepares a **sanitized** change set:
   - Review the whole diff against *Keeping company data out of the repo*. Strip or replace with
     placeholders every tenant, subscription, host pool, resource group, VM, user or IP value, plus any
     logs or output.
   - Put the clean changes on a branch based on `personal/dev`, by cherry-pick or by re-applying, so no
     company commit ever reaches the personal history.
   - Show the person the final diff. Push to the personal repo only after they approve it.
   - Never push enterprise history, tags or branches to the personal remote.
3. The Mac pulls `dev` and reads **Current state** first.

## Who changes what (Q36)

The work-laptop instance **fixes and commits small bugs** found during testing. Examples: wrong property
names, parsing of real status values, throttling and retry tuning, permission-probe gaps. Anything that
changes the design goes into **Current state** as a proposal for the Mac side instead of being built.
That includes new remediations, a changed state catalogue, changed safety rules and new dependencies.
This keeps the two copies from drifting apart.

## Before code reaches the work laptop (Q37)

The Mac side runs the mocked Pester suite and a WPF smoke test, where the window loads and the grid
binds to fake data, in its local Windows 11 VM before each handoff. Code arriving on the work laptop
has passed those tests. A failure there is most likely caused by the real environment, not by a basic
bug.

## How to report back

At the end of a session on the work laptop, add a **Current state** entry with:

- what was tested and against which pool (test / production-read-only),
- pass/fail per feature, with sanitized error text,
- any fixes committed (commit hashes),
- behaviour of the real environment that differs from the design's assumptions (e.g. a status value or
  health-check name not in the state catalogue, a permission the probe missed, a throttling limit hit).

Commit to the enterprise `dev` branch. Then move the sanitized changes, including this file's new
entry, to the personal repo as described in *Moving code between the machines*. The Mac side pulls,
reads this file first, and continues.

## Things only the real environment can settle

Verify these during the first live sessions and record the answers (sanitized) under Current state:

- Join type(s) actually in use on the session hosts (AD DS / hybrid / Entra ID) — the design handles all.
- Whether VMs have outbound access to Microsoft's AVD agent download links (`go.microsoft.com/fwlink/...`;
  confirm the current link IDs from Microsoft's "register session hosts" documentation).
- Whether the host pools send diagnostics to a Log Analytics workspace (AVD Insights).
- Whether operators can read the Entra user directory through Graph with the Az token (full-name search
  and group membership in the user lookup).
- How users are given access to the desktop application groups (built-in Desktop Virtualization User
  role directly, through groups, or a custom role — the lookup only recognises the built-in role).
- Whether the operator's Graph access allows reading Intune device status and triggering Sync.
- Run Command throughput and throttling at 20–25 concurrent VMs (read-only deep scan of production is
  allowed and is the realistic load test).
- The real list of AVD status values and health-check names seen, compared with DESIGN.md §4.3.

## Conventions

- Branches: `main` = releases, `dev` = work. Commit on `dev`.
- Every remediation function supports `-WhatIf` and writes an audit entry.
- Scripts sent to VMs live in `src/AVDHostManager/RemoteScripts/`, are self-contained (no module
  dependency on the VM), and return a single JSON object.
- Unit tests mock every Az cmdlet; integration tests are tagged `Integration` and read
  `local.settings.json`.
