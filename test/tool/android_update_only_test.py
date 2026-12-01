# SPDX-License-Identifier: MPL-2.0
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[2]
MOCK = '''#!/usr/bin/env python3
import json, os, sys, re
from pathlib import Path
role = Path(sys.argv[0]).name
args = sys.argv[1:]
with open(os.environ['CALL_LOG'], 'a') as out:
    out.write(json.dumps([role, *args]) + '\\n')
if role == 'adb':
    if 'pm' in args:
        if os.environ.get('NO_PACKAGE') != '1': print('package:/data/app/base.apk')
    elif 'install' in args and os.environ.get('INSTALL_ERROR'):
        print(os.environ['INSTALL_ERROR'], file=sys.stderr)
        sys.exit(1)
elif role == 'flutter' and os.environ.get('BUILD_FAIL') == '1':
    sys.exit(1)
elif role == 'aapt':
    package = os.environ.get('APK_PACKAGE', 'org.simplegear.peerlinkapp')
    version = re.search(r'^version:\\s*(\\d+\\.\\d+\\.\\d+)\\+(\\d+)\\s*$',
                        Path('pubspec.yaml').read_text(), re.M)
    code = os.environ.get('APK_CODE', version[2])
    name = os.environ.get('APK_NAME', version[1])
    print("package: name='%s' versionCode='%s' versionName='%s'" % (package, code, name))
'''

class AndroidUpdateOnlyTest(unittest.TestCase):
    def run_scenario(self, **overrides):
        with tempfile.TemporaryDirectory(prefix='peerlink-update-only-') as directory:
            root = Path(directory)
            for name in ['adb', 'flutter', 'aapt']:
                binary = root / name
                binary.write_text(MOCK)
                binary.chmod(0o755)
            log = root / 'calls.jsonl'
            apk = root / 'app.apk'
            apk.write_bytes(b'fixture')
            env = dict(os.environ, ADB_BIN=str(root / 'adb'),
                       FLUTTER_BIN=str(root / 'flutter'), AAPT_BIN=str(root / 'aapt'),
                       PEERLINK_ANDROID_APK=str(apk), CALL_LOG=str(log), **overrides)
            result = subprocess.run(['bash', str(REPO / 'tool/run_android_update_only.sh'),
                                     'test-device'], env=env, capture_output=True, text=True)
            calls = [json.loads(line) for line in log.read_text().splitlines()]
            self.assertFalse(any('uninstall' in call or 'clear' in call or '-d' in call for call in calls))
            return result, calls

    def test_success_updates_once_and_launches(self):
        result, calls = self.run_scenario()
        self.assertEqual(result.returncode, 0, result.stderr)
        installs = [call for call in calls if 'install' in call]
        self.assertEqual(len(installs), 1)
        self.assertEqual(installs[0][3:5], ['install', '-r'])
        self.assertEqual(calls[-1][3:6], ['shell', 'am', 'start'])

    def test_missing_package_cannot_create_new_install(self):
        result, calls = self.run_scenario(NO_PACKAGE='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(len(calls), 1)

    def test_build_failure_does_not_install(self):
        result, calls = self.run_scenario(BUILD_FAIL='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any('install' in call for call in calls))

    def test_other_package_cannot_install_second_app(self):
        result, calls = self.run_scenario(APK_PACKAGE='org.other.app')
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any('install' in call for call in calls))

    def test_apk_override_version_is_rejected_before_install(self):
        for changed in [dict(APK_CODE='1'), dict(APK_CODE='2147483000'),
                        dict(APK_NAME='9.9.9')]:
            with self.subTest(changed=changed):
                result, calls = self.run_scenario(**changed)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(any('install' in call for call in calls))
                self.assertFalse(any('am' in call for call in calls))
                events = [json.loads(line) for line in result.stdout.splitlines() if line.startswith('{')]
                self.assertEqual(events[-1]['reason_code'], 'candidate_version_must_match_pubspec')
                self.assertEqual(events[-1]['level'], 'error')
                self.assertRegex(events[-1]['operation_id'], r'^[0-9a-f]{32}$')

    def test_signature_mismatch_stops_without_retry(self):
        result, calls = self.run_scenario(INSTALL_ERROR='INSTALL_FAILED_UPDATE_INCOMPATIBLE')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(sum('install' in call for call in calls), 1)
        self.assertFalse(any('am' in call for call in calls))

    def test_version_downgrade_stops_without_retry(self):
        result, calls = self.run_scenario(INSTALL_ERROR='INSTALL_FAILED_VERSION_DOWNGRADE')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(sum('install' in call for call in calls), 1)
        self.assertFalse(any('am' in call for call in calls))

if __name__ == '__main__':
    unittest.main()
