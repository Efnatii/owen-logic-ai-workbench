"""Offline only. No serial port, GUI events or real bench log."""
import json
import sys
import os
import subprocess
import tempfile
import shutil
from contextlib import nullcontext
import time
import unittest
from pathlib import Path
from unittest.mock import patch, mock_open

sys.path.insert(0, str(Path(__file__).resolve().parent))
import owen_logic_server as srv

TARGET = dict(port="COM7", device_model="PR102", serial_number="TEST")
ROW = dict(image_name="ProgramRelayFBD.exe", pid=42)


class Information(unittest.TestCase):
    def setUp(self):
        self.report = dict(port="COM7", discovery=True,
            ru=["Головное устройство:", "Название подключенного прибора: ПР102-24.241Б.0З",
                "Версия ГЮ прибора: V1.23", "Среднее значение времени цикла: 0,00 мс"],
            digits=["Header", "device: nP102-24.2416.03", "firmware: V1.23"])

    def test_watch_boundary_and_separation_from_write_guard(self):
        data = dict(first=dict(self.report, dialog=100), second=dict(self.report, dialog=101),
                    samples=list(range(0, 5001, 250)))
        result = srv.evaluate_pr_watch(data, "COM7", "ПР102-24.2416.03")
        self.assertEqual(result["duration_ms"], 5000)
        self.assertEqual(result["fresh_reports"], 2)
        self.assertTrue(result["status_stable"])
        self.assertFalse(result["continuous_replies_verified"])
        self.assertFalse(result["write_guard_passed"])
        self.assertFalse(result["execution_permitted_by_this_tool"])

    def test_watch_rejects_bad_intervals(self):
        for samples in ([], [0,5000], list(range(0,5000,100)), [0,100,99]+list(range(200,5100,100)),
                        [0,751]+list(range(800,5100,100)), list(range(900,6000,100))):
            with self.subTest(samples=samples), self.assertRaises(ValueError):
                srv.evaluate_pr_watch(dict(first=dict(self.report, dialog=100),
                    second=dict(self.report, dialog=101), samples=samples), "COM7", "ПР102-24.2416.03")

    def test_watch_rejects_reuse_target_changes_and_missing_discovery(self):
        for change in (dict(dialog=100), dict(port="COM4"), dict(discovery=False),
                       dict(ru=[s.replace("1.23","1.24") for s in self.report["ru"]],
                            digits=[s.replace("1.23","1.24") for s in self.report["digits"]])):
            data = dict(first=dict(self.report, dialog=100),
                        second={**self.report, "dialog":101, **change}, samples=list(range(0,5001,100)))
            with self.assertRaises(ValueError):
                srv.evaluate_pr_watch(data, "COM7", "ПР102-24.2416.03")

    def test_device_only(self):
        result = srv.parse_pr_report(self.report, "COM7")
        self.assertEqual(result["model"], "ПР102-24.2416.03")
        self.assertEqual(result["firmware"], "1.23")
        for flag in ("execution_permitted_by_this_tool", "write_started",
                     "serial_confirmed", "continuous_replies_verified"):
            self.assertFalse(result[flag])

    def test_reject_incomplete_mismatched_or_stale(self):
        for change in (dict(port="COM5"), dict(discovery=False), dict(ru=["Нет связи"]),
                       dict(digits=["Header", "nP102-24.2416.03", "V1.24"]),
                       dict(digits=["Header", "nP102-24.2416.01", "V1.23"])):
            with self.assertRaises(ValueError):
                srv.parse_pr_report({**self.report, **change}, "COM7")


