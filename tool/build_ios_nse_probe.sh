#!/usr/bin/env bash
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.
# SPDX-License-Identifier: MPL-2.0
set -euo pipefail
cd "$SRCROOT/.."
NSE_OUTPUT="$DERIVED_FILE_DIR/NseFlutter"
case "$CONFIGURATION" in
  Debug*) NSE_MODE=debug; NSE_ENGINE=ios ;;
  Profile*) NSE_MODE=profile; NSE_ENGINE=ios-profile ;;
  Release*) NSE_MODE=release; NSE_ENGINE=ios-release ;;
  *) echo "Unsupported NSE configuration" >&2; exit 1 ;;
esac
case "$PLATFORM_NAME" in
  iphoneos) NSE_SLICE=ios-arm64 ;;
  iphonesimulator) NSE_SLICE=ios-arm64_x86_64-simulator ;;
  *) echo "Unsupported NSE SDK" >&2; exit 1 ;;
esac
NSE_SAFE_ENGINE="$FLUTTER_ROOT/bin/cache/artifacts/engine/$NSE_ENGINE/extension_safe/Flutter.xcframework/$NSE_SLICE/Flutter.framework"
if [ ! -d "$NSE_SAFE_ENGINE" ]; then
  echo "Missing extension-safe Flutter engine" >&2
  exit 1
