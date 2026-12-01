# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.
# SPDX-License-Identifier: MPL-2.0
import importlib.util
import json
import tempfile
import unittest
from unittest.mock import patch
import copy
import os
import subprocess
import sys
import plistlib
import base64
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / 'tool'))
SPEC = importlib.util.spec_from_file_location("nse_relocation", ROOT / "tool/relocate_ios_nse_assets.py")
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)
READINESS_SPEC = importlib.util.spec_from_file_location('nse_readiness', ROOT / 'tool/check_ios_nse_readiness.py')
READINESS = importlib.util.module_from_spec(READINESS_SPEC)
READINESS_SPEC.loader.exec_module(READINESS)
PACKAGING_SPEC = importlib.util.spec_from_file_location('nse_packaging', ROOT / 'tool/check_ios_nse_packaging.py')
PACKAGING = importlib.util.module_from_spec(PACKAGING_SPEC)
PACKAGING_SPEC.loader.exec_module(PACKAGING)
EVIDENCE_SPEC = importlib.util.spec_from_file_location('nse_evidence', ROOT / 'tool/summarize_ios_nse_acceptance.py')
EVIDENCE = importlib.util.module_from_spec(EVIDENCE_SPEC)
EVIDENCE_SPEC.loader.exec_module(EVIDENCE)
LAUNCH_SPEC = importlib.util.spec_from_file_location('nse_launch', ROOT / 'tool/summarize_ios_nse_launch.py')
LAUNCH = importlib.util.module_from_spec(LAUNCH_SPEC)
LAUNCH_SPEC.loader.exec_module(LAUNCH)


