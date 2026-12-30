"""Offline device selection and diagnostic summary checks with synthetic input."""
from contextlib import redirect_stderr, redirect_stdout
import io
import json
from pathlib import Path
import plistlib
import runpy
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, call, patch

from iphone_restart import receipt, verify_process


probe = runpy.run_path(str(Path(__file__).with_name("test-iphone.py")))
eligible = probe["eligible"]


def phone(transport="wired"):
    return {
        "identifier": "test-device",
        "properties": {
            "hardware": {"productFamily": "iPhone", "fidelity": "physical", "udid": "test-udid"},
            "connection": {"transportType": transport, "pairingState": "paired", "state": "connected"},
        },
    }


class DeviceSelectionTests(unittest.TestCase):
    def test_bundle_configuration_is_local_and_unambiguous(self):
        with tempfile.TemporaryDirectory() as folder:
            config = Path(folder) / "Local.xcconfig"
            self.assertEqual(probe["device_bundle"](config), "app.codexdisplay")
            config.write_text("CODEX_DISPLAY_BUNDLE_ID = org.example.test // signing\nCODEX_DISPLAY_LEGACY_CLIENT = NO\n")
            self.assertEqual(probe["device_bundle"](config), "org.example.test")
            for value in ("invalid", "org.bad\nCODEX_DISPLAY_BUNDLE_ID = org.duplicate", ""):
                config.write_text("CODEX_DISPLAY_BUNDLE_ID = " + value)
                with self.assertRaises(SystemExit):
                    probe["device_bundle"](config)

    def test_wired_and_usb_work_by_default_and_with_wireless_enabled(self):
        for transport in ("wired", "USB"):
            with self.subTest(transport=transport):
                device = phone(transport)
                self.assertTrue(eligible(device))
                self.assertTrue(eligible(device, wireless=True))
                self.assertEqual(probe["hardware"](device)["udid"], "test-udid")

    def test_top_level_xcode_fields_require_opt_in_for_local_network(self):
        device = {
            "identifier": "test-device",
            "properties": {},
            "hardwareProperties": {"deviceType": "IPHONE", "reality": "Physical", "udid": "test-udid"},
            "connectionProperties": {
                "tunnelState": "Connected", "transportType": "localNetwork", "pairingState": "Paired",
            },
        }
        self.assertFalse(eligible(device))
        self.assertTrue(eligible(device, wireless=True))
        self.assertEqual(probe["hardware"](device)["udid"], "test-udid")

    def test_single_key_enum_objects(self):
        device = phone()
        for fields in device["properties"].values():
            for key, value in fields.items():
                if key != "udid":
                    fields[key] = {value: {}}
        self.assertTrue(eligible(device))
        device["properties"]["connection"]["pairingState"] = {"unpaired": {}}
        self.assertFalse(eligible(device, wireless=True))

    def test_wireless_never_relaxes_device_or_trust_checks(self):
        for section, key, value in (
            ("hardware", "productFamily", "iPad"),
            ("hardware", "fidelity", "simulator"),
            ("connection", "pairingState", "unpaired"),
            ("connection", "state", "disconnected"),
            ("connection", "transportType", "unknown"),
        ):
            with self.subTest(key=key):
                device = phone("localNetwork")
                device["properties"][section][key] = value
                self.assertFalse(eligible(device, wireless=True))

    def test_missing_or_empty_identifiers_are_ineligible(self):
        for key in ("identifier", "udid"):
            for value in ("", None):
                with self.subTest(key=key, value=value):
                    device = phone()
                    fields = device if key == "identifier" else device["properties"]["hardware"]
                    if value is None:
                        del fields[key]
                    else:
                        fields[key] = value
                    self.assertFalse(eligible(device))


class RunningAppTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.app = Path(directory.name)
        info = {"CFBundleIdentifier": probe["BUNDLE"], "CFBundleVersion": "28",
                "CFBundleShortVersionString": "1", "CFBundleExecutable": "CodexDisplay"}
        (self.app / "Info.plist").write_bytes(plistlib.dumps(info))
        self.installed = {"bundleIdentifier": probe["BUNDLE"], "bundleVersion": "28", "version": "1",
                          "url": "file:///private-container/CodexDisplay.app/"}
        self.live = {"processIdentifier": 86542, "executable": self.installed["url"] + "CodexDisplay"}
        self.output = io.StringIO()

    def inspect(self, processes, *options):
        run = probe["run"]
        device = Mock(side_effect=[{"devices": [phone("localNetwork")]},
                                   {"apps": [self.installed]}, {"runningProcesses": processes}])
        with patch.object(sys, "argv", ["test-iphone.py", "--check-running", "--wireless", *options]), \
                patch.dict(run.__globals__, APP=self.app, device=device), \
                patch.object(subprocess, "run", side_effect=AssertionError("Unexpected command")), \
                patch.object(subprocess, "Popen", side_effect=AssertionError("Unexpected process")), \
                redirect_stdout(self.output), redirect_stderr(self.output):
            try:
                run()
            finally:
                reads = [call("list", "devices"),
                         call("device", "info", "apps", "--device", "test-device", "--bundle-id", probe["BUNDLE"]),
                         call("device", "info", "processes", "--device", "test-device")]
                self.assertEqual(device.call_args_list, reads[:device.call_count])
        self.assertEqual(device.call_count, 3)

    def test_read_only_mode_checks_installed_executable_without_launch_or_build(self):
        self.inspect([{"processIdentifier": 7, "executable": "file:///private-other"}, self.live])
        self.assertIn("build 28 is running", self.output.getvalue())
        for value in ("private-", "test-device", "86542", str(self.app)):
            self.assertNotIn(value, self.output.getvalue())

    def test_read_only_mode_can_still_confirm_the_previous_signed_build(self):
        legacy = self.app / "CodexVision.app"
        legacy.mkdir()
        info = plistlib.loads((self.app / "Info.plist").read_bytes())
        info["CFBundleExecutable"] = "CodexVision"
        (legacy / "Info.plist").write_bytes(plistlib.dumps(info))
        self.app = self.app / "CodexDisplay.app"
        self.installed["url"] = "file:///private-container/CodexVision.app/"
        with self.assertRaises(SystemExit):
            self.inspect([self.live])
        self.inspect([dict(self.live, executable=self.installed["url"] + "CodexVision")])

    def test_missing_old_ambiguous_or_invalid_process_cannot_confirm_running(self):
        old = dict(self.live, executable="file:///old/CodexDisplay.app/CodexDisplay")
        for rows in ([], [old], [old, self.live], [self.live, self.live],
                     [dict(self.live, processIdentifier=True)], None):
            with self.subTest(rows=rows), self.assertRaisesRegex(SystemExit, "confirm.*running") as error:
                self.inspect(rows)
            self.assertNotIn("private-", str(error.exception))

    def test_rejects_wrong_bundle_version_or_container_and_incompatible_modes(self):
        for key, value in (("bundleIdentifier", "private-other"), ("bundleVersion", "27"),
                           ("version", "2"), ("url", "file:///private-other/Other.app/")):
            with self.subTest(key=key), patch.dict(self.installed, {key: value}), self.assertRaises(SystemExit) as error:
                self.inspect([self.live])
            self.assertNotIn("private-", str(error.exception))
        with self.assertRaises(SystemExit) as error:
            self.inspect([self.live], "--retention")
        self.assertEqual(error.exception.code, 2)

    def test_truncated_local_build_metadata_fails_without_diagnostics(self):
        (self.app / "Info.plist").write_bytes(b"<plist><dict><key>private-corrupt")
        with self.assertRaisesRegex(SystemExit, "Could not verify") as error:
            self.inspect([self.live])
        self.assertNotIn(str(self.app), str(error.exception))
        self.assertNotIn("private-", self.output.getvalue())