fi
case "${1:-}" in
  build)
    NSE_TARGET=lib/app/background/ios_nse_probe.dart
    NSE_DEFINES=(-dDartDefines=)
    if [ -n "${NSE_PRODUCTION_CATCHUP:-}" ]; then
      [ "$NSE_PRODUCTION_CATCHUP" = YES ] || { echo 'Invalid production catch-up mode' >&2; exit 1; }
      [ "$PLATFORM_NAME" = iphoneos ] && [ "$NSE_MODE" = release ] || { echo 'Production catch-up requires device Release' >&2; exit 1; }
      [ -z "${NSE_PRODUCTION_ADMISSION:-}${NSE_PRODUCTION_ADMISSION_EXPIRY:-}${NSE_SHARED_STORAGE_FIXTURE:-}${NSE_RELAY_CATCHUP_FIXTURE:-}${NSE_REAL_WORKLOAD:-}${NSE_FIXTURE_PATH:-}${NSE_LIFECYCLE_HOLD:-}" ] || {
        echo 'Production catch-up cannot mix probes/fixtures' >&2; exit 1;
      }
      for NSE_REQUIRED in PEERLINK_PRODUCTION_SHARED_STORAGE PEERLINK_NSE_PRODUCTION_CATCHUP; do
        case " ${SWIFT_ACTIVE_COMPILATION_CONDITIONS:-} " in
          *" $NSE_REQUIRED "*) ;;
          *) echo 'Production catch-up requires both native gates' >&2; exit 1 ;;
        esac
      done
      case " ${SWIFT_ACTIVE_COMPILATION_CONDITIONS:-} " in
        *' PEERLINK_NSE_PRODUCTION_ADMISSION '*|*' PEERLINK_SHARED_STORAGE_FOUNDATION '*|*' PEERLINK_NSE_LIFECYCLE '*|*' PEERLINK_NSE_RELAY_CATCHUP '*|*' PEERLINK_NSE_ACCEPTANCE_TIMEOUT '*|*' PEERLINK_NSE_ACCEPTANCE_EXPIRY '*)
          echo 'Production catch-up native mode conflict' >&2; exit 1 ;;
      esac
      NSE_TARGET=lib/app/background/ios_nse_production_catchup.dart
      NSE_DEFINES=("--dart-define=$(printf '%s' 'PEERLINK_NSE_PRODUCTION_CATCHUP=true' | base64 | tr -d '\n')"
        "--dart-define=$(printf '%s' 'PEERLINK_PRODUCTION_SHARED_STORAGE=true' | base64 | tr -d '\n')")
    else
      case " ${SWIFT_ACTIVE_COMPILATION_CONDITIONS:-} " in
        *' PEERLINK_NSE_PRODUCTION_CATCHUP '*) echo 'Production catch-up requires matching Dart mode' >&2; exit 1 ;;
      esac
    fi
    if [ -n "${NSE_PRODUCTION_ADMISSION:-}" ]; then
      [ "$NSE_PRODUCTION_ADMISSION" = YES ] || { echo 'Invalid production admission mode' >&2; exit 1; }
      [ -z "${NSE_SHARED_STORAGE_FIXTURE:-}${NSE_RELAY_CATCHUP_FIXTURE:-}${NSE_REAL_WORKLOAD:-}${NSE_FIXTURE_PATH:-}${NSE_LIFECYCLE_HOLD:-}" ] || {
        echo 'Production admission cannot mix fixtures/workloads' >&2; exit 1;
      }
      for NSE_REQUIRED in PEERLINK_PRODUCTION_SHARED_STORAGE PEERLINK_NSE_PRODUCTION_ADMISSION; do
        case " ${SWIFT_ACTIVE_COMPILATION_CONDITIONS:-} " in
          *" $NSE_REQUIRED "*) ;;
          *) echo 'Production admission requires both native gates' >&2; exit 1 ;;
        esac
      done
      if [ -n "${NSE_PRODUCTION_ADMISSION_EXPIRY:-}" ]; then
        [ "$NSE_PRODUCTION_ADMISSION_EXPIRY" = YES ] || { echo 'Invalid admission expiry mode' >&2; exit 1; }
        case " ${SWIFT_ACTIVE_COMPILATION_CONDITIONS:-} " in
          *' PEERLINK_NSE_ACCEPTANCE_EXPIRY '*) ;;
          *) echo 'Admission expiry requires its explicit native gate' >&2; exit 1 ;;
        esac
      else
        case " ${SWIFT_ACTIVE_COMPILATION_CONDITIONS:-} " in
          *' PEERLINK_NSE_ACCEPTANCE_EXPIRY '*) echo 'Admission expiry must be explicit' >&2; exit 1 ;;
        esac
      fi
      NSE_TARGET=lib/app/background/ios_nse_production_admission.dart
      NSE_DEFINES=("--dart-define=$(printf '%s' 'PEERLINK_NSE_PRODUCTION_ADMISSION=true' | base64 | tr -d '\n')"
        "--dart-define=$(printf '%s' 'PEERLINK_PRODUCTION_SHARED_STORAGE=true' | base64 | tr -d '\n')")
    else
      [ -z "${NSE_PRODUCTION_ADMISSION_EXPIRY:-}" ] || { echo 'Admission expiry requires production admission' >&2; exit 1; }
      case " ${SWIFT_ACTIVE_COMPILATION_CONDITIONS:-} " in
        *' PEERLINK_NSE_PRODUCTION_ADMISSION '*) echo 'Production native gate requires matching Dart mode' >&2; exit 1 ;;
      esac
    fi
    if [ -n "${NSE_RELAY_CATCHUP_FIXTURE:-}" ]; then
      [ "$NSE_RELAY_CATCHUP_FIXTURE" = YES ] && [ "${NSE_SHARED_STORAGE_FIXTURE:-}" = YES ] || {
        echo 'Relay catch-up requires the isolated shared fixture' >&2; exit 1;
      }
      case " ${SWIFT_ACTIVE_COMPILATION_CONDITIONS:-} " in
        *' PEERLINK_NSE_RELAY_CATCHUP '*) ;;
        *) echo 'Relay catch-up requires native compile gate' >&2; exit 1 ;;
      esac
    fi
    if [ -n "${NSE_SHARED_STORAGE_FIXTURE:-}" ]; then
      [ "$NSE_SHARED_STORAGE_FIXTURE" = YES ] || { echo 'Invalid shared fixture mode' >&2; exit 1; }
      [ "${FLUTTER_TARGET:-}" = lib/app/background/ios_shared_storage_fixture.dart ] || {
        echo 'Shared fixture requires the isolated Runner Dart target' >&2; exit 1;
      }
      [ -z "${NSE_REAL_WORKLOAD:-}${NSE_FIXTURE_PATH:-}" ] || { echo 'Shared fixture cannot mix receiving fixtures' >&2; exit 1; }
      case " ${SWIFT_ACTIVE_COMPILATION_CONDITIONS:-} " in
        *' PEERLINK_SHARED_STORAGE_FOUNDATION '*) ;;
        *) echo 'Shared fixture requires native compile gate' >&2; exit 1 ;;
      esac
      NSE_TARGET=lib/app/background/ios_shared_storage_probe.dart
      NSE_DEFINES=("--dart-define=$(printf '%s' 'NSE_SHARED_STORAGE_FIXTURE=true' | base64 | tr -d '\n')")
      if [ "${NSE_RELAY_CATCHUP_FIXTURE:-}" = YES ]; then
        NSE_DEFINES+=("--dart-define=$(printf '%s' 'NSE_RELAY_CATCHUP_FIXTURE=true' | base64 | tr -d '\n')")
      fi
    fi
    if [ -n "${NSE_REAL_WORKLOAD:-}" ]; then
      case "$NSE_REAL_WORKLOAD" in W[1-9]) ;; *) echo "Invalid workload" >&2; exit 1 ;; esac
      case " ${SWIFT_ACTIVE_COMPILATION_CONDITIONS:-} " in
        *PEERLINK_NSE_ACCEPTANCE_METRICS*) ;;
        *) echo "Workload requires acceptance metrics build" >&2; exit 1 ;;
      esac
      NSE_TARGET=lib/app/background/ios_nse_real_workload_entrypoint.dart
      NSE_DEFINES=("--dart-define=$(printf '%s' "NSE_REAL_WORKLOAD=$NSE_REAL_WORKLOAD" | base64 | tr -d '\n')")
    fi
    if [ -n "${NSE_FIXTURE_PATH:-}" ]; then
      [ -n "${NSE_REAL_WORKLOAD:-}" ] || { echo 'Fixture requires workload' >&2; exit 1; }
      case " ${SWIFT_ACTIVE_COMPILATION_CONDITIONS:-} " in
        *' PEERLINK_NSE_LIFECYCLE '*) ;;
        *) echo 'Fixture requires lifecycle build' >&2; exit 1 ;;
      esac
      case "${NSE_LIFECYCLE_HOLD:-}" in
        ''|beforeChatCommit|afterCommit|relayResponse|ledgerBeforeAck|ackNetworkWait|partialCiphertext|ciphertextComplete|ciphertextStaged|mediaDecrypted) ;;
        *) echo 'Invalid lifecycle checkpoint' >&2; exit 1 ;;
      esac
      test -f "$NSE_FIXTURE_PATH/fixture.json"
      # assemble's legacy -d is comma-split by args before decoding. Pass each
      # encoded Dart define separately so additional flags cannot be discarded.
      NSE_DEFINES+=("--dart-define=$(printf '%s' 'NSE_RECOVERABLE_FIXTURE=true' | base64 | tr -d '\n')"
        "--dart-define=$(printf '%s' "NSE_LIFECYCLE_HOLD=${NSE_LIFECYCLE_HOLD:-}" | base64 | tr -d '\n')")
      case " ${SWIFT_ACTIVE_COMPILATION_CONDITIONS:-} " in
        *' PEERLINK_NSE_ACCEPTANCE_EXPIRY '*)
          NSE_DEFINES+=("--dart-define=$(printf '%s' 'NSE_ACTIVE_EXPIRY=true' | base64 | tr -d '\n')") ;;
      esac
    else
      case " ${SWIFT_ACTIVE_COMPILATION_CONDITIONS:-} " in
        *' PEERLINK_NSE_LIFECYCLE '*) echo 'Lifecycle build requires prepared fixture' >&2; exit 1 ;;
      esac
      [ -z "${NSE_LIFECYCLE_HOLD:-}" ] || { echo 'Hold requires fixture' >&2; exit 1; }
    fi
    mkdir -p "$NSE_OUTPUT"
    # The provider changed from SQLite to SQLCipher. Incremental assemble does
    # not remove the obsolete native asset from this target-owned output.
    rm -rf "$NSE_OUTPUT/native_assets/sqlite3.framework"
    "$FLUTTER_ROOT/bin/flutter" assemble --no-version-check --output="$NSE_OUTPUT" \
      -dTargetPlatform=ios -dTargetFile="$NSE_TARGET" "${NSE_DEFINES[@]}" \
      -dBuildMode="$NSE_MODE" -dConfiguration="$CONFIGURATION" \
      -dIosArchs="$ARCHS" -dSdkRoot="$SDKROOT" \
      -dTreeShakeIcons=false -dTrackWidgetCreation=false -dDartObfuscation=false \
      "${NSE_MODE}_ios_bundle_flutter_assets"
    # Flutter assemble unpacks the normal engine. Always replace it with the
    # SDK's extension-safe variant; never inherit Runner's engine or plugins.
    rsync -a --delete "$NSE_SAFE_ENGINE/" "$NSE_OUTPUT/Flutter.framework/"
    python3 tool/relocate_ios_nse_assets.py "$NSE_OUTPUT/App.framework/flutter_assets/NativeAssetsManifest.json"
    ;;
  embed)
    NSE_FIXTURE_DEST="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/NseFixture"
    # This generated test bundle must never survive switching back to ordinary.
    if [ -n "${NSE_FIXTURE_PATH:-}" ]; then
      case " ${SWIFT_ACTIVE_COMPILATION_CONDITIONS:-} " in
        *' PEERLINK_NSE_LIFECYCLE '*) ;;
        *) echo 'Fixture embedding requires lifecycle build' >&2; exit 1 ;;
      esac
      mkdir -p "$NSE_FIXTURE_DEST"
      rsync -a --delete "$NSE_FIXTURE_PATH/" "$NSE_FIXTURE_DEST/"
    elif [ -d "$NSE_FIXTURE_DEST" ]; then
      rm -rf "$NSE_FIXTURE_DEST"
    fi
    if [ "$NSE_MODE" = release ]; then
      python3 tool/ios_nse_framework_layout.py stage "$NSE_OUTPUT" \
        "$BUILT_PRODUCTS_DIR/PeerLinkNseFrameworks" \
        --executable "$TARGET_BUILD_DIR/$EXECUTABLE_PATH"
      exit
    fi
    NSE_DEST="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH"
    mkdir -p "$NSE_DEST"
    # Remove only the obsolete generated provider, never application storage.
    rm -rf "$NSE_DEST/sqlite3.framework"
    for NSE_FRAMEWORK in "$NSE_OUTPUT/App.framework" "$NSE_OUTPUT/Flutter.framework" \
      "$NSE_OUTPUT"/native_assets/*.framework; do
      [ -d "$NSE_FRAMEWORK" ] || continue
      NSE_NAME=$(basename "$NSE_FRAMEWORK")
      [ "$NSE_NAME" != sqlite3.framework ] || continue
      # Runner's RemoveHeadersOnCopy also strips nested framework headers and
      # modules. Strip BEFORE signing, or the embedded NSE seal becomes invalid.
      rsync -a --delete --delete-excluded --exclude Headers --exclude Modules \
        "$NSE_FRAMEWORK/" "$NSE_DEST/$NSE_NAME/"
      if [ "${CODE_SIGNING_ALLOWED:-NO}" != NO ] && [ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
        /usr/bin/codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" \
          --timestamp=none "$NSE_DEST/$NSE_NAME"
      fi
    done
    test -f "$NSE_DEST/sqlcipher.framework/sqlcipher"
    test -f "$NSE_DEST/App.framework/flutter_assets/NativeAssetsManifest.json"
    ;;
  embed-runner)
    [ "$NSE_MODE" = release ] || exit 0
    python3 tool/ios_nse_framework_layout.py embed \
      "$BUILT_PRODUCTS_DIR/PeerLinkNseFrameworks" \
      "$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH" --symbols "$DWARF_DSYM_FOLDER_PATH"
    for NSE_NAME in PeerLinkNseApp PeerLinkNseFlutter PeerLinkNseSqlcipher PeerLinkNseObjectiveC; do
      if [ "${CODE_SIGNING_ALLOWED:-NO}" != NO ] && [ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
        /usr/bin/codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" \
          --timestamp=none "$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH/$NSE_NAME.framework"
      fi
    done
    ;;
  *) echo "Expected build, embed or embed-runner" >&2; exit 1 ;;
esac
