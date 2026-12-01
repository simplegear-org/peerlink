#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Read-only Stage 1 provisioning/effective-entitlements audit. Never installs."""
import argparse
import datetime
import json
import plistlib
import subprocess
from pathlib import Path
import check_ios_nse_packaging as packaging
import check_ios_shared_storage as shared
from ios_nse_framework_layout import check_structure

APP_GROUP = 'group.org.simplegear.peerlinkapp'
KEYCHAIN = shared.TEAM + '.org.simplegear.peerlinkapp'
def requirements(profile, bundle, now=None, distribution='ad-hoc'):
    now = now or datetime.datetime.now(datetime.timezone.utc)
    allowed = profile.get('Entitlements', {})
    failures = []
    if APP_GROUP not in allowed.get('com.apple.security.application-groups', []):
        failures.append('production-app-group')
    if not shared.authorized(KEYCHAIN, allowed.get('keychain-access-groups', [])):
        failures.append('shared-keychain')
    if shared.TEAM not in profile.get('TeamIdentifier', []):
        failures.append('team')
    if allowed.get('application-identifier') != shared.TEAM + '.' + bundle:
        failures.append('app-id')
    expiry = profile.get('ExpirationDate')
    if not isinstance(expiry, datetime.datetime) or expiry.replace(tzinfo=datetime.timezone.utc) <= now:
        failures.append('expired')
    if allowed.get('get-task-allow', False):
        failures.append('development-profile')
    if distribution == 'ad-hoc':
        if not profile.get('ProvisionedDevices') or profile.get('ProvisionsAllDevices', False):
            failures.append('non-adhoc-profile')
    elif distribution == 'app-store':
        if profile.get('ProvisionedDevices') or profile.get('ProvisionsAllDevices', False):
            failures.append('non-appstore-profile')
    else:
        failures.append('invalid-distribution')
    if bundle == shared.BUNDLE_IDS[0]:
        if allowed.get('aps-environment') != 'production':
            failures.append('push-environment')
        if not shared.authorized(shared.TEAM + '.' + bundle, allowed.get('keychain-access-groups', [])):
            failures.append('private-keychain')
        if not allowed.get('com.apple.developer.usernotifications.communication', False):
            failures.append('communication')
        if not shared.authorized('applinks:simplegear.org', allowed.get('com.apple.developer.associated-domains', [])):
            failures.append('associated-domains')
    return failures


def local_profiles(distribution='ad-hoc'):
    candidates = {bundle: 0 for bundle in shared.BUNDLE_IDS}
    for directory in ['Library/MobileDevice/Provisioning Profiles',
                      'Library/Developer/Xcode/UserData/Provisioning Profiles']:
        for path in sorted((Path.home() / directory).glob('*.mobileprovision')):
            decoded = subprocess.run(['security', 'cms', '-D', '-i', str(path)], capture_output=True)
            assert decoded.returncode == 0, 'Profile decode unavailable'
            profile = plistlib.loads(decoded.stdout)
            app_id = profile.get('Entitlements', {}).get('application-identifier', '')
            for bundle in shared.BUNDLE_IDS:
                if app_id == shared.TEAM + '.' + bundle:
                    reasons = requirements(profile, bundle, distribution=distribution)
                    candidates[bundle] += not reasons
                    print(json.dumps(dict(bundle=bundle, failures=reasons), sort_keys=True))
                    if not reasons:
                        print(json.dumps(dict(compatible_selector=profile.get('Name'), bundle=bundle), sort_keys=True))
    print(json.dumps(dict(production_shared_candidates=candidates), sort_keys=True))
    return all(candidates.values())


def audit_pair(infos, signed):
    for info, values, bundle in zip(infos, signed, shared.BUNDLE_IDS):
        packaging.check_no_simulator_storage_test(info)
        assert info['CFBundleIdentifier'] == bundle, 'Bundle ID'
        assert info.get('PeerLinkSharedFixtureMode', '') in ['', 'NO'], 'Fixture flag'
        assert info['PeerLinkSharedStorage'] == dict(appGroup=APP_GROUP, keychainGroup=KEYCHAIN), 'Production configuration'
        assert values.get('application-identifier') == shared.TEAM + '.' + bundle, 'Signed App ID'
        assert values.get('com.apple.developer.team-identifier') == shared.TEAM, 'Signed team'
        assert values.get('com.apple.security.application-groups') == [APP_GROUP], 'Effective App Group'
        expected = [KEYCHAIN]
        assert values.get('keychain-access-groups') == expected, 'Effective Keychain/default group'
        assert not values.get('get-task-allow', False), 'Debug entitlement'
    assert signed[0].get('aps-environment') == 'production', 'Runner APS'
    assert 'aps-environment' not in signed[1], 'NSE APS'


