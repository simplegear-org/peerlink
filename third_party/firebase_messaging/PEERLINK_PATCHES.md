# Scoped FlutterFire notification persistence

Foreground delivery requires a resumed Flutter host and an unlocked keyguard.
Full-screen calls reuse the existing Flutter host; locked delivery keeps the
background path until unlock.

2026-10-22 cold delivery: the init provider registers a process-local native
Activity lifecycle observer. Foreground delivery requires a resumed Activity
and an unlocked keyguard; a receiver/headless engine's FOREGROUND process
importance is insufficient. Cold FCM therefore uses the existing background
executor instead of publishing to an unobserved foreground channel. The seam
holds only weak Activity references, retires them on pause/destroy, and replaces
its callback registration if the Application instance changes. No new runtime,
storage owner, payload cache, permissions or migration-gate bypass is introduced.
Robolectric covers the actual cold receiver dispatch, resumed/paused Activity,
and locked-screen routing. Real FCM after task swipe remains a device gate.

2026-10-20 migration admission: receive and tap callbacks first read the
StorageService-derived `migration/exclusive-ready-v2` certificate through the
existing storage-protection plugin. Missing/malformed certificate denies native
handoff/cache/key access. Dart independently authenticates the SQLCipher journal
under its mutation lease; the certificate is not a second migration authority.

Upstream: published `firebase_messaging` 16.5.0 (BSD-3-Clause). Unmodified
Dart/iOS/macOS and Android sources are bundled with their original LICENSE and
copyright headers; examples and upstream tests are omitted.

Android's existing `FlutterFirebaseMessagingStore` owns only bounded notification
tap recovery. It seals the entire ordered notification map (including IDs) with
AES-256-GCM and an independent, non-exportable Android Keystore key. This is SDK
platform state, not a second Chat database, media key, runtime or delivery ledger.
It never ACKs messages. Dart APIs and notification reconstruction stay unchanged.

The same SDK preferences file contains one fixed-name authenticated envelope.
At most 100 notifications / 1 MiB decoded JSON are accepted. New nonces come from
the cipher provider; version/domain AAD binds the envelope. Missing keys over
existing ciphertext, corruption, unsupported versions and persistence failures
fail closed without reset, plaintext fallback or key replacement. Fixed native
warnings contain no exception, payload, identifier or path. Live delivery still
runs if persistence fails; tap recovery is unavailable until the cause is fixed.

Startup and receive/read/remove migrate historical SDK-owned plaintext entries:
validate bounded JSON → encrypt → decrypt/compare → synchronous atomic preferences
commit replacing the old map. A failed commit is retried before serving reads;
unrecognized records block migration and remain intact. No broad prefs cleanup.
Android owns the preferences/backup-file atomic-write lifecycle. This is a
single-process SDK seam; do not enable a second Android process for this plugin.
Keystore keys are not deleted on notification removal. CE storage is unavailable
before first unlock; no Direct Boot copy is introduced. Android backup/transfer
remains excluded by the application policy. No iOS policy is changed.

Verification: local JVM tests exercise actual AES-GCM and Robolectric preferences
with an injected test key provider. Physical Keystore/BFU/AFU, process-death tap
recovery and full container extraction remain separate acceptance requirements.

Platform reference: [Android Keystore AES-GCM contract](https://developer.android.com/reference/android/security/keystore/KeyGenParameterSpec).

Callback safety follow-up (2026-10-16): receive live handoff and encrypted cache
use separate bounded workers, each with one active thread, queue 16 and 30-second
idle retirement. Receiver completion and tap/initial waits have an eight-second
deadline; rejected work finishes safely, expired queued tasks do not start.
Started OS I/O is not forcibly cancellable. Live delivery proceeds before cache;
overload may lose an accelerator/cache attempt, never a committed Chat record.
Memory tap/consumption caches are bounded to 100. Cold onNewIntent reads off-main,
duplicate opens are coalesced, getInitialMessage consumes its staged initial value
once and timed-out reads leave persisted tap data intact. Public Dart API unchanged.
Background pre-init wakes are bounded to 16 with 30-second monotonic expiry;
callback wait is 25 seconds. Missing engine/payload and throwing dispatch release
waiters; interruption is restored. No native ACK or second runtime is added.
Robolectric tests exercise the actual initial/opened plugin methods, memory and
restart paths, missing/corrupt keys/cache and controlled slow-key timeout. These
tests do not establish physical FCM/Keystore/BFU acceptance.
