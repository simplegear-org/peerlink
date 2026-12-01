#!/usr/bin/env python3
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.
# SPDX-License-Identifier: MPL-2.0
"""Audit a built NSE, not Runner's foreground assets. No execution claim."""
import argparse
import datetime
import hashlib
import fnmatch
import json
import plistlib
import re
import subprocess
import tempfile
import os
from pathlib import Path
from ios_nse_framework_layout import NAMES, frameworks_for, snapshot_for


def info(bundle):
    return plistlib.loads((bundle / 'Info.plist').read_bytes())


def check_executable(bundle):
    """Reject missing, escaped and non-executable bundle entrypoints before tools."""
    name = info(bundle).get('CFBundleExecutable')
    assert isinstance(name, str) and name and Path(name).name == name and name not in {'.', '..'}, 'Invalid bundle executable name'
    binary = bundle / name
    assert not binary.is_symlink() and binary.is_file(), 'Missing or linked bundle executable'
    assert os.access(binary, os.X_OK), 'Bundle executable has no execute permission'
    return binary


def signature(bundle):
    details = subprocess.run(['codesign', '-d', '-v', str(bundle)], capture_output=True, text=True)
    if details.returncode or 'Signature=adhoc' in details.stderr:
        assert details.returncode == 0 or 'code object is not signed at all' in details.stderr, 'Unreadable signature'
        return None
    subprocess.run(['codesign', '--verify', '--strict', str(bundle)], check=True, capture_output=True)
    entitlements = subprocess.run(['codesign', '-d', '--entitlements', ':-', str(bundle)],
                                 check=True, capture_output=True).stdout
    values = plistlib.loads(entitlements) if entitlements.strip() else {}
    assert not values.get('com.apple.security.application-groups'), 'Unexpected App Group entitlement'
    assert not values.get('keychain-access-groups'), 'Unexpected Keychain sharing entitlement'
    team = next((line.split('=', 1)[1] for line in details.stderr.splitlines() if line.startswith('TeamIdentifier=')), None)
    assert team and team != 'not set', 'Missing signature team'
    return team, values


def check_acceptance_mode(binary, allow_acceptance_diagnostics=False):
    assert allow_acceptance_diagnostics or b'nse_acceptance_' not in binary.read_bytes(), \
        'Acceptance diagnostics in ordinary artifact; restore a default build'
    assert allow_acceptance_diagnostics or b'nse_catchup reason=' not in binary.read_bytes(), \
        'Relay catch-up fixture in ordinary artifact'


def check_acceptance_symbols(binary, allow_acceptance_diagnostics=False):
    """Independent of log strings: reject diagnostic-only compiled members."""
    if allow_acceptance_diagnostics:
        return
    symbols = subprocess.check_output(['xcrun', 'nm', '-j', str(binary)])
    demangled = subprocess.check_output(['xcrun', 'swift-demangle'], input=symbols).decode()
    for line in demangled.splitlines():
        diagnostic = ('NotificationService.recordMemory(' in line
                      or 'FlutterNotificationProbeRuntime.recordAcceptance(' in line
                      or 'FlutterNotificationProbeRuntime.acceptanceRequest' in line
                      or 'FlutterNotificationProbeRuntime.delayedResult' in line
                      or 'NseOperatorTokenArtifact.write(' in line
                      or ('Runner.AppDelegate.application(' in line
                          and 'didRegisterForRemoteNotificationsWithDeviceToken:' in line))
        assert not diagnostic, 'Acceptance diagnostics symbols in ordinary artifact'


