#!/usr/bin/env bash
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.
# SPDX-License-Identifier: MPL-2.0
set -euo pipefail
cd "$(dirname "$0")/.."
bash tool/check_ios_native_tests.sh
NSE_CHECK_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/peerlink-nse-check.XXXXXX")
python3 -B tool/check_ios_nse_readiness.py --project-only
plutil -lint ios/PeerLinkNotificationService/Info.plist ios/Runner.xcodeproj/project.pbxproj
NSE_FLUTTER_ROOT=$(sed -n 's/^FLUTTER_ROOT=//p' ios/Flutter/Generated.xcconfig)
NSE_ENGINE_FRAMEWORKS="$NSE_FLUTTER_ROOT/bin/cache/artifacts/engine/ios-release/extension_safe/Flutter.xcframework/ios-arm64"
if [ ! -d "$NSE_ENGINE_FRAMEWORKS/Flutter.framework" ]; then
  echo "Missing extension-safe Flutter release engine" >&2
  exit 1
fi
NSE_SDK_ROOT=$(xcrun --sdk iphoneos --show-sdk-path)
NSE_SIMULATOR_SDK_ROOT=$(xcrun --sdk iphonesimulator --show-sdk-path)
xcrun --sdk iphonesimulator swiftc -warnings-as-errors -typecheck \
  -target arm64-apple-ios15.0-simulator -sdk "$NSE_SIMULATOR_SDK_ROOT" \
  -module-cache-path "$NSE_CHECK_ROOT/swift-cache" -D DEBUG -D PEERLINK_SIMULATOR_STORAGE_TEST \
  ios/PeerLinkNotificationService/NotificationDeliverySession.swift \
  ios/PeerLinkNotificationService/SharedStorageFoundation.swift
if xcrun --sdk iphoneos swiftc -typecheck \
  -target arm64-apple-ios15.0 -sdk "$NSE_SDK_ROOT" \
  -module-cache-path "$NSE_CHECK_ROOT/swift-cache" -D DEBUG -D PEERLINK_SIMULATOR_STORAGE_TEST \
  ios/PeerLinkNotificationService/SharedStorageFoundation.swift > "$NSE_CHECK_ROOT/forbidden-device.log" 2>&1; then
  echo "Simulator protection mode unexpectedly compiled for device" >&2; exit 1
fi
grep -q 'Simulator storage testing requires a Debug Simulator build' "$NSE_CHECK_ROOT/forbidden-device.log"
if xcrun --sdk iphonesimulator swiftc -typecheck \
  -target arm64-apple-ios15.0-simulator -sdk "$NSE_SIMULATOR_SDK_ROOT" \
  -module-cache-path "$NSE_CHECK_ROOT/swift-cache" -D PEERLINK_SIMULATOR_STORAGE_TEST \
  ios/PeerLinkNotificationService/SharedStorageFoundation.swift > "$NSE_CHECK_ROOT/forbidden-release.log" 2>&1; then
  echo "Simulator protection mode unexpectedly compiled without DEBUG" >&2; exit 1
fi
grep -q 'Simulator storage testing requires a Debug Simulator build' "$NSE_CHECK_ROOT/forbidden-release.log"
echo "Simulator storage mode compile isolation: PASS (device/non-Debug rejected)"
xcrun --sdk iphoneos swiftc -warnings-as-errors \
  -target arm64-apple-ios15.0 -sdk "$NSE_SDK_ROOT" \
  -module-cache-path "$NSE_CHECK_ROOT/swift-cache" -D PEERLINK_NSE_ACCEPTANCE_TOKEN_EXPORT \
  -typecheck ios/Runner/NseOperatorTokenArtifact.swift
xcrun --sdk iphoneos swiftc -application-extension -warnings-as-errors \
  -target arm64-apple-ios15.0 -sdk "$NSE_SDK_ROOT" \
  -module-cache-path "$NSE_CHECK_ROOT/swift-cache" -F "$NSE_ENGINE_FRAMEWORKS" \
  -typecheck test/native/ios/extension_engine_compile_probe.swift
