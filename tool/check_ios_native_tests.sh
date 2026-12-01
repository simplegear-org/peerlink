#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Host-only synthetic native tests. No app build, signing, Simulator or device.
set -euo pipefail
cd "$(dirname "$0")/.."
if [ "$(uname -s)" != Darwin ]; then
  echo 'native_test stage=platform result=failed reason=macos_required' >&2
  exit 1
fi
NSE_HOST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/peerlink-native-host.XXXXXX")
trap 'rm -rf "$NSE_HOST_ROOT"' EXIT

swift_test() {
  local name="$1"
  shift
  echo "native_test case=$name stage=compile result=start"
  if ! xcrun swiftc -module-cache-path "$NSE_HOST_ROOT/cache" "$@" -o "$NSE_HOST_ROOT/$name"; then
    echo "native_test case=$name stage=compile result=failed reason=compiler_failed" >&2
    return 1
  fi
  echo "native_test case=$name stage=execute result=start"
  if ! "$NSE_HOST_ROOT/$name"; then
    echo "native_test case=$name stage=execute result=failed reason=contract_failed" >&2
    return 1
  fi
  echo "native_test case=$name stage=execute result=success"
}

python3 -B -m unittest discover -s test/native/ios -p '*_test.py' -v
swift_test storage-protection \
  plugins/peerlink_storage_protection/ios/Classes/StorageProtectionPath.swift \
  test/native/ios/storage_protection_path_test.swift
swift_test protected-export -D PEERLINK_NSE_PRODUCTION_ADMISSION \
  ios/PeerLinkNotificationService/NotificationDeliverySession.swift \
  ios/PeerLinkNotificationService/SharedStorageFoundation.swift \
  test/native/ios/nse_protected_diagnostic_export_test.swift
swift_test shared-storage \
  ios/PeerLinkNotificationService/NotificationDeliverySession.swift \
  ios/PeerLinkNotificationService/SharedStorageFoundation.swift \
  test/native/ios/shared_storage_foundation_test.swift
swift_test root-fault \
  ios/PeerLinkNotificationService/NotificationDeliverySession.swift \
  ios/PeerLinkNotificationService/SharedStorageFoundation.swift \
  test/native/ios/shared_storage_root_fault_test.swift
echo 'native_test case=overlap stage=compile result=start'
xcrun swiftc -module-cache-path "$NSE_HOST_ROOT/cache" \
  ios/PeerLinkNotificationService/NotificationDeliverySession.swift \
  ios/PeerLinkNotificationService/SharedStorageFoundation.swift \
  test/native/ios/shared_storage_overlap_worker.swift -o "$NSE_HOST_ROOT/overlap"
python3 -B tool/check_shared_storage_overlap.py "$NSE_HOST_ROOT/overlap"
swift_test token -D PEERLINK_NSE_ACCEPTANCE_TOKEN_EXPORT \
  ios/Runner/NseOperatorTokenArtifact.swift test/native/ios/nse_operator_token_artifact_test.swift
swift_test session \
  ios/PeerLinkNotificationService/NotificationDeliverySession.swift \
  test/native/ios/notification_delivery_session_test.swift
swift_test readiness \
  ios/PeerLinkNotificationService/NotificationDeliverySession.swift \
  test/native/ios/storage_migration_readiness_test.swift
swift_test delivery \
  ios/PeerLinkNotificationService/NotificationDeliverySession.swift \
  ios/PeerLinkNotificationService/NotificationProbeDelivery.swift \
  test/native/ios/notification_probe_delivery_test.swift
echo 'native_test stage=host_suite result=success'