def check_runner_metadata(runner):
    """Validate install-time identity/layout before inspecting native tools."""
    bundle = runner / 'PlugIns/PeerLinkNotificationService.appex'
    assert bundle.is_dir(), 'Runner does not embed NSE in PlugIns'
    assert not list(runner.rglob('*.xctest')), 'Test artifacts embedded in Runner'
    assert not list(runner.rglob('PeerLinkNseProbeTests*')), 'NSE test artifacts embedded in Runner'
    assert {p.name for p in runner.rglob('PeerLinkNotificationService.appex')} == {bundle.name}
    assert len(list(runner.rglob('PeerLinkNotificationService.appex'))) == 1, 'Duplicate NSE bundle'
    runner_info, extension_info = info(runner), info(bundle)
    check_executable(runner)
    check_executable(bundle)
    assert extension_info['NSExtension']['NSExtensionPointIdentifier'] == 'com.apple.usernotifications.service'
    assert extension_info['NSExtension']['NSExtensionPrincipalClass'] == 'PeerLinkNotificationService.NotificationService'
    assert extension_info['CFBundleExecutable'] == 'PeerLinkNotificationService'
    for key in ['CFBundleShortVersionString', 'CFBundleVersion', 'MinimumOSVersion']:
        assert runner_info.get(key) and '$(' not in runner_info[key], f'Unresolved Runner {key}'
        assert runner_info[key] == extension_info.get(key), f'Runner/NSE {key} mismatch'
    assert runner_info['CFBundleIdentifier'] == 'org.simplegear.peerlinkapp'
    assert extension_info['CFBundleIdentifier'] == 'org.simplegear.peerlinkapp.NotificationService'
    return bundle


def check_ordinary_shared_isolation(metadata):
    check_production_admission_mode(metadata)
    check_production_catchup_mode(metadata)
    check_no_simulator_storage_test(metadata)
    assert metadata.get('PeerLinkSharedFixtureMode', '') in ['', '$(NSE_SHARED_STORAGE_FIXTURE)'], 'Shared fixture in ordinary artifact'
    configuration = metadata.get('PeerLinkSharedStorage', {})
    assert isinstance(configuration, dict), 'Invalid shared configuration'
    assert all(value in ['', '$(PEERLINK_SHARED_APP_GROUP)', '$(PEERLINK_SHARED_KEYCHAIN_GROUP)']
               for value in configuration.values()), 'Shared storage activated in ordinary artifact'


def check_no_simulator_storage_test(metadata):
    assert metadata.get('PeerLinkSimulatorStorageTest', '') in ['', 'NO', '$(PEERLINK_SIMULATOR_STORAGE_TEST)'], 'Simulator protection mode in ordinary/device artifact'


def check_profile_app_id(metadata, profile, entitlements):
    application_id = entitlements.get('application-identifier', '')
    assert any(application_id == prefix + '.' + metadata['CFBundleIdentifier']
               for prefix in profile.get('ApplicationIdentifierPrefix', [])), 'Signed App ID/bundle ID mismatch'
    assert fnmatch.fnmatchcase(application_id, profile['Entitlements'].get('application-identifier', '')), 'Profile App ID mismatch'


def check_runner(runner, mode, platform, require_signed=False, allow_acceptance_diagnostics=False):
    bundle = check_runner_metadata(runner)
    runner_info = info(runner)
    check_ordinary_shared_isolation(runner_info)
    check_acceptance_mode(runner / runner_info['CFBundleExecutable'], allow_acceptance_diagnostics)
    check_acceptance_symbols(runner / runner_info['CFBundleExecutable'], allow_acceptance_diagnostics)
    runner_snapshot = runner / 'Frameworks/App.framework/App'
    assert b'ios_shared_storage_fixture.dart' not in runner_snapshot.read_bytes(), 'Shared fixture code in ordinary Runner'
    check(bundle, mode, platform, allow_acceptance_diagnostics)
    runner_signature, extension_signature = signature(runner), signature(bundle)
    if runner_signature or extension_signature or require_signed:
        assert runner_signature and extension_signature, 'Runner/NSE signature mismatch or unsigned bundle'
        assert runner_signature[0] == extension_signature[0], 'Runner/NSE team mismatch'
        # Certificate fingerprint compares actual identities, not just teams.
        identities = []
        for item in [runner, bundle, *sorted((runner / 'Frameworks').glob('*.framework')),
                     *sorted((bundle / 'Frameworks').glob('*.framework'))]:
            assert signature(item)[0] == runner_signature[0], 'Framework signature team mismatch'
            with tempfile.TemporaryDirectory() as temporary:
                prefix = str(Path(temporary) / 'certificate')
                subprocess.run(['codesign', '-d', '--extract-certificates=' + prefix, str(item)], check=True, capture_output=True)
                identities.append(hashlib.sha256(Path(prefix + '0').read_bytes()).digest())
        assert all(identity == identities[0] for identity in identities), 'Signing identity mismatch'
        for item, signed in [(runner, runner_signature), (bundle, extension_signature)]:
            profile_path = item / 'embedded.mobileprovision'
            assert profile_path.is_file(), 'Signed device bundle missing profile'
            profile = plistlib.loads(subprocess.check_output(['security', 'cms', '-D', '-i', str(profile_path)]))
            assert signed[0] in profile['TeamIdentifier'], 'Profile team mismatch'
            assert profile['ExpirationDate'].replace(tzinfo=datetime.timezone.utc) > datetime.datetime.now(datetime.timezone.utc), 'Expired embedded profile'
            check_profile_app_id(info(item), profile, signed[1])
            assert signed[1].get('com.apple.developer.team-identifier') == signed[0], 'Entitlement team mismatch'
            assert identities[0] in [hashlib.sha256(c).digest() for c in profile['DeveloperCertificates']], 'Signing certificate absent from profile'
            for key in ['aps-environment', 'get-task-allow']:
                assert signed[1].get(key) == profile['Entitlements'].get(key), 'Profile signing entitlement mismatch'
        print('Runner/NSE/framework signatures + entitlements: PASS')
    else:
        print('Actual signing: PENDING (unsigned/ad-hoc); structural audit only')
    print('Runner embedded NSE IDs/versions/executable/test isolation: PASS')


