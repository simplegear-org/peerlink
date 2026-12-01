#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Build-only NSE framework relocation; never reads application storage."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
from types import MappingProxyType
import uuid


NAMES = MappingProxyType({'App': 'PeerLinkNseApp', 'Flutter': 'PeerLinkNseFlutter',
         'sqlcipher': 'PeerLinkNseSqlcipher', 'objective_c': 'PeerLinkNseObjectiveC'})
PREFIX = 'org.simplegear.peerlinkapp.nse.'
REASONS = frozenset({'nse_output_invalid', 'nse_executable_missing',
    'nse_framework_missing', 'nse_executable_invalid', 'nse_native_asset_invalid',
    'nse_legacy_output_unknown', 'nse_stage_missing'})


def engine_symbols(extension_safe=False):
    flutter = Path(os.environ.get('FLUTTER_ROOT', '/nonexistent'))
    relative = ('extension_safe/' if extension_safe else '') + 'Flutter.xcframework/ios-arm64/dSYMs/Flutter.framework.dSYM'
    sdk = flutter / 'bin/cache/artifacts/engine/ios-release' / relative
    if sdk.is_dir():
        return sdk
    stamp = flutter / 'bin/cache/engine.stamp'
    version = stamp.read_text().strip() if stamp.is_file() else ''
    if not re.fullmatch('[0-9a-f]{40}', version):
        return None
    cached = Path(__file__).resolve().parents[1] / '.dart_tool/peerlink-ios-symbols' / version / relative
    return cached if cached.is_dir() else None


def frameworks_for(extension):
    assert extension.parent.name == 'PlugIns', 'nse_container_layout_invalid'
    return extension.parent.parent / 'Frameworks'


def snapshot_for(bundle):
    if (bundle.suffix == '.appex' and
            plistlib.loads((bundle / 'Info.plist').read_bytes()).get('PeerLinkNseFrameworkLayout') == 'container'):
        return frameworks_for(bundle) / 'PeerLinkNseApp.framework/PeerLinkNseApp'
    return bundle / 'Frameworks/App.framework/App'


def check_structure(runner):
    seen = set()
    for path in runner.rglob('Info.plist'):
        # A resource named Info.plist is not necessarily a code bundle.
        if path.parent.suffix not in ('.app', '.appex', '.framework', '.bundle'):
            continue
        identifier = plistlib.loads(path.read_bytes()).get('CFBundleIdentifier')
        if identifier:
            assert re.fullmatch(r'[A-Za-z0-9.-]+', identifier), 'bundle_identifier_invalid'
            assert identifier not in seen, 'bundle_identifier_collision'
            seen.add(identifier)
    for extension in (runner / 'PlugIns').glob('*.appex'):
        assert not (extension / 'Frameworks').exists(), 'nse_nested_frameworks'
        assert not list(extension.rglob('*.framework')), 'nse_nested_frameworks'


def rewrite_binary(binary, identity=None):
    binary.chmod(binary.stat().st_mode | 0o200)
    arguments = ['xcrun', 'install_name_tool']
    if identity:
        arguments += ['-id', identity]
    for old, new in NAMES.items():
        arguments += ['-change', f'@rpath/{old}.framework/{old}',
                      f'@rpath/{new}.framework/{new}']
    subprocess.run([*arguments, str(binary)], check=True, capture_output=True)


def copy_tree(source, target):
    assert target.name in {f'{x}.framework' for x in NAMES.values()} | {
        f'{x}.framework.dSYM' for x in NAMES.values()}, 'nse_output_invalid'
    if target.exists():
        assert not target.is_symlink(), 'nse_output_invalid'
        shutil.rmtree(target)
    shutil.copytree(source, target,
                    ignore=shutil.ignore_patterns('Headers', 'Modules', '_CodeSignature'))


