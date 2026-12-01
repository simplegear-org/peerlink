# Disposable Simulator composition fixture

Uses the real `AppCompositionRoot → StorageService → IdentityService` and native
filesystem/Keychain/SQLCipher/PLM1 owners. No user data, historical container or
Keychain export is used. Build only Debug Simulator with the explicit existing
`PEERLINK_SIMULATOR_STORAGE_TEST=true` opt-in. This simulates missing Class C
attributes; it is not physical protection acceptance.

Create a new Simulator named `PeerLink-Tangash-Analyze-<suffix>`. The guarded
`tool/check_tangash_analyze_simulator.py` accepts an explicit booted Simulator
with that prefix and a Debug fixture artifact only. It does not boot, erase,
delete canonical files or invoke physical-device tools.

Select `test/fixtures/tangash_analyze/runner.dart` as the Flutter target.
Private baseline omits the Dart production-shared define and uses ordinary
Runner entitlements/default Keychain queries. Shared update adds
`PEERLINK_PRODUCTION_SHARED_STORAGE=true`, production shared entitlements and
the same Team/application/default Keychain identity. Supply the correct
AppIdentifierPrefix in the local Simulator xcconfig, and let Xcode generate
Simulator ad-hoc entitlements. Unsigned builds do not prove App Group admission.

The baseline creates one synthetic unread media message, contact/group, two
group-key versions, a 4096-byte PLM1 object and a real app log. It synchronizes
the badge through its normal owner after insertion, then freezes hashes of
seven domain tables, identity/account IDs, DB/media keys and media read-back.
Shared mode never seeds or creates replacement fixture data; comparison is strict.

Run the driver with `--simulator <disposable-id> --app <fixture.app>
--output <temporary-result.json>`. Run again with `--restart-only` for N+1
without another install. Results and baseline snapshots remain outside Git in
the synthetic container/selected temporary output. Only aggregate results are
printed; fixture errors include safe codes, not raw exceptions.
For private→shared/N+1 add `--expect-continuity`: the driver requires an existing
baseline comparison, shared mode and a complete relocation journal.

This is current private runtime format compatibility, not a claim to reproduce
the unknown historical source/dependencies or hardware ACL of Tangash 2302.
The production packaging checker rejects the fixture path/marker in AOT.
