# SPDX-License-Identifier: MPL-2.0
import copy
import datetime
import plistlib
import sys
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / 'tool'))
import check_ios_production_shared_storage as production
import check_ios_shared_storage as shared


class ProductionSharedPackaging(unittest.TestCase):
    def test_production_catchup_requires_explicit_exclusive_audit(self):
        check = production.packaging.check_production_catchup_mode
        for value in ['', 'NO', '$(NSE_PRODUCTION_CATCHUP)']:
            check(dict(PeerLinkProductionCatchupMode=value))
        metadata = dict(PeerLinkProductionCatchupMode='YES')
        with self.assertRaises(AssertionError): check(metadata)
        check(metadata, True)
        for conflict in [dict(PeerLinkProductionAdmissionMode='YES'),
                         dict(PeerLinkProductionAdmissionExpiryMode='YES'),
                         dict(PeerLinkSharedFixtureMode='YES')]:
            with self.assertRaises(AssertionError): check({**metadata, **conflict}, True)
        with self.assertRaises(AssertionError): check({}, True)

    def test_admission_mode_is_explicit_and_config_is_not_relay(self):
        for value in ['', 'NO', '$(NSE_PRODUCTION_ADMISSION)']:
            production.packaging.check_production_admission_mode(dict(PeerLinkProductionAdmissionMode=value))
        with self.assertRaises(AssertionError):
            production.packaging.check_production_admission_mode(dict(PeerLinkProductionAdmissionMode='YES'))
        production.packaging.check_production_admission_mode(dict(PeerLinkProductionAdmissionMode='YES'), True)
        expiry = dict(PeerLinkProductionAdmissionMode='YES', PeerLinkProductionAdmissionExpiryMode='YES')
        with self.assertRaises(AssertionError):
            production.packaging.check_production_admission_mode(expiry, True)
        production.packaging.check_production_admission_mode(expiry, True, True)
        with self.assertRaises(AssertionError):
            production.packaging.check_production_admission_mode(expiry, False, True)
        with self.assertRaises(AssertionError):
            production.packaging.check_production_admission_mode({}, True)
        source = (ROOT/'ios/ProductionNseAdmission.xcconfig').read_text()
        active = '\n'.join(x for x in source.splitlines() if not x.startswith('//'))
        self.assertIn('#include "ProductionSharedStorage.xcconfig"', active)
        self.assertIn('NSE_PRODUCTION_ADMISSION = YES', active)
        self.assertNotIn('PEERLINK_NSE_RELAY_CATCHUP', active)

    def test_build_gate_rejects_mismatch_and_fixture_before_flutter(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            engine = base/'bin/cache/artifacts/engine/ios-release/extension_safe/Flutter.xcframework/ios-arm64/Flutter.framework'
            engine.mkdir(parents=True)
            capture = base/'args'
            flutter = base/'bin/flutter'
            flutter.write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "$CAPTURE"\nexit 9\n')
            flutter.chmod(0o755)
            env = dict(os.environ, SRCROOT=str(ROOT/'ios'), CONFIGURATION='Release',
                PLATFORM_NAME='iphoneos', FLUTTER_ROOT=str(base), DERIVED_FILE_DIR=str(base/'derived'),
                ARCHS='arm64', SDKROOT='synthetic', CAPTURE=str(capture))
            for settings in [dict(NSE_PRODUCTION_ADMISSION='YES'),
                dict(NSE_PRODUCTION_ADMISSION='YES', NSE_SHARED_STORAGE_FIXTURE='YES'),
                dict(NSE_PRODUCTION_ADMISSION_EXPIRY='YES'),
                dict(NSE_PRODUCTION_ADMISSION='YES', NSE_PRODUCTION_ADMISSION_EXPIRY='YES',
                    SWIFT_ACTIVE_COMPILATION_CONDITIONS='PEERLINK_PRODUCTION_SHARED_STORAGE PEERLINK_NSE_PRODUCTION_ADMISSION'),
                dict(NSE_PRODUCTION_ADMISSION='YES',
                    SWIFT_ACTIVE_COMPILATION_CONDITIONS='PEERLINK_PRODUCTION_SHARED_STORAGE PEERLINK_NSE_PRODUCTION_ADMISSION PEERLINK_NSE_ACCEPTANCE_EXPIRY'),
                dict(NSE_PRODUCTION_CATCHUP='YES'),
                dict(NSE_PRODUCTION_CATCHUP='YES', NSE_PRODUCTION_ADMISSION='YES'),
                dict(NSE_PRODUCTION_CATCHUP='YES', NSE_SHARED_STORAGE_FIXTURE='YES'),
                dict(NSE_PRODUCTION_CATCHUP='YES',
                    SWIFT_ACTIVE_COMPILATION_CONDITIONS='PEERLINK_PRODUCTION_SHARED_STORAGE PEERLINK_NSE_PRODUCTION_CATCHUP PEERLINK_NSE_ACCEPTANCE_EXPIRY'),
                dict(SWIFT_ACTIVE_COMPILATION_CONDITIONS='PEERLINK_NSE_PRODUCTION_CATCHUP'),
                dict(SWIFT_ACTIVE_COMPILATION_CONDITIONS='PEERLINK_NSE_PRODUCTION_ADMISSION')]:
                result = subprocess.run(['bash',str(ROOT/'tool/build_ios_nse_probe.sh'),'build'],
                    env={**env, **settings}, capture_output=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(capture.exists())
            result = subprocess.run(['bash',str(ROOT/'tool/build_ios_nse_probe.sh'),'build'],
                env={**env, 'NSE_PRODUCTION_ADMISSION':'YES',
                     'SWIFT_ACTIVE_COMPILATION_CONDITIONS':'PEERLINK_PRODUCTION_SHARED_STORAGE PEERLINK_NSE_PRODUCTION_ADMISSION'},
                capture_output=True)
            self.assertEqual(result.returncode, 9)
            self.assertIn('-dTargetFile=lib/app/background/ios_nse_production_admission.dart', capture.read_text())
            result = subprocess.run(['bash',str(ROOT/'tool/build_ios_nse_probe.sh'),'build'],
                env={**env, 'NSE_PRODUCTION_CATCHUP':'YES',
                     'SWIFT_ACTIVE_COMPILATION_CONDITIONS':'PEERLINK_PRODUCTION_SHARED_STORAGE PEERLINK_NSE_PRODUCTION_CATCHUP'},
                capture_output=True)
            self.assertEqual(result.returncode, 9)
            self.assertIn('-dTargetFile=lib/app/background/ios_nse_production_catchup.dart', capture.read_text())

    def profile(self, bundle):
        return dict(TeamIdentifier=[shared.TEAM], ProvisionedDevices=['synthetic'],
            ExpirationDate=datetime.datetime(2099, 1, 1),
            Entitlements={'application-identifier': shared.TEAM + '.' + bundle,
                'com.apple.security.application-groups': [production.APP_GROUP],
                'keychain-access-groups': [shared.TEAM + '.*'],
                'aps-environment': 'production',
                'com.apple.developer.associated-domains': ['applinks:*'],
                'com.apple.developer.usernotifications.communication': True})

    def test_real_capabilities_independent_of_profile_name(self):
        for bundle in shared.BUNDLE_IDS:
            self.assertEqual(production.requirements(self.profile(bundle), bundle), [])

    def test_appstore_and_adhoc_profiles_cannot_substitute_each_other(self):
        for bundle in shared.BUNDLE_IDS:
            adhoc = self.profile(bundle)
            store = self.profile(bundle)
            store.pop('ProvisionedDevices')
            store['Entitlements']['beta-reports-active'] = True
            self.assertEqual(production.requirements(store, bundle, distribution='app-store'), [])
            self.assertIn('non-adhoc-profile', production.requirements(store, bundle))
            self.assertIn('non-appstore-profile',
                          production.requirements(adhoc, bundle, distribution='app-store'))
            store['ProvisionsAllDevices'] = True
            self.assertIn('non-appstore-profile',
                          production.requirements(store, bundle, distribution='app-store'))

    def test_fixture_group_is_not_production(self):
        bundle = shared.BUNDLE_IDS[0]
        profile = self.profile(bundle)
        profile['Entitlements']['com.apple.security.application-groups'] = [shared.APP_GROUP]
        self.assertIn('production-app-group', production.requirements(profile, bundle))

    def test_missing_shared_keychain(self):
        bundle = shared.BUNDLE_IDS[1]
        profile = self.profile(bundle)
        profile['Entitlements']['keychain-access-groups'] = [shared.TEAM + '.' + bundle]
        self.assertIn('shared-keychain', production.requirements(profile, bundle))

    def test_wrong_bundle_team_expiry_and_development(self):
        bundle = shared.BUNDLE_IDS[0]
        profile = self.profile(bundle)
        profile.update(TeamIdentifier=['OTHER'], ExpirationDate=datetime.datetime(2000, 1, 1))
        profile['Entitlements'].update({'application-identifier': 'wrong', 'get-task-allow': True})
        self.assertTrue({'team', 'app-id', 'expired', 'development-profile'} <= set(production.requirements(profile, bundle)))

    def test_runner_preserves_old_default_keychain_order(self):
        values = plistlib.loads((ROOT / 'ios/Runner/ProductionSharedStorage.entitlements').read_bytes())
        self.assertEqual(values['keychain-access-groups'], [
            '$(AppIdentifierPrefix)org.simplegear.peerlinkapp'])

    def test_nse_has_only_shared_keychain_and_no_aps(self):
        values = plistlib.loads((ROOT / 'ios/PeerLinkNotificationService/ProductionSharedStorage.entitlements').read_bytes())
        self.assertEqual(values['keychain-access-groups'], ['$(AppIdentifierPrefix)org.simplegear.peerlinkapp'])
        self.assertNotIn('aps-environment', values)

    def test_config_cannot_enable_catchup_or_fixture(self):
        lines = (ROOT / 'ios/ProductionSharedStorage.xcconfig').read_text().splitlines()
        active = '\n'.join(line for line in lines if not line.startswith('//'))
        self.assertNotIn('PEERLINK_NSE_RELAY_CATCHUP', active)
        self.assertNotIn('PEERLINK_SHARED_STORAGE_FOUNDATION', active)
        self.assertIn('NSE_SHARED_STORAGE_FIXTURE =', active)
        self.assertNotIn('NSE_SHARED_STORAGE_FIXTURE = YES', active)
        self.assertIn('#include "ProductionStorageRuntime.xcconfig"', active)
        self.assertIn('group.org.simplegear.peerlinkapp\n',
                      (ROOT / 'ios/ProductionStorageRuntime.xcconfig').read_text())

    def test_effective_entitlements_reject_wrong_default_and_fixture(self):
        infos, signed = [], []
        for index, bundle in enumerate(shared.BUNDLE_IDS):
            infos.append(dict(CFBundleIdentifier=bundle, PeerLinkSharedFixtureMode='NO',
                PeerLinkSharedStorage=dict(appGroup=production.APP_GROUP, keychainGroup=production.KEYCHAIN)))
            signed.append({'application-identifier': shared.TEAM + '.' + bundle,
                'com.apple.developer.team-identifier': shared.TEAM,
                'com.apple.security.application-groups': [production.APP_GROUP],
                'keychain-access-groups': [production.KEYCHAIN]})
        signed[0]['aps-environment'] = 'production'
        production.audit_pair(infos, signed)
        for metadata in infos:
            metadata['PeerLinkSimulatorStorageTest'] = 'YES'
            with self.assertRaises(AssertionError): production.audit_pair(infos, signed)
            del metadata['PeerLinkSimulatorStorageTest']
        wrong = copy.deepcopy(signed)
        wrong[0]['keychain-access-groups'].insert(0, shared.TEAM + '.unexpected')
        with self.assertRaises(AssertionError): production.audit_pair(infos, wrong)
        infos[0]['PeerLinkSharedFixtureMode'] = 'YES'
        with self.assertRaises(AssertionError): production.audit_pair(infos, signed)


if __name__ == '__main__': unittest.main()
