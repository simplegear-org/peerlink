# SPDX-License-Identifier: MPL-2.0
import base64
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'tool'))
from build_ios_runner import release_environment


def encode(values):
    return ','.join(base64.b64encode(f'{k}={v}'.encode()).decode() for k, v in values.items())


def decode(env):
    return dict(base64.b64decode(x).decode().split('=', 1) for x in env['DART_DEFINES'].split(','))


class ReleaseRuntimeTests(unittest.TestCase):
    def env(self):
        return dict(PLATFORM_NAME='iphoneos', PRODUCT_BUNDLE_IDENTIFIER='org.simplegear.peerlinkapp',
                    TARGET_NAME='Runner', DEVELOPMENT_TEAM='36WZ459LJ7',
                    PEERLINK_RELEASE_RUNTIME='YES', NSE_PRODUCTION_CATCHUP='YES',
                    FLUTTER_BUILD_NUMBER='2026110102',
                    SWIFT_ACTIVE_COMPILATION_CONDITIONS='PEERLINK_PRODUCTION_SHARED_STORAGE',
                    PEERLINK_SHARED_APP_GROUP='group.org.simplegear.peerlinkapp',
                    PEERLINK_SHARED_KEYCHAIN_GROUP='36WZ459LJ7.org.simplegear.peerlinkapp',
                    CODE_SIGN_ENTITLEMENTS='Runner/ProductionSharedStorage.entitlements')

    def test_archive_drops_stale_operator_policy_and_keeps_other_defines(self):
        env = self.env()
        env.update(FLUTTER_TARGET='tool/inspect_private_storage.dart', DART_DEFINES=encode({
            'PEERLINK_PRODUCTION_SHARED_STORAGE': 'false',
            'PEERLINK_REQUIRE_EXISTING_IDENTITY': 'true',
            'PEERLINK_EXISTING_SHARED_STORAGE_ONLY': 'true',
            'PEERLINK_UPDATE_BUILD_NUMBER': 'old', 'PUSH_SERVER_URL': 'CUSTOM_CANARY'}))
        result = release_environment(env)
        values = decode(result)
        self.assertEqual(values['PEERLINK_PRODUCTION_SHARED_STORAGE'], 'true')
        self.assertEqual(values['PEERLINK_RELEASE_STORAGE'], 'true')
        self.assertEqual(values['PEERLINK_REQUIRE_EXISTING_IDENTITY'], 'false')
        self.assertEqual(values['PEERLINK_EXISTING_SHARED_STORAGE_ONLY'], 'false')
        self.assertEqual(values['PEERLINK_UPDATE_BUILD_NUMBER'], '2026110102')
        self.assertEqual(values['PUSH_SERVER_URL'], 'CUSTOM_CANARY')
        self.assertEqual(result['FLUTTER_TARGET'], 'lib/main.dart')
        self.assertEqual(env['FLUTTER_TARGET'], 'tool/inspect_private_storage.dart')

    def test_adhoc_and_archive_use_same_runtime_with_stricter_update_admission(self):
        archive = decode(release_environment(self.env()))
        adhoc = decode(release_environment({**self.env(),
            'PEERLINK_RELEASE_STORAGE_POLICY': 'existing_shared'}))
        self.assertEqual(adhoc.pop('PEERLINK_EXISTING_SHARED_STORAGE_ONLY'), 'true')
        self.assertEqual(archive.pop('PEERLINK_EXISTING_SHARED_STORAGE_ONLY'), 'false')
        self.assertEqual(archive, adhoc)

    def test_explicit_migration_is_separate_and_preserves_identity(self):
        values = decode(release_environment({**self.env(),
            'PEERLINK_RELEASE_STORAGE_POLICY': 'resume_private'}))
        self.assertEqual(values['PEERLINK_RELEASE_STORAGE'], 'false')
        self.assertEqual(values['PEERLINK_REQUIRE_EXISTING_IDENTITY'], 'true')
        self.assertEqual(values['PEERLINK_EXISTING_SHARED_STORAGE_ONLY'], 'false')

    def test_legacy_continuation_keeps_archive_runtime_but_forbids_fresh_identity(self):
        archive = decode(release_environment(self.env()))
        local = decode(release_environment({**self.env(),
            'PEERLINK_RELEASE_STORAGE_POLICY': 'existing_migration'}))
        self.assertEqual(local.pop('PEERLINK_REQUIRE_EXISTING_IDENTITY'), 'true')
        self.assertEqual(archive.pop('PEERLINK_REQUIRE_EXISTING_IDENTITY'), 'false')
        self.assertEqual(local, archive)

    def test_missing_native_contracts_and_invalid_input_fail_safely(self):
        for changed in [{'NSE_PRODUCTION_CATCHUP': ''}, {'FLUTTER_BUILD_NUMBER': 'SECRET_CANARY'},
                        {'PEERLINK_RELEASE_STORAGE_POLICY': 'SECRET_CANARY'},
                        {'PEERLINK_SHARED_KEYCHAIN_GROUP': ''}, {'DART_DEFINES': '%SECRET_CANARY'}]:
            with self.subTest(changed=changed), self.assertRaises(ValueError) as caught:
                release_environment({**self.env(), **changed})
            self.assertNotIn('SECRET_CANARY', str(caught.exception))
        repeated = encode({'a': 'b'})
        with self.assertRaisesRegex(ValueError, 'invalid_defines'):
            release_environment({**self.env(), 'DART_DEFINES': repeated + ',' + repeated})

    def test_simulator_inputs_remain_unchanged(self):
        env = {**self.env(), 'PLATFORM_NAME': 'iphonesimulator', 'DART_DEFINES': 'untouched'}
        self.assertEqual(release_environment(env), env)

    def test_release_rejects_stale_generated_version_before_assembly(self):
        env = {**self.env(), 'FLUTTER_BUILD_NAME': '4.0.0'}
        release_environment(env, expected_version=('4.0.0', 2026110102))
        for version in [('4.0.0', 2026110103), ('4.0.1', 2026110102)]:
            with self.assertRaisesRegex(ValueError, 'release_version_must_match_pubspec'):
                release_environment(env, expected_version=version)


if __name__ == '__main__':
    unittest.main()
