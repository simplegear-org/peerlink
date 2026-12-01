# SPDX-License-Identifier: MPL-2.0
import copy
import datetime
import importlib.util
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tool'))
spec = importlib.util.spec_from_file_location('shared_audit', Path(__file__).resolve().parents[3] / 'tool/check_ios_shared_storage.py')
audit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(audit)


class SharedPackagingTests(unittest.TestCase):
    def fixture(self):
        prefix = audit.TEAM
        shared = prefix + '.org.simplegear.peerlinkapp.shared-fixture'
        app_group = 'group.org.simplegear.peerlinkapp.shared-fixture'
        ids = ['org.simplegear.peerlinkapp', 'org.simplegear.peerlinkapp.NotificationService']
        infos = [dict(CFBundleIdentifier=value, CFBundleVersion='synthetic', PeerLinkSharedFixtureMode='YES',
            PeerLinkSharedStorage=dict(appGroup=app_group, keychainGroup=shared)) for value in ids]
        signed = [{'application-identifier':prefix+'.'+value, 'com.apple.developer.team-identifier':prefix,
            'com.apple.security.application-groups':[app_group],
            'keychain-access-groups':[shared, prefix+'.'+value]} for value in ids]
        signed[0]['aps-environment'] = 'production'
        return infos + signed

    def profile(self, metadata, signed):
        return dict(Name=audit.PROFILE_NAMES[metadata['CFBundleIdentifier']],
            ExpirationDate=datetime.datetime(2099, 1, 1),
            ProvisionedDevices=['synthetic-disposable-device'],
            TeamIdentifier=[audit.TEAM], ApplicationIdentifierPrefix=[audit.TEAM],
            DeveloperCertificates=[b'synthetic-certificate'],
            Entitlements={**signed, 'keychain-access-groups': [audit.TEAM + '.*']})

    def test_pair(self):
        audit.audit_pair(*self.fixture())

    def test_fixture_selectors_match_xcconfig_and_installed_profile_names(self):
        root = Path(__file__).resolve().parents[3]
        settings = dict(line.split(' = ', 1) for line in
            (root / 'ios/SharedStorageFixture.xcconfig').read_text().splitlines()
            if ' = ' in line and not line.startswith('//'))
        for index, target in enumerate(['Runner', 'PeerLinkNotificationService']):
            metadata, signed = self.fixture()[index], self.fixture()[index + 2]
            profile = self.profile(metadata, signed)
            profile['Name'] = 'PeerLink Shared Fixture ' + ('Runner' if index == 0 else 'NSE') + ' AdHoc'
            self.assertEqual(settings['PEERLINK_SHARED_PROFILE_' + target], profile['Name'])
            self.assertEqual(audit.profile_requirements(profile, metadata['CFBundleIdentifier'], audit.TEAM), [])
        self.assertEqual(settings['PROVISIONING_PROFILE_SPECIFIER'], '$(PEERLINK_SHARED_PROFILE_$(TARGET_NAME))')

    def test_selector_fix_does_not_bypass_capability_or_profile_isolation(self):
        for index in [0, 1]:
            metadata, signed = self.fixture()[index], self.fixture()[index + 2]
            profile = self.profile(metadata, signed)
            profile['Entitlements'].pop('com.apple.security.application-groups')
            self.assertEqual(audit.profile_requirements(profile, metadata['CFBundleIdentifier'], audit.TEAM), ['app-group'])
            profile = self.profile(metadata, signed)
            for name in ['AdHoc', 'PeerLink NSE AdHoc', 'PeerLink Shared Fixture AdHoc',
                         'PeerLink NSE Shared Fixture AdHoc', audit.PROFILE_NAMES[audit.BUNDLE_IDS[1 - index]]]:
                with self.subTest(index=index, name=name):
                    profile['Name'] = name
                    self.assertEqual(audit.profile_requirements(profile, metadata['CFBundleIdentifier'], audit.TEAM),
                                     ['fixture-profile-selector'])

    def test_every_identity_group_and_activation_mismatch_denies(self):
        for index, key, value in [
            (0, 'CFBundleIdentifier', 'other'), (1, 'CFBundleVersion', 'other'),
            (0, 'PeerLinkSharedFixtureMode', ''), (1, 'PeerLinkSharedStorage', {}),
            (2, 'keychain-access-groups', []), (3, 'com.apple.security.application-groups', []),
            (3, 'application-identifier', 'other'), (2, 'com.apple.developer.team-identifier', 'other'),
            (3, 'keychain-access-groups', [audit.TEAM + '.org.simplegear.peerlinkapp.shared-fixture', 'other']),
            (2, 'get-task-allow', True), (2, 'aps-environment', 'development'),
            (3, 'com.apple.developer.networking.networkextension', ['packet-tunnel-provider']),
        ]:
            with self.subTest(key=key, index=index):
                items = copy.deepcopy(self.fixture())
                items[index][key] = value
                with self.assertRaises(AssertionError): audit.audit_pair(*items)

    def test_embedded_profiles_authorize_effective_entitlements_and_certificate(self):
        runner, extension, r_signed, e_signed = self.fixture()
        for metadata, signed in [(runner, r_signed), (extension, e_signed)]:
            audit.audit_profile(metadata, signed, self.profile(metadata, signed), b'synthetic-certificate')

    def test_wrong_provisioning_capability_keychain_identity_expiry_and_certificate(self):
        for index in [0, 1]:
            items = self.fixture()
            metadata, signed = items[index], items[index + 2]
            for field, value in [
                ('com.apple.security.application-groups', ['group.org.simplegear.peerlinkapp']),
                ('com.apple.security.application-groups', []),
                ('keychain-access-groups', [audit.TEAM + '.' + metadata['CFBundleIdentifier']]),
                ('application-identifier', audit.TEAM + '.other'),
                ('get-task-allow', True),
            ]:
                with self.subTest(index=index, field=field, value=value):
                    profile = self.profile(metadata, signed)
                    profile['Entitlements'][field] = value
                    with self.assertRaises(AssertionError):
                        audit.audit_profile(metadata, signed, profile, b'synthetic-certificate')
            for field, value in [('TeamIdentifier', ['OTHERTEAM1']),
                ('Name', 'AdHoc'),
                ('ProvisionedDevices', []),
                ('ProvisionsAllDevices', True),
                ('ApplicationIdentifierPrefix', ['OTHERTEAM1']),
                ('DeveloperCertificates', [b'wrong']),
                ('ExpirationDate', datetime.datetime(2000, 1, 1))]:
                with self.subTest(index=index, field=field):
                    profile = self.profile(metadata, signed)
                    profile[field] = value
                    with self.assertRaises(AssertionError):
                        audit.audit_profile(metadata, signed, profile, b'synthetic-certificate')

    def test_wildcard_cannot_grant_other_prefix_or_shell_glob(self):
        self.assertTrue(audit.authorized(audit.TEAM + '.fixture', [audit.TEAM + '.*']))
        for pattern in ['OTHERTEAM1.*', audit.TEAM + '.fixtur?', '*fixture', audit.TEAM + '.*fixture*']:
            self.assertFalse(audit.authorized(audit.TEAM + '.fixture', [pattern]))

    def test_signed_entitlement_drift(self):
        metadata, _, signed, _ = self.fixture()
        for key in ['aps-environment', 'get-task-allow', 'beta-reports-active']:
            profile = self.profile(metadata, signed)
            profile['Entitlements'][key] = 'drift'
            with self.subTest(key=key), self.assertRaises(AssertionError):
                audit.audit_profile(metadata, signed, profile, b'synthetic-certificate')

    def test_normal_release_rejects_shared_fixture_flags_and_roots(self):
        audit.packaging.check_ordinary_shared_isolation({})
        audit.packaging.check_ordinary_shared_isolation(dict(PeerLinkSharedStorage=dict(appGroup='', keychainGroup='')))
        for value in [dict(PeerLinkSharedFixtureMode='YES'),
            dict(PeerLinkSharedStorage=dict(appGroup=audit.APP_GROUP)),
            dict(PeerLinkSharedStorage=dict(keychainGroup=audit.TEAM + audit.KEYCHAIN_SUFFIX))]:
            with self.subTest(value=value), self.assertRaises(AssertionError):
                audit.packaging.check_ordinary_shared_isolation(value)

    def test_fixture_entrypoint_does_not_allow_production_or_other_workload(self):
        entrypoint = b'ios_shared_storage_fixture.dart'
        audit.audit_fixture_snapshot(entrypoint, entrypoint)
        with self.assertRaises(AssertionError):
            audit.audit_fixture_snapshot(b'ios_nse_probe.dart', entrypoint)
        for graph in [b'package:peerlink/main.dart', b'AppCompositionRoot', b'NetworkDependencies',
                      b'CallService', b'BootstrapSignalingService', b'ios_nse_real_workload']:
            with self.subTest(graph=graph), self.assertRaises(AssertionError):
                audit.audit_fixture_snapshot(entrypoint + b'\0' + graph, entrypoint)


if __name__ == '__main__': unittest.main()
