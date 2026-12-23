# Optional single-instance helper for OWEN Logic

The optional Windows tray helper starts with OWEN Logic and exits when that
editor process ends. It does not run at sign-in or wait in the background
between editor sessions. The protected shortcuts work even when MCP is offline.
It does not communicate with a controller, send keystrokes, modify the editor
binary or terminate existing editors. Installing the MCP server alone leaves
Windows settings unchanged.

## Supported installation

Use a 64-bit Windows desktop with .NET Framework 4.x, the Framework64 C#
compiler, Windows Forms and PowerShell. Run as the current desktop user.
The installer checks for these existing per-user settings before redirecting them.

- `%LOCALAPPDATA%\Programs\Owen\Owen Logic\ProgramRelayFBD.exe`
- Desktop shortcut `Owen Logic.lnk` and Start menu shortcut
  `Programs\Owen\Owen Logic\Owen Logic.lnk` pointing to that executable
  without arguments
- Default value at `HKCU\Software\Classes\OwenLogic.Document2\shell\open\command`
  set to the quoted editor path followed by `"%1"`

Different installations, pinned shortcuts or a file association override may
use another launch path. Check those before relying on the helper.

## Build and test without installing

From the repository root in PowerShell, run

```powershell
& .\tools\OwenSingleInstance\Build-Test.ps1
```

The test uses a mock editor in its own directory and a separate set of named
Windows objects. It races six launches, checks a direct duplicate, closes the
mock and opens it again with a filename containing spaces. Both cycles must
end with the guard gone and the status file removed. The obsolete watch option
and a missing project must also exit immediately. A successful test
builds `OwenSingleInstance.exe` locally. No executable is distributed.

## Opt in

Close the editor normally, save any changes and ensure no transfer is in progress.
Review the scripts and run the following commands only on the intended account.

```powershell
& .\tools\OwenSingleInstance\Setup.ps1 -Action Install
& .\tools\OwenSingleInstance\Setup.ps1 -Action Status
```

Installation copies the helper and setup script to
`%LOCALAPPDATA%\Programs\OwenSingleInstance`, backs up the shortcuts under
`original`, redirects both shortcuts and the per-user open command, and
creates the `on-demand.v1` opt-in file for MCP. No Startup entry is created.

### Upgrade from the previous always-on helper

After building, close OWEN Logic and exit the old tray helper. From the build
directory in this repository run `& .\tools\OwenSingleInstance\Setup.ps1 -Action Upgrade`.
This requires the existing shortcuts and association to point to the helper.
It saves the previous files and removes the old Startup shortcut only if its
target and `--watch` argument match. Restart any older MCP process outside
transfers to load the updated launch path.

## Behavior and limits

- The managed entry points serialize launches. A repeat launch tries to
  activate the existing editor. If a second project was requested, open it
  from **Файл → Открыть** in that editor. The helper does not replace a project.
- The watcher waits at least 1.2 seconds for the editor host to read its own
  executable, then holds a read-only handle with exclusive sharing and checks
  for Windows error 32 on a second read. Direct EXE launches bypass the initial
  launch gate and can race before the lock is held. A different installation
  is outside the file lock. A conflict triggers a warning, not forced closure.
- The tray shows the protected PID. The local `status.txt` stores state and
  process IDs and can be stale after a crash. Check the tray and running
  processes. Do not start a transfer if lock verification fails.
- When the tracked editor process ends, the guard releases the file, removes
  the tray icon and status file and exits. Minimizing the editor or closing a
  single project while the editor keeps running does not end protection.
- **Starting the editor EXE directly while no helper is running bypasses
  protection.** Use the redirected shortcuts, the file association or the
  updated MCP launcher. Verify the shortcuts again after an editor update.
  The helper does not reserve the COM port. See the
  [MCP diagnostics](../../mcp/pr-diagnostics.md) for session behavior.

## Restore the previous launch paths

Close the editor and wait for the helper to exit. In the same account, run

```powershell
& "$env:LOCALAPPDATA\Programs\OwenSingleInstance\Setup.ps1" -Action Remove
```

This restores the original launch paths still targeting the helper and removes
the MCP opt-in marker. The backup folder and utility files remain for review.
Check the restored paths before manually archiving the installation directory.
The installer refuses to overwrite an existing helper executable.