class DeviceErrorTests(unittest.TestCase):
    def message(self, response, operation=("process", "launch")):
        result = subprocess.CompletedProcess([], 1, response, b"private-stderr")
        output = io.StringIO()
        with patch.object(subprocess, "run", return_value=result), redirect_stdout(output), \
                redirect_stderr(output), self.assertRaises(SystemExit) as error:
            probe["device"]("device", *operation, "--device", "private-phone", "private-bundle")
        self.assertNotIn("private-", str(error.exception) + output.getvalue())
        return str(error.exception)

    def test_nested_launch_denials_only_give_fixed_manual_open_advice(self):
        for domain, code, reason in (("FBSOpenApplicationServiceErrorDomain", 1, "RequestDenied"),
                                     ("FBSOpenApplicationErrorDomain", 3, "Security")):
            nested = {"domain": domain, "code": code, "userInfo": {
                "BSErrorCodeDescription": {"string": reason}, "description": "private-details"}}
            outer = {"domain": "com.apple.dt.CoreDeviceError", "code": 10002,
                     "userInfo": {"NSUnderlyingError": {"error": nested}}}
            with self.subTest(reason=reason):
                response = json.dumps({"error": outer}).encode()
                self.assertIn("Open Codex Display", self.message(response))
                self.assertNotIn("Open Codex Display", self.message(response, ("install", "app")))

    def test_malformed_or_unrelated_errors_cannot_imply_a_launch_denial(self):
        for response in (b"private-malformed", b"[]", b'{"error":"private-Security"}',
                         b'{"error":{"domain":"OtherDomain","code":3,"reason":"Security"}}',
                         b'{"error":{"domain":"FBSOpenApplicationErrorDomain","code":5,"reason":"Security"}}',
                         b'{"error":{"domain":"FBSOpenApplicationErrorDomain","code":3,"message":"private-Security"}}'):
            with self.subTest(response=response):
                self.assertIn("device operation failed", self.message(response))


class PhoneResultTests(unittest.TestCase):
    cases = ("CameraTests/testOne", "CameraTests/testTwo")
    first = "Test Case '-[DisplayTests.CameraTests testOne]' passed (0.10 seconds)."
    both = first + "\nTest Case '-[DisplayTests.CameraTests testTwo]' passed (0.10 seconds)."

    def failure(self, status, text, cases=None):
        output = io.StringIO()
        with redirect_stdout(output), redirect_stderr(output), self.assertRaises(SystemExit) as error:
            probe["verify_case_results"](status, cases or self.cases, text)
        self.assertEqual(output.getvalue(), "", "Leave the output streams clear for app restoration.")
        return str(error.exception)

    def test_denied_launch_does_not_dump_the_entire_selection(self):
        cases = probe["CASES"]
        message = self.failure(65, "private device diagnostic", cases)
        self.assertIn(f"0 of {len(cases)}", message)
        self.assertNotIn("private", message)
        self.assertNotIn(cases[0], message)
        self.assertLess(len(message), 300)

    def test_partial_results_keep_missing_case_and_known_phase(self):
        text = self.first + "\nPhysical check failed during recover by ID, code -1001."
        message = self.failure(65, text)
        self.assertIn("1 of 2", message)
        self.assertIn(self.cases[1], message)
        self.assertIn("recover by ID, code -1001", message)
        self.assertNotIn(self.cases[0], message)

    def test_failure_never_repeats_an_arbitrary_phase(self):
        text = self.first + "\nPhysical check failed during confidential content, code 400."
        self.assertNotIn("confidential", self.failure(0, text))

    def test_all_cases_and_successful_xcode_exit_are_both_required(self):
        self.assertIn("2 of 2", self.failure(65, self.both))
        self.assertIn("1 of 2", self.failure(0, self.first))
        probe["verify_case_results"](0, self.cases, self.both)

    def test_a_different_class_with_a_matching_suffix_does_not_pass(self):
        wrong = self.both.replace(".CameraTests ", ".OtherCameraTests ")
        self.assertIn("0 of 2", self.failure(0, wrong))