class NseEvidenceTests(unittest.TestCase):
    def test_production_catchup_terminal_codes_are_reduced_without_raw_data(self):
        records = [dict(filename='PeerLinkNotificationService', pid=1,
            timestamp='2026-10-29T06:44:18+00:00',
            message='nse_finish reason=production_catchup_fail elapsed_ms=2170'),
            dict(filename='PeerLinkNotificationService', pid=1,
            timestamp='2026-10-29T06:45:18+00:00',
            message='nse_finish reason=production_catchup_pass elapsed_ms=1000')]
        result = EVIDENCE.summarize(records)
        self.assertEqual([x['reason'] for x in result['finishes']],
                         ['production_catchup_fail', 'production_catchup_pass'])
        self.assertEqual([x['elapsed_ms'] for x in result['finishes']], [2170, 1000])
        self.assertEqual(result['status'], 'PENDING')

    def test_installed_paths_and_first_failure_remain_separate_from_retry(self):
        old = '/PRIVATE_OLD/Runner.app/PlugIns/Probe.appex/PeerLinkNotificationService'
        new = '/PRIVATE_NEW/Runner.app/PlugIns/Probe.appex/PeerLinkNotificationService'
        failed = ('Submitting extension overlay (host PID 12345, path ' + new + '):\n'
                  'will use existing: service = org.simplegear.peerlinkapp.NotificationService, '
                  f'existing = {str(Path(old).parent)}, conflicting = {str(Path(new).parent)}\n'
                  f'posix_spawn({old}) failed, error 0x2 - No such file or directory')
        retry = 'nse_start\nnse_dart_start\nnse_finish reason=probe_pass\nnse_dart_stopped cleanup=1'
        result = LAUNCH.first_apns_result(failed, retry,
            previous_executable=old, current_executable=new)
        self.assertEqual(result['first_apns_outcome'], 'FAIL')
        self.assertEqual(result['retry_outcome'], 'observed_completion')
        self.assertTrue(result['first_apns']['installed_build_paths_verified'])
        self.assertEqual(result['first_apns']['requested_executable_categories'], ['current_build'])
        self.assertEqual(result['first_apns']['failed_executable_categories'], ['previous_build'])
        self.assertFalse(result['first_apns']['dart_cause_established'])
        self.assertFalse(result['launch_reliability_pass'])
        self.assertFalse(LAUNCH.summarize(failed)['installed_build_paths_verified'])
        for private in ['PRIVATE_', '12345', 'Runner.app', 'Probe.appex']:
            self.assertNotIn(private, json.dumps(result))

    def test_framework_failure_and_other_process_markers_do_not_prove_nse_launch(self):
        source = 'posix_spawn(/private/Flutter.framework/Flutter) failed, error 0x2'
        result = LAUNCH.summarize(source)
        self.assertEqual(result['enoent_spawns'], 0)
        self.assertEqual(result['framework_enoent_spawns'], 1)
        self.assertEqual(result['failure_boundary'], 'inconclusive')
        records = [{'processImagePath': '/private/Runner', 'eventMessage': 'nse_start\nnse_finish'},
                   {'processImagePath': '/private/PeerLinkNotificationService',
                    'eventMessage': 'nse_start'}]
        self.assertEqual(LAUNCH.first_apns_result(json.dumps(records))['first_apns_outcome'], 'inconclusive')
        self.assertEqual(LAUNCH.first_apns_result('no INFO capture')['first_apns_outcome'], 'inconclusive')

    def test_first_apns_cli_fails_even_when_retry_completes(self):
        with tempfile.TemporaryDirectory() as temporary:
            first, retry = Path(temporary) / 'first', Path(temporary) / 'retry'
            first.write_text('posix_spawn(/private/PeerLinkNotificationService) failed, error 0x2')
            retry.write_text('nse_start\nnse_finish reason=dart_sqlite_pass')
            command = ['python3', str(ROOT / 'tool/summarize_ios_nse_launch.py'),
                       str(first), '--first-apns', '--retry-log', str(retry)]
            failed = subprocess.run(command, capture_output=True, text=True)
            self.assertEqual(failed.returncode, 1)
            self.assertEqual(json.loads(failed.stdout)['retry_outcome'], 'observed_completion')
            first.write_text('missing capture')
            self.assertEqual(subprocess.run(command, capture_output=True).returncode, 2)
            first.write_text(retry.read_text())
            self.assertEqual(subprocess.run(command, capture_output=True).returncode, 0)

    def test_old_log_image_path_is_not_a_failed_spawn(self):
        old = '/PRIVATE_OLD/PeerLinkNotificationService'
        current = '/PRIVATE_CURRENT/PeerLinkNotificationService'
        records = [
            {'processImagePath': '/sbin/runningboardd', 'eventMessage':
             f'Submitting extension overlay (host PID 1, path {current}):'},
            {'processImagePath': old, 'eventMessage': 'nse_start'},
            {'processImagePath': old, 'eventMessage': 'nse_finish reason=dart_sqlite_pass'}]
        result = LAUNCH.first_apns_result(json.dumps(records),
            previous_executable=old, current_executable=current)
        self.assertEqual(result['first_apns_outcome'], 'observed_completion')
        self.assertEqual(result['first_apns']['requested_executable_categories'], ['current_build'])
        self.assertFalse(result['first_apns']['spawn_used_previous_bundle_path'])
        self.assertEqual(result['first_apns']['enoent_spawns'], 0)
        self.assertNotIn('PRIVATE_', json.dumps(result))

    def test_capture_handoff_removes_cross_source_copies_only(self):
        def record(timestamp, message):
            return dict(filename='PeerLinkNotificationService', pid=1,
                timestamp='2026-10-18T00:00:' + timestamp, message=message)
        old = [record('00.000000', 'nse_start'),
               record('00.100000', 'nse_dart_start'),
               record('00.100001', 'nse_dart_start'),  # real duplicate retained
               record('05.000001', 'nse_start'),
               record('05.000200', 'nse_dart_start')]
        new = [record('05.000009', 'nse_start'), record('05.000208', 'nse_dart_start')]
        merged = EVIDENCE.handoff_captures([old, new])
        self.assertEqual(len(merged), 5)
        self.assertEqual(sum(r['message'] == 'nse_dart_start' for r in merged), 3)
        self.assertEqual(sum(r['message'] == 'nse_start' for r in merged), 2)
        with self.assertRaisesRegex(AssertionError, 'request boundary'):
            EVIDENCE.handoff_captures([old, new[1:]])

    def test_launch_evidence_matches_old_executable_without_exporting_paths(self):
        source = ('will use existing: service = org.simplegear.peerlinkapp.NotificationService, '
                  'existing = /PRIVATE_OLD/Probe.appex, conflicting = /PRIVATE_NEW/Probe.appex\n'
                  'posix_spawn(/PRIVATE_OLD/Probe.appex/PeerLinkNotificationService) failed, error 0x2\n'
                  'removing job: caller = runningboardd')
        result = LAUNCH.summarize(source)
        self.assertTrue(result['spawn_used_previous_bundle_path'])
        self.assertTrue(result['failed_job_removed'])
        self.assertFalse(result['launch_reliability_pass'])
        self.assertNotIn('PRIVATE_', json.dumps(result))
        self.assertEqual(LAUNCH.summarize('ENOENT')['localization'], 'inconclusive')
        self.assertFalse(LAUNCH.summarize(source.replace('posix_spawn(/PRIVATE_OLD', 'posix_spawn(/PRIVATE_NEW'))['spawn_used_previous_bundle_path'])

    def test_log_show_timezone_and_process_name_are_normalized(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / 'markers.json'
            path.write_text(json.dumps([{
                'processImagePath': '/private/container/PeerLinkNotificationService',
                'processID': 123456, 'timestamp': '2026-10-17 21:44:18.367126+0300',
                'eventMessage': 'nse_acceptance_workload name=W2 passed=1 elapsed_ms=100'}]))
            result = EVIDENCE.summarize(EVIDENCE.read_records(path))
            self.assertEqual(result['workloads'][0]['workload'], 'W2')
            self.assertEqual(result['status'], 'PENDING')
            self.assertNotIn('private/container', json.dumps(result))

    def test_workload_stages_are_allowlisted_and_never_certify_go(self):
        records = [dict(filename='PeerLinkNotificationService', pid=123456,
            timestamp='2026-10-17T00:00:00+00:00', message=message) for message in [
            'nse_acceptance_stage phase=afterDecrypt elapsed_ms=10',
            'nse_acceptance_stage phase=private_payload elapsed_ms=11',
            'nse_acceptance_workload name=W7 passed=1 elapsed_ms=100',
            'nse_acceptance_workload name=private_payload passed=1 elapsed_ms=100']]
        result = EVIDENCE.summarize(records)
        self.assertEqual(result['status'], 'PENDING')
        self.assertEqual(len(result['workloads']), 1)
        self.assertEqual(result['workload_stages'][0]['phase'], 'afterDecrypt')
        self.assertEqual(len(result['workload_stages']), 1)
        self.assertNotIn('private_payload', json.dumps(result))
        self.assertNotIn('123456', json.dumps(result))

    def test_expiry_cancellation_timing_is_allowlisted_without_exporting_ids(self):
        records = [{'filename': '/private/DO_NOT_EXPORT/PeerLinkNotificationService',
            'pid': 999, 'timestamp': '2026-10-20T12:00:00+00:00',
            'message': f'nse_acceptance_memory footprint=1 footprint_peak=2 rss=3 rss_peak=4 phase={phase} request=00000000-0000-0000-0000-000000000001'}
            for phase in ['native_cancel_sent', 'dart_cancel_received', 'private_payload']]
        result = EVIDENCE.summarize(records)
        phases = [point['phase'] for point in result['diagnostic_requests'][0]['checkpoints']]
        self.assertEqual(phases, ['native_cancel_sent', 'dart_cancel_received'])
        self.assertEqual(result['status'], 'PENDING')
        self.assertNotIn('DO_NOT_EXPORT', json.dumps(result))
        self.assertNotIn('00000000-0000-0000-0000-000000000001', json.dumps(result))
        self.assertNotIn('private_payload', json.dumps(result))

    def test_headroom_remains_advisory_and_zero_is_unknown(self):
        records = []
        for available, phase in [(100, 'native_entry'), (0, 'after_cleanup'),
                                 (999, 'private_payload')]:
            records.append({'pid': 99999, 'filename': 'PeerLinkNotificationService',
                'timestamp': '2026-01-01T00:00:00+00:00',
                'message': f'nse_acceptance_headroom available={available} phase={phase} '
                           'request=11111111-1111-1111-1111-111111111111'})
        result = EVIDENCE.summarize(records)
        observations = result['diagnostic_requests'][0]['headroom_observations']
        self.assertEqual([item['available_bytes'] for item in observations], [100, 0])
        self.assertEqual([item['interpretation'] for item in observations],
                         ['advisory_snapshot', 'unknown_zero'])
        self.assertEqual(result['status'], 'PENDING')
        self.assertEqual(result['observed_max_inflight_diagnostic_requests'], 0)
        for forbidden in ['99999', '11111111-', 'private_payload']:
            self.assertNotIn(forbidden, json.dumps(result))

    def test_overlapping_requests_are_correlated_and_sanitized(self):
        ids = ['11111111-1111-1111-1111-111111111111',
               '22222222-2222-2222-2222-222222222222']
        records = []
        for second, request, phase in [(0, 0, 'native_entry'), (1, 1, 'native_entry'),
                (2, 0, 'after_cleanup'), (3, 0, 'terminal_superseded'),
                (4, 0, 'content_handler_returned'), (5, 1, 'after_cleanup'),
                (6, 1, 'terminal_dart_timeout'), (7, 1, 'content_handler_returned')]:
            records.append({'pid': 99999, 'filename': 'PeerLinkNotificationService',
                'timestamp': f'2026-01-01T00:00:0{second}+00:00',
                'message': 'nse_acceptance_memory footprint=1 footprint_peak=2 rss=3 rss_peak=4 '
                           f'phase={phase} request={ids[request]}', 'secret': 'DO_NOT_EXPORT'})
        result = EVIDENCE.summarize(records)
        self.assertEqual(result['observed_max_inflight_diagnostic_requests'], 2)
        self.assertEqual(result['status'], 'PENDING')
        for request in result['diagnostic_requests']:
            self.assertEqual(request['terminal_markers'], 1)
            self.assertEqual(request['handler_return_markers'], 1)
            self.assertEqual(request['cleanup_markers'], 1)
        text = json.dumps(result)
        for forbidden in [*ids, '99999', 'DO_NOT_EXPORT', '2026-01-01']:
            self.assertNotIn(forbidden, text)

    def test_arbitrary_or_other_process_messages_are_never_exported(self):
        self.assertEqual(EVIDENCE.summarize([{'filename': 'Runner', 'message': 'nse_start'},
            {'filename': 'PeerLinkNotificationService', 'message': 'private payload'}])['process_count'], 0)
        # Actual syslog uses an absolute filename, not the display basename.
        result = EVIDENCE.summarize([{'filename': '/private/DO_NOT_EXPORT/PeerLinkNotificationService',
            'message': 'nse_start', 'pid': 99999, 'timestamp': '2026-01-01T00:00:00+00:00'}])
        self.assertEqual(result['marker_counts']['nse_start'], 1)
        self.assertNotIn('DO_NOT_EXPORT', json.dumps(result))


class NseProjectTests(unittest.TestCase):
    def test_runner_metadata_rejects_stale_versions_missing_and_duplicate_extension(self):
        with tempfile.TemporaryDirectory() as temporary:
            runner = Path(temporary) / 'Runner.app'
            bundle = runner / 'PlugIns/PeerLinkNotificationService.appex'
            bundle.mkdir(parents=True)
            metadata = {'CFBundleShortVersionString': '4.0.0', 'CFBundleVersion': '2026101901',
                        'MinimumOSVersion': '15.0', 'CFBundleExecutable': 'Runner',
                        'CFBundleIdentifier': 'org.simplegear.peerlinkapp'}
            extension = {**metadata, 'CFBundleExecutable': 'PeerLinkNotificationService',
                         'CFBundleIdentifier': metadata['CFBundleIdentifier'] + '.NotificationService',
                         'NSExtension': {'NSExtensionPointIdentifier': 'com.apple.usernotifications.service',
                         'NSExtensionPrincipalClass': 'PeerLinkNotificationService.NotificationService'}}
            for path, values in [(runner, metadata), (bundle, extension)]:
                (path / 'Info.plist').write_bytes(plistlib.dumps(values))
                binary = path / values['CFBundleExecutable']
                binary.write_bytes(b'synthetic')
                binary.chmod(0o700)
            self.assertEqual(PACKAGING.check_runner_metadata(runner), bundle)
            for key in ['CFBundleVersion', 'CFBundleShortVersionString', 'MinimumOSVersion']:
                (bundle / 'Info.plist').write_bytes(plistlib.dumps({**extension, key: 'previous'}))
                with self.assertRaisesRegex(AssertionError, 'mismatch'):
                    PACKAGING.check_runner_metadata(runner)
            (bundle / 'Info.plist').write_bytes(plistlib.dumps(extension))
            duplicate = runner / 'Resources/PeerLinkNotificationService.appex'
            duplicate.mkdir(parents=True)
            with self.assertRaisesRegex(AssertionError, 'Duplicate'):
                PACKAGING.check_runner_metadata(runner)
            duplicate.rmdir()
            (bundle / 'PeerLinkNotificationService').unlink()
            with self.assertRaisesRegex(AssertionError, 'Missing'):
                PACKAGING.check_runner_metadata(runner)

    def test_wildcard_profile_cannot_authorize_wrong_signed_bundle_identity(self):
        profile = {'ApplicationIdentifierPrefix': ['SYNTHETIC'],
                   'Entitlements': {'application-identifier': 'SYNTHETIC.*'}}
        metadata = {'CFBundleIdentifier': 'example.NSE'}
        PACKAGING.check_profile_app_id(metadata, profile, {'application-identifier': 'SYNTHETIC.example.NSE'})
        for app_id in ['SYNTHETIC.other', 'WRONG.example.NSE', '']:
            with self.assertRaisesRegex(AssertionError, 'Signed App ID/bundle ID'):
                PACKAGING.check_profile_app_id(metadata, profile, {'application-identifier': app_id})

    def test_lifecycle_defines_are_independent_and_fail_closed(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            sdk = root / 'flutter'
            engine = sdk / 'bin/cache/artifacts/engine/ios-release/extension_safe/Flutter.xcframework/ios-arm64/Flutter.framework'
            engine.mkdir(parents=True)
            executable = sdk / 'bin/flutter'
            executable.write_text('#!/bin/bash\nprintf "%s\\n" "$@" > "$NSE_CAPTURE_ARGS"\nexit 91\n')
            executable.chmod(0o700)
            fixture = root / 'fixture'
            fixture.mkdir()
            (fixture / 'fixture.json').write_text('{}')
            capture = root / 'arguments'
            environment = {**os.environ, 'SRCROOT': str(ROOT / 'ios'),
                'DERIVED_FILE_DIR': str(root / 'derived'), 'CONFIGURATION': 'Release',
                'PLATFORM_NAME': 'iphoneos', 'FLUTTER_ROOT': str(sdk),
                'NSE_REAL_WORKLOAD': 'W2', 'NSE_FIXTURE_PATH': str(fixture),
                'NSE_LIFECYCLE_HOLD': 'ledgerBeforeAck',
                'SWIFT_ACTIVE_COMPILATION_CONDITIONS': 'PEERLINK_NSE_ACCEPTANCE_METRICS PEERLINK_NSE_LIFECYCLE',
                'ARCHS': 'arm64', 'SDKROOT': str(root), 'NSE_CAPTURE_ARGS': str(capture)}
            command = ['bash', str(ROOT / 'tool/build_ios_nse_probe.sh'), 'build']
            result = subprocess.run(command, env=environment, capture_output=True)
            self.assertEqual(result.returncode, 91)
            arguments = capture.read_text().splitlines()
            encoded = [a.split('=', 1)[1] for a in arguments if a.startswith('--dart-define=')]
            self.assertEqual([base64.b64decode(value).decode() for value in encoded],
                ['NSE_REAL_WORKLOAD=W2', 'NSE_RECOVERABLE_FIXTURE=true', 'NSE_LIFECYCLE_HOLD=ledgerBeforeAck'])
            self.assertTrue(all(',' not in value for value in encoded))
            expiry = subprocess.run(command, env={**environment,
                'SWIFT_ACTIVE_COMPILATION_CONDITIONS': environment['SWIFT_ACTIVE_COMPILATION_CONDITIONS'] + ' PEERLINK_NSE_ACCEPTANCE_EXPIRY'}, capture_output=True)
            self.assertEqual(expiry.returncode, 91)
            self.assertIn(base64.b64encode(b'NSE_ACTIVE_EXPIRY=true').decode(), capture.read_text())
            for override in [{'NSE_LIFECYCLE_HOLD': 'unknown'},
                             {'SWIFT_ACTIVE_COMPILATION_CONDITIONS': 'PEERLINK_NSE_ACCEPTANCE_METRICS'},
                             {'NSE_FIXTURE_PATH': ''}]:
                capture.unlink(missing_ok=True)
                rejected = subprocess.run(command, env={**environment, **override}, capture_output=True)
                self.assertNotEqual(rejected.returncode, 0)
                self.assertFalse(capture.exists())

    def test_executable_integrity_rejects_enoent_escape_symlink_and_mode(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            for name in ['../outside', '/absolute', '', '..']:
                (root / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleExecutable': name}))
                with self.assertRaisesRegex(AssertionError, 'Invalid bundle executable'):
                    PACKAGING.check_executable(root)
            (root / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleExecutable': 'NSE'}))
            with self.assertRaisesRegex(AssertionError, 'Missing or linked'):
                PACKAGING.check_executable(root)
            binary = root / 'NSE'
            binary.write_bytes(b'synthetic')
            binary.chmod(0o600)
            with self.assertRaisesRegex(AssertionError, 'execute permission'):
                PACKAGING.check_executable(root)
            binary.chmod(0o700)
            self.assertEqual(PACKAGING.check_executable(root), binary)
            binary.unlink()
            binary.symlink_to(root / 'Info.plist')
            with self.assertRaisesRegex(AssertionError, 'Missing or linked'):
                PACKAGING.check_executable(root)

    @unittest.skipUnless(sys.platform == 'darwin', 'Requires macOS Mach-O tools and xcrun swiftc')
    def test_actual_compiled_token_export_rejected_even_without_log_prefix(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / 'Artifact.swift'
            source.write_text((ROOT / 'ios/Runner/NseOperatorTokenArtifact.swift').read_text()
                              .replace('nse_acceptance_', 'redacted_'))
            binary = root / 'Artifact.dylib'
            common = ['xcrun', 'swiftc', '-module-cache-path', str(root / 'cache'),
                      '-emit-library', '-module-name', 'Runner', str(source), '-o', str(binary)]
            subprocess.run(common, check=True, capture_output=True)
            PACKAGING.check_acceptance_mode(binary)
            PACKAGING.check_acceptance_symbols(binary)
            subprocess.run([*common, '-D', 'PEERLINK_NSE_ACCEPTANCE_TOKEN_EXPORT'],
                           check=True, capture_output=True)
            PACKAGING.check_acceptance_mode(binary)
            with self.assertRaisesRegex(AssertionError, 'Acceptance diagnostics symbols'):
                PACKAGING.check_acceptance_symbols(binary)

    def test_diagnostic_members_rejected_without_log_markers(self):
        members = [
            'PeerLinkNotificationService.NotificationService.recordMemory(log: __C.OSLog) -> ()',
            'PeerLinkNotificationService.FlutterNotificationProbeRuntime.delayedResult.setter',
            'PeerLinkNotificationService.FlutterNotificationProbeRuntime.recordAcceptance(phase: Swift.String) -> ()',
            'PeerLinkNotificationService.FlutterNotificationProbeRuntime.acceptanceRequest.getter',
            'Runner.NseOperatorTokenArtifact.write(_: Foundation.Data, log: (Swift.String) -> ()) throws -> ()',
            'Runner.AppDelegate.application(_: __C.UIApplication, didRegisterForRemoteNotificationsWithDeviceToken: Foundation.Data) -> ()',
        ]
        for member in members:
            with self.subTest(member=member), patch.object(
                    PACKAGING.subprocess, 'check_output', side_effect=[b'symbol', member.encode()]):
                with self.assertRaisesRegex(AssertionError, 'Acceptance diagnostics symbols'):
                    PACKAGING.check_acceptance_symbols(Path('binary'))
        with patch.object(PACKAGING.subprocess, 'check_output') as command:
            PACKAGING.check_acceptance_symbols(Path('binary'), True)
            command.assert_not_called()
        with patch.object(PACKAGING.subprocess, 'check_output', side_effect=[b'symbol',
                b'Runner.AppDelegate.application(_:didReceiveRemoteNotification:)']):
            PACKAGING.check_acceptance_symbols(Path('binary'))

    def test_runner_token_export_diagnostics_rejected_before_packaging(self):
        with tempfile.TemporaryDirectory() as temporary:
            runner = Path(temporary) / 'Runner.app'
            extension = runner / 'PlugIns/PeerLinkNotificationService.appex'
            extension.mkdir(parents=True)
            common = {'CFBundleShortVersionString': '1.0', 'CFBundleVersion': '1',
                      'MinimumOSVersion': '15.0'}
            (runner / 'Info.plist').write_bytes(plistlib.dumps({**common,
                'CFBundleIdentifier': 'org.simplegear.peerlinkapp', 'CFBundleExecutable': 'Runner'}))
            (extension / 'Info.plist').write_bytes(plistlib.dumps({**common,
                'CFBundleIdentifier': 'org.simplegear.peerlinkapp.NotificationService',
                'CFBundleExecutable': 'PeerLinkNotificationService',
                'NSExtension': {'NSExtensionPointIdentifier': 'com.apple.usernotifications.service',
                    'NSExtensionPrincipalClass': 'PeerLinkNotificationService.NotificationService'}}))
            (extension / 'PeerLinkNotificationService').write_bytes(b'synthetic')
            (extension / 'PeerLinkNotificationService').chmod(0o700)
            (runner / 'Runner').write_bytes(b'nse_acceptance_token_export_ready')
            (runner / 'Runner').chmod(0o700)
            with self.assertRaisesRegex(AssertionError, 'Acceptance diagnostics'):
                PACKAGING.check_runner(runner, 'release', 'device')

    def test_ordinary_artifact_rejects_acceptance_diagnostics(self):
        with tempfile.TemporaryDirectory() as temporary:
            binary = Path(temporary) / 'NSE'
            binary.write_bytes(b'ordinary nse_start nse_finish')
            PACKAGING.check_acceptance_mode(binary)
            binary.write_bytes(b'nse_acceptance_hold seconds=60')
            with self.assertRaises(AssertionError):
                PACKAGING.check_acceptance_mode(binary)
            PACKAGING.check_acceptance_mode(binary, allow_acceptance_diagnostics=True)

    def test_ordinary_artifact_rejects_relay_catchup_native_gate(self):
        with tempfile.TemporaryDirectory() as temporary:
            binary = Path(temporary) / 'NSE'
            binary.write_bytes(b'nse_catchup reason=%{public}@')
            with self.assertRaisesRegex(AssertionError, 'Relay catch-up fixture'):
                PACKAGING.check_acceptance_mode(binary)
            PACKAGING.check_acceptance_mode(binary, allow_acceptance_diagnostics=True)

    @unittest.skipUnless(sys.platform == 'darwin', 'Requires macOS plutil framework embedding')
    def test_embedding_strips_headers_modules_before_signing_and_clears_stale_copies(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            output = root / 'derived/NseFlutter'
            sdk = root / 'flutter/bin/cache/artifacts/engine/ios/extension_safe/Flutter.xcframework/ios-arm64/Flutter.framework'
            sdk.mkdir(parents=True)
            for name in ['App', 'Flutter', 'sqlcipher']:
                framework = output / ('' if name != 'sqlcipher' else 'native_assets') / (name + '.framework')
                (framework / 'Headers').mkdir(parents=True)
                (framework / 'Modules').mkdir()
                (framework / 'Headers/public.h').write_text('header')
                (framework / 'Modules/module.modulemap').write_text('module')
                (framework / name).write_text('binary')
            assets = output / 'App.framework/flutter_assets'
            assets.mkdir()
            (assets / 'NativeAssetsManifest.json').write_text('{}')
            # Old provider copies must never be re-embedded after a hook switch.
            stale_output = output / 'native_assets/sqlite3.framework'
            stale_output.mkdir(parents=True)
            (stale_output / 'sqlite3').write_text('obsolete')
            destination = root / 'products/Probe.appex/Frameworks'
            stale_destination = destination / 'sqlite3.framework'
            stale_destination.mkdir(parents=True)
            (stale_destination / 'sqlite3').write_text('obsolete')
            (destination / 'Flutter.framework/Headers').mkdir(parents=True)
            (destination / 'Flutter.framework/Headers/stale.h').write_text('stale')
            fixture_destination = root / 'products/Probe.appex/NseFixture'
            fixture_destination.mkdir()
            (fixture_destination / 'fixture.json').write_text('synthetic')
            environment = {**os.environ, 'SRCROOT': str(ROOT / 'ios'),
                           'DERIVED_FILE_DIR': str(root / 'derived'), 'CONFIGURATION': 'Debug',
                           'PLATFORM_NAME': 'iphoneos', 'FLUTTER_ROOT': str(root / 'flutter'),
                           'TARGET_BUILD_DIR': str(root / 'products'), 'FRAMEWORKS_FOLDER_PATH': 'Probe.appex/Frameworks',
                           'UNLOCALIZED_RESOURCES_FOLDER_PATH': 'Probe.appex',
                           'CODE_SIGNING_ALLOWED': 'NO'}
            subprocess.run(['bash', str(ROOT / 'tool/build_ios_nse_probe.sh'), 'embed'], env=environment, check=True)
            for framework in destination.glob('*.framework'):
                self.assertFalse((framework / 'Headers').exists())
                self.assertFalse((framework / 'Modules').exists())
                self.assertTrue((framework / framework.stem).is_file())
            self.assertTrue((destination / 'App.framework/flutter_assets/NativeAssetsManifest.json').is_file())
            self.assertFalse(stale_destination.exists())
            self.assertFalse(fixture_destination.exists())

    def test_physical_payload_has_only_synthetic_alert_and_mutable_content(self):
        payload = json.loads((ROOT / 'test/native/ios/fixtures/nse_probe.apns').read_text())
        self.assertEqual(set(payload), {'aps'})
        self.assertEqual(set(payload['aps']), {'alert', 'mutable-content', 'badge'})
        self.assertEqual(payload['aps']['mutable-content'], 1)
        self.assertEqual(payload['aps']['badge'], 1)
        self.assertEqual(payload['aps']['alert'], {
            'title': 'PeerLink probe', 'subtitle': 'Synthetic alert only',
            'body': 'NSE feasibility test'})

    @unittest.skipUnless(sys.platform == 'darwin', 'Requires macOS plutil OpenStep project parser')
    def test_current_wiring(self):
        project = READINESS.load_project()
        READINESS.audit_project(project)
        phase = next(v for v in project['objects'].values() if v.get('name') == 'Embed isolated NSE Dart assets')
        self.assertEqual(phase['outputPaths'], [])
        self.assertTrue(any(v.get('name') == 'Embed NSE container frameworks'
                            for v in project['objects'].values()))

    @unittest.skipUnless(sys.platform == 'darwin', 'Requires macOS plutil OpenStep project parser')
    def test_versioned_device_and_simulator_sdk_rejected(self):
        original = READINESS.load_project()
        for sdk in ['iPhoneOS18.0.sdk', 'iPhoneSimulator26.5.sdk']:
            project = copy.deepcopy(original)
            reference = next(v for v in project['objects'].values() if v.get('name') == 'Foundation.framework')
            reference['path'] = 'Platforms/SDKs/' + sdk + '/System/Library/Frameworks/Foundation.framework'
            with self.assertRaises(AssertionError):
                READINESS.audit_project(project)

    @unittest.skipUnless(sys.platform == 'darwin', 'Requires macOS plutil OpenStep project parser')
    def test_missing_runner_dependency_rejected(self):
        project = READINESS.load_project()
        runner = next(v for v in project['objects'].values() if v.get('isa') == 'PBXNativeTarget' and v['name'] == 'Runner')
        runner['dependencies'] = []
        with self.assertRaises(AssertionError):
            READINESS.audit_project(project)

    def test_native_probe_cannot_access_production_storage_or_register_plugins(self):
        for path in (ROOT / 'ios/PeerLinkNotificationService').glob('*.swift'):
            source = path.read_text()
            if path.name == 'NotificationService.swift':
                # Only production catch-up forwards the bounded lookup hint.
                # Ordinary probes still receive no payload; no mode accepts roots.
                self.assertIn('#if PEERLINK_NSE_PRODUCTION_CATCHUP\n    let runtime', source)
                self.assertEqual(source.count('request.content.userInfo'), 1)
                source = source.replace('notificationUserInfo: request.content.userInfo',
                                        'notificationUserInfo: boundedLookupHint')
            if path.name == 'SharedStorageFoundation.swift':
                # The narrowly scoped platform adapter is now the explicit
                # owner of shared discovery/Keychain. Ordinary probe code must
                # still have no direct access or payload-selected roots.
                self.assertIn('forSecurityApplicationGroupIdentifier: appGroup', source)
                self.assertIn('kSecAttrAccessGroup: accessGroup', source)
                self.assertNotIn('request.content.userInfo', source)
                self.assertNotIn('GeneratedPluginRegistrant', source)
                continue
            for forbidden in ['GeneratedPluginRegistrant', 'containerURL(', 'SecItem', 'ChatDatabase',
                              'StorageService', 'HeadlessMessageRuntime', 'request.content.userInfo']:
                self.assertNotIn(forbidden, source)
        runtime = (ROOT / 'ios/PeerLinkNotificationService/FlutterNotificationProbeRuntime.swift').read_text()
        self.assertIn('#elseif PEERLINK_SHARED_STORAGE_FOUNDATION\n        sharedStorageChannel = SharedStorageChannel', runtime)
        self.assertIn('#if PEERLINK_NSE_PRODUCTION_ADMISSION || PEERLINK_NSE_PRODUCTION_CATCHUP\n        sharedStorageChannel = SharedStorageChannel', runtime)
        self.assertIn('retainLeaseUntilDispose: true, diagnostics: diagnostics', runtime)
        self.assertIn('Production admission requires production sharing without fixtures or stalls', runtime)
        ordinary = plistlib.loads((ROOT / 'ios/Runner/Runner.entitlements').read_bytes())
        self.assertNotIn('com.apple.security.application-groups', ordinary)
        self.assertNotIn('keychain-access-groups', ordinary)


class NseAssetRelocationTests(unittest.TestCase):
    def test_preserves_provider_and_is_idempotent(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "NativeAssetsManifest.json"
            provider = "package:sqlite3/src/ffi/libsqlite3.g.dart"
            manifest = {"format-version": [1, 0, 0], "native-assets": {
                "ios_arm64": {provider: ["absolute", "sqlcipher.framework/sqlcipher"]}}}
            path.write_text(json.dumps(manifest))
            MODULE.relocate(path)
            once = path.read_bytes()
            MODULE.relocate(path)
            self.assertEqual(path.read_bytes(), once)
            relocated = json.loads(once)
            self.assertEqual(relocated["format-version"], [1, 0, 0])
            self.assertEqual(relocated["native-assets"]["ios_arm64"][provider],
                             ["absolute", "@rpath/sqlcipher.framework/sqlcipher"])
            self.assertEqual(set(relocated["native-assets"]["ios_arm64"]), {provider})

    def test_rejects_system_or_external_provider_without_modifying_input(self):
        for entry in [["system", "libsqlite3.dylib"], ["system", "@rpath/sqlcipher.framework/sqlcipher"],
                      ["absolute", "/Runner.app/Frameworks/sqlcipher.framework/sqlcipher"],
                      ["absolute", "../sqlcipher.framework/sqlcipher"]]:
            with self.subTest(entry=entry), tempfile.TemporaryDirectory() as temporary:
                path = Path(temporary) / "NativeAssetsManifest.json"
                original = json.dumps({"native-assets": {"ios_arm64": {"sqlite": entry}}})
                path.write_text(original)
                with self.assertRaises(ValueError):
                    MODULE.relocate(path)
                self.assertEqual(path.read_text(), original)


if __name__ == "__main__":
    unittest.main()
