#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Update the selected iPhone safely, or run the selected macOS release target."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import uuid

ROOT = Path(__file__).resolve().parents[1]
BUNDLE = 'org.simplegear.peerlinkapp'
GROUP = 'group.' + BUNDLE
NSE_MODE = 'bounded_text_catchup'


class UpdateRefused(Exception):
    def __init__(self, reason, stage='preflight'):
        super().__init__(reason)
        self.stage = stage


def source_version():
    match = re.search(r'^version:\s*(\d+\.\d+\.\d+)\+(\d{1,12})\s*$',
                      (ROOT / 'pubspec.yaml').read_text(), re.MULTILINE)
    if not match:
        raise UpdateRefused('source_version_invalid')
    return match[1], int(match[2])


def command(args, evidence, name):
    with (evidence / (name + '.log')).open('w') as output:
        try:
            result = subprocess.run(args, cwd=ROOT, stdout=output, stderr=subprocess.STDOUT,
                                    timeout=1200 if name in ('build', 'macos-launch') else 180)
        except subprocess.TimeoutExpired:
            raise UpdateRefused(name + '_timeout', stage=name) from None
    if result.returncode:
        if name == 'launch':
            try:
                pending = [json.loads((evidence / 'launch.json').read_text())]
                locked_code = False
                locked_description = False
                while pending:
                    value = pending.pop()
                    if isinstance(value, dict):
                        locked_code |= value.get('domain') == 'FBSOpenApplicationErrorDomain' and value.get('code') == 7
                        pending.extend(value.values())
                    elif isinstance(value, list):
                        pending.extend(value)
                    elif isinstance(value, str):
                        locked_description |= 'locked' in value.lower()
                if locked_code and locked_description:
                    raise UpdateRefused('device_locked', stage=name)
            except (OSError, ValueError):
                pass  # Keep the bounded generic failure when JSON is absent.
        raise UpdateRefused(name + '_failed', stage=name)


def device_query(device, evidence, name, args):
    path = evidence / (name + '.json')
    command(['xcrun', 'devicectl', 'device', 'info', *args, '--device', device,
             '--timeout', '30', '--json-output', str(path), '--quiet'], evidence, name)
    return json.loads(path.read_text())['result']


def legacy_without_shared_group(app, resume_legacy=False):
    # The released legacy Runner did not request the later App Group. This is
    # host transport eligibility only; native existing-identity/source admission
    # still authorizes migration, never this metadata or an empty fresh root.
    return (resume_legacy and app.get('appGroupIdentifiers') == [] and
            app.get('version') == '3.14.3' and
            app.get('bundleVersion') == '2026092202')


def validate_installed(apps, resume_legacy=False):
    if len(apps) != 1 or apps[0].get('bundleIdentifier') != BUNDLE:
        raise UpdateRefused('existing_package_required')
    app = apps[0]
    if (app.get('appGroupIdentifiers') != [GROUP] and
            not legacy_without_shared_group(app, resume_legacy)):
        raise UpdateRefused('installed_storage_configuration_mismatch')
    version = str(app.get('bundleVersion', ''))
    if not re.fullmatch(r'[0-9]{1,12}', version):
        raise UpdateRefused('installed_version_unverified')
    return int(version)


PRIVATE_DB = 'Library/Application Support/peerlink/database/peerlink.sqlite'
SHARED_DB = 'peerlink/database/peerlink.sqlite'
READINESS_PATH = 'Library/Application Support/peerlink-update-ready.json'


def regular_database(item, path):
    return (item.get('relativePath') == path and
            item.get('metadata', {}).get('size', 0) > 0 and
            item.get('resources', {}).get('isDirectory') is False and
            item.get('resources', {}).get('isSymbolicLink', True) is False)


def has_private_database_artifacts(files):
    return any(f.get('relativePath', '') == PRIVATE_DB or
               f.get('relativePath', '').startswith((PRIVATE_DB + '-', PRIVATE_DB + '.'))
               for f in files)


def validate_readiness(value, expected_version):
    if (not isinstance(value, dict) or value.get('kind') != 'peerlink_update_readiness' or
            value.get('schema') != 1 or value.get('bundle_id') != BUNDLE or
            value.get('build_number') != str(expected_version) or
            value.get('storage_admitted') is not True or value.get('identity_preserved') is not True or
            not re.fullmatch(r'[0-9a-f]{32}', str(value.get('operation_id', '')))):
        raise UpdateRefused('update_readiness_invalid')


