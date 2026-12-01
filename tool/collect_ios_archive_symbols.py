#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Collect authentic UUID-matched dSYM bundles into a completed local Archive."""
import argparse
import json
import plistlib
from pathlib import Path
import re
import shutil
import subprocess
import uuid

from ios_nse_framework_layout import engine_symbols


def uuids(path):
    output = subprocess.check_output(['xcrun', 'dwarfdump', '--uuid', str(path)],
                                     stderr=subprocess.DEVNULL, text=True)
    return frozenset(re.findall(r'UUID: ([A-Fa-f0-9-]+) \(([^)]+)\)', output))


def collect(archive, products):
    app = archive / 'Products/Applications/Runner.app'
    assert archive.suffix == '.xcarchive' and app.is_dir(), 'archive_missing'
    candidates = list(products.rglob('*.dSYM'))
    original_engine = engine_symbols()
    if original_engine:
        candidates.append(original_engine)
    index = []
    for bundle in candidates:
        for dwarf in (bundle / 'Contents/Resources/DWARF').glob('*'):
            if dwarf.is_file() and not dwarf.is_symlink():
                index.append((uuids(dwarf), bundle, dwarf.name))
    missing = []
    destination = archive / 'dSYMs'
    destination.mkdir(exist_ok=True)
    for framework in (app / 'Frameworks').glob('*.framework'):
        metadata = plistlib.loads((framework / 'Info.plist').read_bytes())
        executable = metadata['CFBundleExecutable']
        assert Path(executable).name == executable, 'framework_executable_invalid'
        expected = uuids(framework / executable)
        assert expected, 'framework_uuid_missing'
        target = destination / (framework.name + '.dSYM')
        if (target / 'Contents/Resources/DWARF' / executable).is_file():
            if expected <= uuids(target / 'Contents/Resources/DWARF' / executable):
                continue
        match = next(((bundle, name) for values, bundle, name in index if expected <= values), None)
        if match is None:
            missing.append(executable)
            continue
        assert not target.is_symlink(), 'symbols_target_invalid'
        if target.exists():
            shutil.rmtree(target)
        bundle, original_name = match
        shutil.copytree(bundle, target)
        dwarf = target / 'Contents/Resources/DWARF'
        if original_name != executable:
            (dwarf / original_name).rename(dwarf / executable)
        assert expected <= uuids(dwarf / executable), 'symbols_uuid_mismatch'
    return missing


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('archive', type=Path)
    parser.add_argument('--products', required=True, type=Path)
    args = parser.parse_args()
    operation = str(uuid.uuid4())
    def event(result, reason):
        print(json.dumps(dict(event_code='IOS_ARCHIVE_SYMBOLS', component='ios_build',
            stage='archive_symbols', result=result, reason_code=reason, operation_id=operation,
            level='error' if result == 'failed' else 'warning' if result == 'deferred' else 'info')))
    event('started', 'none')
    try:
        missing = collect(args.archive, args.products)
    except AssertionError as failure:
        reason = str(failure)
        allowed = {'archive_missing', 'framework_executable_invalid', 'framework_uuid_missing',
                   'symbols_target_invalid', 'symbols_uuid_mismatch'}
        event('failed', reason if reason in allowed else 'symbols_artifact_invalid')
        return 1
    except subprocess.CalledProcessError:
        event('failed', 'symbols_tool_failed')
        return 1
    except OSError:
        event('failed', 'symbols_io_failed')
        return 1
    except (ValueError, KeyError):
        event('failed', 'symbols_metadata_invalid')
        return 1
    if missing:
        if set(missing) == {'WebRTC'}:
            event('deferred', 'webrtc_vendor_symbols_missing')
            return 0
        event('failed', 'framework_symbols_missing')
        return 1
    event('success', 'none')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