@unittest.skipUnless(os.name == "nt", "Windows sharing semantics")
class WindowsLaunchGuard(unittest.TestCase):
    def test_windows_tray_needs_both_pid_event_and_denied_read(self):
        import ctypes
        from ctypes import wintypes

        kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        create = srv._win_function(kernel, "CreateEventW", wintypes.HANDLE, wintypes.LPVOID,
                                  wintypes.BOOL, wintypes.BOOL, wintypes.LPCWSTR)
        close = srv._win_function(kernel, "CloseHandle", wintypes.BOOL, wintypes.HANDLE)
        # Use the test process and a temporary file, never the installed editor.
        pid = os.getpid()
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "fixture.bin"
            path.write_bytes(b"fixture")
            with srv._protect_image(path), self.assertRaises(RuntimeError):
                srv._check_tray_lock(pid, path)
            marker = create(None, True, True, rf"Local\OwenSingleInstance.Locked.{pid}")
            self.assertTrue(marker)
            try:
                with self.assertRaises(RuntimeError):
                    srv._check_tray_lock(pid, path)
                with srv._protect_image(path):
                    srv._check_tray_lock(pid, path)
            finally:
                close(marker)

    def test_running_copy_survives_and_lock_released_after_abort(self):
        # Isolated stdin-only test program. Never start a second real editor.
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "mock-editor.exe"
            shutil.copyfile(Path(os.environ["SystemRoot"]) / "System32" / "sort.exe", path)
            def start():
                return subprocess.Popen([str(path)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=subprocess.PIPE, creationflags=subprocess.CREATE_NO_WINDOW)
            first = start()
            try:
                time.sleep(0.3)
                self.assertIsNone(first.poll())
                with self.assertRaises(TimeoutError):
                    with srv._protect_image(path):
                        with self.assertRaises(OSError) as exc:
                            start().communicate(b"b\r\na\r\n", timeout=4)
                        self.assertEqual(exc.exception.winerror, 32)
                        self.assertIsNone(first.poll())
                        raise TimeoutError("simulated device fault")
                self.assertEqual(start().communicate(b"b\r\na\r\n", timeout=4)[0].splitlines(), [b"a",b"b"])
            finally:
                self.assertEqual(first.communicate(b"d\r\nc\r\n",timeout=4)[0].splitlines(), [b"c",b"d"])

    def test_mcp_launch_gate(self):
        with patch.object(srv, "_launch_owen_logic") as spawn:
            with srv._launch_gate():
                with self.assertRaises(RuntimeError):
                    srv.launch_owen_logic({})
                spawn.assert_not_called()
            srv.launch_owen_logic({})
            spawn.assert_called_once()


class OnDemandLaunch(unittest.TestCase):
    def test_launch_returns_editor_pid_and_preserves_project_argument(self):
        with tempfile.TemporaryDirectory() as folder:
            exe = Path(folder) / "editor.exe"
            exe.touch()
            project = Path(folder) / "Example file.owle"
            project.touch()
            helper = Path(folder) / "helper.exe"
            (helper.parent / "status.txt").write_text("LOCKED 42 100", encoding="utf-8")
            with (patch.object(srv, "find_installation_data", return_value={"executable": str(exe)}),
                  patch.object(srv, "_on_demand_helper", return_value=helper),
                  patch.object(srv, "windows_gui_runtime_env", return_value=({}, [])),
                  patch.object(srv.subprocess, "Popen") as start,
                  patch.object(srv, "_owner_pids", return_value=[42]),
                  patch.object(srv, "_editor_binary", return_value=exe.resolve()),
                  patch.object(srv, "_check_tray_lock") as lock,
                  patch.object(srv, "enum_windows", return_value=[]) as windows):
                start.return_value.pid = 100
                start.return_value.poll.return_value = None
                result = srv._launch_owen_logic({"project_path": str(project), "wait_seconds": 0})
                self.assertEqual(start.call_args.args[0], [str(helper), str(project.resolve())])
                self.assertEqual((result["pid"], result["guard_pid"]), (42, 100))
                windows.assert_called_once_with(pid=42, owen_only=False)
                lock.assert_called_with(42, exe)

    def test_failed_launch_cannot_reuse_old_report(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(srv.subprocess, "Popen") as proc:
            helper = Path(folder) / "helper.exe"
            (helper.parent / "status.txt").write_text("LOCKED 42 99", encoding="utf-8")
            proc.pid = 100
            proc.poll.side_effect = [None, 2]
            with self.assertRaises(RuntimeError):
                srv._guarded_editor_pid(helper, proc, Path("editor.exe"))


class PortOwner(unittest.TestCase):
    def test_owner_is_observation_not_permanent_lock(self):
        samples = [(0, (42,)), (100, ()), (200, (42,)), (300, ())]
        data = srv._owner_summary(samples, 42)
        self.assertEqual(data["owner_pid"], 42)
        self.assertEqual(data["last_sample_pids"], [])
        self.assertEqual(data["observed_intervals"], 2)
        self.assertFalse(data["continuous_ownership_verified"])
        self.assertFalse(data["write_guard_passed"])
        self.assertFalse(data["execution_permitted_by_this_tool"])

    def test_missing_wrong_or_competing_owner(self):
        for rows in ([], [(1,())], [(1,(43,))], [(1,(42,43))],
                     [(1,(42,)),(100,()),(200,(43,))]):
            data = srv._owner_summary(rows, 42)
            self.assertFalse(data["port_owner_verified"])
            self.assertIsNone(data["owner_pid"])

    def test_only_second_editor_owns_port(self):
        data = srv._owner_summary([(0,()), (100,(43,))])
        self.assertEqual(data["observed_owner_pids"], [43])
        self.assertEqual(data["owner_pid"], 43)

    def test_port_path_change_aborts(self):
        with patch.object(srv,"_owner_pids",return_value=[42]), \
                patch.object(srv,"_EditorUsbHandles"), \
                patch.object(srv,"_usb_serial_path",side_effect=["usb0","usb1"]):
            with self.assertRaises(RuntimeError):
                srv._observe_port("COM7")

    def test_no_arbitrary_port_paths(self):
        for port in ("", "COM0", "COM7:", "COM7/foo", "AUX"):
            with self.assertRaises(ValueError):
                srv._usb_serial_path(port)


class DiagnosticsPrivacy(unittest.TestCase):
    def test_new_tools_registered_and_dispatched(self):
        response = srv.handle_request({"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
        names = [tool["name"] for tool in response["result"]["tools"]]
        for operation in ("pr_session", "pr_port_owner", "pr_information_read", "pr_link_watch"):
            name = "owen_logic_" + operation
            with self.subTest(name=name), patch.object(srv, operation, return_value={"ok": True}) as handler:
                self.assertEqual(names.count(name), 1)
                self.assertTrue(srv.call_tool_data(name, {})["ok"])
                handler.assert_called_once_with({})

    def test_create_private_log_directory_and_filter_sensitive_fields(self):
        with tempfile.TemporaryDirectory() as folder:
            log = Path(folder) / "new" / "pr-guard.jsonl"
            with patch.object(srv, "PR_GUARD_LOG", log):
                srv._log_pr_check(dict(action="link_watch", ok=False, port="COM7",
                                       title="private", serial_number="private",
                                       reason="private", path="private"))
                srv._log_pr_check(dict(action="session_end", ok=True))
            first, second = map(json.loads, log.read_text(encoding="utf-8").splitlines())
            self.assertEqual(set(first), {"time", "action", "port", "ok"})
            self.assertTrue(second["ok"])

    def test_owner_returns_window_handle_without_project_name(self):
        data = dict(port_owner_verified=True, owner_pid=42, editor_pids=[42])
        window = dict(pid=42, hwnd=11, title="Owen Logic - private.owle")
        with patch.object(srv, "_observe_port", return_value=data), \
             patch.object(srv, "enum_windows", return_value=[window]), \
             patch.object(srv, "_log_pr_check"):
            result = srv.call_tool_data("owen_logic_pr_port_owner", {"port": "COM7"})
        self.assertEqual(result["editors"], [{"pid": 42, "window_handles": [11]}])
        self.assertNotIn("private", json.dumps(result))


class Guard(unittest.TestCase):
    def setUp(self):
        def replace(name, **kwargs):
            p = patch.object(srv, name, **kwargs)
            self.addCleanup(p.stop)
            return p.start()
        self.processes = replace("tasklist_programrelay", return_value=[ROW])
        replace("_editor_binary", return_value=Path("mock-editor.exe"))
        replace("_launch_gate", side_effect=nullcontext)
        self.lock = replace("_protect_image", side_effect=lambda path: nullcontext())
        self.window = replace("select_window", return_value=dict(pid=42, hwnd=11, title="Test"))
        self.log = replace("PR_GUARD_LOG")
        self.log.open = mock_open()
        self.keys = replace("send_hotkey", side_effect=AssertionError("UI forbidden"))
        self.probe = replace("_observe_port", return_value={"port":"COM7","port_owner_verified":True})
        self.seq = 0

    def test_no_read_or_permit_if_lock_fails(self):
        self.lock.side_effect = PermissionError("lock denied")
        with patch.object(srv, "_read_protected_information") as read:
            self.assertFalse(srv.pr_link_watch({})["ok"])
            read.assert_not_called()
            self.assertFalse(srv.pr_write_guard("download", TARGET)["passed"])

    def test_other_file_lock_is_not_trusted(self):
        self.lock.side_effect = OSError(13, "sharing", None, 32)
        with patch.object(srv, "_check_tray_lock", side_effect=RuntimeError("no marker")):
            with self.assertRaises(RuntimeError):
                srv.pr_session({"action":"begin"})
            self.assertFalse(srv.pr_session({"action":"status"})["active"])

    def test_tray_survives_diagnostic_without_a_session(self):
        self.lock.side_effect = OSError(13, "sharing", None, 32)
        with patch.object(srv, "_check_tray_lock") as check, patch.object(
            srv, "_read_protected_information", return_value={"ok":True,"port":"COM7"}
        ):
            result = srv.pr_information_read({})
            self.assertEqual(check.call_count, 2)
            self.assertFalse(result["image_lock_released"])
            self.assertEqual(result["image_lock_owner"],"tray")

    def test_tray_disappearance_invalidates_session(self):
        self.lock.side_effect = OSError(13, "sharing", None, 32)
        with patch.object(srv, "_check_tray_lock") as check:
            self.assertTrue(srv.pr_session({"action":"begin"})["active"])
            self.addCleanup(srv.pr_session, {"action":"end"})
            check.side_effect = RuntimeError("tray gone")
            self.assertFalse(srv.pr_session({"action":"status"})["ok"])
            check.side_effect = None
            self.assertFalse(srv.pr_session({"action":"status"})["ok"])
            self.assertFalse(srv.pr_session({"action":"end"})["active"])

    def test_persistent_session_and_nested_read(self):
        state = srv.pr_session({"action":"begin"})
        self.addCleanup(srv.pr_session, {"action":"end"})
        self.assertTrue(state["active"])
        with self.assertRaises(RuntimeError):
            srv.pr_session({"action":"begin"})
        with patch.object(srv, "_read_protected_information", return_value={"ok":True,"port":"COM7"}):
            self.assertFalse(srv.pr_information_read({})["image_lock_released"])
        self.lock.assert_called_once()
        self.assertTrue(srv.pr_session({"action":"status"})["active"])
        self.assertFalse(srv.pr_session({"action":"end"})["active"])

    def test_session_latches_violation_until_end(self):
        srv.pr_session({"action":"begin"})
        self.addCleanup(srv.pr_session, {"action":"end"})
        self.processes.return_value = [ROW,dict(ROW, pid=45)]
        srv._pr_hold["thread"].join(timeout=2)
        self.processes.return_value = [ROW]
        result = srv.pr_session({"action":"status"})
        self.assertFalse(result["ok"])
        self.assertTrue(result["active"])
        self.assertFalse(srv.pr_link_watch({})["ok"])
        self.assertFalse(srv.pr_session({"action":"end"})["active"])

    def test_second_instance_on_final_check(self):
        def finish(*args):
            self.processes.return_value = [ROW,dict(ROW, pid=45)]
            return {"ok":True,"port":"COM7"}
        with patch.object(srv, "_read_protected_information", side_effect=finish):
            self.assertFalse(srv.pr_link_watch({})["ok"])

    def test_report_without_owner_is_not_confirmation(self):
        self.probe.return_value={"port":"COM7","port_owner_verified":False}
        with patch.object(srv,"_read_protected_information",return_value={"ok":True,"port":"COM7"}):
            self.assertFalse(srv.pr_link_watch({"port":"COM7"})["ok"])

    def reply(self, editor, target):
        self.seq += 1
        return dict(ok=True, editor=editor, target=target, received=time.monotonic(), sequence=self.seq)

    def test_real_five_seconds_with_fake_replies(self):
        with patch.object(srv, "pr_editor_reply", self.reply):
            start = time.monotonic()
            result = srv.pr_write_guard("download", TARGET)
            self.assertTrue(result["passed"], result)
            self.assertGreaterEqual(time.monotonic() - start, 5)
            self.assertGreaterEqual(result["samples"], 8)
            self.assertFalse(result["write_started"])
            self.log.open().write.assert_called_once()

    def test_instances(self):
        for rows in ([], [ROW, dict(ROW, pid=43)], [dict(error="unknown")]):
            self.processes.return_value = rows
            with patch.object(srv, "pr_editor_reply") as reader:
                self.assertFalse(srv.pr_write_guard("download", TARGET)["passed"])
                reader.assert_not_called()

    def test_untrusted_input_and_alias(self):
        for name, action, actual in (("device_download", "connect", "download"),
                                    ("live_device_preflight", "update_firmware", "firmware_update"),
                                    ("live_device_preflight", "program_download", "download")):
            data = srv.call_tool_data("owen_logic_" + name, dict(action=action, target=TARGET,
                       passed=True, dry_run=False, simulated=True, samples=99, write_guard={"passed":True}))
            check = data.get("preflight", data)
            if "preflight" in data:
                self.assertFalse(data["ok"])
            self.assertEqual(check["action"], actual)
            self.assertFalse(check["preflight_passed"])
            self.assertFalse(check["execution_permitted_by_this_tool"])
            self.assertFalse(check["opened_serial_port"])
            self.assertIn("свежих", check["write_guard"]["reason"])

    def test_keyboard(self):
        for tool in ("send_hotkey", "send_hotkey_safe"):
            for keys in (["CTRL", "F7"], ["f7", "ctrl"], [" ctrl ", "f7"], ["ENTER"], ["ALT", "D"]):
                with self.assertRaises((ValueError, RuntimeError)):
                    srv.call_tool("owen_logic_" + tool, {"keys": keys})
        self.keys.assert_not_called()

    def test_faults_and_fresh_retry(self):
        for failure in ("port", "model", "serial", "stale", "frozen", "timeout",
                        "late", "disconnect", "window", "second", "last", "gap"):
            with self.subTest(failure=failure), patch.object(srv, "time") as clock:
                tick = [0.]
                clock.monotonic.side_effect = lambda: tick[0]
                clock.sleep.side_effect = lambda seconds: tick.__setitem__(0, tick[0]+seconds)
                self.seq = 0
                def read(editor, target):
                    r = self.reply(editor, target)
                    r["received"] = tick[0]
                    if failure == "last" and tick[0] >= 5:
                        self.processes.return_value = [ROW, dict(ROW, pid=43)]
                    if self.seq == 10:
                        if failure in ("port", "model", "serial"):
                            values = list(target)
                            values[("port","model","serial").index(failure)] = "OTHER"
                            r["target"] = tuple(values)
                        if failure == "stale": r["received"] -= 1
                        if failure == "frozen": r["sequence"] = 9
                        if failure == "timeout": raise TimeoutError()
                        if failure == "late": tick[0] += 1
                        if failure == "disconnect": r["ok"] = False
                        if failure == "window": self.window.return_value["hwnd"] = 12
                        if failure == "second": self.processes.return_value = [ROW, dict(ROW,pid=43)]
                        if failure == "gap": clock.sleep.side_effect = lambda s: tick.__setitem__(0,tick[0]+1)
                    return r
                with patch.object(srv, "pr_editor_reply", read):
                    self.assertFalse(srv.pr_write_guard("firmware_update", TARGET)["passed"])
                self.processes.return_value = [ROW]
                self.window.return_value["hwnd"] = 11
                clock.sleep.side_effect = lambda s: tick.__setitem__(0,tick[0]+s)
                before = tick[0]
                with patch.object(srv, "pr_editor_reply", lambda e,t: dict(self.reply(e,t), received=tick[0])):
                    self.assertTrue(srv.pr_write_guard("firmware_update", TARGET)["passed"])
                    self.assertGreaterEqual(tick[0]-before,5)

    def test_log_error(self):
        self.log.open.side_effect = OSError()
        self.assertIn("журнал", srv.pr_write_guard("download", TARGET)["reason"])

    def test_log_failure_releases_session(self):
        self.log.parent.mkdir.side_effect = PermissionError("test")
        self.addCleanup(srv.pr_session, {"action": "end"})
        with self.assertRaises(PermissionError):
            srv.pr_session({"action": "begin"})
        self.assertFalse(srv.pr_session({"action": "status"})["active"])

if __name__ == "__main__":
    unittest.main(verbosity=2)
