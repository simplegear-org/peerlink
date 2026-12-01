#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Strict isolated-fixture audit. No provisioning updates or Developer Portal calls."""
import argparse
import datetime
import hashlib
import json
import plistlib
import re
import subprocess
import tempfile
from pathlib import Path

import check_ios_nse_packaging as packaging

APP_GROUP = 'group.org.simplegear.peerlinkapp.shared-fixture'
KEYCHAIN_SUFFIX = '.org.simplegear.peerlinkapp.shared-fixture'
TEAM = '36WZ459LJ7'
BUNDLE_IDS = ['org.simplegear.peerlinkapp', 'org.simplegear.peerlinkapp.NotificationService']
PROFILE_NAMES = dict(zip(BUNDLE_IDS, ['PeerLink Shared Fixture Runner AdHoc', 'PeerLink Shared Fixture NSE AdHoc']))


def authorized(value, patterns):
    """Apple entitlement wildcard: an optional terminal *, never shell globbing."""
    return any(isinstance(pattern, str) and (value == pattern or
        (pattern.endswith('*') and '*' not in pattern[:-1] and value.startswith(pattern[:-1])))
        for pattern in patterns)


def profile_requirements(profile, bundle_id, team, now=None):
    """Return only sanitized reason codes, never profile/device/secret contents."""
    now = now or datetime.datetime.now(datetime.timezone.utc)
    entitlements = profile.get('Entitlements', {})
    failures = []
    if profile.get('Name') != PROFILE_NAMES[bundle_id]:
        failures.append('fixture-profile-selector')
    if not profile.get('ProvisionedDevices') or profile.get('ProvisionsAllDevices', False):
        failures.append('non-adhoc-profile')
    expiry = profile.get('ExpirationDate')
    if not isinstance(expiry, datetime.datetime) or expiry.replace(tzinfo=datetime.timezone.utc) <= now:
        failures.append('expired')
    if team not in profile.get('TeamIdentifier', []):
        failures.append('team')
    if team not in profile.get('ApplicationIdentifierPrefix', []) or not authorized(
            team + '.' + bundle_id, [entitlements.get('application-identifier', '')]):
        failures.append('app-id')
    if APP_GROUP not in entitlements.get('com.apple.security.application-groups', []):
        failures.append('app-group')
    required = [team + KEYCHAIN_SUFFIX]
    if bundle_id == BUNDLE_IDS[0]:
        required.append(team + '.' + bundle_id)
    if not all(authorized(group, entitlements.get('keychain-access-groups', [])) for group in required):
        failures.append('keychain-group')
    if entitlements.get('get-task-allow', False):
        failures.append('development-profile')
    if bundle_id == BUNDLE_IDS[0] and entitlements.get('aps-environment') != 'production':
        failures.append('push-environment')
    return failures


def audit_profile(info, signed, profile, certificate, now=None):
    team = signed['com.apple.developer.team-identifier']
    failures = profile_requirements(profile, info['CFBundleIdentifier'], team, now)
    assert not failures, 'Embedded provisioning incompatible: ' + ','.join(failures)
    allowed = profile['Entitlements']
    for key in ['aps-environment', 'get-task-allow', 'beta-reports-active']:
        assert signed.get(key) == allowed.get(key), 'Profile entitlement drift: ' + key
    assert certificate in profile.get('DeveloperCertificates', []), 'Signing certificate absent from profile'
    assert all(authorized(group, allowed.get('keychain-access-groups', []))
               for group in signed['keychain-access-groups']), 'Profile Keychain access mismatch'


def audit_pair(runner_info, extension_info, runner_entitlements, extension_entitlements):
    configs = [value.get('PeerLinkSharedStorage') for value in [runner_info, extension_info]]
    assert isinstance(configs[0], dict) and configs[0] == configs[1], 'Shared configuration mismatch'
    app_group = configs[0].get('appGroup')
    keychain = configs[0].get('keychainGroup')
    assert app_group == APP_GROUP, 'Not the isolated fixture group'
    assert isinstance(keychain, str) and re.fullmatch(r'[A-Z0-9]{10}\.org\.simplegear\.peerlinkapp\.shared-fixture', keychain), 'Invalid shared Keychain group'
    prefix = keychain[:10]
    assert prefix == TEAM, 'Unexpected signing team'
    expected_ids = BUNDLE_IDS
    for info, entitlements, bundle_id in zip([runner_info, extension_info],
        [runner_entitlements, extension_entitlements], expected_ids):
        assert info.get('CFBundleIdentifier') == bundle_id, 'Wrong bundle'
        assert info.get('PeerLinkSharedFixtureMode') == 'YES', 'Fixture mode missing'
        assert entitlements.get('com.apple.developer.team-identifier') == prefix, 'Signing prefix mismatch'
        assert entitlements.get('application-identifier') == prefix + '.' + bundle_id, 'Signed app ID mismatch'
        assert entitlements.get('com.apple.security.application-groups') == [app_group], 'App Group entitlement mismatch'
        groups = entitlements.get('keychain-access-groups', [])
        assert keychain in groups and len(groups) == len(set(groups)), 'Shared Keychain entitlement missing'
        assert set(groups) <= {keychain, prefix + '.' + bundle_id}, 'Unexpected Keychain access'
        assert set(entitlements) <= {'application-identifier', 'com.apple.developer.team-identifier',
            'com.apple.security.application-groups', 'keychain-access-groups', 'aps-environment',
            'get-task-allow', 'beta-reports-active'}, 'Unexpected signed entitlement'
        assert not entitlements.get('get-task-allow', False), 'Debug entitlement in Release fixture'
    assert prefix + '.' + expected_ids[0] in runner_entitlements['keychain-access-groups'], 'Private fixture promotion group missing'
    assert runner_info.get('CFBundleVersion') == extension_info.get('CFBundleVersion'), 'Build version mismatch'
    assert runner_entitlements.get('aps-environment') == 'production', 'Runner push environment drift'
    assert 'aps-environment' not in extension_entitlements, 'Unexpected NSE push entitlement'


