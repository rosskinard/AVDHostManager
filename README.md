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

Deep (Run Command) health checks, disk cleanup, user lookup and reports come next.

- Design: [docs/DESIGN.md](docs/DESIGN.md)
- Testing on the work laptop: [docs/HANDOFF.md](docs/HANDOFF.md)
