#!/usr/bin/env python3
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.
# SPDX-License-Identifier: MPL-2.0
"""Give hook-produced framework paths the extension's own dyld rpath prefix."""
import json
import sys
from pathlib import Path


def relocate(path: Path) -> None:
    manifest = json.loads(path.read_text())
    for assets in manifest["native-assets"].values():
        for entry in assets.values():
            kind, name = entry
            relative = name.removeprefix("@rpath/")
            if kind != "absolute" or ".framework/" not in relative or Path(relative).is_absolute() or ".." in Path(relative).parts:
                raise ValueError("NSE accepts only bundled hook-produced frameworks")
            entry[1] = f"@rpath/{relative}"
    staging = path.with_suffix(".tmp")
    staging.write_text(json.dumps(manifest, separators=(",", ":")))
    staging.replace(path)


if __name__ == "__main__":
    relocate(Path(sys.argv[1]))
