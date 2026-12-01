#!/usr/bin/env python3
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.
# SPDX-License-Identifier: MPL-2.0
"""Read-only target/signing audit. Never contacts the Developer Portal."""
import argparse
import datetime
import fnmatch
import json
import plistlib
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PROJECT = ROOT / 'ios/Runner.xcodeproj/project.pbxproj'


def load_project():
    return json.loads(subprocess.check_output(['plutil', '-convert', 'json', '-o', '-', str(PROJECT)]))


def audit_project(project):
    objects = project['objects']
    targets = {o['name']: o for o in objects.values() if o.get('isa') == 'PBXNativeTarget'}
    runner, extension = targets['Runner'], targets['PeerLinkNotificationService']
    for o in objects.values():
        if o.get('isa') == 'PBXFileReference' and o.get('path', '').endswith('.framework'):
            assert not re.search(r'iPhone(?:OS|Simulator)[^/]*\.sdk/', o['path']), 'Versioned SDK framework path'
            if o.get('name') == 'Foundation.framework':
                assert o['sourceTree'] == 'SDKROOT'
                assert o['path'] == 'System/Library/Frameworks/Foundation.framework'
    dependencies = [objects[d]['target'] for d in runner['dependencies']]
    extension_id = next(k for k, v in objects.items() if v is extension)
    assert extension_id in dependencies
    assert all(objects[d]['name'] != 'PeerLinkNseProbeTests' for d in dependencies)
    embedded = []
    for phase_id in runner['buildPhases']:
        phase = objects[phase_id]
        for file_id in phase.get('files', []):
            reference = objects[objects[file_id]['fileRef']]
            assert not reference.get('path', '').endswith('.xctest'), 'Test artifacts in Runner'
            if phase['isa'] != 'PBXCopyFilesBuildPhase':
                assert not reference.get('path', '').endswith('.appex'), 'Extension outside PlugIns'
            if phase['isa'] == 'PBXCopyFilesBuildPhase' and reference.get('path', '').endswith('.appex'):
                embedded.append(reference['path'])
                assert phase['dstSubfolderSpec'] == '13'
    assert embedded == ['PeerLinkNotificationService.appex']
    configs = {}
    for name in ['Runner', 'PeerLinkNotificationService', 'PeerLinkNseProbeTests']:
        target = targets[name]
        configurations = [objects[c] for c in objects[target['buildConfigurationList']]['buildConfigurations']]
        configs[name] = {c['name']: c for c in configurations}
        assert set(configs[name]) == {'Debug', 'Profile', 'Release'}
    for mode in ['Debug', 'Profile', 'Release']:
        r = configs['Runner'][mode]['buildSettings']
        e = configs['PeerLinkNotificationService'][mode]
        settings = e['buildSettings']
        assert settings['SKIP_INSTALL'] == 'YES'
        assert settings['APPLICATION_EXTENSION_API_ONLY'] == 'YES'
        assert settings['PRODUCT_BUNDLE_IDENTIFIER'] == 'org.simplegear.peerlinkapp.NotificationService'
        assert settings['DEVELOPMENT_TEAM'] == r['DEVELOPMENT_TEAM']
        assert settings['CODE_SIGN_STYLE'] == r['CODE_SIGN_STYLE']
        assert settings['IPHONEOS_DEPLOYMENT_TARGET'] == '15.0'
        assert objects[e['baseConfigurationReference']]['path'] == (
            'Release.xcconfig' if mode == 'Release' else 'Foundation.xcconfig')
        assert settings['LD_RUNPATH_SEARCH_PATHS'] == (
            '@executable_path/../../Frameworks' if mode == 'Release'
            else '@executable_path/Frameworks')
        assert not settings.get('CODE_SIGN_ENTITLEMENTS')
        test_settings = configs['PeerLinkNseProbeTests'][mode]['buildSettings']
        assert '/extension_safe/Flutter.xcframework/' in test_settings['FRAMEWORK_SEARCH_PATHS'][0]
        assert test_settings['NSE_TEST_ENGINE'] == {'Debug': 'ios', 'Profile': 'ios-profile', 'Release': 'ios-release'}[mode]
        assert test_settings['NSE_TEST_SLICE[sdk=iphonesimulator*]'] == 'ios-arm64_x86_64-simulator'
    print('NSE target wiring/configuration/SDKROOT: PASS')


def resolved_settings(configuration, identity=None):
    values = []
    for name in ['Runner', 'PeerLinkNotificationService']:
        command = [
            'xcodebuild', '-project', str(PROJECT.parent), '-target', name,
            '-configuration', configuration, '-sdk', 'iphoneos', '-showBuildSettings', '-json'
        ]
        if identity:
            command.append('CODE_SIGN_IDENTITY=' + identity)
        output = subprocess.check_output(command, stderr=subprocess.DEVNULL)
        values.append(next(v['buildSettings'] for v in json.loads(output) if v['target'] == name))
    return values