def stage(output, destination, executable):
    assert destination.name == 'PeerLinkNseFrameworks', 'nse_output_invalid'
    assert executable.is_file(), 'nse_executable_missing'
    destination.mkdir(parents=True, exist_ok=True)
    for old, new in NAMES.items():
        source = output / (f'{old}.framework' if old in ('App', 'Flutter')
                           else f'native_assets/{old}.framework')
        assert source.is_dir(), 'nse_framework_missing'
        target = destination / f'{new}.framework'
        copy_tree(source, target)
        metadata = plistlib.loads((target / 'Info.plist').read_bytes())
        assert metadata['CFBundleExecutable'] == old, 'nse_executable_invalid'
        (target / old).rename(target / new)
        metadata.update(CFBundleIdentifier=PREFIX + old.lower().replace('_', '-'),
                        CFBundleExecutable=new, CFBundleName=new)
        (target / 'Info.plist').write_bytes(plistlib.dumps(metadata))
        rewrite_binary(target / new, f'@rpath/{new}.framework/{new}')
        symbols = source.with_suffix('.framework.dSYM')
        if old == 'Flutter':
            symbols = engine_symbols(extension_safe=True)
        if symbols is not None and symbols.is_dir():
            symbol_target = destination / f'{new}.framework.dSYM'
            copy_tree(symbols, symbol_target)
            dwarf = symbol_target / 'Contents/Resources/DWARF'
            (dwarf / old).rename(dwarf / new)
    manifest_path = destination / 'PeerLinkNseApp.framework/flutter_assets/NativeAssetsManifest.json'
    manifest = json.loads(manifest_path.read_text())
    for assets in manifest['native-assets'].values():
        for entry in assets.values():
            assert entry[0] == 'absolute', 'nse_native_asset_invalid'
            expected = {f'@rpath/{old}.framework/{old}': f'@rpath/{new}.framework/{new}'
                        for old, new in NAMES.items() if old in ('sqlcipher', 'objective_c')}
            assert entry[1] in expected, 'nse_native_asset_invalid'
            entry[1] = expected[entry[1]]
    manifest_path.write_text(json.dumps(manifest, separators=(',', ':')))
    rewrite_binary(executable)
    legacy = executable.parent / 'Frameworks'
    if legacy.exists():
        assert not legacy.is_symlink(), 'nse_output_invalid'
        assert all(p.name in {f'{x}.framework' for x in NAMES} | {'sqlite3.framework'}
                   for p in legacy.iterdir()), 'nse_legacy_output_unknown'
        shutil.rmtree(legacy)


def embed(source, destination, symbols=None):
    assert source.name == 'PeerLinkNseFrameworks' and source.is_dir(), 'nse_stage_missing'
    assert destination.name == 'Frameworks', 'nse_output_invalid'
    destination.mkdir(parents=True, exist_ok=True)
    for name in NAMES.values():
        copy_tree(source / f'{name}.framework', destination / f'{name}.framework')
        if symbols is not None and (source / f'{name}.framework.dSYM').is_dir():
            symbols.mkdir(parents=True, exist_ok=True)
            copy_tree(source / f'{name}.framework.dSYM', symbols / f'{name}.framework.dSYM')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('stage_name', choices=['stage', 'embed'])
    parser.add_argument('source', type=Path)
    parser.add_argument('destination', type=Path)
    parser.add_argument('--executable', type=Path)
    parser.add_argument('--symbols', type=Path)
    args = parser.parse_args()
    operation = str(uuid.uuid4())
    def event(result, reason):
        print(json.dumps(dict(event_code='IOS_NSE_PACKAGING', component='ios_build',
            stage=args.stage_name, result=result, reason_code=reason, operation_id=operation,
            level='error' if result == 'failed' else 'info')))
    event('started', 'none')
    try:
        if args.stage_name == 'stage':
            assert args.executable is not None, 'nse_executable_missing'
            stage(args.source, args.destination, args.executable)
        else:
            embed(args.source, args.destination, args.symbols)
    except AssertionError as failure:
        reason = str(failure)
        event('failed', reason if reason in REASONS else 'nse_artifact_invalid')
        return 1
    except subprocess.CalledProcessError:
        event('failed', 'nse_binary_relocation_failed')
        return 1
    except OSError:
        event('failed', 'nse_artifact_io_failed')
        return 1
    except (ValueError, KeyError):
        event('failed', 'nse_native_asset_invalid')
        return 1
    event('success', 'none')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