class ProbeCleanupTests(unittest.TestCase):
    def setUp(self):
        self.bridge = Mock()
        self.bridge.poll.return_value = None
        self.device, self.verify = Mock(), Mock()
        self.info = {"CFBundleVersion": "test"}

    def finish(self, tested=True):
        finish = probe["finish_probe"]
        with patch.dict(finish.__globals__, device=self.device, verify_installed=self.verify), \
                redirect_stdout(io.StringIO()):
            finish(self.bridge, tested, "phone", self.info)

    def assert_restored(self):
        self.assertEqual(self.device.call_args_list, [
            call("device", "install", "app", "--device", "phone", probe["APP"]),
            call("device", "process", "launch", "--device", "phone", probe["BUNDLE"])])
        self.verify.assert_called_once_with("phone", self.info)

    def test_interrupted_bridge_shutdown_still_restores_and_propagates_failure(self):
        self.bridge.wait.side_effect = KeyboardInterrupt
        with self.assertRaises(KeyboardInterrupt):
            self.finish()
        self.assert_restored()

    def test_unresponsive_bridge_still_restores_after_bounded_waits(self):
        self.bridge.wait.side_effect = subprocess.TimeoutExpired("bridge", 10)
        with self.assertRaises(subprocess.TimeoutExpired):
            self.finish()
        self.assert_restored()
        self.bridge.kill.assert_called_once_with()
        self.assertEqual(self.bridge.wait.call_args_list, [call(timeout=10), call(timeout=10)])

    def test_failed_setup_stops_bridge_without_replacing_the_app(self):
        self.finish(tested=False)
        self.bridge.terminate.assert_called_once_with()
        self.device.assert_not_called()
        self.verify.assert_not_called()

    def test_failed_restore_verification_prevents_relaunch(self):
        self.verify.side_effect = SystemExit("wrong build")
        with self.assertRaisesRegex(SystemExit, "restoration.*wrong build"):
            self.finish()
        self.device.assert_called_once_with("device", "install", "app", "--device", "phone", probe["APP"])

    def test_denied_relaunch_after_failure_keeps_original_error_and_reports_both_stages(self):
        self.device.side_effect = [{}, SystemExit("iOS denied launch")]
        output = io.StringIO()
        with redirect_stderr(output), self.assertRaisesRegex(SystemExit, "original test error"):
            try:
                raise SystemExit("original test error")
            finally:
                self.finish()
        self.assert_restored()
        self.assertIn("restored and verified. Relaunch failed. iOS denied launch", output.getvalue())

    def test_denied_relaunch_after_success_still_fails_the_command(self):
        self.device.side_effect = [{}, SystemExit("iOS denied launch")]
        with self.assertRaisesRegex(SystemExit, "restored and verified.*iOS denied launch"):
            self.finish()
        self.assert_restored()

    def test_restart_relaunch_checks_the_installed_build_before_replacing_the_test_process(self):
        restore = probe["restore_app"]
        operations = Mock()
        operations.attach_mock(self.device, "device")
        operations.attach_mock(self.verify, "verify")
        with patch.dict(restore.__globals__, device=self.device, verify_installed=self.verify), \
                redirect_stdout(io.StringIO()):
            restore("phone", self.info, terminate_existing=True)
        self.assertEqual(operations.mock_calls, [
            call.device("device", "install", "app", "--device", "phone", probe["APP"]),
            call.verify("phone", self.info),
            call.device("device", "process", "launch", "--device", "phone", "--terminate-existing", probe["BUNDLE"]),
        ])