def local_profiles():
    profiles = []
    for directory in [Path.home() / 'Library/MobileDevice/Provisioning Profiles',
                      Path.home() / 'Library/Developer/Xcode/UserData/Provisioning Profiles']:
        for path in directory.glob('*.mobileprovision'):
            decoded = subprocess.run(['security', 'cms', '-D', '-i', str(path)], capture_output=True)
            if decoded.returncode == 0:
                profiles.append(plistlib.loads(decoded.stdout))
    return profiles


def audit_signing(configuration, identity=None):
    values = resolved_settings(configuration, identity)
    profiles = local_profiles()
    teams = {v.get('DEVELOPMENT_TEAM', '') for v in values}
    assert len(teams) == 1 and '' not in teams, 'Signing team mismatch'
    assert len({v['CODE_SIGN_STYLE'] for v in values}) == 1, 'Signing style mismatch'
    assert len({v.get('CODE_SIGN_IDENTITY') for v in values}) == 1, 'Signing identity mismatch'
    assert values[1]['APPLICATION_EXTENSION_API_ONLY'] == 'YES'
    assert values[0]['IPHONEOS_DEPLOYMENT_TARGET'] == values[1]['IPHONEOS_DEPLOYMENT_TARGET'] == '15.0'
    now = datetime.datetime.now(datetime.timezone.utc)
    ready = True
    for value in values:
        bundle = value['PRODUCT_BUNDLE_IDENTIFIER']
        team = value['DEVELOPMENT_TEAM']
        development = 'Development' in value.get('CODE_SIGN_IDENTITY', '') or 'Developer' in value.get('CODE_SIGN_IDENTITY', '')
        selected = value.get('PROVISIONING_PROFILE_SPECIFIER', '') or value.get('PROVISIONING_PROFILE', '')
        compatible = []
        for profile in profiles:
            entitlements = profile.get('Entitlements', {})
            expiration = profile.get('ExpirationDate')
            if not expiration or expiration.replace(tzinfo=datetime.timezone.utc) <= now:
                continue
            if team not in profile.get('TeamIdentifier', []):
                continue
            app_id = entitlements.get('application-identifier', '')
            prefix, _, pattern = app_id.partition('.')
            if prefix not in profile.get('ApplicationIdentifierPrefix', []) or not fnmatch.fnmatchcase(bundle, pattern):
                continue
            if bool(entitlements.get('get-task-allow')) != development:
                continue
            if selected and selected not in [profile.get('Name'), profile.get('UUID')]:
                continue
            # Runner entitlements remain intact; profile must authorize them.
            requested_path = value.get('CODE_SIGN_ENTITLEMENTS')
            requested = plistlib.loads((ROOT / 'ios' / requested_path).read_bytes()) if requested_path else {}
            if any(key not in entitlements for key in requested):
                continue
            # Xcode derives aps-environment from the selected profile when
            # processing signing entitlements; source Runner.entitlements is
            # deliberately unchanged. Verify actual signed values separately.
            if 'aps-environment' in requested and entitlements['aps-environment'] not in ['development', 'production']:
                continue
            if entitlements.get('com.apple.security.application-groups') or entitlements.get('keychain-access-groups'):
                # Default application Keychain group is provisioning metadata,
                # not an explicitly requested shared group. No sharing requested.
                if entitlements.get('com.apple.security.application-groups'):
                    continue
            compatible.append(profile)
        expected = 'development' if development else 'distribution'
        print(f"{value['TARGET_NAME']}: bundle={bundle} team={team} style={value['CODE_SIGN_STYLE']} identity={value.get('CODE_SIGN_IDENTITY', '')}")
        print(f"  expected profile: {expected}, App ID={bundle}; explicit selector={'set (redacted)' if selected else 'automatic/unset'}; compatible local profiles={len(compatible)}")
        ready = ready and bool(compatible)
    print('Signing configuration mismatch: none')
    print('Local provisioning: ' + ('CANDIDATES FOUND (signed build still required)' if ready else 'PENDING: missing compatible unexpired profile for one or both targets'))
    return ready


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--project-only', action='store_true')
    parser.add_argument('--configuration', choices=['Debug', 'Profile', 'Release'], default='Release')
    parser.add_argument('--identity', choices=['Apple Development', 'Apple Distribution'], help='Read-only build-setting override')
    args = parser.parse_args()
    audit_project(load_project())
    if not args.project_only:
        audit_signing(args.configuration, args.identity)
