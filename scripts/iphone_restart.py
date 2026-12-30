"""Verify a pending iPhone review across a forced exit, without using a personal project."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import shutil
import stat
import subprocess
import tempfile
import time


def check(condition, message):
    if not condition:
        raise SystemExit(message)


def build(root, work, dest, info):
    # Only the throwaway project gets a probe entry point. Share app sources and
    # signing settings without adding test launch switches to the installed app.
    ios = root / 'ios'
    shutil.copytree(ios / 'Display', work / 'Display', ignore=shutil.ignore_patterns('CodexDisplayApp.swift'))
    shutil.copytree(ios / 'Config', work / 'Config')
    for name in ('RestartApp.swift', 'RestartStorage.swift'):
        shutil.copyfile(ios / 'Probes' / name, work / 'Display' / name)
    shutil.copyfile(ios / 'Tests/RestartCache.swift', work / 'Display/RestartCache.swift')
    for folder in ('Tests', 'UITests'):
        (work / folder).mkdir()
    (work / 'Frameworks').symlink_to(ios / 'Frameworks', target_is_directory=True)
    shutil.copyfile(ios / 'project.yml', work / 'project.yml')
    generated = subprocess.run(['xcodegen', 'generate'], cwd=work, capture_output=True)
    check(not generated.returncode, 'Unable to generate the temporary restart project.')
    output = work / 'derived'
    result = subprocess.run([
        'xcodebuild', '-quiet', '-project', work / 'CodexDisplay.xcodeproj', '-scheme', 'CodexDisplay',
        '-configuration', 'Debug', '-destination', dest, '-derivedDataPath', output,
        'CODE_SIGN_STYLE=Automatic', 'DEVELOPMENT_TEAM=' + info['MWDAT']['TeamID'],
        'CODEX_DISPLAY_BUNDLE_ID=' + info['CFBundleIdentifier'], 'build',
    ], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=360)
    if result.returncode:
        for error in re.findall(rb'\b(\w+\.swift:\d+:\d+: error: [^\r\n]{1,160})', result.stdout)[:6]:
            print(error.decode(errors='replace'))
        raise SystemExit('Unable to build the restart probe. Check Xcode and the installed development profile.')
    probe = output / 'Build/Products/Debug-iphoneos/CodexDisplay.app'
    settings = plistlib.loads((probe / 'Info.plist').read_bytes())
    check(all(settings[k] == info[k] for k in ('CFBundleIdentifier', 'CFBundleVersion',
                                                'CFBundleShortVersionString', 'MWDAT', 'CFBundleExecutable'))
          and settings['MWDAT']['Analytics']['OptOut'] is True, 'Unexpected restart test host.')
    check(subprocess.run(['codesign', '--verify', '--deep', '--strict', probe], capture_output=True).returncode == 0,
          'Unexpected test app signature.')
    return probe


def receipt(files, run_id, pid, expected):
    # Never use a receipt alone as authority to terminate a process. Match the
    # fresh launch PID, installed executable and live process list as well.
    prefix = f'cv-restart-{run_id}-{pid}-'
    names = [f['name'] for f in files if f['name'].startswith(prefix)]
    if not names:
        return None
    check(len(names) == 1, 'Ambiguous restart result.')
    match = re.fullmatch(r'([a-z]{1,32})-(0|[1-9][0-9]{0,3})', names[0][len(prefix):])
    check(match, 'Malformed restart result.')
    if match[1].startswith('failed'):
        raise SystemExit('The restart check failed during ' + match[1][6:] + '.')
    count = int(match[2])
    # The scan includes at least three directories in the shared entry budget.
    valid = (expected == 'cleaned' and count == 0) or (
        expected in ('ready', 'declined', 'verified') and 0 < count <= 1021)
    check(match[1] == expected and valid, 'Unexpected restart result or file count.')
    return count


def verify_process(processes, executable, pid, running):
    check(type(pid) is int and pid > 1 and executable.startswith('file:///')
          and executable.endswith('/CodexDisplay.app/CodexDisplay'), 'Invalid test host identity.')
    matching = [p for p in processes if p.get('processIdentifier') == pid or p.get('executable') == executable]
    check((len(matching) == 1 and matching[0].get('executable') == executable
           and matching[0].get('processIdentifier') == pid) if running else not matching,
          'Unable to confirm the exact restart test process state.')


def pending_run(path):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            attrs = os.fstat(fd)
            check(stat.S_ISREG(attrs.st_mode) and attrs.st_size == 32 and attrs.st_nlink == 1 and attrs.st_uid == os.getuid()
                  and stat.S_IMODE(attrs.st_mode) == 0o600, 'Unsafe restart recovery marker.')
            raw = os.read(fd, 33)
            check(re.fullmatch(rb'[0-9a-f]{32}', raw), 'Invalid restart recovery marker.')
            return raw.decode('ascii')
        finally:
            os.close(fd)
    except FileNotFoundError:
        return None
    except OSError:
        raise SystemExit('Cannot read restart recovery marker.') from None


def record_run(path, run_id):
    check(re.fullmatch(r'[0-9a-f]{32}', run_id), 'Invalid restart run ID.')
    try:
        with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), 'wb') as f:
            f.write(run_id.encode('ascii'))
            f.flush()
            os.fsync(f.fileno())
    except OSError:
        raise SystemExit('Cannot reserve restart recovery marker.') from None


def exercise(device, phone, info, probe, work, restore, recovery_dir=None):
    bundle = info['CFBundleIdentifier']
    # A disconnected phone can outlive this temporary project. Record just the
    # interrupted run ID, scoped to this device and bundle, never the pairing.
    scope = hashlib.sha256((phone + '\0' + bundle).encode()).hexdigest()
    marker = (recovery_dir or work) / ('restart-pending-' + scope)
    run_id = secrets.token_hex(16)
    invitation = f'.cv-restart-{run_id}.json'
    project = work / 'Demo'
    project.mkdir()
    welcome = project / 'Welcome.md'
    initial = 'The project marker is Pebble ' + run_id[:12] + '.\n'
    welcome.write_text(initial)
    pairing = work / 'pair'
    output = work / 'output'
    container = ['--device', phone, '--domain-type', 'appDataContainer', '--domain-identifier', bundle]
    pids = set()

    def unlocked():
        check(not device('device', 'info', 'lockState', '--device', phone).get('passcodeRequired', True),
              'Unlock the iPhone before the restart check.')

    def installed_executable():
        apps = device('device', 'info', 'apps', '--device', phone, '--bundle-id', bundle)['apps']
        check(len(apps) == 1 and apps[0].get('bundleIdentifier') == bundle
              and apps[0].get('bundleVersion') == info['CFBundleVersion'], 'Unexpected installed probe.')
        url = apps[0].get('url')
        check(isinstance(url, str) and url.startswith('file:///') and url.rstrip('/').endswith('/CodexDisplay.app')
              and info['CFBundleExecutable'] == 'CodexDisplay', 'Invalid test host identity.')
        return url.rstrip('/') + '/' + info['CFBundleExecutable']

    def launch(stage, owner=run_id):
        # The invitation is transferred separately. Launch metadata only carries
        # an ephemeral test reference and a fixed phase name.
        env = {'CV_RESTART_RUN': owner, 'CV_RESTART_PHASE': stage}
        result = device('device', 'process', 'launch', '--device', phone, '--terminate-existing',
                        '--environment-variables', json.dumps(env), bundle)
        pid = result.get('process', {}).get('processIdentifier')
        check(type(pid) is int and pid > 1 and pid not in pids, 'Xcode did not confirm a new process.')
        pids.add(pid)
        return pid

    def processes():
        return device('device', 'info', 'processes', '--device', phone)['runningProcesses']

    def caches():
        return device('device', 'info', 'files', *container, '--subdirectory', 'Library/Caches',
                      '--no-recurse')['files']

    def wait_for_receipt(stage, status, pid, owner=run_id):
        end = time.monotonic() + (175 if stage == 'review' else 55)
        while time.monotonic() < end:
            if stage != 'cleanup':
                check(bridge.poll() is None, 'The isolated bridge stopped before verification.')
            count = receipt(caches(), owner, pid, status)
            if count is not None:
                if stage != 'cleanup':
                    unchanged()
                verify_process(processes(), executable, pid, True)
                return count
            time.sleep(0.75)
        raise SystemExit('No verified restart receipt during ' + stage + '.')

    def wait_for_removal(owner):
        end = time.monotonic() + 25
        while time.monotonic() < end:
            if not any(f['name'].startswith(f'cv-restart-{owner}-') or
                       f['name'] in (f'.cv-restart-{owner}.json', '.cv-restart-owner') for f in caches()):
                return
            time.sleep(0.6)
        raise SystemExit('Temporary restart files still present.')

    def release(owner):
        check(pending_run(marker) == owner, 'The restart recovery marker changed.')
        marker.unlink()

    def cleanup(owner):
        check(installed_executable() == executable, 'The restart probe changed before cleanup.')
        check(pending_run(marker) == owner, 'The restart recovery marker changed.')
        wait_for_receipt('cleanup', 'cleaned', launch('cleanup', owner), owner)
        wait_for_removal(owner)
        release(owner)
        print('Interrupted restart cleanup verified.', flush=True)

    def unchanged():
        check(not pairing.exists() and list(project.iterdir()) == [welcome] and not welcome.is_symlink()
              and welcome.read_text() == initial, 'Unexpected pairing or project change.')

    with output.open('wb') as log:
        bridge = subprocess.Popen(['node', 'server/test/phone-probe.mjs', project, pairing, 'restart'],
                                  stdin=subprocess.PIPE, stdout=log, stderr=subprocess.DEVNULL)
    installing = uploading = finished = False
    try:
        for _ in range(200):
            if (pairing.is_file() and output.stat().st_size) or bridge.poll() is not None:
                break
            time.sleep(0.05)
        address = re.fullmatch(r'https://100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d{1,3}\.\d{1,3}:18787#[a-f0-9]{64}',
                               output.read_text().strip())
        check(address and pairing.is_file() and bridge.poll() is None, 'Check Tailscale and the test port 18787.')
        unlocked()
        installing = True
        device('device', 'install', 'app', '--device', phone, probe)
        executable = installed_executable()
        previous = pending_run(marker)
        if previous is not None:
            check(previous != run_id, 'Restart run ID reused.')
            cleanup(previous)
        else:
            check(all(f['name'] != '.cv-restart-owner' for f in caches()), 'Unknown restart owner.')
        check(bridge.poll() is None, 'The isolated bridge stopped before upload.')
        fixture = work / 'invitation'
        fixture.write_text(json.dumps({'run': run_id, 'address': address[0], 'code': pairing.read_text()}))
        record_run(marker, run_id)
        uploading = True
        device('device', 'copy', 'to', *container, '--source', fixture,
               '--destination', 'Library/Caches/' + invitation)
        for stage, status in [('review', 'ready'), ('decline', 'declined'), ('verify', 'verified')]:
            unlocked()
            print('iPhone restart check · ' + stage, flush=True)
            pid = launch(stage)
            count = wait_for_receipt(stage, status, pid)
            print(f'{status} · test markers absent in {count} files checked on device', flush=True)
            if stage == 'verify':
                wait_for_removal(run_id)
                break
            device('device', 'process', 'terminate', '--device', phone, '--pid', str(pid), '--kill', '--wait')
            verify_process(processes(), executable, pid, False)
            unchanged()
            print('Forced exit confirmed · temporary Demo unchanged', flush=True)
            if stage == 'review':
                bridge.stdin.write(b'resume\n')
                bridge.stdin.flush()
                for _ in range(100):
                    if output.read_text().splitlines()[-1:] == ['RESUMED']:
                        break
                    check(bridge.poll() is None, 'The bridge rejected the review boundary.')
                    time.sleep(0.05)
                else:
                    raise SystemExit('No review boundary acknowledgment.')
        bridge.communicate(input=b'verify', timeout=15)
        check(bridge.returncode == 0, 'Unexpected review history, task counts or revocation.')
        unchanged()
        finished = True
        release(run_id)
    finally:
        try:
            # Keep the temporary port reserved until the host confirms cleanup.
            # A failed copy can still have installed the one-use invitation.
            if uploading and not finished:
                cleanup(run_id)
        finally:
            try:
                if bridge.poll() is None:
                    bridge.terminate()
                    try:
                        bridge.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        bridge.kill()
                        bridge.wait(timeout=10)
            finally:
                if installing:
                    restore()


def run(root, phone, dest, info, device, restore):
    print('Building a temporary iPhone host for the forced restart test…', flush=True)
    with tempfile.TemporaryDirectory(prefix='display-restart-') as directory:
        work = Path(directory)
        probe = build(root, work, dest, info)
        recovery_dir = root / '.build'
        recovery_dir.mkdir(mode=0o700, exist_ok=True)
        check(not recovery_dir.is_symlink() and recovery_dir.is_dir(), 'Invalid restart recovery directory.')
        exercise(device, phone, info, probe, work, restore, recovery_dir)
    print('PASS · Three iPhone processes, one recovered review, one decline, no draft and verified revocation.')
