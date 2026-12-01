# SPDX-License-Identifier: MPL-2.0
"""Adversarial keyless forensic fixtures; no device or secure-store access."""
import importlib.util
import json
from pathlib import Path
import sqlite3
import struct
import tempfile
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location(
    "container_audit", Path(__file__).resolve().parents[2] / "tool/audit_storage_container.py"
)
AUDIT = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(AUDIT)


class ContainerAuditTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        for name in ("Library", "Documents", "tmp"):
            (self.root / name).mkdir()
        self.canonical = self.root / "Library/Application Support/peerlink"
        # Deliberately unreadable structural candidate, NOT proof of SQLCipher.
        self.write("database/peerlink.sqlite", b"\xa5" * 4096)

    def write(self, name, data, outside=False):
        path = (self.root if outside else self.canonical) / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        return path

    def run_audit(self, **kwargs):
        return AUDIT.audit(self.root, "ios", **kwargs)

    def test_structural_candidates_never_close_acceptance(self):
        report = self.run_audit()
        self.assertEqual(report["status"], "PASS_FILESYSTEM_ONLY")
        self.assertEqual(report["acceptance"], "PENDING_DEVICE_AND_OWNER_EVIDENCE")
        self.assertIn("media_authentication", report["not_verified"])
        self.assertIn("export_completeness", report["not_verified"])

    def test_plain_sqlite_is_readable_without_key_and_audit_is_read_only(self):
        database = self.canonical / "database/peerlink.sqlite"
        database.unlink()
        with sqlite3.connect(database) as connection:
            connection.execute("CREATE TABLE private_messages(body TEXT)")
            connection.execute("INSERT INTO private_messages VALUES ('private-canary')")
        before = database.read_bytes()
        report = self.run_audit(indicators=(b"private-canary",))
        self.assertEqual(report["issues"]["canonical_database_readable_without_key"], 1)
        self.assertEqual(report["issues"]["known_plaintext_indicator_found"], 1)
        self.assertEqual(before, database.read_bytes())
        self.assertFalse(Path(str(database) + "-wal").exists())
        self.assertNotIn("private-canary", json.dumps(report))

    def test_partial_export_fails(self):
        (self.root / "Documents").rmdir()
        self.assertIn("incomplete_export", self.run_audit()["issues"])

    def test_managed_plaintext_lease_is_not_mislabeled_as_legacy_root(self):
        self.write("tmp/peerlink-media-v1/runtime-example/object.bin", b"\xff\xd8\xffphoto", outside=True)
        report = self.run_audit()
        self.assertNotIn("legacy_root_remaining", report["issues"])
        self.assertIn("plaintext_media_requires_review", report["issues"])

    def test_missing_canonical_database_fails(self):
        (self.canonical / "database/peerlink.sqlite").unlink()
        self.assertIn("canonical_database_missing", self.run_audit()["issues"])

    def test_legacy_state_picker_media_and_backups_fail(self):
        self.write("secure_storage/peerlink.settings.json", b'{"privateKey":"secret"}')
        self.write("Documents/picked_images/private-peer.jpg", b"\xff\xd8\xffphoto", outside=True)
        self.write("tmp/.peerlink.pre-migration-v2/old", b"old", outside=True)
        report = self.run_audit()
        for reason in ("legacy_state_remaining", "picker_original_remaining",
                       "plaintext_media_requires_review", "plaintext_json_requires_review",
                       "private_marker_requires_review", "legacy_root_remaining"):
            self.assertIn(reason, report["issues"])
        self.assertNotIn("private-peer", json.dumps(report))
        self.assertNotIn("secret", json.dumps(report["issues"]))

    def test_plaintext_indicator_crosses_stream_boundary(self):
        self.write("migration/canonical-database-v1", b"x" * (1024 * 1024 - 4) + b"private-canary")
        self.assertIn("known_plaintext_indicator_found",
                      self.run_audit(indicators=(b"private-canary",))["issues"])

    def test_link_does_not_read_external_private_data(self):
        external = self.root.parent / (self.root.name + "-external")
        external.write_bytes(b"external-private-canary")
        self.addCleanup(external.unlink)
        (self.canonical / "escape").symlink_to(external)
        report = self.run_audit(indicators=(b"external-private-canary",))
        self.assertIn("link_or_special_entry", report["issues"])
        self.assertNotIn("known_plaintext_indicator_found", report["issues"])

    def test_root_link_never_scans_target(self):
        link = self.root / "alias"
        link.symlink_to(self.canonical, target_is_directory=True)
        report = AUDIT.audit(link, "ios")
        self.assertEqual(report["counts"], {})
        self.assertIn("invalid_export_root", report["issues"])

    def test_fifo_never_blocks(self):
        import os
        os.mkfifo(self.canonical / "fifo")
        self.assertIn("link_or_special_entry", self.run_audit()["issues"])

    def test_opaque_media_shape_and_shard(self):
        object_id = "a1" * 16
        content = b"PLM1" + b"n" * 12 + struct.pack(">QI", 3, 1048576) + b"abc" + b"t" * 16
        self.write(f"media/objects/a1/{object_id}.plm", content)
        self.assertEqual(self.run_audit()["status"], "PASS_FILESYSTEM_ONLY")
        self.write(f"media/objects/b2/{object_id}.plm", content)
        report = self.run_audit()
        self.assertIn("non_opaque_media_path", report["issues"])
        self.assertIn("duplicate_ciphertext_object", report["issues"])

    def test_truncated_or_wrong_chunk_media_fails(self):
        for chunk, payload in ((1048576, b"short"), (0, b"abc" + b"t" * 16)):
            with self.subTest(chunk=chunk):
                self.write("media/objects/a1/" + "a1" * 16 + ".plm",
                           b"PLM1" + b"n" * 12 + struct.pack(">QI", 3, chunk) + payload)
                self.assertIn("invalid_encrypted_media_shape", self.run_audit()["issues"])

    def test_unknown_empty_directory_and_binary_require_review(self):
        (self.canonical / "private-peer-id").mkdir()
        self.write("Library/Caches/arbitrary", b"\xa5" * 24, outside=True)
        report = self.run_audit()
        self.assertIn("unclassified_canonical_directory", report["issues"])
        self.assertIn("noncanonical_file_requires_review", report["issues"])
        self.assertNotIn("private-peer-id", json.dumps(report))

    def test_limits_fail_closed(self):
        with patch.object(AUDIT, "MAX_FILE_BYTES", 2):
            self.assertIn("scan_byte_limit", self.run_audit()["issues"])
        with patch.object(AUDIT, "MAX_ENTRIES", 1):
            self.assertIn("scan_entry_or_time_limit", self.run_audit()["issues"])
        self.assertIn("scan_entry_or_time_limit", self.run_audit(deadline_seconds=-1)["issues"])

    def test_android_container_contract(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            for name in ("files", "cache", "shared_prefs"):
                (root / name).mkdir()
            target = root / "files/peerlink/database/peerlink.sqlite"
            target.parent.mkdir(parents=True)
            target.write_bytes(b"\xa5" * 4096)
            self.assertEqual(AUDIT.audit(root, "android")["status"], "PASS_FILESYSTEM_ONLY")


if __name__ == "__main__":
    unittest.main()