def validate_storage(private, shared, resume_private=False, readiness=None, expected_version=None,
                     resume_legacy=False):
    if resume_private:
        if not any(regular_database(f, PRIVATE_DB) for f in private):
            raise UpdateRefused('existing_private_database_unverified')
        if any(f.get('resources', {}).get('isDirectory') is not True for f in shared):
            raise UpdateRefused('shared_files_require_reconciliation')
        return
    if has_private_database_artifacts(private):
        raise UpdateRefused('private_canonical_requires_reconciliation')
    if resume_legacy:
        # Metadata cannot attest legacy ownership or migration completion.
        # The explicit candidate requires an existing identity and delegates
        # source/journal/ambiguity checks to the production migration owner.
        # In particular, this mode never authorizes private canonical relocation.
        return
    if readiness is not None:
        validate_readiness(readiness, expected_version)
        return
    if not any(regular_database(f, SHARED_DB) for f in shared):
        raise UpdateRefused('existing_shared_database_unverified')


def preflight(device, evidence, phase, resume_private=False, receipt_version=None,
              resume_legacy=False):
    apps = device_query(device, evidence, phase + '-apps',
                        ['apps', '--bundle-id', BUNDLE, '--include-app-group-identifiers'])
    version = validate_installed(apps['apps'], resume_legacy=resume_legacy)
    private = device_query(device, evidence, phase + '-private',
                           ['files', '--domain-type', 'appDataContainer',
                            '--domain-identifier', BUNDLE, '--recurse'])
    # Detect the incident before build/install, even if shared metadata transport
    # is inaccessible. No metadata marker selects or repairs an authority.
    if not resume_private and has_private_database_artifacts(private['files']):
        raise UpdateRefused('private_canonical_requires_reconciliation')
    if legacy_without_shared_group(apps['apps'][0], resume_legacy):
        # Querying an App Group absent from the installed legacy signature can
        # fail before the production candidate gets to its migration owner.
        validate_storage(private['files'], [], resume_legacy=True)
        return version
    # App Group listings may expose only the provisioning skeleton on iOS.
    # Prefer a bounded app-side post-admission export, never a DB/key export.
    if not resume_private and not resume_legacy and any(regular_database(f, READINESS_PATH) and
                                 f['metadata']['size'] <= 1024 for f in private['files']):
        target = evidence / (phase + '-readiness.json')
        command(['xcrun', 'devicectl', 'device', 'copy', 'from', '--device', device,
                 '--domain-type', 'appDataContainer', '--domain-identifier', BUNDLE,
                 '--source', READINESS_PATH, '--destination', str(target),
                 '--timeout', '30', '--quiet'], evidence, phase + '-readiness-copy')
        if target.stat().st_size > 1024:
            raise UpdateRefused('update_readiness_invalid')
        try:
            readiness = json.loads(target.read_text())
        except (ValueError, UnicodeError):
            raise UpdateRefused('update_readiness_invalid') from None
        validate_storage(private['files'], [], readiness=readiness,
                         expected_version=receipt_version or version)
        return version
    shared = device_query(device, evidence, phase + '-shared',
                          ['files', '--domain-type', 'appGroupDataContainer',
                           '--domain-identifier', GROUP, '--recurse'])
    validate_storage(private['files'], shared['files'], resume_private, resume_legacy=resume_legacy)
    return version


def digest(path):
    value = hashlib.sha256()
    with path.open('rb') as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b''):
            value.update(chunk)
    return value.hexdigest()


def bundle_hashes(path):
    return {str(p.relative_to(path)): digest(p) for p in sorted(path.rglob('*')) if p.is_file()}


def source_hashes():
    paths = subprocess.check_output(['git', 'ls-files', '--cached', '--others',
                                     '--exclude-standard', '-z'], cwd=ROOT).decode().split('\0')
    return {p: digest(ROOT / p) for p in sorted(set(paths)) if p and
            (p.startswith(('lib/', 'ios/', 'tool/', 'plugins/', 'third_party/', '.vscode/')) or
             p in ('pubspec.yaml', 'pubspec.lock')) and (ROOT / p).is_file()}


