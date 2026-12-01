# SPDX-License-Identifier: MPL-2.0
import contextlib
import io
import json
from pathlib import Path
import plistlib
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tool'))
import ios_nse_framework_layout as layout
import collect_ios_archive_symbols as symbols


class NseContainerLayoutTests(unittest.TestCase):
    def bundle(self, path, identifier, executable=None):
        path.mkdir(parents=True, exist_ok=True)
        metadata = dict(CFBundleIdentifier=identifier)
        if executable:
            metadata['CFBundleExecutable'] = executable
            (path / executable).write_bytes(b'original-binary')
        (path / 'Info.plist').write_bytes(plistlib.dumps(metadata))
        return path

    def test_apple_rejections_detect_nested_frameworks_and_duplicate_identifiers(self):
        with tempfile.TemporaryDirectory() as tmp:
            app = self.bundle(Path(tmp) / 'Runner.app', 'app')
            ext = self.bundle(app / 'PlugIns/NSE.appex', 'extension')
            self.bundle(app / 'Frameworks/Flutter.framework', 'io.flutter.flutter')
            nested = self.bundle(ext / 'Frameworks/Flutter.framework', 'io.flutter.flutter')
            with self.assertRaisesRegex(AssertionError, 'bundle_identifier_collision'):
                layout.check_structure(app)
            (nested / 'Info.plist').write_bytes(plistlib.dumps(dict(CFBundleIdentifier='unique')))
            with self.assertRaisesRegex(AssertionError, 'nse_nested_frameworks'):
                layout.check_structure(app)

    def test_invalid_framework_identifier_is_rejected_before_xcode_validation(self):
        with tempfile.TemporaryDirectory() as tmp:
            app = self.bundle(Path(tmp) / 'Runner.app', 'app')
            self.bundle(app / 'Frameworks/Nse.framework', 'app.nse.objective_c')
            with self.assertRaisesRegex(AssertionError, 'bundle_identifier_invalid'):
                layout.check_structure(app)

    def source(self, root):
        output = root / 'generated'
        for old in layout.NAMES:
            relative = f'{old}.framework' if old in ('App', 'Flutter') else f'native_assets/{old}.framework'
            framework = self.bundle(output / relative, 'original.' + old, old)
            (framework / 'Headers').mkdir()
            (framework / 'Headers/test.h').write_text('header')
        assets = output / 'App.framework/flutter_assets'
        assets.mkdir()
        (assets / 'NativeAssetsManifest.json').write_text(json.dumps({'native-assets': {'ios_arm64': {
            'sqlite': ['absolute', '@rpath/sqlcipher.framework/sqlcipher'],
            'objc': ['absolute', '@rpath/objective_c.framework/objective_c']}}}))
        symbols = output / 'App.framework.dSYM/Contents/Resources/DWARF'
        symbols.mkdir(parents=True)
        (symbols / 'App').write_bytes(b'original-symbols')
        return output

    def test_separate_nse_images_assets_symbols_and_parent_layout(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            output = self.source(root)
            stage = root / 'products/PeerLinkNseFrameworks'
            app = self.bundle(root / 'Runner.app', 'app')
            ext = self.bundle(app / 'PlugIns/NSE.appex', 'extension', 'NSE')
            metadata = plistlib.loads((ext / 'Info.plist').read_bytes())
            metadata['PeerLinkNseFrameworkLayout'] = 'container'
            (ext / 'Info.plist').write_bytes(plistlib.dumps(metadata))
            with patch.object(layout, 'rewrite_binary') as rewrite:
                layout.stage(output, stage, ext / 'NSE')
                self.assertEqual(rewrite.call_count, 5)
            layout.embed(stage, app / 'Frameworks', root / 'dSYMs')
            layout.check_structure(app)
            for old, new in layout.NAMES.items():
                target = app / f'Frameworks/{new}.framework'
                values = plistlib.loads((target / 'Info.plist').read_bytes())
                self.assertEqual(values['CFBundleIdentifier'], layout.PREFIX + old.lower().replace('_', '-'))
                self.assertEqual(values['CFBundleExecutable'], new)
                self.assertEqual((target / new).read_bytes(), b'original-binary')
                self.assertFalse((target / 'Headers').exists())
            self.assertEqual(layout.snapshot_for(ext), app / 'Frameworks/PeerLinkNseApp.framework/PeerLinkNseApp')
            manifest = json.loads((layout.snapshot_for(ext).parent / 'flutter_assets/NativeAssetsManifest.json').read_text())
            self.assertEqual(manifest['native-assets']['ios_arm64']['sqlite'][1],
                             '@rpath/PeerLinkNseSqlcipher.framework/PeerLinkNseSqlcipher')
            self.assertEqual((root / 'dSYMs/PeerLinkNseApp.framework.dSYM/Contents/Resources/DWARF/PeerLinkNseApp').read_bytes(), b'original-symbols')
            self.assertTrue((output / 'App.framework/App').exists())

    def test_tool_failure_is_typed_correlated_and_does_not_print_paths(self):
        with tempfile.TemporaryDirectory() as tmp:
            secret = Path(tmp) / 'PRIVATE_CANARY'
            output = io.StringIO()
            arguments = ['tool', 'stage', str(secret), str(secret / 'PeerLinkNseFrameworks'),
                         '--executable', str(secret / 'missing')]
            with patch.object(sys, 'argv', arguments), contextlib.redirect_stdout(output):
                self.assertEqual(layout.main(), 1)
            self.assertNotIn('PRIVATE_CANARY', output.getvalue())
            events = [json.loads(line) for line in output.getvalue().splitlines()]
            self.assertEqual([x['result'] for x in events], ['started', 'failed'])
            self.assertEqual(events[0]['operation_id'], events[1]['operation_id'])
            self.assertEqual(events[1]['reason_code'], 'nse_executable_missing')
            self.assertEqual(events[1]['level'], 'error')

    def test_symbols_require_matching_uuid_and_preserve_renamed_image_identity(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            archive = root / 'Candidate.xcarchive'
            app = archive / 'Products/Applications/Runner.app'
            self.bundle(app / 'Frameworks/PeerLinkNseApp.framework', 'app.aot', 'PeerLinkNseApp')
            (app / 'Frameworks/PeerLinkNseApp.framework/PeerLinkNseApp').write_text('CORRECT')
            products = root / 'products'
            dwarf = products / 'App.framework.dSYM/Contents/Resources/DWARF/App'
            dwarf.parent.mkdir(parents=True)
            dwarf.write_text('MISMATCH')
            target = archive / 'dSYMs/PeerLinkNseApp.framework.dSYM/Contents/Resources/DWARF/PeerLinkNseApp'
            def read_uuid(path):
                return frozenset({(path.read_text(), 'arm64')})
            with patch.object(symbols, 'engine_symbols', return_value=None), patch.object(symbols, 'uuids', side_effect=read_uuid):
                self.assertEqual(symbols.collect(archive, products), ['PeerLinkNseApp'])
                self.assertFalse(target.exists())
                dwarf.write_text('CORRECT')
                self.assertEqual(symbols.collect(archive, products), [])
                self.assertEqual(target.read_text(), 'CORRECT')
                self.assertTrue(dwarf.exists())

    def test_symbols_failure_is_correlated_and_sanitized(self):
        output = io.StringIO()
        with patch.object(sys, 'argv', ['tool', '/PRIVATE_CANARY/no.xcarchive', '--products', '/PRIVATE_CANARY']), contextlib.redirect_stdout(output):
            self.assertEqual(symbols.main(), 1)
        self.assertNotIn('PRIVATE_CANARY', output.getvalue())
        events = [json.loads(line) for line in output.getvalue().splitlines()]
        self.assertEqual(events[0]['operation_id'], events[1]['operation_id'])
        self.assertEqual(events[1]['result'], 'failed')
        self.assertEqual(events[1]['reason_code'], 'archive_missing')
        self.assertEqual(events[1]['level'], 'error')

    def test_vendor_symbol_gap_stays_deferred_and_is_not_reported_as_success(self):
        output = io.StringIO()
        with patch.object(sys, 'argv', ['tool', 'A.xcarchive', '--products', 'products']), patch.object(symbols, 'collect', return_value=['WebRTC']), contextlib.redirect_stdout(output):
            self.assertEqual(symbols.main(), 0)
        terminal = json.loads(output.getvalue().splitlines()[-1])
        self.assertEqual(terminal['result'], 'deferred')
        self.assertEqual(terminal['reason_code'], 'webrtc_vendor_symbols_missing')
        self.assertEqual(terminal['level'], 'warning')

    def test_missing_nse_symbols_cannot_be_hidden_by_vendor_exception(self):
        output = io.StringIO()
        with patch.object(sys, 'argv', ['tool', 'A.xcarchive', '--products', 'products']), patch.object(symbols, 'collect', return_value=['WebRTC', 'PeerLinkNseApp']), contextlib.redirect_stdout(output):
            self.assertEqual(symbols.main(), 1)
        terminal = json.loads(output.getvalue().splitlines()[-1])
        self.assertEqual(terminal['result'], 'failed')
        self.assertEqual(terminal['reason_code'], 'framework_symbols_missing')


if __name__ == '__main__':
    unittest.main()
