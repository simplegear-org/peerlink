# SPDX-License-Identifier: MPL-2.0
import base64
import json
import io
import plistlib
from pathlib import Path
import sys
import tempfile
import subprocess
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tool'))
import check_ios_storage_build as gate
import run_ios_update_only as update


class StorageUpdateTests(unittest.TestCase):
    def test_exact_legacy_without_group_requires_explicit_mode(self):
        legacy = dict(bundleIdentifier=update.BUNDLE, version='3.14.3',
                      bundleVersion='2026092202', appGroupIdentifiers=[])
        with self.assertRaisesRegex(update.UpdateRefused, 'installed_storage_configuration_mismatch'):
            update.validate_installed([legacy])
        self.assertEqual(update.validate_installed([legacy], resume_legacy=True), 2026092202)
        for changed in [dict(version='4.0.0'), dict(version='3.14.4'),
                        dict(bundleVersion='2026092203'), dict(appGroupIdentifiers=None),
                        dict(appGroupIdentifiers=['foreign']),
                        dict(appGroupIdentifiers=[update.GROUP, 'foreign']),
                        dict(bundleIdentifier='foreign')]:
            with self.subTest(changed=changed), self.assertRaises(update.UpdateRefused):
                update.validate_installed([{**legacy, **changed}], resume_legacy=True)

    def test_legacy_preflight_skips_unentitled_shared_query_but_preserves_private_guard(self):
        legacy = dict(bundleIdentifier=update.BUNDLE, version='3.14.3',
                      bundleVersion='2026092202', appGroupIdentifiers=[])
        for suffix in [None, '', '-wal', '-shm', '.stage']:
            private = [] if suffix is None else [{'relativePath': update.PRIVATE_DB + suffix}]
            with self.subTest(suffix=suffix), tempfile.TemporaryDirectory() as tmp, \
                    patch.object(update, 'device_query', side_effect=[
                        {'apps': [legacy]}, {'files': private}]) as query, \
                    patch.object(update, 'command') as command:
                if suffix is None:
                    self.assertEqual(update.preflight('synthetic', Path(tmp), 'legacy',
                                                     resume_legacy=True), 2026092202)
                else:
                    with self.assertRaisesRegex(update.UpdateRefused, 'private_canonical'):
                        update.preflight('synthetic', Path(tmp), 'legacy', resume_legacy=True)
                self.assertEqual(query.call_count, 2)
                command.assert_not_called()

    def test_legacy_continuation_requires_explicit_mode_and_never_relocates_private_db(self):
        with self.assertRaisesRegex(update.UpdateRefused, 'existing_shared_database_unverified'):
            update.validate_storage([], [])
        update.validate_storage([], [], resume_legacy=True)
        for suffix in ['', '-wal', '-shm']:
            with self.assertRaisesRegex(update.UpdateRefused, 'private_canonical_requires_reconciliation'):
                update.validate_storage([{'relativePath': update.PRIVATE_DB + suffix}], [], resume_legacy=True)

    def test_legacy_prepare_selects_production_policy_and_existing_identity(self):
        with tempfile.TemporaryDirectory() as tmp:
            evidence = Path(tmp)
            app = evidence / 'extracted/Runner.app'
            app.mkdir(parents=True)
            (app / 'Info.plist').write_bytes(plistlib.dumps(dict(
                CFBundleIdentifier=update.BUNDLE, CFBundleVersion='42',
                CFBundleShortVersionString='4.0.0')))
            with patch.object(update, 'command') as commands, \
                    patch.object(update, 'source_version', return_value=('4.0.0', 42)), \
                    patch.object(update, 'source_hashes', return_value={}), \
                    patch.object(update, 'bundle_hashes', return_value={}), \
                    patch.object(update, 'digest', return_value='a' * 64):
                update.prepare(evidence, '4.0.0', 42, resume_legacy=True)
            calls = {call.args[2]: call.args[0] for call in commands.call_args_list}
            self.assertIn('PEERLINK_RELEASE_STORAGE_POLICY=existing_migration', calls['build'])
            self.assertIn('--dart-define=PEERLINK_EXISTING_SHARED_STORAGE_ONLY=false', calls['configure'])
            self.assertIn('--dart-define=PEERLINK_REQUIRE_EXISTING_IDENTITY=true', calls['configure'])
            self.assertIn('--allow-catchup', calls['signed-audit'])
            self.assertEqual(json.loads((evidence / 'manifest.json').read_text())['mode'], 'existing_migration')

    def env(self):
        return dict(PLATFORM_NAME='iphoneos', PRODUCT_BUNDLE_IDENTIFIER=gate.BUNDLE,
                    TARGET_NAME='Runner', DEVELOPMENT_TEAM='36WZ459LJ7',
                    DART_DEFINES=base64.b64encode(b'PEERLINK_PRODUCTION_SHARED_STORAGE=true').decode(),
                    SWIFT_ACTIVE_COMPILATION_CONDITIONS='PEERLINK_PRODUCTION_SHARED_STORAGE',
                    PEERLINK_SHARED_APP_GROUP=gate.GROUP,
                    PEERLINK_SHARED_KEYCHAIN_GROUP='36WZ459LJ7.' + gate.BUNDLE,
                    CODE_SIGN_ENTITLEMENTS='Runner/ProductionSharedStorage.entitlements')

    def test_ordinary_vscode_build_fails_before_flutter(self):
        env = self.env()
        env.update(DART_DEFINES='', SWIFT_ACTIVE_COMPILATION_CONDITIONS='',
                   CODE_SIGN_ENTITLEMENTS='Runner/Runner.entitlements')
        with self.assertRaisesRegex(ValueError, 'shared_dart_gate_missing'):
            gate.validate(env)
        source = (ROOT / 'ios/Runner.xcodeproj/project.pbxproj').read_text()
        self.assertIn('tool/build_ios_runner.py', source)
        import build_ios_runner
        with self.assertRaisesRegex(ValueError, 'shared_dart_gate_missing'):
            build_ios_runner.release_environment(env)

    def test_paired_configuration_passes_and_each_missing_contract_fails(self):
        gate.validate(self.env())
        for key in ['SWIFT_ACTIVE_COMPILATION_CONDITIONS', 'PEERLINK_SHARED_APP_GROUP',
                    'PEERLINK_SHARED_KEYCHAIN_GROUP', 'CODE_SIGN_ENTITLEMENTS']:
            with self.subTest(key=key), self.assertRaises(ValueError):
                gate.validate({**self.env(), key: ''})
        gate.validate({**self.env(), 'PLATFORM_NAME': 'iphonesimulator', 'DART_DEFINES': ''})

    def test_duplicate_false_and_malformed_defines_are_denied(self):
        valid = self.env()['DART_DEFINES']
        false = base64.b64encode(b'PEERLINK_PRODUCTION_SHARED_STORAGE=false').decode()
        for value in ['%', false, valid + ',' + false]:
            with self.subTest(value=value), self.assertRaises(ValueError):
                gate.validate({**self.env(), 'DART_DEFINES': value})

    def test_incident_state_refused_before_build_and_install(self):
        with tempfile.TemporaryDirectory() as tmp:
            with patch.object(update, 'device_query', side_effect=[
                {'apps': [dict(bundleIdentifier=update.BUNDLE, bundleVersion='2026103014',
                               appGroupIdentifiers=[update.GROUP])]},
                {'files': [{'relativePath': update.PRIVATE_DB}]},
            ]) as query, patch.object(update, 'command') as command:
                with self.assertRaisesRegex(update.UpdateRefused, 'private_canonical'):
                    update.update('synthetic', Path(tmp), lambda _: self.fail('Build must not run'))
                self.assertEqual(query.call_count, 2)
                command.assert_not_called()

    def test_empty_or_missing_shared_metadata_never_selects_fresh_storage(self):
        for files in [[], [{'relativePath': 'peerlink.sqlite', 'metadata': {'size': 0}}]]:
            with self.assertRaises(update.UpdateRefused):
                update.validate_storage([], files)
        for apps in [[], [dict(bundleIdentifier=update.BUNDLE, bundleVersion='1', appGroupIdentifiers=[])]]:
            with self.assertRaises(update.UpdateRefused):
                update.validate_installed(apps)

    def test_actual_container_root_paths_and_private_sidecars(self):
        shared = [dict(relativePath=update.SHARED_DB, metadata={'size': 4096},
                       resources={'isDirectory': False, 'isSymbolicLink': False})]
        update.validate_storage([], shared)
        for path in [update.PRIVATE_DB, update.PRIVATE_DB + '-wal', update.PRIVATE_DB + '.stage']:
            with self.subTest(path=path), self.assertRaisesRegex(update.UpdateRefused, 'private_canonical'):
                update.validate_storage([{'relativePath': path}], shared)
        for wrong in ['peerlink.sqlite', 'other/' + update.SHARED_DB]:
            with self.assertRaisesRegex(update.UpdateRefused, 'existing_shared'):
                update.validate_storage([], [{**shared[0], 'relativePath': wrong}])

    def test_explicit_resume_requires_private_database_and_empty_shared(self):
        private = [dict(relativePath=update.PRIVATE_DB, metadata={'size': 4096},
                        resources={'isDirectory': False, 'isSymbolicLink': False})]
        shared = [dict(relativePath='Library', resources={'isDirectory': True})]
        update.validate_storage(private, shared, resume_private=True)
        for invalid in [[], [{**private[0], 'resources': {'isDirectory': False, 'isSymbolicLink': True}}]]:
            with self.assertRaises(update.UpdateRefused):
                update.validate_storage(invalid, shared, resume_private=True)
        with self.assertRaisesRegex(update.UpdateRefused, 'shared_files'):
            update.validate_storage(private, shared + [{'relativePath': 'unknown'}], resume_private=True)

    def test_app_side_readiness_replaces_content_false_group_listing(self):
        receipt = dict(kind='peerlink_update_readiness', schema=1,
                       bundle_id=update.BUNDLE, build_number='21',
                       storage_admitted=True, identity_preserved=True, operation_id='a' * 32)
        update.validate_storage([], [], readiness=receipt, expected_version=21)
        for changed in [dict(build_number='20'), dict(identity_preserved=False),
                        dict(storage_admitted=False), dict(operation_id='private'), dict(schema=2)]:
            with self.subTest(changed=changed), self.assertRaisesRegex(update.UpdateRefused, 'readiness_invalid'):
                update.validate_storage([], [], readiness={**receipt, **changed}, expected_version=21)
        with self.assertRaisesRegex(update.UpdateRefused, 'private_canonical'):
            update.validate_storage([{'relativePath': update.PRIVATE_DB}], [], readiness=receipt, expected_version=21)

    def test_postinstall_checks_previous_installed_receipt_before_new_launch(self):
        with patch.object(update, 'preflight', side_effect=[10, 10, 11]) as preflight, \
                patch.object(update, 'command'):
            update.update('synthetic', Path('/tmp'), lambda _: (Path('/tmp/Runner.app'), 11))
            self.assertEqual(preflight.call_args.kwargs['receipt_version'], 10)

    def test_locked_launch_preserves_typed_reason_without_raw_error(self):
        import json
        with tempfile.TemporaryDirectory() as tmp:
            evidence = Path(tmp)
            (evidence / 'launch.json').write_text(json.dumps({'error': {
                'domain': 'FBSOpenApplicationErrorDomain', 'code': 7,
                'description': 'Device locked PRIVATE_CANARY'}}))
            with patch.object(update.subprocess, 'run') as run:
                run.return_value.returncode = 1
                with self.assertRaisesRegex(update.UpdateRefused, '^device_locked$') as caught:
                    update.command(['synthetic'], evidence, 'launch')
                self.assertEqual(caught.exception.stage, 'launch')
                self.assertEqual(run.call_count, 1)

    def test_preparation_always_uses_main_and_preserves_existing_identity(self):
        source = (ROOT / 'tool/run_ios_update_only.py').read_text()
        self.assertIn("'--target', 'lib/main.dart'", source)
        self.assertIn('--dart-define=PEERLINK_REQUIRE_EXISTING_IDENTITY=true', source)
        profiles = __import__('json').loads((ROOT / '.vscode/launch.json').read_text())['configurations']
        ios = [p for p in profiles if p['name'].startswith('peerlink iOS')]
        self.assertEqual(len(ios), 2)
        self.assertTrue(all('run_ios_update_only.py' in p['command'] for p in ios))
        self.assertTrue(all('--resume-private' not in p['command'] for p in ios))
        self.assertTrue(all(p['env']['PEERLINK_SELECTED_DEVICE'] ==
                            '${command:flutter.getSelectedDeviceId}' for p in ios))
        self.assertTrue(all('--device' not in p['command'] for p in ios))

    def test_prepare_uses_catchup_config_and_requires_matching_signed_aot(self):
        for refuse_audit in [False, True]:
            with self.subTest(refuse_audit=refuse_audit), tempfile.TemporaryDirectory() as tmp:
                evidence = Path(tmp)
                app = evidence / 'extracted/Runner.app'
                app.mkdir(parents=True)
                (app / 'Info.plist').write_bytes(plistlib.dumps(dict(
                    CFBundleIdentifier=update.BUNDLE, CFBundleVersion='42',
                    CFBundleShortVersionString='4.0.0')))

                def command(args, evidence, stage):
                    if stage == 'signed-audit' and refuse_audit:
                        raise update.UpdateRefused('signed-audit_failed', stage=stage)

                with patch.object(update, 'command', side_effect=command) as commands, \
                        patch.object(update, 'source_version', return_value=('4.0.0', 42)), \
                        patch.object(update, 'source_hashes', return_value={}), \
                        patch.object(update, 'bundle_hashes', return_value={}), \
                        patch.object(update, 'digest', return_value='a' * 64):
                    if refuse_audit:
                        with self.assertRaisesRegex(update.UpdateRefused, 'signed-audit_failed'):
                            update.prepare(evidence, '4.0.0', 42)
                        self.assertFalse((evidence / 'manifest.json').exists())
                    else:
                        self.assertEqual(update.prepare(evidence, '4.0.0', 42), app)
                        manifest = json.loads((evidence / 'manifest.json').read_text())
                        self.assertEqual(manifest['nse_mode'], 'bounded_text_catchup')
                    calls = {call.args[2]: call.args[0] for call in commands.call_args_list}
                    build = calls['build']
                    self.assertEqual(build[build.index('-xcconfig') + 1],
                                     str(ROOT / 'ios/ProductionNseCatchup.xcconfig'))
                    self.assertIn('--allow-catchup', calls['signed-audit'])
                    self.assertIn('--dart-define=PEERLINK_EXISTING_SHARED_STORAGE_ONLY=true',
                                  calls['configure'])
                    self.assertIn('--dart-define=PEERLINK_REQUIRE_EXISTING_IDENTITY=true',
                                  calls['configure'])

    def test_install_failure_has_no_retry_uninstall_or_launch(self):
        with patch.object(update, 'preflight', side_effect=[10, 10]), \
                patch.object(update, 'command', side_effect=update.UpdateRefused('install_failed')) as command:
            with self.assertRaisesRegex(update.UpdateRefused, 'install_failed'):
                update.update('synthetic', Path('/tmp'), lambda _: (Path('/tmp/Runner.app'), 11))
            self.assertEqual(command.call_count, 1)
            self.assertEqual(command.call_args.args[0][3:5], ['install', 'app'])

    def test_host_failure_exports_safe_mode_stage_and_random_correlation(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'pubspec.yaml').write_text('version: 4.0.0+42\n')
            evidence = root / 'evidence'
            evidence.mkdir()
            with patch.object(update, 'ROOT', root), \
                    patch.object(update.tempfile, 'mkdtemp', return_value=str(evidence)), \
                    patch.object(update, 'preflight', side_effect=update.UpdateRefused(
                        'existing_shared_database_unverified')), \
                    patch.object(sys, 'argv', ['updater', '--device', 'synthetic', '--preflight-only']), \
                    patch.object(sys, 'stdout', new_callable=io.StringIO):
                self.assertEqual(update.main(), 1)
            result = json.loads((evidence / 'result.json').read_text())
            self.assertEqual(result['status'], 'FAIL')
            self.assertEqual(result['stage'], 'preflight')
            self.assertEqual(result['reason_code'], 'existing_shared_database_unverified')
            self.assertEqual(result['nse_mode'], 'bounded_text_catchup')
            self.assertRegex(result['operation_id'], r'^[0-9a-f]{32}$')
            self.assertNotIn(str(root), json.dumps(result))

    def run_selected(self, args, selected=None, command_failure=None, installed=None):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'pubspec.yaml').write_text('version: 4.0.0+42\n')
            evidence = root / 'evidence'
            evidence.mkdir()
            env = {} if selected is None else {'PEERLINK_SELECTED_DEVICE': selected}
            def install_candidate(device, evidence, build, *modes):
                if installed is not None:
                    build(installed)
            with patch.object(update, 'ROOT', root), \
                    patch.dict(update.os.environ, env, clear=True), \
                    patch.object(update.tempfile, 'mkdtemp', return_value=str(evidence)), \
                    patch.object(sys, 'argv', ['updater', *args]), \
                    patch.object(sys, 'stdout', new_callable=io.StringIO), \
                    patch.object(update, 'command', side_effect=command_failure) as command, \
                    patch.object(update, 'update', side_effect=install_candidate) as install, \
                    patch.object(update, 'prepare') as prepare, \
                    patch.object(update, 'preflight') as preflight:
                code = update.main()
            result = json.loads((evidence / 'result.json').read_text())
            return code, result, command, install, prepare, preflight

    def test_install_uses_exact_pubspec_number_without_auto_increment(self):
        for installed, relation in [(41, 'newer_build'), (42, 'same_build')]:
            for args in [[], ['--build-number', '42']]:
                with self.subTest(installed=installed, args=args):
                    code, result, _, _, prepare, _ = self.run_selected(
                        args, 'synthetic', installed=installed)
                    self.assertEqual(code, 0)
                    self.assertEqual(result['build_relation'], relation)
                    self.assertEqual(prepare.call_args.args[1:3], ('4.0.0', 42))

    def test_older_candidate_stops_before_build(self):
        code, result, command, _, prepare, _ = self.run_selected([], 'synthetic', installed=43)
        self.assertEqual(code, 1)
        self.assertEqual(result['reason_code'], 'candidate_version_downgrade')
        self.assertEqual(result['build_relation'], 'older_build')
        self.assertEqual(result['stage'], 'preflight')
        self.assertEqual(result['result'], 'failed')
        self.assertRegex(result['operation_id'], r'^[0-9a-f]{32}$')
        prepare.assert_not_called()
        command.assert_not_called()

    def test_migration_still_requires_a_newer_build(self):
        for mode in ['--resume-private', '--resume-legacy']:
            code, result, command, _, prepare, _ = self.run_selected([mode], 'synthetic', installed=42)
            self.assertEqual(code, 1)
            self.assertEqual(result['reason_code'], 'candidate_version_not_newer')
            self.assertEqual(result['build_relation'], 'same_build')
            prepare.assert_not_called()
            command.assert_not_called()

    def test_override_mismatch_stops_before_build_or_device_access(self):
        for args in [['--build-number', '41'], ['--build-number', '43'],
                     ['--prepare-only', '--build-number', '43']]:
            code, result, command, install, prepare, preflight = self.run_selected(args, 'synthetic')
            self.assertEqual(code, 1)
            self.assertEqual(result['reason_code'], 'build_number_must_match_pubspec')
            for mock in [command, install, prepare, preflight]:
                mock.assert_not_called()

    def test_prepare_only_defaults_to_source_number(self):
        code, _, command, install, prepare, preflight = self.run_selected(['--prepare-only'])
        self.assertEqual(code, 0)
        self.assertEqual(prepare.call_args.args[1:3], ('4.0.0', 42))
        for mock in [command, install, preflight]:
            mock.assert_not_called()

    def test_direct_prepare_rejects_any_version_different_from_source(self):
        with patch.object(update, 'source_version', return_value=('4.0.0', 42)), \
                patch.object(update, 'command') as command:
            for name, number in [('4.0.0', 43), ('4.0.1', 42), ('4.0.0', 41)]:
                with self.assertRaisesRegex(update.UpdateRefused, 'candidate_version_must_match_pubspec'):
                    update.prepare(Path('/tmp'), name, number)
            command.assert_not_called()

    def test_selected_iphone_is_forwarded_without_default_or_auto_selection(self):
        for selected in ['synthetic-iphone-a', 'synthetic-iphone-b']:
            code, result, command, install, _, _ = self.run_selected([], selected)
            self.assertEqual(code, 0)
            self.assertEqual(install.call_args.args[0], selected)
            self.assertEqual(result['nse_mode'], update.NSE_MODE)
            command.assert_not_called()
        code, result, command, install, _, _ = self.run_selected(['--device', 'explicit'], 'selected')
        self.assertEqual(install.call_args.args[0], 'explicit')

    def test_missing_selection_stops_without_device_or_launch(self):
        code, result, command, install, prepare, preflight = self.run_selected([])
        self.assertEqual(code, 1)
        self.assertEqual(result['reason_code'], 'device_selection_required')
        for action in [command, install, prepare, preflight]:
            action.assert_not_called()

    def test_prepare_only_needs_no_selected_device(self):
        code, result, command, install, prepare, preflight = self.run_selected(
            ['--prepare-only', '--build-number', '42'])
        self.assertEqual(code, 0)
        self.assertEqual(result['stage'], 'prepared')
        prepare.assert_called_once()
        for action in [command, install, preflight]:
            action.assert_not_called()

    def test_selected_macos_only_uses_flutter_release(self):
        code, result, command, install, prepare, preflight = self.run_selected([], 'macos')
        self.assertEqual(code, 0)
        self.assertEqual(result['nse_mode'], 'not_applicable')
        self.assertEqual(result['stage'], 'launched')
        self.assertEqual(command.call_args.args[0], [
            'flutter', 'run', '--release', '--device-id', 'macos', '--no-resident',
            '--dart-define=PUSH_SERVER_URL=__SET_PUSH_SERVER_URL__'])
        for action in [install, prepare, preflight]:
            action.assert_not_called()

    def test_macos_preflight_and_ios_only_options_are_refused(self):
        for args in [['--preflight-only'], ['--prepare-only', '--build-number', '43'],
                     ['--resume-private'], ['--build-number', '43']]:
            code, result, command, install, prepare, preflight = self.run_selected(args, 'macos')
            self.assertEqual(code, 1)
            self.assertEqual(result['reason_code'], 'macos_mode_unsupported')
            for action in [command, install, prepare, preflight]:
                action.assert_not_called()

    def test_macos_launch_failure_keeps_safe_stage_and_reason(self):
        code, result, _, install, _, _ = self.run_selected([], 'macos',
            update.UpdateRefused('macos-launch_failed', stage='macos-launch'))
        self.assertEqual(code, 1)
        self.assertEqual(result['stage'], 'macos-launch')
        self.assertEqual(result['reason_code'], 'macos-launch_failed')
        self.assertRegex(result['operation_id'], r'^[0-9a-f]{32}$')
        install.assert_not_called()

    def test_postinstall_failed_storage_guard_never_launches(self):
        with patch.object(update, 'preflight', side_effect=[10, 10, update.UpdateRefused('storage_unverified')]), \
                patch.object(update, 'command') as command:
            with self.assertRaises(update.UpdateRefused):
                update.update('synthetic', Path('/tmp'), lambda _: (Path('/tmp/Runner.app'), 11))
            self.assertEqual(command.call_count, 1)

    def test_success_uses_one_update_and_one_launch(self):
        with patch.object(update, 'preflight', side_effect=[10, 10, 11]), \
                patch.object(update, 'command') as command:
            update.update('synthetic', Path('/tmp'), lambda _: (Path('/tmp/Runner.app'), 11))
            self.assertEqual(command.call_count, 2)
            self.assertEqual(command.call_args_list[0].args[0][3:5], ['install', 'app'])
            self.assertEqual(command.call_args_list[1].args[0][3:5], ['process', 'launch'])
            self.assertNotIn('--terminate-existing', command.call_args_list[1].args[0])

    def test_same_build_requires_coredevice_install_receipt_before_launch(self):
        for bundle_id in [update.BUNDLE, 'foreign.bundle', None]:
            with self.subTest(bundle_id=bundle_id), tempfile.TemporaryDirectory() as tmp:
                evidence = Path(tmp)

                def command(args, evidence, stage):
                    if stage == 'install' and bundle_id is not None:
                        (evidence / 'install.json').write_text(json.dumps({
                            'result': {'installedApplications': [{'bundleID': bundle_id}]},
                        }))

                def build(_):
                    return evidence / 'Runner.app', 42

                with patch.object(update, 'preflight', side_effect=[42, 42, 42]) as preflight, \
                        patch.object(update, 'command', side_effect=command) as commands:
                    if bundle_id == update.BUNDLE:
                        update.update('synthetic', evidence, build)
                        self.assertEqual([call.args[2] for call in commands.call_args_list],
                                         ['install', 'launch'])
                        self.assertEqual(preflight.call_args.kwargs['receipt_version'], 42)
                    else:
                        with self.assertRaisesRegex(update.UpdateRefused, '^install_receipt_unverified$') as caught:
                            update.update('synthetic', evidence, build)
                        self.assertEqual(caught.exception.stage, 'install')
                        self.assertEqual([call.args[2] for call in commands.call_args_list], ['install'])

    def test_host_timeout_is_typed_and_never_retried(self):
        with tempfile.TemporaryDirectory() as tmp, \
                patch.object(update.subprocess, 'run', side_effect=subprocess.TimeoutExpired('private-canary', 1)) as run:
            with self.assertRaisesRegex(update.UpdateRefused, '^install_timeout$') as failure:
                update.command(['private-canary'], Path(tmp), 'install')
            self.assertEqual(failure.exception.stage, 'install')
            self.assertEqual(run.call_count, 1)


if __name__ == '__main__':
    unittest.main()
