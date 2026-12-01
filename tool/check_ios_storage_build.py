#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Fail before building a device Runner that drops production storage access."""
import base64
import os
import sys

BUNDLE = 'org.simplegear.peerlinkapp'
GROUP = 'group.' + BUNDLE


def validate(env):
    if env.get('PLATFORM_NAME') != 'iphoneos' or env.get('PRODUCT_BUNDLE_IDENTIFIER') != BUNDLE:
        return
    if env.get('TARGET_NAME') != 'Runner':
        raise ValueError('unexpected_target')
    definitions = {}
    try:
        for encoded in env.get('DART_DEFINES', '').split(','):
            if not encoded:
                continue
            value = base64.b64decode(encoded, validate=True).decode('utf-8')
            name, separator, data = value.partition('=')
            if not separator or name in definitions:
                raise ValueError('duplicate_or_invalid_define')
            definitions[name] = data
    except (ValueError, UnicodeError):
        raise ValueError('invalid_defines') from None
    if definitions.get('PEERLINK_PRODUCTION_SHARED_STORAGE') != 'true':
        raise ValueError('shared_dart_gate_missing')
    if 'PEERLINK_PRODUCTION_SHARED_STORAGE' not in env.get('SWIFT_ACTIVE_COMPILATION_CONDITIONS', '').split():
        raise ValueError('shared_native_gate_missing')
    if env.get('PEERLINK_SHARED_APP_GROUP') != GROUP:
        raise ValueError('app_group_mismatch')
    team = env.get('DEVELOPMENT_TEAM', '')
    if not team or env.get('PEERLINK_SHARED_KEYCHAIN_GROUP') != team + '.' + BUNDLE:
        raise ValueError('keychain_group_mismatch')
    if env.get('CODE_SIGN_ENTITLEMENTS') != 'Runner/ProductionSharedStorage.entitlements':
        raise ValueError('entitlements_mismatch')


if __name__ == '__main__':
    try:
        validate(os.environ)
    except ValueError as failure:
        # Finite codes only; never print environment/defines/native errors.
        print('PeerLink iOS build refused: ' + str(failure), file=sys.stderr)
        sys.exit(1)