def signed_entitlements(bundle):
    subprocess.run(['codesign', '--verify', '--strict', str(bundle)], check=True, capture_output=True)
    details = subprocess.run(['codesign', '-d', '-v', str(bundle)], check=True, capture_output=True).stderr
    assert b'Signature=adhoc' not in details, 'Ad-hoc signature'
    result = subprocess.run(['codesign', '-d', '--entitlements', ':-', str(bundle)], check=True, capture_output=True)
    return plistlib.loads(result.stdout) if result.stdout.strip() else {}


def signing_certificate(bundle):
    with tempfile.TemporaryDirectory() as temporary:
        prefix = str(Path(temporary) / 'certificate')
        subprocess.run(['codesign', '-d', '--extract-certificates=' + prefix, str(bundle)],
                       check=True, capture_output=True)
        return Path(prefix + '0').read_bytes()


def audit_fixture_snapshot(snapshot, entrypoint):
    assert entrypoint in snapshot, 'Isolated Dart entrypoint missing'
    for forbidden in [b'package:peerlink/main.dart', b'AppCompositionRoot', b'NetworkDependencies',
                      b'CallService', b'BootstrapSignalingService', b'ios_nse_real_workload']:
        assert forbidden not in snapshot, 'Production graph in signed fixture'


def audit_local_profiles():
    """No Portal calls, profile UUIDs are represented by short hashes only."""
    paths = set()
    for directory in ['Library/MobileDevice/Provisioning Profiles',
                      'Library/Developer/Xcode/UserData/Provisioning Profiles']:
        paths.update((Path.home() / directory).glob('*.mobileprovision'))
    candidates = {bundle: 0 for bundle in BUNDLE_IDS}
    for path in sorted(paths):
        decoded = subprocess.run(['security', 'cms', '-D', '-i', str(path)], capture_output=True)
        assert decoded.returncode == 0, 'Local profile decode failed; check macOS security access'
        profile = plistlib.loads(decoded.stdout)
        app_id = profile.get('Entitlements', {}).get('application-identifier', '')
        for bundle in BUNDLE_IDS:
            if app_id != TEAM + '.' + bundle:
                continue
            failures = profile_requirements(profile, bundle, TEAM)
            candidates[bundle] += not failures
            print(json.dumps(dict(bundle=bundle,
                profile=hashlib.sha256(profile.get('UUID', '').encode()).hexdigest()[:12],
                app_group=APP_GROUP in profile.get('Entitlements', {}).get('com.apple.security.application-groups', []),
                failures=failures), sort_keys=True))
    print(json.dumps(dict(local_release_candidates=candidates), sort_keys=True))
    return all(candidates.values())


def audit_bundle(runner):
    extension = packaging.check_runner_metadata(runner)
    bundles = [runner, extension]
    infos = [packaging.info(bundle) for bundle in bundles]
    signed = [signed_entitlements(bundle) for bundle in bundles]
    audit_pair(*infos, *signed)
    # Reuse extension-safe engine, SQLCipher, AOT, native asset and runpath checks.
    packaging.check(extension, 'release', 'iphoneos', allow_acceptance_diagnostics=True)
    certificates = []
    frameworks = sorted(runner.rglob('*.framework'))
    assert frameworks, 'Missing Flutter frameworks'
    for bundle in [*bundles, *frameworks]:
        values = signed_entitlements(bundle)
        if bundle in frameworks:
            assert not values, 'Framework entitlement drift'
        certificates.append(signing_certificate(bundle))
    assert all(value == certificates[0] for value in certificates), 'Signing identity mismatch'
    for bundle, metadata, values in zip(bundles, infos, signed):
        profile_path = bundle / 'embedded.mobileprovision'
        assert profile_path.is_file(), 'Missing embedded provisioning'
        decoded = subprocess.run(['security', 'cms', '-D', '-i', str(profile_path)],
                                 check=True, capture_output=True)
        audit_profile(metadata, values, plistlib.loads(decoded.stdout), certificates[0])
    for bundle, entrypoint in [(runner, b'ios_shared_storage_fixture.dart'),
                               (extension, b'ios_shared_storage_probe.dart')]:
        snapshot = packaging.snapshot_for(bundle).read_bytes()
        audit_fixture_snapshot(snapshot, entrypoint)
    assert not list(runner.rglob('fixture.json')), 'File-backed fixture secrets'


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('runner', type=Path, nargs='?')
    parser.add_argument('--profiles', action='store_true', help='Sanitized read-only local Release capability audit')
    args = parser.parse_args()
    if args.profiles:
        ready = audit_local_profiles()
        print('Local isolated provisioning: ' + ('CANDIDATES FOUND; signed build required' if ready else 'BLOCKED'))
        if not ready:
            raise SystemExit(1)
    if args.runner is None:
        if not args.profiles:
            parser.error('runner or --profiles is required')
        return
    audit_bundle(args.runner)
    print('Signed isolated App Group/Keychain configuration: PASS (not device acceptance/production GO)')


if __name__ == '__main__':
    main()
