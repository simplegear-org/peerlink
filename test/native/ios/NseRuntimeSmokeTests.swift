// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// SPDX-License-Identifier: MPL-2.0

import Foundation
import UserNotifications
import XCTest

/// Logic test: executes the actual extension's packaged Debug Dart/native
/// assets. No Runner host or foreground Flutter entrypoint is involved.
/// Simulator JIT execution is not proof of device AOT or OS NSE memory limits.
final class NseRuntimeSmokeTests: XCTestCase {
  func testPackagedExtensionDartAndSqliteRoundTrip() throws {
    let tests = Bundle(for: NseRuntimeSmokeTests.self)
    let url = tests.bundleURL.appendingPathComponent("PeerLinkNotificationService.appex")
    let fixture = try XCTUnwrap(Bundle(url: url))
    let runtime = FlutterNotificationProbeRuntime(bundle: fixture)
    let temporaryRoot = FileManager.default.temporaryDirectory
    let existing = try Set(FileManager.default.contentsOfDirectory(atPath: temporaryRoot.path))
    let finished = expectation(description: "extension Dart and SQLite completion")
    let cleanup = expectation(description: "engine cleanup on next platform turn")
    let original = UNMutableNotificationContent()
    original.title = "probe"
    original.subtitle = "synthetic subtitle"
    original.body = "test-only"
    original.badge = 7
    var completions = 0
    let delivery = NotificationProbeDelivery<UNNotificationContent>(
      content: original, runtime: runtime
    ) {
      content, reason in
      completions += 1
      XCTAssertEqual(reason, "dart_sqlite_pass")
      XCTAssertEqual(content.title, original.title)
      XCTAssertEqual(content.subtitle, original.subtitle)
      XCTAssertEqual(content.body, original.body)
      XCTAssertEqual(content.badge, original.badge)
      finished.fulfill()
      DispatchQueue.main.async { cleanup.fulfill() }
    }
    delivery.start(deadline: 10)
    withExtendedLifetime(delivery) {
      wait(for: [finished, cleanup], timeout: 15)
      delivery.expire()
      XCTAssertEqual(completions, 1)
      let remaining =
        (try? FileManager.default.contentsOfDirectory(atPath: temporaryRoot.path)) ?? []
      XCTAssertTrue(
        remaining.filter { $0.hasPrefix("peerlink-nse-") && !existing.contains($0) }.isEmpty)
    }
  }

  func testMissingAssetsPreserveOriginalAlertExactlyOnce() {
    // The test bundle lacks the extension's Frameworks/App.framework.
    // Exercise the real runtime's asset failure, without starting an engine.
    assertFailurePreservesOriginalAlert(bundle: Bundle(for: Self.self))
  }

  func testMissingSqlcipherPreservesOriginalAlertExactlyOnce() throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try manager.createDirectory(at: root, withIntermediateDirectories: false)
    let tests = Bundle(for: Self.self)
    let source = tests.bundleURL.appendingPathComponent("PeerLinkNotificationService.appex")
    let fixture = root.appendingPathComponent("Probe.appex")
    try manager.copyItem(at: source, to: fixture)
    try manager.removeItem(at: fixture.appendingPathComponent("Frameworks/sqlcipher.framework"))
    assertFailurePreservesOriginalAlert(bundle: try XCTUnwrap(Bundle(url: fixture)))
    try manager.removeItem(at: root)
  }

  private func assertFailurePreservesOriginalAlert(bundle: Bundle) {
    let runtime = FlutterNotificationProbeRuntime(bundle: bundle)
    let original = UNMutableNotificationContent()
    original.title = "PeerLink probe"
    original.subtitle = "Synthetic alert only"
    original.body = "NSE feasibility test"
    original.badge = 1
    let finished = expectation(description: "original alert on asset failure")
    finished.assertForOverFulfill = true
    var completions = 0
    let delivery = NotificationProbeDelivery<UNNotificationContent>(
      content: original, runtime: runtime
    ) { content, reason in
      completions += 1
      XCTAssertEqual(reason, "dart_sqlite_fail")
      XCTAssertTrue(content === original)
      XCTAssertEqual(content.title, "PeerLink probe")
      XCTAssertEqual(content.subtitle, "Synthetic alert only")
      XCTAssertEqual(content.body, "NSE feasibility test")
      XCTAssertEqual(content.badge, 1)
      finished.fulfill()
    }
    delivery.start(deadline: 10)
    withExtendedLifetime(delivery) {
      wait(for: [finished], timeout: 15)
      delivery.expire()
      delivery.supersede()
      delivery.start()
      XCTAssertEqual(completions, 1)
    }
  }
}
