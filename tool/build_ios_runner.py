#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Normalize production Release inputs before Flutter assembly, never device data."""
import base64
import os
import re
import sys

from check_ios_storage_build import validate
from run_ios_update_only import source_version, UpdateRefused


def release_environment(source, expected_version=None):
    env = dict(source)
    if (env.get('PLATFORM_NAME') != 'iphoneos' or
            env.get('PEERLINK_RELEASE_RUNTIME') != 'YES'):
        validate(env)
        return env
    definitions = {}
    try:
        for encoded in env.get('DART_DEFINES', '').split(','):
            if not encoded:
                continue
            name, separator, value = base64.b64decode(encoded, validate=True).decode().partition('=')
            if not separator or not name or name in definitions:
                raise ValueError()
            definitions[name] = value
    except (ValueError, UnicodeError):
        raise ValueError('invalid_defines') from None
    if env.get('NSE_PRODUCTION_CATCHUP') != 'YES':
        raise ValueError('release_catchup_missing')
    policy = env.get('PEERLINK_RELEASE_STORAGE_POLICY', 'automatic')
    if policy not in ('automatic', 'existing_shared', 'resume_private', 'existing_migration'):
        raise ValueError('release_storage_policy_invalid')
    number = env.get('FLUTTER_BUILD_NUMBER', '')
    if not re.fullmatch(r'[0-9]{1,12}', number):
        raise ValueError('release_build_number_invalid')
    if expected_version is not None and (
            env.get('FLUTTER_BUILD_NAME'), int(number)) != expected_version:
        raise ValueError('release_version_must_match_pubspec')
    # Generated.xcconfig may retain another workflow's flags/entrypoint. These
    # protected inputs come from the selected Xcode policy, never that cache.
    definitions.update({
        'PEERLINK_PRODUCTION_SHARED_STORAGE': 'true',
        'PEERLINK_RELEASE_STORAGE': 'false' if policy == 'resume_private' else 'true',
        'PEERLINK_EXISTING_SHARED_STORAGE_ONLY': 'true' if policy == 'existing_shared' else 'false',
        'PEERLINK_REQUIRE_EXISTING_IDENTITY': 'true' if policy in ('resume_private', 'existing_migration') else 'false',
        'PEERLINK_UPDATE_BUILD_NUMBER': number,
    })
    env['DART_DEFINES'] = ','.join(base64.b64encode(f'{k}={v}'.encode()).decode()
                                  for k, v in sorted(definitions.items()))
    env['FLUTTER_TARGET'] = 'lib/main.dart'
    validate(env)
    return env


if __name__ == '__main__':
    try:
        environment = release_environment(os.environ, expected_version=source_version())
    except (ValueError, UpdateRefused) as failure:
        print('PeerLink iOS build refused: ' + str(failure), file=sys.stderr)
        sys.exit(1)
    os.execve('/bin/sh', ['/bin/sh', environment['FLUTTER_ROOT'] +
                         '/packages/flutter_tools/bin/xcode_backend.sh', 'build'], environment)
