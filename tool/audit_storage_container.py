#!/usr/bin/env python3
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.
# SPDX-License-Identifier: MPL-2.0
"""Read-only, keyless audit of a complete exported app data container.

Output contains counts/reason codes only. This is filesystem evidence, never
proof of migration completion, authenticated encryption or plaintext dedup.
"""
import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import stat
import struct
import time

MAX_ENTRIES = 100_000
MAX_FILE_BYTES = 2 * 1024**3
MAX_TOTAL_BYTES = 16 * 1024**3
OPAQUE_OBJECT = re.compile(r"media/objects/([a-f0-9]{2})/([a-f0-9]{32})\.plm\Z")
RECOVERY_DB = re.compile(r"database/recovery/source-[0-9]+\.sqlite\Z")
FIXED_FILES = {
    "migration/canonical-database-v1", ".ios-durable-root-v2",
    ".ios-post-rollback-history-v1",
    "secure_storage/box_mutations.sqlite",
    "secure_storage/box_mutations.sqlite-wal",
    "secure_storage/box_mutations.sqlite-shm",
    "secure_storage/box_mutations.sqlite-journal",
}
FIXED_DIRECTORIES = {
    "database", "database/recovery", "migration", "secure_storage", "media",
    "media/objects",
}
OPAQUE_SHARD = re.compile(r"media/objects/[a-f0-9]{2}\Z")
LEGACY_ROOTS = (
    "tmp/.peerlink", "tmp/peerlink", "Library/Caches/.peerlink",
    "Library/Caches/peerlink", "cache/.peerlink", "cache/peerlink", "files/.peerlink",
)


def is_legacy_path(relative):
    return (
        any(part.endswith((".pre-migration-v1", ".pre-migration-v2")) for part in relative.split("/"))
        or any(relative == root or relative.startswith(root + "/")
               or relative.startswith(root + ".pre-migration-v") for root in LEGACY_ROOTS)
    )


PRIVATE_MARKERS = tuple(
    b"-----BEGIN " + kind + b"PRIVATE KEY-----" for kind in (b"", b"EC ", b"RSA ")
) + (
    b'"privateKey"', b'"private_key"',
    b"peerlink.identity.private_key", b"peerlink.database.key.v1",
    b"peerlink.media.key.v1", b'"payload_json"', b'"fileDataBase64"',
    b'"identityBundle"', b'"group_keys"',
)


def plain_media(data):
    return (
        data.startswith((b"\xff\xd8\xff", b"\x89PNG\r\n\x1a\n", b"GIF87a",
                         b"GIF89a", b"OggS", b"fLaC", b"ID3", b"%PDF-"))
        or data[4:8] == b"ftyp"
        or (data[:4] == b"RIFF" and data[8:12] in (b"WEBP", b"WAVE", b"AVI "))
    )


def ordinary_sqlite_reads(path):
    # immutable prevents WAL/shm creation and uses only the exported snapshot.
    connection = None
    try:
        connection = sqlite3.connect(path.as_uri() + "?mode=ro&immutable=1", uri=True)
        connection.execute("SELECT count(*) FROM sqlite_master").fetchone()
        return True
    except sqlite3.DatabaseError:
        return False
    finally:
        if connection is not None:
            connection.close()