def check_production_admission_mode(metadata, allow=False, allow_expiry=False):
    value = metadata.get('PeerLinkProductionAdmissionMode', '')
    assert value in ['', 'NO', '$(NSE_PRODUCTION_ADMISSION)', 'YES'], 'Invalid production admission mode'
    assert (value == 'YES') == allow, 'Production admission requires explicit matching audit mode'
    expiry = metadata.get('PeerLinkProductionAdmissionExpiryMode', '')
    assert expiry in ['', 'NO', '$(NSE_PRODUCTION_ADMISSION_EXPIRY)', 'YES'], 'Invalid admission expiry mode'
    assert not allow_expiry or allow, 'Expiry requires admission audit'
    assert (expiry == 'YES') == allow_expiry, 'Admission expiry requires explicit matching audit mode'


def check_production_catchup_mode(metadata, allow=False):
    value = metadata.get('PeerLinkProductionCatchupMode', '')
    assert value in ['', 'NO', '$(NSE_PRODUCTION_CATCHUP)', 'YES'], 'Invalid production catch-up mode'
    assert (value == 'YES') == allow, 'Production catch-up requires explicit matching audit mode'
    if allow:
        check_production_admission_mode(metadata)
        assert metadata.get('PeerLinkSharedFixtureMode', '') in ['', 'NO'], 'Catch-up fixture conflict'


