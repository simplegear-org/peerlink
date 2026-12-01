#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Disposable native EX/SH process matrix; no APNs/SQLCipher lifecycle claim."""
import argparse
import json
import os
import plistlib
import selectors
import subprocess
import tempfile
from pathlib import Path


def keychain_matrix(simulator):
    """Compile isolated simulated entitlements; never sign a production app."""
    project = Path(__file__).resolve().parent.parent
    source = project / 'ios/PeerLinkNotificationService'
    sdk = subprocess.check_output(['xcrun', '--sdk', 'iphonesimulator', '--show-sdk-path'], text=True).strip()
    prefix = ['xcrun', 'simctl', 'spawn', simulator]
    with tempfile.TemporaryDirectory(prefix='peerlink-keychain-') as directory:
        root = Path(directory)
        for role in ['runner', 'nse', 'denied']:
            identity = '36WZ459LJ7.org.simplegear.peerlinkapp'
            group = identity + ('.denied' if role == 'denied' else '')
            entitlement = root / f'{role}.entitlements'
            entitlement.write_bytes(plistlib.dumps({
                'application-identifier': identity + ('.NotificationService' if role != 'runner' else ''),
                'com.apple.developer.team-identifier': '36WZ459LJ7',
                'keychain-access-groups': [group]}))
            subprocess.run([
                'xcrun', '--sdk', 'iphonesimulator', 'swiftc', '-target', 'arm64-apple-ios15.0-simulator',
                '-sdk', sdk, '-module-cache-path', str(root / 'cache'),
                '-D', 'DEBUG', '-D', 'PEERLINK_SIMULATOR_STORAGE_TEST',
                '-Xlinker', '-sectcreate', '-Xlinker', '__TEXT', '-Xlinker', '__entitlements',
                '-Xlinker', str(entitlement), str(source / 'NotificationDeliverySession.swift'),
                str(source / 'SharedStorageFoundation.swift'),
                str(project / 'test/native/ios/shared_storage_overlap_worker.swift'),
                '-o', str(root / role)], check=True, capture_output=True, timeout=120)
        for role, mode in [('runner', 'write'), ('runner', 'default'), ('nse', 'read'),
                           ('denied', 'denied'), ('nse', 'read')]:
            result = subprocess.run([*prefix, str(root / role), f'keychain-{mode}', str(root)],
                                    check=True, capture_output=True, text=True, timeout=15)
            assert result.stdout.strip() == 'KEYCHAIN_PASS', 'Keychain admission failure'
    print(json.dumps(dict(environment='SIMULATOR_NATIVE_KEYCHAIN', result='PASS',
                          runner_default=True, nse_shared=True, missing=True, denied=True,
                          repeated_process=True, hardware='NOT_RUN'), sort_keys=True))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('worker', type=Path, nargs='?')
    parser.add_argument('--simulator', help='Explicit disposable Simulator UDID only')
    parser.add_argument('--keychain', action='store_true', help='Synthetic Keychain matrix in that Simulator')
    parser.add_argument('--sqlcipher', type=Path, help='Exact SQLCipher library for synthetic concurrent read fixture')
    args = parser.parse_args()
    if args.keychain:
        if not args.simulator:
            parser.error('--keychain requires an explicit disposable --simulator')
        keychain_matrix(args.simulator)
        return
    if args.worker is None:
        parser.error('worker required for overlap')
    prefix = ['xcrun', 'simctl', 'spawn', args.simulator] if args.simulator else []
    processes = []
    environment = os.environ.copy()
    if args.sqlcipher:
        name = ('SIMCTL_CHILD_' if args.simulator else '') + 'PEERLINK_OVERLAP_SQLCIPHER'
        environment[name] = str(args.sqlcipher.resolve())

    def start(mode, root):
        child = subprocess.Popen([*prefix, str(args.worker.resolve()), mode, str(root)],
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=environment)
        processes.append(child)
        with selectors.DefaultSelector() as selector:
            selector.register(child.stdout, selectors.EVENT_READ)
            assert selector.select(10), 'Worker startup deadline'
            result = child.stdout.readline().strip()
        if result.startswith('HELD:'):
            child.worker_pid = int(result.split(':')[1])
            result = 'HELD'
        assert result in {'HELD', 'BUSY', 'DEFERRED', 'PREPARED', 'PUBLISHED'}, 'Worker failed'
        if result != 'HELD':
            assert child.wait(timeout=10) == 0, 'Worker exit failure'
        return child, result

    def expect(mode, root, result):
        child, actual = start(mode, root)
        assert actual == result, f'{mode}: expected {result}, observed {actual}'
        return child

    def stop(child):
        if args.simulator and hasattr(child, 'worker_pid'):
            # simctl is a host launcher, not the worker PID. Killing the launcher
            # alone can leave the Simulator lease alive until the hold expires.
            subprocess.run([*prefix, '/bin/kill', '-KILL', str(child.worker_pid)],
                           check=True, capture_output=True, timeout=10)
        else:
            child.kill()
        child.wait(timeout=10)

    try:
        with tempfile.TemporaryDirectory(prefix='peerlink-overlap-') as directory:
            root = Path(directory)
            expect('prepare', root, 'PREPARED')
            expect('reader', root, 'DEFERRED')
            expect('catchup', root, 'DEFERRED')
            runner = expect('writer', root, 'HELD')
            expect('reader', root, 'BUSY')
            expect('writer', root, 'BUSY')
            stop(runner)
            expect('reader', root, 'DEFERRED')
            expect('publish', root, 'PUBLISHED')
            runner = expect('reader', root, 'HELD')
            extension = expect('catchup', root, 'HELD')
            expect('admission', root, 'BUSY')
            expect('writer', root, 'BUSY')
            stop(extension)
            expect('writer', root, 'BUSY')
            stop(runner)
            admission = expect('admission', root, 'HELD')
            expect('catchup', root, 'BUSY')
            stop(admission)
            recovered = expect('writer', root, 'HELD')
            expect('reader', root, 'BUSY')
            stop(recovered)
            retry = expect('reader', root, 'HELD')
            stop(retry)
            print(json.dumps(dict(
                environment='SIMULATOR_NATIVE_PROCESS_OVERLAP' if args.simulator else 'HOST_NATIVE_PROCESS_OVERLAP',
                result='PASS', exclusive_shared=True, readiness_fail_closed=True,
                two_readers=True, sigkill_recovery=True, idempotent_retry=True,
                catchup_shared=True, immutable_admission_exclusive=True,
                admission_nonblocking=True, sqlcipher='PASS' if args.sqlcipher else 'NOT_RUN', keychain='NOT_RUN',
                apns_nse_lifecycle='NOT_RUN'), sort_keys=True))
    finally:
        for child in processes:
            if child.poll() is None:
                stop(child)


if __name__ == '__main__':
    main()