def audit(container, platform, indicators=(), deadline_seconds=120):
    if platform not in ("ios", "android"):
        raise ValueError("Unsupported platform")
    container = Path(container).absolute()
    issues, counts = Counter(), Counter()
    report = {"platform": platform, "scope": "keyless_exported_filesystem",
              "not_verified": ["export_completeness", "migration_phase_complete", "secure_store_key_absence",
                               "media_authentication", "plaintext_content_dedup",
                               "live_container_snapshot_consistency"]}
    started = time.monotonic()
    canonical_relative = ("Library/Application Support/peerlink" if platform == "ios"
                          else "files/peerlink")
    canonical = container / canonical_relative
    required = ("Library", "Documents", "tmp") if platform == "ios" else ("files", "cache", "shared_prefs")
    if container.is_symlink() or not container.is_dir():
        issues["invalid_export_root"] += 1
        report.update(status="FAIL", counts={}, issues=dict(issues),
                      acceptance="PENDING_DEVICE_AND_OWNER_EVIDENCE")
        return report
    for directory in required:
        candidate = container / directory
        if candidate.is_symlink() or not candidate.is_dir():
            issues["incomplete_export"] += 1
    if not (canonical / "database/peerlink.sqlite").is_file():
        issues["canonical_database_missing"] += 1
    encrypted_hashes = set()
    patterns = PRIVATE_MARKERS + tuple(indicators)
    overlap = max(map(len, patterns), default=1) - 1
    total_bytes = 0
    try:
        stack = [container]
        while stack:
            directory = stack.pop()
            with os.scandir(directory) as entries:
                for entry in entries:
                    counts["entries"] += 1
                    if counts["entries"] > MAX_ENTRIES or time.monotonic() - started > deadline_seconds:
                        raise TimeoutError
                    info = entry.stat(follow_symlinks=False)
                    relative = Path(entry.path).relative_to(container).as_posix()
                    if stat.S_ISLNK(info.st_mode) or not (stat.S_ISDIR(info.st_mode) or stat.S_ISREG(info.st_mode)):
                        issues["link_or_special_entry"] += 1
                        continue
                    historical = is_legacy_path(relative)
                    if historical:
                        issues["legacy_root_remaining"] += 1
                    canonical_prefix = canonical_relative + "/"
                    local = relative[len(canonical_prefix):] if relative.startswith(canonical_prefix) else None
                    if stat.S_ISDIR(info.st_mode):
                        if local is not None and local not in FIXED_DIRECTORIES and not OPAQUE_SHARD.fullmatch(local):
                            issues["unclassified_canonical_directory"] += 1
                        stack.append(Path(entry.path))
                        continue
                    counts["files"] += 1
                    if info.st_size > MAX_FILE_BYTES or total_bytes + info.st_size > MAX_TOTAL_BYTES:
                        issues["scan_byte_limit"] += 1
                        continue
                    total_bytes += info.st_size
                    if local is None:
                        # SDK/platform files need explicit review too; unknown binary
                        # content is not evidence of encryption or absence of secrets.
                        issues["noncanonical_file_requires_review"] += 1
                    is_db = local == "database/peerlink.sqlite" or bool(local and RECOVERY_DB.fullmatch(local))
                    match = OPAQUE_OBJECT.fullmatch(local or "")
                    if local is not None:
                        if local.startswith("media/objects/") and (match is None or match[1] != match[2][:2]):
                            issues["non_opaque_media_path"] += 1
                        elif not (match or is_db or local in FIXED_FILES or local in ("database/peerlink.sqlite-wal", "database/peerlink.sqlite-shm")):
                            issues["unclassified_canonical_file"] += 1
                    if relative.startswith("Documents/picked_images/"):
                        issues["picker_original_remaining"] += 1
                    if local and (local.startswith("sqlite/") or (local.startswith("secure_storage/") and local.endswith(".json"))):
                        issues["legacy_state_remaining"] += 1
                    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
                    with os.fdopen(os.open(entry.path, flags), "rb") as source:
                        current = os.fstat(source.fileno())
                        if (current.st_ino, current.st_size, current.st_mtime_ns) != (info.st_ino, info.st_size, info.st_mtime_ns) or not stat.S_ISREG(current.st_mode):
                            issues["snapshot_changed"] += 1
                            continue
                        head = source.read(64)
                        source.seek(0)
                        if head.startswith(b"SQLite format 3\x00"):
                            # Auxiliary SDK SQLite may be legitimate, so require review
                            # rather than silently allow it or call it private chat data.
                            issues["plaintext_sqlite_requires_review"] += 1
                        if plain_media(head):
                            issues["plaintext_media_requires_review"] += 1
                        if head.lstrip().startswith((b"{", b"[")):
                            issues["plaintext_json_requires_review"] += 1
                        if is_db:
                            counts["encrypted_database_candidates"] += 1
                            if info.st_size == 0 or info.st_size % 4096 != 0:
                                issues["invalid_database_shape"] += 1
                            if ordinary_sqlite_reads(Path(entry.path)):
                                issues["canonical_database_readable_without_key"] += 1
                        if match:
                            counts["opaque_media_objects"] += 1
                            valid = head.startswith(b"PLM1") and len(head) >= 28
                            if valid:
                                size, chunk = struct.unpack(">QI", head[16:28])
                                valid = chunk in (65536, 1048576)
                                if valid:
                                    chunks = max(1, (size + chunk - 1) // chunk)
                                    valid = chunks <= 0xffffffff and info.st_size == 28 + size + chunks * 16
                            if not valid:
                                issues["invalid_encrypted_media_shape"] += 1
                        digest = hashlib.sha256()
                        tail, found = b"", set()
                        consumed = 0
                        while True:
                            if time.monotonic() - started > deadline_seconds:
                                raise TimeoutError
                            block = source.read(1024 * 1024)
                            if not block:
                                break
                            consumed += len(block)
                            if consumed > info.st_size:
                                issues["snapshot_changed"] += 1
                                break
                            digest.update(block)
                            window = tail + block
                            for index, pattern in enumerate(patterns):
                                if pattern in window:
                                    found.add(index)
                            tail = window[-overlap:] if overlap else b""
                        if consumed != info.st_size:
                            issues["snapshot_changed"] += 1
                        after = os.fstat(source.fileno())
                        if (after.st_size, after.st_mtime_ns) != (info.st_size, info.st_mtime_ns):
                            issues["snapshot_changed"] += 1
                        if any(index < len(PRIVATE_MARKERS) for index in found):
                            issues["private_marker_requires_review"] += 1
                        if any(index >= len(PRIVATE_MARKERS) for index in found):
                            issues["known_plaintext_indicator_found"] += 1
                        if match:
                            fingerprint = digest.digest()
                            if fingerprint in encrypted_hashes:
                                issues["duplicate_ciphertext_object"] += 1
                            encrypted_hashes.add(fingerprint)
    except TimeoutError:
        issues["scan_entry_or_time_limit"] += 1
    except (OSError, ValueError):
        issues["unreadable_export"] += 1
    counts["scanned_bytes"] = total_bytes
    report.update(status="FAIL" if issues else "PASS_FILESYSTEM_ONLY",
                  counts=dict(sorted(counts.items())), issues=dict(sorted(issues.items())),
                  acceptance="PENDING_DEVICE_AND_OWNER_EVIDENCE")
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("container", type=Path)
    parser.add_argument("--platform", required=True, choices=("ios", "android"))
    parser.add_argument("--indicators", type=Path, help="Local UTF-8 known private strings, one per line; never echoed")
    args = parser.parse_args()
    try:
        indicators = ()
        if args.indicators:
            if args.indicators.stat().st_size > 64 * 1024:
                raise ValueError
            indicators = tuple(line for line in args.indicators.read_bytes().splitlines() if line)
            if any(len(line) < 8 for line in indicators):
                raise ValueError
        report = audit(args.container, args.platform, indicators)
    except (OSError, ValueError):
        report = {"status": "FAIL", "issues": {"invalid_input": 1}}
    print(json.dumps(report, sort_keys=True))
    return 0 if report["status"] == "PASS_FILESYSTEM_ONLY" else 1


if __name__ == "__main__":
    raise SystemExit(main())
