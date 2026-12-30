"""Exercise restart recovery with synthetic Xcode responses and no attached device."""
from contextlib import redirect_stdout
import hashlib
import io
from ipaddress import IPv4Network
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch

import iphone_restart as restart


class ReceiptTests(unittest.TestCase):
    def test_only_cleanup_can_report_zero_and_normal_counts_include_three_roots(self):
        def read(label, value):
            row = {'name': f'cv-restart-trial-42-{label}-{value}'}
            return restart.receipt([row], 'trial', 42, label)

        for label, value in [('ready', '0'), ('verified', '1022'), ('declined', '01'),
                             ('cleaned', '00'), ('cleaned', '1'), ('unknown', '9')]:
            with self.subTest(label=label, value=value), self.assertRaises(SystemExit):
                read(label, value)
        self.assertEqual(read('cleaned', '0'), 0)
        self.assertEqual(read('verified', '1021'), 1021)


class RestartRunnerTests(unittest.TestCase):
    run_id = 'a' * 32
    invitation = '.cv-restart-' + run_id + '.json'
    cleaned = 'cv-restart-' + run_id + '-42-cleaned-0'
    url = 'file:///test/CodexDisplay.app'

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.work = Path(directory.name)
        self.marker = self.work / ('restart-pending-' + hashlib.sha256(b'phone\0fixture').hexdigest())
        self.info = {'CFBundleIdentifier': 'fixture', 'CFBundleVersion': '1', 'CFBundleExecutable': 'CodexDisplay'}
        self.app = {'bundleIdentifier': 'fixture', 'bundleVersion': '1', 'url': self.url}
        self.process = {'processIdentifier': 42, 'executable': self.url + '/CodexDisplay'}
        self.pids = [42]
        self.running = False
        self.bridge = Mock()
        self.bridge.poll.return_value = None
        self.restore = Mock()
        self.events = []
        self.destination = None
        self.owners = []
        self.uploads = []
        self.disconnect = False
        self.preexisting = []
        self.interruption = InterruptedError
        self.samples = [[self.cleaned], []]
        self.clock = 0

    def sleep(self, seconds):
        self.clock += seconds

    def device(self, command, action, operation, *args):
        if action == 'install':
            return {}
        if operation == 'lockState':
            return {'passcodeRequired': False}
        if operation == 'apps':
            return {'apps': [self.app]}
        if action == 'copy':
            self.uploads.append((list(self.owners), self.marker.read_bytes()))
            self.destination = args[args.index('--destination') + 1]
            if self.interruption:
                raise self.interruption
            (self.work / 'pair').unlink()
            return {}
        if operation == 'launch':
            env = json.loads(args[args.index('--environment-variables') + 1])
            self.owners.append(env['CV_RESTART_RUN'])
            self.events.append(env['CV_RESTART_PHASE'])
            self.running = True
            if self.disconnect and self.events[-1] == 'cleanup':
                raise ConnectionError('disconnected')
            self.process['processIdentifier'] = self.pids.pop(0)
            return {'process': self.process}
        if operation == 'processes':
            self.events.append('identity')
            return {'runningProcesses': [self.process] if self.running else []}
        if operation == 'terminate':
            self.assertEqual(self.events[-1], 'identity')
            self.assertEqual(int(args[args.index('--pid') + 1]), self.process['processIdentifier'])
            self.events.append('exit')
            self.running = False
            self.process['processIdentifier'] += 1
            return {}
        if operation == 'files':
            if self.destination is None and not self.events:
                return {'files': [{'name': name} for name in self.preexisting]}
            if self.disconnect:
                raise ConnectionError('disconnected')
            self.events.append('sample')
            sample = self.samples.pop(0) if len(self.samples) > 1 else self.samples[0]
            return {'files': [{'name': name} for name in sample]}
        self.fail('Unexpected device operation')

    def exercise(self):
        def launch_bridge(*args, **kwargs):
            (self.work / 'pair').write_text('test')
            host = IPv4Network('100.64.0.0/10')[1]
            kwargs['stdout'].write(f'https://{host}:18787#'.encode() + b'a' * 64)
            kwargs['stdout'].flush()
            return self.bridge

        with patch.object(restart.subprocess, 'Popen', launch_bridge), \
                patch.object(restart.secrets, 'token_hex', return_value=self.run_id), \
                patch.object(restart.time, 'sleep', self.sleep), \
                patch.object(restart.time, 'monotonic', lambda: self.clock), redirect_stdout(io.StringIO()):
            restart.exercise(self.device, 'phone', self.info, 'host', self.work, self.restore, self.marker.parent)

    def test_normal_restart_uses_three_distinct_processes_and_verifies_removal(self):
        self.interruption = None
        self.pids = [42, 43, 44]
        self.samples = [[f'cv-restart-{self.run_id}-{pid}-{status}-22']
                        for pid, status in [(42, 'ready'), (43, 'declined'), (44, 'verified')]]
        self.samples.extend([['.cv-restart-owner'], []])
        self.bridge.stdin.write.side_effect = lambda _: (self.work / 'output').write_text('RESUMED\n')
        self.bridge.returncode = 0
        self.exercise()
        self.assertEqual([event for event in self.events if event != 'sample'],
                         ['review', 'identity', 'exit', 'identity', 'decline', 'identity',
                          'exit', 'identity', 'verify', 'identity'])
        self.assertEqual(self.events.count('sample'), 5)
        self.bridge.communicate.assert_called_once_with(input=b'verify', timeout=15)
        self.restore.assert_called_once_with()
        self.assertFalse(self.marker.exists())

    def test_unconfirmed_cleanup_keeps_only_a_private_run_marker(self):
        self.samples = [[]]
        with self.assertRaisesRegex(SystemExit, 'cleanup'):
            self.exercise()
        self.assertEqual(list(self.work.glob('restart-pending-*')), [self.marker])
        self.assertEqual(self.marker.read_bytes(), self.run_id.encode())
        self.assertEqual(self.marker.stat().st_mode & 0o777, 0o600)

    def test_disconnected_cleanup_is_retried_before_next_invitation(self):
        self.interruption = None
        self.disconnect = True
        self.run_id = old = 'b' * 32
        with self.assertRaises(ConnectionError):
            self.exercise()
        self.assertEqual(self.events, ['review', 'cleanup'])
        self.assertEqual(self.marker.read_text(), old)
        self.restore.assert_called_once_with()

        self.work = self.work / 'retry'
        self.work.mkdir()
        self.owners.clear()
        self.disconnect = False
        self.run_id = 'a' * 32
        self.interruption = KeyboardInterrupt
        self.pids = [41, 42]
        self.samples = [[f'cv-restart-{old}-41-cleaned-0'], [], [self.cleaned], []]
        with self.assertRaises(KeyboardInterrupt):
            self.exercise()
        self.assertEqual(self.uploads, [([], old.encode()), ([old], self.run_id.encode())])
        self.assertEqual(self.owners, [old, self.run_id])
        self.assertFalse(self.marker.exists())
        self.assertEqual(self.restore.call_count, 2)

    def test_recovery_marker_rejects_replacement_and_links(self):
        restart.record_run(self.marker, self.run_id)
        with self.assertRaises(SystemExit):
            restart.record_run(self.marker, 'b' * 32)
        self.assertEqual(restart.pending_run(self.marker), self.run_id)
        link = self.marker.with_name('linked')
        link.symlink_to(self.marker)
        with self.assertRaises(SystemExit):
            restart.pending_run(link)
        self.marker.chmod(0o644)
        with self.assertRaises(SystemExit):
            restart.pending_run(self.marker)

    def test_orphaned_owner_is_never_claimed_without_local_run_id(self):
        self.preexisting = ['.cv-restart-owner']
        with self.assertRaisesRegex(SystemExit, 'owner'):
            self.exercise()
        self.assertIsNone(self.destination)
        self.assertFalse(self.owners)
        self.restore.assert_called_once_with()

    def test_invalid_local_marker_blocks_upload(self):
        self.marker.write_bytes(b'A' * 32)
        self.marker.chmod(0o600)
        with self.assertRaisesRegex(SystemExit, 'marker'):
            self.exercise()
        self.assertFalse(self.owners)
        self.assertIsNone(self.destination)
        self.assertEqual(self.marker.read_bytes(), b'A' * 32)
        self.restore.assert_called_once_with()

    def test_mismatched_owner_blocks_new_invitation_and_preserves_marker(self):
        old = 'b' * 32
        self.marker.write_text(old)
        self.marker.chmod(0o600)
        self.samples = [[f'cv-restart-{old}-42-failedcleanup-0']]
        with self.assertRaisesRegex(SystemExit, 'failed during cleanup'):
            self.exercise()
        self.assertIsNone(self.destination)
        self.assertEqual(self.owners, [old])
        self.assertEqual(self.marker.read_text(), old)
        self.restore.assert_called_once_with()

    def test_cleanup_cannot_reuse_previous_process_id(self):
        self.interruption = None
        self.pids = [42, 42]
        self.samples = [[self.cleaned.replace('cleaned', 'failedreview')]]
        with self.assertRaisesRegex(SystemExit, 'new process'):
            self.exercise()
        self.assertNotIn('exit', self.events)
        self.restore.assert_called_once_with()

    def test_interrupted_upload_waits_for_matching_acknowledgment_and_removal(self):
        self.interruption = KeyboardInterrupt
        self.samples = [[self.cleaned.replace('-42-', '-41-')], [], [self.cleaned],
                        [self.invitation], ['.cv-restart-owner'], [self.cleaned], []]
        with self.assertRaises(KeyboardInterrupt):
            self.exercise()
        self.assertEqual(self.destination, 'Library/Caches/' + self.invitation)
        self.assertEqual(self.events[0], 'cleanup')
        self.assertIn('identity', self.events)
        self.assertEqual(self.events.count('sample'), 7)
        self.restore.assert_called_once_with()

    def test_missing_cleanup_receipt_times_out_and_restores(self):
        self.samples = [[]]
        with self.assertRaisesRegex(SystemExit, 'cleanup'):
            self.exercise()
        self.assertGreater(self.clock, 2)
        self.assertLess(self.clock, 65)
        self.restore.assert_called_once_with()

    def test_residual_marker_prevents_cleanup_confirmation(self):
        self.samples = [[self.cleaned], ['.cv-restart-owner']]
        with self.assertRaisesRegex(SystemExit, 'still present'):
            self.exercise()
        self.restore.assert_called_once_with()

    def test_duplicate_cleanup_acknowledgments_fail_and_restore(self):
        self.samples = [[self.cleaned, self.cleaned]]
        with self.assertRaisesRegex(SystemExit, 'Ambiguous'):
            self.exercise()
        self.restore.assert_called_once_with()

    def test_cleanup_requires_matching_live_process(self):
        self.process['executable'] = 'file:///test/Unrelated.app/Unrelated'
        with self.assertRaisesRegex(SystemExit, 'process state'):
            self.exercise()
        self.restore.assert_called_once_with()

    def test_wrong_host_never_receives_an_invitation_or_cleanup_launch(self):
        self.app['url'] = 'file:///test/Unrelated.app'
        with self.assertRaises(SystemExit):
            self.exercise()
        self.assertIsNone(self.destination)
        self.assertFalse(self.events)
        self.restore.assert_called_once_with()

    def test_restoration_failure_propagates_after_cleanup_failure(self):
        self.samples = [[self.cleaned.replace('cleaned', 'failedcleanup')]]
        self.restore.side_effect = SystemExit('Restore failed')
        with self.assertRaisesRegex(SystemExit, 'Restore failed') as caught:
            self.exercise()
        self.assertIn('failed during cleanup', str(caught.exception.__context__))
        self.bridge.terminate.assert_called_once_with()


if __name__ == '__main__':
    unittest.main()
