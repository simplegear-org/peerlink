"""No filesystem-only restore of a profile whose keys remain device-bound."""
from pathlib import Path
import unittest
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]
ANDROID = ROOT / 'android/app/src/main'
NS = '{http://schemas.android.com/apk/res/android}'
DOMAINS = {'root', 'file', 'database', 'sharedpref', 'external',
           'device_root', 'device_file', 'device_database', 'device_sharedpref'}


class AndroidBackupPolicyTest(unittest.TestCase):
    def test_manifest_disables_backup_and_wires_both_platform_formats(self):
        app = ET.parse(ANDROID / 'AndroidManifest.xml').getroot().find('application')
        self.assertEqual(app.get(NS + 'allowBackup'), 'false')
        self.assertEqual(app.get(NS + 'fullBackupContent'), '@xml/backup_rules')
        self.assertEqual(app.get(NS + 'dataExtractionRules'), '@xml/data_extraction_rules')

    def test_every_transport_excludes_ce_de_sdk_and_external_artifacts(self):
        legacy = ET.parse(ANDROID / 'res/xml/backup_rules.xml').getroot()
        modern = ET.parse(ANDROID / 'res/xml/data_extraction_rules.xml').getroot()
        self.assertEqual(legacy.tag, 'full-backup-content')
        self.assertEqual(modern.tag, 'data-extraction-rules')
        self.assertEqual({node.tag for node in modern}, {'cloud-backup', 'device-transfer'})
        for policy in [legacy, *modern]:
            with self.subTest(transport=policy.tag):
                self.assertFalse(policy.findall('include'))
                self.assertEqual({node.get('domain') for node in policy}, DOMAINS)
                self.assertTrue(all(node.tag == 'exclude' and node.get('path') == '.'
                                    for node in policy))


if __name__ == '__main__':
    unittest.main()
