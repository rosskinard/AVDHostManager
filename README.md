# AVD Host Manager

PowerShell 7 + WPF tool for health checks and remediation of personal (single-session, persistent)
Azure Virtual Desktop session hosts.

![Demo mode](docs/images/demo-mode.png)

## Run it

Windows with PowerShell 7.4 or later:

```powershell
./Start-AVDHostManager.ps1          # sign in to Azure
./Start-AVDHostManager.ps1 -Demo    # sample data, no sign-in
```

The launcher offers to install the Az modules it needs for your user account.

## Test it

```powershell
./tests/Invoke-Tests.ps1            # mocked Pester tests + WPF smoke test
```

## Status

- Slice 1: read-only quick-tier dashboard (sign-in, tenant picker, host pool discovery, health grid).
- Slice 2: remediations (agent restart/reinstall/re-register, VM power actions, SxS, domain join,
  sessions, drain, assignment) with dry run, session safety, batches in waves, audit log and
  permission-aware buttons. Not yet tested against real Azure.
- Slice 3: deep health checks through a read-only Run Command (disk, restart, updates, Intune,
  agent, SxS, logons, join), a "Ready" state, cached results, disk cleanup and Intune sync fixes.
- Slice 4: "Find user…" — search by name, email or VM name across every personal host pool and see why
  that person's desktop may not be available (no desktop, desktops in two pools, not in the desktop
  application group, application group in no workspace, plus every health finding on their desktops).

- Slice 5: reports — "Export…" saves the hosts shown in the grid (with its filter and search) as a
  self-contained HTML report or a CSV file for Excel. [Sample report (demo data)](docs/sample-report.html).

- Slice 6: agent update window — "Agent updates…" shows when Azure may update the AVD agent on the
  host pool and lets you set up to two weekly 2-hour maintenance windows (or no schedule), with a dry
  run and an audit entry.

  ![Agent updates dialog in demo mode](docs/images/agent-updates.png)

- Slice 7: Intune status through Microsoft Graph — every refresh looks up each VM's Intune device:
  compliance and last check-in in a new "Intune" column, details in the side panel, findings for
  non-compliant, no check-in for 7 days, no Intune device, duplicate records and a primary user who is
  not the assigned user, and an "Ask Intune to sync" fix. "Connect Intune…" signs in to Microsoft Graph
  when the Azure sign-in may not read Intune (needs the `Microsoft.Graph.Authentication` module).

- Slice 8: Log Analytics — when the host pool sends its Connection and Error logs to a workspace,
  every refresh reads the last 24 hours: a "Last connection" column, a Connections section in the side
  panel, a warning when a desktop's last connection attempt failed (with the AVD error code and
  message) and a note for errors the user recovered from. The user lookup shows the person's own
  connection and feed errors per host pool.

Every feature in the design is now built. Nothing has been tested against real Azure yet. Nothing has been tested against real Azure yet.

![Find user window (demo data)](docs/images/user-lookup.png)

- Design: [docs/DESIGN.md](docs/DESIGN.md)
- Testing on the work laptop: [docs/HANDOFF.md](docs/HANDOFF.md)