def prepare(evidence, name, number, resume_private=False, resume_legacy=False):
    if (name, number) != source_version():
        raise UpdateRefused('candidate_version_must_match_pubspec', stage='configure')
    if resume_private and resume_legacy:
        raise UpdateRefused('conflicting_migration_modes')
    policy = 'resume_private' if resume_private else 'existing_migration' if resume_legacy else 'existing_shared'
    sources = source_hashes()
    command(['flutter', 'build', 'ios', '--release', '--config-only', '--no-codesign',
             '--no-pub', '--target', 'lib/main.dart', '--build-name', name,
             '--build-number', str(number),
             '--dart-define=PEERLINK_PRODUCTION_SHARED_STORAGE=true',
             '--dart-define=PEERLINK_EXISTING_SHARED_STORAGE_ONLY=' + ('false' if resume_private or resume_legacy else 'true'),
             '--dart-define=PEERLINK_REQUIRE_EXISTING_IDENTITY=true',
             '--dart-define=PEERLINK_UPDATE_BUILD_NUMBER=' + str(number),
             '--dart-define=PUSH_SERVER_URL=__SET_PUSH_SERVER_URL__'], evidence, 'configure')
    command(['xcodebuild', '-workspace', 'ios/Runner.xcworkspace', '-scheme', 'Runner',
             '-configuration', 'Release', '-sdk', 'iphoneos', '-destination', 'generic/platform=iOS',
             '-xcconfig', str(ROOT / 'ios/ProductionNseCatchup.xcconfig'),
             'PEERLINK_RELEASE_STORAGE_POLICY=' + policy,
             '-derivedDataPath', str(evidence / 'derived'), 'CODE_SIGN_STYLE=Manual', 'build'],
            evidence, 'build')
    original = evidence / 'derived/Build/Products/Release-iphoneos/Runner.app'
    archive = evidence / 'Runner.app.zip'
    command(['ditto', '-c', '-k', '--sequesterRsrc', '--keepParent', str(original), str(archive)],
            evidence, 'freeze')
    command(['ditto', '-x', '-k', str(archive), str(evidence / 'extracted')], evidence, 'extract')
    app = evidence / 'extracted/Runner.app'
    files = bundle_hashes(app)
    if files != bundle_hashes(original):
        raise UpdateRefused('frozen_bundle_mismatch')
    info = plistlib.loads((app / 'Info.plist').read_bytes())
    if (info.get('CFBundleIdentifier') != BUNDLE or
            info.get('CFBundleVersion') != str(number) or
            info.get('CFBundleShortVersionString') != name):
        raise UpdateRefused('candidate_identity_mismatch')
    command([sys.executable, 'tool/check_ios_production_shared_storage.py', '--allow-catchup', str(app)],
            evidence, 'signed-audit')
    if source_hashes() != sources:
        raise UpdateRefused('source_changed_during_build')
    manifest = dict(version=str(number), mode='existing_migration' if resume_legacy else
                    'resume_private_existing_identity' if resume_private else 'existing_shared_only',
                    bundle_files=files, source_files=sources, zip_sha256=digest(archive),
                    nse_mode=NSE_MODE, candidate_only=True)
    (evidence / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
    return app


def update(device, evidence, build, resume_private=False, resume_legacy=False):
    installed = preflight(device, evidence, 'before-build', resume_private=resume_private,
                          resume_legacy=resume_legacy)
    app, number = build(installed)
    if preflight(device, evidence, 'before-install', resume_private=resume_private,
                 resume_legacy=resume_legacy) != installed:
        raise UpdateRefused('installed_version_changed')
    install_receipt = evidence / 'install.json'
    command(['xcrun', 'devicectl', 'device', 'install', 'app', '--device', device,
             str(app), '--timeout', '60', '--json-output', str(install_receipt),
             '--quiet'], evidence, 'install')
    if number == installed:
        # A version query alone cannot distinguish the replacement from the old app.
        try:
            installed_apps = json.loads(install_receipt.read_text())['result']['installedApplications']
        except (OSError, ValueError, KeyError, TypeError):
            raise UpdateRefused('install_receipt_unverified', stage='install') from None
        if not isinstance(installed_apps, list) or not any(
                isinstance(app, dict) and app.get('bundleID') == BUNDLE for app in installed_apps):
            raise UpdateRefused('install_receipt_unverified', stage='install')
    # Any failure stops; never uninstall, clear, downgrade, retry or launch.
    if preflight(device, evidence, 'after-install', resume_private=resume_private,
                 receipt_version=installed, resume_legacy=resume_legacy) != number:
        raise UpdateRefused('installed_version_mismatch')
    command(['xcrun', 'devicectl', 'device', 'process', 'launch', '--device', device,
             BUNDLE, '--timeout', '30', '--json-output', str(evidence / 'launch.json'),
             '--quiet'], evidence, 'launch')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--device', default=os.environ.get('PEERLINK_SELECTED_DEVICE'),
                        help='Selected VS Code device, or an explicit iPhone ID/name or macos')
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument('--prepare-only', action='store_true')
    modes.add_argument('--preflight-only', action='store_true')
    parser.add_argument('--build-number', type=int,
                        help='Optional assertion: must equal the build number in pubspec.yaml')
    migrations = parser.add_mutually_exclusive_group()
    migrations.add_argument('--resume-private', action='store_true',
                        help='Explicit one-time private-to-empty-shared migration; existing identity required')
    migrations.add_argument('--resume-legacy', action='store_true',
                            help='Explicit production legacy/shared migration continuation; existing identity required')
    args = parser.parse_args()
    # Private host evidence, not an application logger or a device data export.
    os.umask(0o077)
    os.environ.pop('XCODE_XCCONFIG_FILE', None)
    parent = ROOT / '.dart_tool/peerlink-ios-updates'
    parent.mkdir(parents=True, exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix='shared-', dir=parent))
    operation = uuid.uuid4().hex
    nse_mode = 'not_applicable' if args.device == 'macos' else NSE_MODE
    result = dict(event_code='IOS_UPDATE', component='ios_updater', result='start',
                  status='STARTED', stage='preflight', reason_code='none', operation_id=operation,
                  nse_mode=nse_mode, storage_mode='existing_migration' if args.resume_legacy else
                  'resume_private' if args.resume_private else 'existing_shared')
    (evidence / 'result.json').write_text(json.dumps(result, indent=2) + '\n')
    try:
        name, number = source_version()
        if args.device != 'macos' and args.build_number is not None and args.build_number != number:
            raise UpdateRefused('build_number_must_match_pubspec')
        if not args.prepare_only and not args.device:
            raise UpdateRefused('device_selection_required')

        def build(installed):
            if number < installed:
                result['build_relation'] = 'older_build'
                raise UpdateRefused('candidate_version_downgrade')
            same_build = number == installed
            result['build_relation'] = 'same_build' if same_build else 'newer_build'
            if same_build and (args.resume_private or args.resume_legacy):
                raise UpdateRefused('candidate_version_not_newer')
            return prepare(evidence, name, number, args.resume_private, args.resume_legacy), number

        if args.device == 'macos':
            if args.preflight_only or args.prepare_only or args.resume_private or args.resume_legacy or args.build_number:
                raise UpdateRefused('macos_mode_unsupported')
            command(['flutter', 'run', '--release', '--device-id', 'macos', '--no-resident',
                     '--dart-define=PUSH_SERVER_URL=__SET_PUSH_SERVER_URL__'],
                    evidence, 'macos-launch')
        elif args.preflight_only:
            preflight(args.device, evidence, 'check-only', args.resume_private, resume_legacy=args.resume_legacy)
        elif args.prepare_only:
            prepare(evidence, name, number, args.resume_private, args.resume_legacy)
        else:
            update(args.device, evidence, build, args.resume_private, args.resume_legacy)
        result.update(status='PASS', result='success', stage='preflight' if args.preflight_only else
                      'prepared' if args.prepare_only else 'launched', reason_code='none')
    except UpdateRefused as failure:
        result['status'] = 'FAIL'
        result['result'] = 'failed'
        result['stage'] = failure.stage
        result['reason_code'] = str(failure)
    except (OSError, ValueError, KeyError, subprocess.SubprocessError):
        result['status'] = 'FAIL'
        result['result'] = 'failed'
        result['reason_code'] = 'host_workflow_failed'
    (evidence / 'result.json').write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps(result))
    print('Evidence: ' + str(evidence.relative_to(ROOT)))
    return 0 if result['status'] == 'PASS' else 1


if __name__ == '__main__':
    sys.exit(main())
