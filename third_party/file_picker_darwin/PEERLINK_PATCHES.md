# file_picker_darwin 2.1.0 — scoped iOS picker copies

Upstream: https://github.com/vicajilau/flutter_file_picker/tree/main/packages/file_picker_darwin
License: MIT (see LICENSE). Only runtime sources and package metadata vendored.
The workspace-only `resolution` setting is omitted for the path dependency.

iOS `copyToTemporaryDirectory` creates `tmp/peerlink-picker-v1/<UUID>/<name>`.
It never removes an existing `tmp/<name>`, preventing cross-operation collisions.
The existing CanonicalMediaStore receives typed SDK provenance, imports with a
durable encrypted recovery reference, authenticates the canonical equivalent,
then retires just the returned copy. Empty operation directories are retained;
unknown/partial SDK outputs are preserved. No global temporary cleanup is used.
macOS external source semantics and plugin channel API remain unchanged.

Partial copy/error before a returned path and OS-internal transcoding remain
unattributed. This patch does not claim crash-safe OS temp retention or native
device acceptance. Production App Group/NSE migration is outside this patch.