echo "Extension-safe headless Flutter API compile audit: PASS (not an execution proof)"
for NSE_ADMISSION_MODE in normal expiry; do
  NSE_ADMISSION_FLAGS=(-D PEERLINK_PRODUCTION_SHARED_STORAGE -D PEERLINK_NSE_PRODUCTION_ADMISSION)
  if [ "$NSE_ADMISSION_MODE" = expiry ]; then NSE_ADMISSION_FLAGS+=(-D PEERLINK_NSE_ACCEPTANCE_EXPIRY); fi
  xcrun --sdk iphoneos swiftc -application-extension -warnings-as-errors \
    -target arm64-apple-ios15.0 -sdk "$NSE_SDK_ROOT" \
    -module-cache-path "$NSE_CHECK_ROOT/swift-cache" -F "$NSE_ENGINE_FRAMEWORKS" \
    "${NSE_ADMISSION_FLAGS[@]}" -typecheck ios/PeerLinkNotificationService/*.swift
done
 xcrun --sdk iphoneos swiftc -application-extension -warnings-as-errors \
  -target arm64-apple-ios15.0 -sdk "$NSE_SDK_ROOT" \
  -module-cache-path "$NSE_CHECK_ROOT/swift-cache" -F "$NSE_ENGINE_FRAMEWORKS" \
  -D PEERLINK_PRODUCTION_SHARED_STORAGE -D PEERLINK_NSE_PRODUCTION_CATCHUP \
  -typecheck ios/PeerLinkNotificationService/*.swift
echo "Production catch-up native compile audit: PASS (not device acceptance)"
for acceptance_mode in TIMEOUT EXPIRY; do
  xcrun --sdk iphoneos swiftc -application-extension -warnings-as-errors \
    -target arm64-apple-ios15.0 -sdk "$NSE_SDK_ROOT" \
    -module-cache-path "$NSE_CHECK_ROOT/swift-cache" -F "$NSE_ENGINE_FRAMEWORKS" \
    -D PEERLINK_NSE_ACCEPTANCE_METRICS -D "PEERLINK_NSE_ACCEPTANCE_$acceptance_mode" \
    -typecheck ios/PeerLinkNotificationService/*.swift
done
xcrun --sdk iphoneos swiftc -application-extension -warnings-as-errors \
  -target arm64-apple-ios15.0 -sdk "$NSE_SDK_ROOT" \
  -module-cache-path "$NSE_CHECK_ROOT/swift-cache" -F "$NSE_ENGINE_FRAMEWORKS" \
  -D PEERLINK_NSE_ACCEPTANCE_METRICS -D PEERLINK_NSE_LIFECYCLE \
  -D PEERLINK_NSE_ACCEPTANCE_EXPIRY \
  -typecheck ios/PeerLinkNotificationService/*.swift
echo "Isolated acceptance memory/timeout/expiry compile audit: PASS"
xcrun --sdk iphoneos swiftc -application-extension -warnings-as-errors \
  -target arm64-apple-ios15.0 -sdk "$NSE_SDK_ROOT" \
  -module-cache-path "$NSE_CHECK_ROOT/swift-cache" -F "$NSE_ENGINE_FRAMEWORKS" \
  -D PEERLINK_SHARED_STORAGE_FOUNDATION \
  -D PEERLINK_NSE_RELAY_CATCHUP \
  -typecheck ios/PeerLinkNotificationService/*.swift
echo "Isolated shared-storage native compile audit: PASS (not entitlement/device proof)"
xcrun --sdk iphoneos swiftc -application-extension -warnings-as-errors \
  -target arm64-apple-ios15.0 -sdk "$NSE_SDK_ROOT" \
  -module-cache-path "$NSE_CHECK_ROOT/swift-cache" -F "$NSE_ENGINE_FRAMEWORKS" \
  -D PEERLINK_PRODUCTION_SHARED_STORAGE \
  -typecheck ios/PeerLinkNotificationService/*.swift
echo "Production shared foundation compile audit: PASS (catch-up disabled)"
for configuration in Debug Profile Release; do
  if ! xcodebuild -project ios/Runner.xcodeproj -scheme PeerLinkNotificationService \
    -configuration "$configuration" -sdk iphoneos \
    -derivedDataPath "$NSE_CHECK_ROOT/build" CODE_SIGNING_ALLOWED=NO \
    build analyze > "$NSE_CHECK_ROOT/$configuration.log" 2>&1; then
    tail -n 60 "$NSE_CHECK_ROOT/$configuration.log"
    exit 1
  fi
  echo "NSE $configuration unsigned build/analyze: PASS"
  NSE_PRODUCTS="$NSE_CHECK_ROOT/build/Build/Products/$configuration-iphoneos"
  NSE_BUNDLE="$NSE_PRODUCTS/PeerLinkNotificationService.appex"
  NSE_PACKAGING_FLAGS=(--mode "$(echo "$configuration" | tr '[:upper:]' '[:lower:]')")
  if [ "$configuration" = Release ]; then
    NSE_PACKAGING_FLAGS+=(--allow-production-catchup)
    NSE_AUDIT_CONTAINER="$NSE_CHECK_ROOT/UnsignedPackaging.app"
    mkdir -p "$NSE_AUDIT_CONTAINER/PlugIns"
    ditto "$NSE_BUNDLE" "$NSE_AUDIT_CONTAINER/PlugIns/PeerLinkNotificationService.appex"
    python3 tool/ios_nse_framework_layout.py embed \
      "$NSE_PRODUCTS/PeerLinkNseFrameworks" "$NSE_AUDIT_CONTAINER/Frameworks"
    NSE_BUNDLE="$NSE_AUDIT_CONTAINER/PlugIns/PeerLinkNotificationService.appex"
  fi
  python3 tool/check_ios_nse_packaging.py "$NSE_BUNDLE" \
    "${NSE_PACKAGING_FLAGS[@]}"
done
echo "Logs: $NSE_CHECK_ROOT"
echo "Unsigned build/packaging/native lifecycle PASS; signed readiness uses a separate audit; real device AOT/APNs/memory remain pending."
