# SPDX-License-Identifier: MPL-2.0
"""Exercise the production PushKit branches against a controllable CallKit reply."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


@unittest.skipUnless(sys.platform == 'darwin', 'Requires the Swift host toolchain')
class VoipReportTest(unittest.TestCase):
    def test_callkit_completion(self):
        root = Path(__file__).resolve().parents[3]
        source = (root / 'ios/Runner/AppDelegate.swift').read_text()
        methods = source[source.index('  private typealias ReportCompletion'):
                         source.index('  private func endSystemCall()')]
        fixture = Path(__file__).with_suffix('.swift').read_text()
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder)
            swift = path / 'Fixture.swift'
            swift.write_text(fixture.replace('// INSERT RUNNER REPORT METHODS', methods))
            exe = path / 'fixture'
            subprocess.run(['xcrun', 'swiftc', '-module-cache-path', str(path / 'cache'),
                            str(root / 'ios/PeerLinkNotificationService/NotificationDeliverySession.swift'),
                            str(swift), '-o', str(exe)], check=True)
            subprocess.run([str(exe)], check=True, timeout=15)