def audit_runtime(runner, allow_admission=False, allow_admission_expiry=False, allow_catchup=False):
    check_structure(runner)
    extension = packaging.check_runner_metadata(runner)
    packaging.check_executable(runner)
    bundles = [runner, extension]
    infos = [packaging.info(item) for item in bundles]
    packaging.check_production_admission_mode(infos[1], allow_admission, allow_admission_expiry)
    packaging.check_production_catchup_mode(infos[1], allow_catchup)
    assert not allow_catchup or not (allow_admission or allow_admission_expiry), 'Conflicting production modes'
    assert not list(runner.rglob('fixture.json')), 'File-backed fixture resources'
    for item, info in zip(bundles, infos):
        assert info['PeerLinkSharedStorage'] == dict(appGroup=APP_GROUP, keychainGroup=KEYCHAIN), 'Production runtime configuration'
        expiry = item == extension and allow_admission_expiry
        packaging.check_acceptance_mode(item / info['CFBundleExecutable'], expiry)
        packaging.check_acceptance_symbols(item / info['CFBundleExecutable'], expiry)
        assert not (item / 'NseFixture').exists(), 'Fixture resources'
        snapshot = packaging.snapshot_for(item).read_bytes()
        if item == runner:
            assert b'ios_nse_production_admission.dart' not in snapshot, 'NSE admission in Runner AOT'
            assert b'ios_nse_production_catchup.dart' not in snapshot, 'NSE catch-up in Runner AOT'
            assert b'ios_nse_relay_catchup_composition.dart' not in snapshot, 'Relay NSE in Runner AOT'
        else:
            assert (b'ios_nse_production_admission.dart' in snapshot) == allow_admission, 'Admission AOT mismatch'
            assert (b'ios_nse_production_catchup.dart' in snapshot) == allow_catchup, 'Catch-up AOT mismatch'
            assert (b'ios_nse_production_catchup_composition.dart' in snapshot) == allow_catchup, 'Catch-up composition mismatch'
            assert (b'ios_nse_relay_catchup_composition.dart' in snapshot) == allow_catchup, 'Relay composition mismatch'
            assert (b'ios_nse_admission_composition.dart' in snapshot) == (allow_admission or allow_catchup), 'Admission Dart gate mismatch'
            assert (b'nse_production_catchup passed=' in (item / info['CFBundleExecutable']).read_bytes()) == allow_catchup, 'Catch-up native mode mismatch'
            marker = b'nse_production_admission passed='
            assert (marker in (item / info['CFBundleExecutable']).read_bytes()) == allow_admission, 'Admission native mode mismatch'
            assert (b'nse_acceptance_hold seconds=60' in (item / info['CFBundleExecutable']).read_bytes()) == allow_admission_expiry, 'Admission expiry native mode mismatch'
        for forbidden in [b'ios_shared_storage_fixture.dart', b'ios_shared_storage_probe.dart',
                          b'fixtures/tangash_analyze', b'Synthetic storage check',
                          b'ios_nse_real_workload']:
            assert forbidden not in snapshot, 'Fixture/catch-up AOT'
    packaging.check(extension, 'release', 'iphoneos', allow_acceptance_diagnostics=True,
                    allow_production_admission=allow_admission,
                    allow_production_admission_expiry=allow_admission_expiry,
                    allow_production_catchup=allow_catchup)
    return bundles, infos


def audit_bundle(runner, allow_admission=False, allow_admission_expiry=False, allow_catchup=False,
                 distribution='ad-hoc'):
    bundles, infos = audit_runtime(runner, allow_admission, allow_admission_expiry, allow_catchup)
    signed = [shared.signed_entitlements(item) for item in bundles]
    audit_pair(infos, signed)
    for framework in runner.rglob('*.framework'):
        assert not shared.signed_entitlements(framework), 'Framework entitlement drift'
    certificates = [shared.signing_certificate(item) for item in [*bundles, *runner.rglob('*.framework')]]
    assert len(set(certificates)) == 1, 'Signing identity mismatch'
    for item, info, values in zip(bundles, infos, signed):
        profile = plistlib.loads(subprocess.check_output(['security', 'cms', '-D', '-i', str(item / 'embedded.mobileprovision')]))
        assert not requirements(profile, info['CFBundleIdentifier'], distribution=distribution), 'Provisioning capabilities blocked'
        packaging.check_profile_app_id(info, profile, values)
        assert certificates[0] in profile.get('DeveloperCertificates', []), 'Certificate membership'
        for key, value in values.items():
            permitted = profile['Entitlements'].get(key)
            if isinstance(value, list):
                assert all(shared.authorized(entry, permitted or []) for entry in value), 'Unauthorized array entitlement'
            else:
                assert value == permitted, 'Unauthorized entitlement'
    print('Signed production packaging PASS; device acceptance is a separate gate')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--profiles', action='store_true')
    parser.add_argument('--unsigned-runtime', action='store_true',
                        help='Build-only runtime audit; does not verify signing or authorize publication')
    parser.add_argument('--distribution', choices=['ad-hoc', 'app-store'], default='ad-hoc')
    parser.add_argument('--allow-admission-only', action='store_true', help='Explicit Stage 3 production admission without Relay')
    parser.add_argument('--allow-admission-expiry', action='store_true', help='Explicit OS-expiry hold after admission; never ordinary')
    parser.add_argument('--allow-catchup', action='store_true', help='Explicit Stage 4 bounded text candidate; never ordinary')
    parser.add_argument('runner', type=Path, nargs='?')
    args = parser.parse_args()
    if args.profiles and not local_profiles(args.distribution):
        print('BLOCKED: production shared provisioning; no signing/Portal changes performed')
        raise SystemExit(1)
    if args.runner:
        if args.unsigned_runtime:
            audit_runtime(args.runner, args.allow_admission_only, args.allow_admission_expiry,
                          args.allow_catchup)
            print('Unsigned runtime packaging PASS; signing and device acceptance UNVERIFIED')
        else:
            audit_bundle(args.runner, allow_admission=args.allow_admission_only,
                         allow_admission_expiry=args.allow_admission_expiry,
                         allow_catchup=args.allow_catchup, distribution=args.distribution)
    if not args.profiles and not args.runner:
        parser.error('--profiles or signed Runner.app required')


if __name__ == '__main__':
    main()
