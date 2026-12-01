# SPDX-License-Identifier: MPL-2.0
"""Compile the actual Runner projection with a synthetic-key macOS harness."""
from pathlib import Path
import subprocess
import tempfile
import unittest
import sys


@unittest.skipUnless(sys.platform == 'darwin', 'Requires macOS Security/CryptoKit and xcrun swiftc')
class NativeBlockedPeerProjectionTest(unittest.TestCase):
    def test_channel_rebind_and_fail_closed(self):
        root = Path(__file__).resolve().parents[3]
        source = (root / "ios/Runner/AppDelegate.swift").read_text()
        channel = "final class AccessControlChannel" + source.split(
            "final class AccessControlChannel", 1
        )[1].split("\nfinal class DeepLinkChannel", 1)[0]
        with tempfile.TemporaryDirectory(prefix="peerlink-native-channel-test-") as temp:
            generated = Path(temp) / "Channel.swift"
            generated.write_text("import Foundation\n" + channel)
            binary = Path(temp) / "fixture"
            subprocess.run([
                "xcrun", "swiftc", "-module-cache-path", str(Path(temp) / "module-cache"),
                str(generated), str(root / "test/native/ios/native_access_control_channel_test.swift"),
                "-o", str(binary),
            ], check=True)
            subprocess.run([str(binary)], check=True)

    def test_real_projection(self):
        root = Path(__file__).resolve().parents[3]
        source = (root / "ios/Runner/AppDelegate.swift").read_text()
        projection = source.split("struct NativeBlockedPeerProjection {", 1)[1]
        projection = "struct NativeBlockedPeerProjection {" + projection.split(
            "\nfinal class AccessControlChannel", 1
        )[0]
        with tempfile.TemporaryDirectory(prefix="peerlink-native-privacy-test-") as temp:
            generated = Path(temp) / "Projection.swift"
            generated.write_text("import Foundation\nimport Security\nimport CryptoKit\n" + projection)
            binary = Path(temp) / "fixture"
            subprocess.run([
                "xcrun", "swiftc", "-module-cache-path", str(Path(temp) / "module-cache"),
                str(generated), str(root / "test/native/ios/native_blocked_peer_projection_test.swift"),
                "-o", str(binary),
            ], check=True)
            subprocess.run([str(binary)], check=True)


if __name__ == "__main__":
    unittest.main()