class RestartSelectionTests(unittest.TestCase):
    def test_kill_requires_one_matching_pid_and_exact_executable(self):
        app = 'file:///test/CodexDisplay.app/CodexDisplay'
        owner = {'processIdentifier': 23, 'executable': app}
        wrong = {'processIdentifier': 23, 'executable': 'file:///different/app'}
        another = {'processIdentifier': 24, 'executable': app}
        verify_process([owner], app, 23, True)
        verify_process([], app, 23, False)
        for live in ([], [wrong], [another], [owner, another], [owner, wrong]):
            with self.subTest(live=live), self.assertRaises(SystemExit):
                verify_process(live, app, 23, True)
        for live in ([owner], [another], [wrong]):
            with self.subTest(live=live), self.assertRaises(SystemExit):
                verify_process(live, app, 23, False)
        for invalid in (None, True, 0, -1, 1):
            with self.subTest(invalid=invalid), self.assertRaises(SystemExit):
                verify_process([], app, invalid, False)

    def test_restart_requires_a_unique_fresh_receipt_and_nonempty_scan(self):
        def result(*entries):
            return receipt([{'name': 'cv-restart-' + text} for text in entries], 'trial', 22, 'ready')

        self.assertEqual(result('trial-22-ready-24'), 24)
        self.assertIsNone(result('old-22-ready-24', 'trial-23-ready-24'))
        for invalid in (('trial-22-ready-24', 'trial-22-ready-25'), ('trial-22-ready-0',),
                        ('trial-22-ready-1025',), ('trial-22-verified-2',), ('trial-22-failedpair-0',),
                        ('trial-22-ready-1-extra',)):
            with self.subTest(invalid=invalid), self.assertRaises(SystemExit):
                result(*invalid)


class RetentionSummaryTests(unittest.TestCase):
    def test_completed_scan_reports_files_by_root_with_a_shared_budget(self):
        check = probe["completed_counts"]
        line = "CVCompleted files=615 caches=10 preferences=605 temporary=0"
        self.assertEqual(check(f"noise\n{line}\r\nmore noise"), (615, 10, 605, 0))
        self.assertEqual(check("CVCompleted files=1 caches=0 preferences=0 temporary=1"), (1, 0, 0, 1))
        self.assertEqual(check("CVCompleted files=1021 caches=1 preferences=1019 temporary=1"),
                         (1021, 1, 1019, 1))

    def test_completed_scan_rejects_ambiguous_incomplete_or_impossible_counts(self):
        line = "CVCompleted files=615 caches=10 preferences=605 temporary=0"
        for text in ("", "CVCompleted files=615", line + "\n" + line, "CVCompleted truncated\n" + line,
                     line + "\nCVCompleted files=615", line + "\n CVCompleted", line + " private-extra",
                     line[:-1], line.replace("615", "0615"),
                     line.replace("605", "604"), line.replace("605", "606"), line.replace("10", "１０"),
                     "CVCompleted files=0 caches=0 preferences=0 temporary=0",
                     "CVCompleted files=1 caches=2 preferences=-1 temporary=0",
                     "CVCompleted files=1022 caches=1 preferences=1020 temporary=1"):
            with self.subTest(text=text):
                with self.assertRaises(SystemExit) as error:
                    probe["completed_counts"](text)
                self.assertNotIn("private-extra", str(error.exception))

    def test_review_outage_timing_cannot_reuse_read_only_results(self):
        phone = "CVReviewOutage offlineMs=9630 recheckedMs=30910\n"
        bridge = "REVIEW_OUTAGE_MS=22004\n"
        other_phone = "CVOutage detectedMs=1070 recoveredMs=29003\n"
        other_bridge = "OUTAGE_MS=22004\n"
        check = probe["outage_times"]
        self.assertEqual(check(phone, bridge, review=True), (22004, 9630, 30910))
        with self.assertRaises(SystemExit):
            check(phone, bridge)
        for client, server in ((other_phone, bridge), (phone, other_bridge), (phone * 2, bridge),
                               (phone, bridge * 2), (phone.replace("30910", "9630"), bridge),
                               (phone, "REVIEW_OUTAGE_MS=21999")):
            with self.subTest(phone=client, bridge=server), self.assertRaises(SystemExit):
                check(client, server, review=True)

    def test_outage_requires_independent_listener_and_phone_evidence(self):
        phone = "CVOutage detectedMs=1070 recoveredMs=29003\n"
        bridge = "OUTAGE_MS=22004\n"
        check = probe["outage_times"]
        self.assertEqual(check(phone, bridge), (22004, 1070, 29003))
        for client, server in (("", bridge), (phone, ""), (phone * 2, bridge), (phone, bridge * 2),
                               (phone.replace("29003", "50"), bridge), (phone, "OUTAGE_MS=21999")):
            with self.subTest(phone=client, bridge=server), self.assertRaises(SystemExit):
                check(client, server)

    def test_accepts_counts_that_change_or_have_no_matches(self):
        first = "1,0,0,0,1,0,0,0,2,0,0,0"
        last = "2,4,2,1,1,1,2,1,2,1,1,1"
        rows = probe["retention_counts"](
            f"noise\nCVRetention start={first} before={first} after={last}\r\nmore noise")
        self.assertEqual(rows, [(1, 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0)] * 2
                         + [(2, 4, 2, 1, 1, 1, 2, 1, 2, 1, 1, 1)])

    def test_missing_ambiguous_or_invalid_counts_are_inconclusive(self):
        row = "1,4,2,1,1,1,1,1,2,1,1,0"
        line = f"CVRetention start={row} before={row} after={row}"
        for text in ("", line + "\n" + line, line + " extra", "CVRetention truncated\n" + line,
                     "CVRetention before=1,4,2,1 after=1,4,2,1"):
            with self.subTest(text=text), self.assertRaises(SystemExit):
                probe["retention_counts"](text)
        for index, value in ((0, "0"), (0, "33"), (1, "-1"), (1, "0"), (2, "5"), (2, "0"), (3, "3"),
                             (4, "０"), (5, "2"), (6, "3"), (7, "10000000"), (8, "1"), (9, "2"),
                             (10, "2"), (11, "2"), (11, "1,1"), (11, "")):
            parts = row.split(",")
            parts[index] = value
            with self.subTest(index=index, value=value), self.assertRaises(SystemExit):
                probe["retention_counts"](line.rsplit("=", 1)[0] + "=" + ",".join(parts))

    def test_rejects_inconsistent_continuity_and_wrong_baseline(self):
        check = probe["continuity_counts"]
        first = "CVContinuity old=1 saved=2 prior=0,0,0,0,0"
        second = "CVContinuity old=0 saved=0 prior=2,0,1,0,1"
        self.assertEqual(check(first, 1, 2, None), (1, 2, 0, 0, 0, 0, 0))
        self.assertEqual(check(second, 1, 2, 2), (0, 0, 2, 0, 1, 0, 1))
        for text, prior in ((first, 2), (second, None), (first + "\n" + first, None),
                            (first + " extra", None), (first.replace("old=1", "old=2"), None),
                            (first.replace("saved=2", "saved=3"), None), (second, 1), ("", 2),
                            (second.replace(",1,0,1", ",2,0,0"), 2), (second[:-1] + "0", 2)):
            with self.subTest(text=text, prior=prior), self.assertRaises(SystemExit):
                check(text, 1, 2, prior)


class RetentionLaunchTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        root = Path(folder.name)
        self.plan = root / "test.xctestrun"
        self.plan.write_bytes(plistlib.dumps({"DisplayTests": {
            "TestHostBundleIdentifier": probe["BUNDLE"], "IsAppHostedTestBundle": True}}))
        self.info = {"CFBundleIdentifier": probe["BUNDLE"], "CFBundleVersion": "1",
                     "CFBundleShortVersionString": "1", "MWDAT": {"Analytics": {"OptOut": True}}}
        host = root / "Debug-iphoneos/CodexDisplay.app/Info.plist"
        host.parent.mkdir(parents=True)
        host.write_bytes(plistlib.dumps(self.info))
        self.bundles = []
        self.output = io.StringIO()
        self.device = Mock(return_value={"passcodeRequired": False})
        self.verify = Mock()
        self.keys = []
        self.result = ("private-fixture\nCVRetention start=1,2,2,0,1,0,1,1,2,1,0,0 "
                       "before=1,2,2,0,1,0,1,1,2,1,1,0 after=1,3,2,1,1,1,1,0,2,1,1,1\n"
                       "Test Case '-[DisplayTests.DiagnosticRetentionTests testOnDeviceReportClear]' passed\n")

    def test_disposable_invitation_only_appears_in_private_plan(self):
        fixture = '{"marker":"synthetic-phone-check","approval":false}'
        config = plistlib.loads(self.plan.read_bytes())
        path = "__TESTROOT__/Debug-iphoneos/CodexDisplay.app"
        config["DisplayTests"].update(TestHostPath=path, EnvironmentVariables={"EXISTING": "preserved"})
        original = plistlib.dumps(config)
        self.plan.write_bytes(original)
        with probe["private_plan"](self.plan, self.info, {"CV_PHONE_FIXTURE": fixture}) as (plan, work):
            self.assertNotEqual(plan, self.plan)
            self.assertEqual(plan.parent, self.plan.parent)
            self.assertEqual(plan.suffix, ".xctestrun")
            self.assertTrue(plan.is_file() and not plan.is_symlink())
            self.assertTrue(work.is_dir() and not work.is_symlink())
            self.assertEqual(plan.stat().st_mode & 0o177, 0)
            self.assertEqual(work.stat().st_mode & 0o077, 0)
            config["DisplayTests"]["EnvironmentVariables"]["CV_PHONE_FIXTURE"] = fixture
            self.assertEqual(plistlib.loads(plan.read_bytes()), config)
            self.assertEqual(self.plan.read_bytes(), original)
            self.assertFalse(any(work.iterdir()))
        self.assertFalse(plan.exists() or work.exists())
        self.assertEqual(self.plan.read_bytes(), original)

    def test_private_plan_and_results_removed_when_launch_raises(self):
        original = self.plan.read_bytes()
        with self.assertRaisesRegex(RuntimeError, "synthetic failure"):
            with probe["private_plan"](self.plan, self.info, {"CV_PHONE_FIXTURE": "{}"}) as (plan, work):
                bundle = work / "partial.xcresult"
                bundle.mkdir()
                (bundle / "output").write_text("synthetic diagnostic")
                raise RuntimeError("synthetic failure")
        self.assertFalse(plan.exists() or work.exists())
        self.assertEqual(self.plan.read_bytes(), original)

    def test_private_plan_rejects_mismatched_bundle_before_yield(self):
        config = plistlib.loads(self.plan.read_bytes())
        config["DisplayTests"]["TestHostBundleIdentifier"] = "test.wrong.bundle"
        original = plistlib.dumps(config)
        self.plan.write_bytes(original)
        with self.assertRaises(SystemExit):
            with probe["private_plan"](self.plan, self.info, {"CV_PHONE_FIXTURE": "{}"}):
                self.fail("A mismatched host received the invitation.")
        self.assertEqual(list(self.plan.parent.glob("*.xctestrun")), [self.plan])
        self.assertEqual(self.plan.read_bytes(), original)

    def simulate(self, args, **options):
        self.assertEqual(args[:2], ["xcodebuild", "test-without-building"])
        self.assertIn("-resultBundlePath", args)
        bundle = Path(args[args.index("-resultBundlePath") + 1])
        self.assertEqual(bundle.suffix, ".xcresult")
        self.assertEqual(bundle.parent, Path(options["cwd"]))
        self.assertEqual(bundle.parent.stat().st_mode & 0o077, 0)
        self.assertNotIn(bundle, self.bundles)
        self.bundles.append(bundle)
        bundle.mkdir()
        (bundle / "output").write_text("private-fixture")
        plan = Path(args[args.index("-xctestrun") + 1])
        self.assertEqual(plan.parent, self.plan.parent)
        target = plistlib.loads(plan.read_bytes())["DisplayTests"]
        self.assertEqual(target["EnvironmentVariables"]["CV_RETENTION_CHECK"], "1")
        env = target["EnvironmentVariables"]
        self.assertEqual(target["CommandLineArguments"][-2:], ["-deferGlassesAtLaunch", "YES"])
        self.assertEqual(env["CV_RETENTION_STEP"], str(len(self.bundles)))
        self.assertEqual(len(env["CV_RETENTION_KEY"]), 44)
        self.keys.append(env["CV_RETENTION_KEY"])
        if isinstance(self.result, Exception):
            raise self.result
        stage = "saved=1 prior=0,0,0,0,0" if len(self.bundles) == 1 else "saved=0 prior=1,0,1,0,0"
        return subprocess.CompletedProcess(args, 0, (self.result + f"CVContinuity old=1 {stage}\n").encode())

    def run_probe(self):
        check = probe["check_retention"]
        with patch.dict(check.__globals__, device=self.device, verify_installed=self.verify), \
                patch.object(subprocess, "run", self.simulate), \
                redirect_stdout(self.output), redirect_stderr(self.output):
            check("private-phone", "private-destination", self.plan, self.info)

    def verify_cleanup(self, count):
        self.assertEqual(len(self.bundles), count)
        self.assertTrue(all(not bundle.parent.exists() for bundle in self.bundles))
        self.assertEqual(list(self.plan.parent.glob("*.xctestrun")), [self.plan])
        self.assertEqual(self.device.call_args_list[-2:], [
            call("device", "install", "app", "--device", "private-phone", probe["APP"]),
            call("device", "process", "launch", "--device", "private-phone", probe["BUNDLE"])])
        self.verify.assert_called_once_with("private-phone", self.info)
        self.assertNotIn("private-", self.output.getvalue())
        self.assertNotIn(str(self.plan.parent), self.output.getvalue())

    def test_prints_only_counts_and_removes_both_result_bundles(self):
        self.run_probe()
        self.verify_cleanup(2)
        self.assertEqual(self.keys[0], self.keys[1])
        self.assertNotIn(self.keys[0], self.output.getvalue())
        self.assertEqual(self.output.getvalue().count("known 1 · matched 0"), 4)
        self.assertEqual(self.output.getvalue().count("known 1 · matched 1"), 2)
        self.assertIn("inconclusive", self.output.getvalue())
        self.assertIn("missing values 1 · other labels 1 · devices 2", self.output.getvalue())
        self.assertEqual(self.output.getvalue().count("raw without recognized token 1"), 2)
        self.assertEqual(self.output.getvalue().count("isolated elsewhere 1"), 2)
        self.assertEqual(self.output.getvalue().count("opaque fields 1"), 2)
        self.assertIn("appended 1", self.output.getvalue())

    def test_malformed_result_restores_without_repeating_diagnostics(self):
        self.result = self.result.replace("1,3,2,1,1,1", "1,3,2,1,1,2")
        with self.assertRaises(SystemExit) as error:
            self.run_probe()
        self.assertNotIn("private-", str(error.exception))
        self.assertNotIn("Before report clear", self.output.getvalue())
        self.verify_cleanup(1)

    def test_failed_probe_reports_only_a_known_stage_and_restores(self):
        self.result = "private-fixture: failed - Expected first DAT configuration in this process. private-secret"
        with self.assertRaisesRegex(SystemExit, "already active or unavailable") as error:
            self.run_probe()
        self.assertNotIn("private-", str(error.exception))
        self.verify_cleanup(1)

    def test_timeout_also_removes_the_partial_bundle_and_restores(self):
        self.result = subprocess.TimeoutExpired("private-command", 1, output=b"private-fixture")
        with self.assertRaisesRegex(SystemExit, "timed out"):
            self.run_probe()
        self.verify_cleanup(1)

    def test_relaunch_denial_does_not_replace_the_retention_failure(self):
        self.result = "private-fixture: failed - No stable initial SDK sample."
        self.device.side_effect = [{"passcodeRequired": False}, {}, SystemExit("iOS denied launch")]
        with self.assertRaisesRegex(SystemExit, "Initial cache unavailable"):
            self.run_probe()
        self.verify_cleanup(1)
        self.assertIn("iOS denied launch", self.output.getvalue())

    def test_missing_plan_fails_without_paths_or_device_operations(self):
        self.plan = self.plan.with_name("private-missing.xctestrun")
        with self.assertRaises(SystemExit) as error:
            self.run_probe()
        self.assertNotIn(str(self.plan), str(error.exception))
        self.device.assert_not_called()
        self.verify.assert_not_called()


if __name__ == "__main__":
    unittest.main()
