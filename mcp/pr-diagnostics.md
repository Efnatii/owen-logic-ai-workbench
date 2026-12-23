# OWEN Logic controller diagnostics

Use the tools below while the editor is idle. Never start a diagnostic during a
transfer. The MCP server does not open a second connection to the serial port.
It does not operate the editor's manual download controls.

## Requirements

- Windows x64, 64-bit Python and an interactive desktop running OWEN Logic.
  The observer must be able to query the editor process and its handles.
- The USB serial driver must expose a device named `\Device\USBSER<number>`.
  The handle filter matches the access mask seen in OWEN Logic 3.4.381.
  Other drivers or builds may return no match.
- Reading reports requires the Russian editor UI, Windows PowerShell 5.1,
  Windows OCR for Russian and English, and `pr_info_readonly.ps1` alongside
  `owen_logic_server.py`. The current model parser expects the format
  `ПРnnn-nn.nnnn.nn`. Other formats are rejected.

## Launching the editor

When the [on-demand helper](../tools/OwenSingleInstance/README.md) is installed
for the matching per-user editor, `owen_logic_launch` starts the helper and
verifies the editor PID and file lock. The response distinguishes `pid`
(editor) from `guard_pid` (helper). A launch with an existing editor is
rejected. If confirmation fails, inspect the running editor before retrying.
The helper exits with the editor even if MCP is still running. With no opt-in
file, the original direct launch path is preserved.

## Example workflow

Replace the example port and model with the values shown by the editor.
Call the tools from one persistent MCP process. Keep the editor window and
project unchanged throughout a session.

| Tool | Example arguments | What to expect |
| --- | --- | --- |
| `owen_logic_pr_port_owner` | `{"port":"COM7"}` | Samples the port for at least five seconds across the detected editor processes. Can be used to distinguish two existing copies before starting a session. |
| `owen_logic_pr_session` | `{"action":"begin"}` | Requires exactly one editor. Holds an exclusive read handle on its executable and a launch gate shared by cooperating MCP instances in the Windows session. |
| `owen_logic_pr_session` | `{"action":"status"}` | Returns the process ID, check count and any detected fault. A detected process change stays recorded until the session ends. |
| `owen_logic_pr_information_read` | `{"port":"COM7"}` | Observes one newly opened device report and matches the observed port owner to the editor. |
| `owen_logic_pr_link_watch` | `{"port":"COM7","model":"ПР102-24.2416.03"}` | Compares two new reports and samples the editor status for at least five seconds between them. |
| `owen_logic_pr_session` | `{"action":"end"}` | Releases MCP-owned locks. Always end an idle session, including after a failed check. |

For either report tool, close any old information dialog **before** the call.
While the call is running, open **Прибор → Информация** in the same editor
within 20 seconds for a single report or 40 seconds for the paired check.
Wait for discovery and the complete report. For the paired check, close the
first report after it has been read, wait at least five seconds, then reopen it
within the observation window. Leave the second report visible until completion.
If the discovery phase was missed, close the dialog and start a fresh check.
The helper reads the report label in memory. It sends no clicks or keystrokes.

## Interpreting results

- `owner_pid` identifies the only editor PID observed holding the port during
  the interval. `last_sample_pids` describes the final sample separately.
  `editors` exposes PIDs and window handles without project titles. The observer
  inspects editor handle metadata and briefly duplicates a candidate handle
  with zero requested access to check its device name. It releases that
  reference within the sample. It cannot detect every short change between
  samples or identify owners outside the editor. No match is inconclusive.
- The launch lock applies to the selected executable while held. It cannot
  prevent every manual launch from another installation. Without a tray helper,
  exiting MCP releases its locks and standalone report calls hold them only
  for the call. The owner-only observer does not acquire a session.
- With the optional [tray helper](../tools/OwenSingleInstance/README.md),
  MCP checks a signalled event for the editor PID and verifies that Windows
  rejects another read of the executable with sharing violation 32. Both are
  required to accept an external lock. The session reports `image_lock_owner`
  as `tray` or `mcp`. A detected loss of the tray lock invalidates the session.
  Ending the MCP session does not release the tray lock. This signal is a
  local coordination mechanism, not authentication or permission to write.
- A successful paired check requires two fresh dialogs, matching model and
  firmware, stable process, window, status and device path, an observed matching
  editor PID, and status sampling gaps no greater than 750 ms. It cannot verify
  the controller serial number, continuous packet replies or continuous port
  ownership. A missed sample alone does not establish a USB disconnect.
- Session start/end, owner observations, paired checks and write preflights
  log selected fields to `%LOCALAPPDATA%\OwenLogicMCP\pr-guard.jsonl`
  (home directory fallback). The log omits titles, project paths, serial
  numbers, raw error messages and screenshots. Treat the log as local data.

## Compatibility

Preflight for `download`, `firmware_update` and `replication_write` now requires
fresh, sequenced device replies for five seconds. The production reply adapter
is intentionally unavailable. These checks therefore fail closed. Only tests
supply simulated replies. No write executor is included. Preflight aliases use
their own declared action and return the actual check result. The generic
hotkey sender and its raw-key alias now accept only documented offline shortcuts.
The install search also checks the per-user Programs directory.

## Offline tests

Run from the repository root with `python -B -m unittest discover -s mcp -p "test_pr_guard.py" -v`.
The Windows launch test uses a temporary copy of the system sort utility.
It does not launch a second editor or require a controller.