def check(bundle: Path, mode: str, platform: str, allow_acceptance_diagnostics=False,
          allow_production_admission=False, allow_production_admission_expiry=False,
          allow_production_catchup=False) -> None:
    metadata = info(bundle)
    check_production_admission_mode(metadata, allow_production_admission, allow_production_admission_expiry)
    check_production_catchup_mode(metadata, allow_production_catchup)
    if allow_production_catchup:
        assert mode == 'release' and platform == 'iphoneos', 'Production catch-up requires an iPhoneOS release'
        check_no_simulator_storage_test(metadata)
        assert metadata.get('PeerLinkSharedFixtureMode', '') == '', 'Shared fixture in production artifact'
        config = metadata.get('PeerLinkSharedStorage', {})
        assert config.get('appGroup') == 'group.org.simplegear.peerlinkapp', 'Missing production App Group'
        assert config.get('keychainGroup', '').endswith('.org.simplegear.peerlinkapp'), 'Missing production Keychain group'
    elif not allow_acceptance_diagnostics:
        check_ordinary_shared_isolation(metadata)
    check_executable(bundle)
    assert allow_acceptance_diagnostics or not (bundle / 'NseFixture').exists(), 'Synthetic fixture in ordinary artifact'
    assert metadata['CFBundleIdentifier'] == 'org.simplegear.peerlinkapp.NotificationService'
    assert metadata['NSExtension']['NSExtensionPointIdentifier'] == 'com.apple.usernotifications.service'
    assert (bundle / metadata['CFBundleExecutable']).is_file(), 'Missing NSE executable'
    check_acceptance_mode(bundle / metadata['CFBundleExecutable'], allow_acceptance_diagnostics)
    check_acceptance_symbols(bundle / metadata['CFBundleExecutable'], allow_acceptance_diagnostics)
    assert (b'nse_production_catchup passed=' in (bundle / metadata['CFBundleExecutable']).read_bytes()) == allow_production_catchup, 'Production catch-up native/mode mismatch'
    container = mode == 'release'
    if container:
        assert metadata.get('PeerLinkNseFrameworkLayout') == 'container', 'nse_container_layout_missing'
        assert not (bundle / 'Frameworks').exists(), 'nse_nested_frameworks'
        assert b'PeerLinkNseApp.framework' in (bundle / metadata['CFBundleExecutable']).read_bytes(), 'NSE native/runtime layout mismatch'
    names = NAMES if container else {x: x for x in NAMES}
    frameworks = frameworks_for(bundle) if container else bundle / 'Frameworks'
    expected = {f'{x}.framework' for x in names.values()}
    found = {entry.name for entry in frameworks.iterdir() if entry.is_dir()
             and (not container or entry.name.startswith('PeerLinkNse'))}
    assert all(entry.is_dir() or (entry.name.startswith('libswift') and entry.suffix == '.dylib')
               for entry in frameworks.iterdir()), 'Unexpected NSE framework directory artifact'
    assert {f'{names[x]}.framework' for x in ('App', 'Flutter', 'sqlcipher')} <= found
    assert found <= expected, "Unexpected plugin/framework in NSE"
    expected_platform = "IOS" if platform == "iphoneos" else "IOSSIMULATOR"
    for framework in found:
        assert not (frameworks / framework / 'Headers').exists(), 'Headers would invalidate signing after embed'
        assert not (frameworks / framework / 'Modules').exists(), 'Modules would invalidate signing after embed'
        binary = frameworks / framework / framework.removesuffix(".framework")
        build = subprocess.check_output(["xcrun", "vtool", "-show-build", str(binary)], text=True)
        assert f"platform {expected_platform}\n" in build, "Wrong native asset/engine SDK slice"
        if container:
            values = info(frameworks / framework)
            old = next(key for key, value in names.items() if framework == value + '.framework')
            assert values['CFBundleIdentifier'] == 'org.simplegear.peerlinkapp.nse.' + old.replace('_', '-').lower(), 'NSE framework identifier drift'
            assert values['CFBundleExecutable'] == names[old], 'NSE framework executable drift'
    app = frameworks / f'{names["App"]}.framework'
    assets = app / "flutter_assets"
    manifest = json.loads((assets / "NativeAssetsManifest.json").read_text())
    mappings = manifest["native-assets"]
    assert mappings, "Missing native asset mappings"
    for architecture, entries in mappings.items():
        sqlite = entries["package:sqlite3/src/ffi/libsqlite3.g.dart"]
        sqlite_path = f'@rpath/{names["sqlcipher"]}.framework/{names["sqlcipher"]}'
        assert sqlite == ['absolute', sqlite_path], 'SQLite provider changed'
        for kind, relative in entries.values():
            assert kind == "absolute" and ".framework/" in relative
            assert relative.startswith("@rpath/") and ".." not in Path(relative).parts
            assert (frameworks / relative.removeprefix("@rpath/")).is_file(), "Native asset missing from extension"
    safe = subprocess.check_output(['xcrun', 'otool', '-hv',
        str(frameworks / f'{names["Flutter"]}.framework/{names["Flutter"]}')], text=True)
    assert "APP_EXTENSION_SAFE" in safe, "Normal Flutter engine packaged into NSE"
    executable = subprocess.check_output(["xcrun", "otool", "-L", str(bundle / "PeerLinkNotificationService")], text=True)
    assert f'@rpath/{names["sqlcipher"]}.framework/{names["sqlcipher"]}' in executable
    assert f'@rpath/{names["Flutter"]}.framework/{names["Flutter"]}' in executable
    if container:
        assert not any(f'@rpath/{old}.framework/{old}' in executable for old in names), 'NSE links Runner framework'
    assert not any(name in executable for name in ['libsqlite3.dylib', 'libsqlite3.0.dylib']), "System SQLite linked into NSE"
    commands = subprocess.check_output(['xcrun', 'otool', '-l', str(bundle / metadata['CFBundleExecutable'])], text=True)
    runpath = '@executable_path/../../Frameworks' if container else '@executable_path/Frameworks'
    runpaths = re.findall(r'\bpath (\S+) \(offset', commands)
    assert runpath in runpaths, 'Missing NSE framework runpath'
    assert set(runpaths) <= {runpath, '/usr/lib/swift'}, 'Unexpected NSE runpath'
    # MH_APP_EXTENSION_SAFE is a dylib flag, not an executable flag.
    # Target APPLICATION_EXTENSION_API_ONLY is checked by the project audit.
    for framework in found:
        dependencies = subprocess.check_output(['xcrun', 'otool', '-L', str(frameworks / framework / framework.removesuffix('.framework'))], text=True)
        assert not any(name in dependencies for name in ['libsqlite3.dylib', 'libsqlite3.0.dylib']), 'System SQLite dependency'
        if container:
            assert not any(f'@rpath/{old}.framework/{old}' in dependencies for old in names), 'NSE framework links Runner image'
            stem = framework.removesuffix('.framework')
            assert f'@rpath/{framework}/{stem}' in dependencies, 'NSE install name drift'
    with (frameworks / f'{names["Flutter"]}.framework/Info.plist').open('rb') as file:
        assert plistlib.load(file)["BuildMode"] == mode
    if mode != "debug":
        assert not (assets / "kernel_blob.bin").exists(), "Release NSE uses JIT kernel"
        symbols = subprocess.check_output(['xcrun', 'nm', '-g', str(app / names['App'])], text=True)
        assert "_kDartSnapshotText" in symbols and "_kDartSnapshotData" in symbols
        snapshot = (app / names['App']).read_bytes()
        assert (b'ios_nse_production_admission.dart' in snapshot) == allow_production_admission, 'Production admission AOT/mode mismatch'
        assert (b'ios_nse_production_catchup.dart' in snapshot) == allow_production_catchup, 'Production catch-up AOT/mode mismatch'
        if (bundle / 'NseFixture').exists():
            assert b'NSE_RECEIVING_ONLY_V1' in snapshot and b'fixture.json' in snapshot, 'Lifecycle Dart defines missing from AOT'
        if not allow_acceptance_diagnostics:
            assert b'ios_nse_real_workload' not in snapshot, 'Real-workload diagnostic code in ordinary NSE'
            assert b'ios_shared_storage_probe.dart' not in snapshot, 'Shared fixture code in ordinary NSE'
            assert (b'ios_nse_relay_catchup_composition.dart' in snapshot) == allow_production_catchup, 'Relay catch-up composition/mode mismatch'
        assert b"peerlinkNseProbe" in snapshot, "Named NSE entrypoint missing from AOT"
        for forbidden in [b"package:peerlink/main.dart", b"NetworkDependencies", b"AppCompositionRoot",
                          b"CallService", b"flutter_webrtc", b"BootstrapSignalingService"]:
            assert forbidden not in snapshot, "Foreground code found in NSE AOT"
    else:
        assert (assets / "kernel_blob.bin").is_file()
    print(f"NSE {mode} packaging: PASS (extension-safe engine, own Dart assets, bundled SQLCipher)")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path)
    parser.add_argument("--mode", choices=["debug", "profile", "release"], default="release")
    parser.add_argument("--platform", choices=["iphoneos", "iphonesimulator"], default="iphoneos")
    parser.add_argument('--require-signed', action='store_true', help='Require verified Runner + NSE + framework signatures')
    parser.add_argument('--allow-acceptance-diagnostics', action='store_true',
                        help='Explicit opt-in for isolated physical diagnostic artifacts only')
    parser.add_argument('--allow-production-catchup', action='store_true',
                        help='Audit the production iPhoneOS Release extension layout')
    arguments = parser.parse_args()
    if arguments.bundle.suffix == '.xcarchive':
        arguments.bundle = arguments.bundle / 'Products/Applications/Runner.app'
    if arguments.bundle.suffix == '.app':
        assert not arguments.allow_production_catchup, 'Audit production Runner with check_ios_production_shared_storage.py'
        check_runner(arguments.bundle, arguments.mode, arguments.platform, arguments.require_signed,
                     arguments.allow_acceptance_diagnostics)
    else:
        assert not arguments.require_signed, '--require-signed requires Runner.app or archive'
        check(arguments.bundle, arguments.mode, arguments.platform, arguments.allow_acceptance_diagnostics,
              allow_production_catchup=arguments.allow_production_catchup)
