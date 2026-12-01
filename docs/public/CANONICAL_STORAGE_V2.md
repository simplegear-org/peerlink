# Canonical encrypted storage v2

Last reviewed: 2026-11-14

## 1. Current implementation and scope

StorageService opens SQLCipher-encrypted `database/peerlink.sqlite`, typed
application-state nodes in that database and opaque PLM1 AES-256-GCM objects
under `media/objects/<shard>/<random-id>.plm`. MediaPathCodec persists
`media:v2:<random-id>`. Messages, contacts, calls, groups, settings, pending
operations, avatars and durable thumbnails retain their feature-owned APIs.
Transport encryption is independent of local storage encryption.

On iOS the admitted production root is in the App Group's
`Library/Application Support/peerlink`. Runner and the production text NSE
share this root and existing key access. Ordinary existing-data startup requires
preserving admission; conflicting private/shared state fails closed. Archive
fresh bootstrap is permitted only when all known data/key/identity items are
absent. The local updater requires existing state. Native admission checks
first-unlock file protection and canonical readiness before user-data access.

Runner and NSE register shared access before opening handles. Relocation
requires exclusive access. Admission briefly takes a nonblocking advisory lock
on the original App Group coordination file. The lifetime owner then holds a
nonblocking FIFO read descriptor. A suspended owner still excludes relocation,
and the kernel drops its registration on process death. A verified second
hard link fences out the older, single-link protocol while a v2 owner is active.
The last clean release retires that link. After an abrupt exit the next v2
owner can adopt it; older binaries may decline storage admission until then.

iOS temporary media directories carry a v2 PID marker. Recovery requires an
expired marker and confirmed process exit. A reused PID or an inconclusive
probe preserves the directory. V1 cleanup retains its original locking and
content-verification rules.

Android uses private Credential Encrypted persistent storage. Secure-store
failures propagate, error-triggered reset is disabled and no Direct Boot copy
contains chat/media data. Headless/NSE opens existing ready state; it does not
create keys, migrate sources, relocate roots or invent an empty replacement.

### Database and mutable state

The independent random 256-bit database key lives in platform SecretStore.
iOS Runner releases the idle Drift worker in background after admitted
operations settle. Subsequent access reopens the existing file using the
same key and schema, without file creation, rekey or migration. The root
lease remains held; NSE remains an independent bounded owner.
An unavailable existing file fails admission. If Drift reports the same lazy
open failure during cleanup, the owner discards the unopened worker handle.
A distinct close failure keeps admission closed.

Every connection is keyed before schema access and requires the SQLCipher
provider. Drift uses a storage-owned worker; WAL, bounded busy waits and short
transactions permit separate foreground/background connections. Storage
lifetime owners close connections and flush accepted writes on disposal.

CanonicalApplicationState backs ApplicationStateBox with typed SQLCipher nodes.
Mutations update changed nodes transactionally; foreground legacy import uses
read, transaction, semantic read-back and validated source deletion. ReadLatest
observes current durable state rather than a stale isolate snapshot.
The bounded delivered-envelope ledger retains at most 5,000 recent IDs.
Chat writes and ledger commit precede Relay ACK.

Identity/private-key material remains platform-only. Group-key history uses
immutable SQLCipher `(group_id,key_version)` rows and a transactional monotonic
current pointer. Compatibility SecretStateBox names do not create separate
Keychain authority. Missing/corrupt secrets or conflicting history never trigger
automatic key regeneration.

### Media and references

CanonicalMediaStore owns an independent platform-only 256-bit media key,
authenticated chunked PLM1 objects and encrypted metadata. The format detects
corruption, truncation and reordering. Local SHA-256/size deduplication verifies
the existing object and compares bytes before reuse. Digests and original
filenames remain inside encrypted SQLite, not object paths.

Message attachment triggers update full/thumbnail references in the Chat
transaction. Avatar references and derivations share the same store. Scoped
retirement and a durable bounded GC queue preserve objects referenced by other
messages, avatars, pending operations or active leases. Deduplication never
shares transport ciphertext across chats.

LocalMediaAccess supplies bounded read/writable temporary leases for native
consumers, playback, rendering and explicit gallery export. Authentication and
durable metadata commit precede publication. Failed decrypt/save/publication is
terminal; it is not a reason to redownload repeatedly. Temporary cleanup has an
explicit owner and restart recovery, but OS termination cannot guarantee
immediate deletion of a plaintext lease.

### Migration and diagnostics

The 4.0.1 foreground upgrade tolerates individual legacy content failures.
Malformed message JSON is retained in an encrypted quarantine table and excluded
from live history; malformed legacy chat/message entries and invalid or oversized
embedded attachments are skipped with classified diagnostics. Correct neighboring
records continue. Unlinked historical media and picker originals become authenticated
PLM1 recovery objects with durable encrypted references, rather than blocking the
whole upgrade. These archives are not automatically inserted into conversations.
Historical originals use streaming import without the runtime SDK handoff quota.
Picker discovery includes the admitted historical iOS containers, and existing
source-path references take precedence over filename-based recovery.

This is not a blanket exception bypass: key/root conflicts, database or canonical
object integrity errors, changed inventoried sources and failed disk writes still
block readiness. Source deletion still follows committed, authenticated destination
validation. Completed profiles are not remigrated; unfinished 4.0 checkpoints can
resume under the updated content policy.

Foreground migration serializes with other writers, validates complete staged
data and integrity before promotion, and deletes only verified legacy sources.
Restart rebuilds incomplete stages or resumes cleanup without overwriting
canonical state with stale legacy data. Historical database recovery snapshots
are encrypted; they are not additional live authorities. Migration progress
uses finite stages/counts without paths, filenames, identifiers or content.

AppFileLogger emits sanitized structured events under the admitted protected
root with bounded rotation. NSE cannot fall back to private/plaintext logging
after shared-root admission fails. Android notification tap recovery and native
callback projections use independent Keystore-protected envelopes; iOS policy
projections use a device-bound Keychain secret. These are bounded platform
projections, not competing Chat stores.

Functional update and message/media acceptance does not establish complete
container-extraction privacy. Native SDK caches, temporary artifacts, process
death, first-unlock and forensic checks have separate verification requirements.

## 2. Canonical layout

```text
iOS:     <App Group container>/Library/Application Support/peerlink/
Android: <app-private Credential Encrypted persistent directory>/peerlink/

canonical root/
├── database/
│   └── peerlink.sqlite
├── media/
│   └── objects/
│       ├── 00/
│       ├── 01/
│       └── ...
├── logs/
└── migration/
    └── bounded markers / staging state
```

The database is encrypted at rest with one independent database key. WAL,
journals, backups and staged database copies must satisfy the same protection
contract; no plaintext database export may become a durable target or backup.
SQLite/Drift transaction, query and multi-connection semantics must be preserved.
The selected provider is bundled SQLCipher 4 (sqlite3 3.5.1 native-assets hook,
`source: sqlcipher`), shared by Drift and direct lock connections.
The database file belongs in the filesystem, never in Keychain/Keystore.

No authoritative production data may use temporary/cache roots or
`Documents/picked_images`. Root/key resolution failure is explicit; it must not
create a new empty store or switch to a plaintext/temporary fallback.
Logs and external markers contain only bounded sanitized operational data, never
keys, tokens, plaintext, original filenames, content hashes or ownership metadata.
Detailed migration inventory/ownership belongs inside encrypted storage.

Desktop must use its platform's persistent private directory and secure-key
mechanism; web requires a separate supported storage adapter. Mobile background
guarantees do not apply to either. Desktop/web storage adapters require their own platform verification.

## 3. Keys and encrypted media

Platform secure storage holds only bounded security secrets: the database key,
one independent media key, identity/private keys and other security key material.
Mutable application state uses feature repositories backed by encrypted SQLite,
not a generic API named `secure_storage`. Secrets never fall back to container
files. Unavailable keys cause an explicit unavailable-storage result; do not
regenerate keys over existing ciphertext or silently downgrade encryption.

All durable local media use authenticated encryption with the same media key.
Per-file HKDF keys, random/wrapped DEKs and separate per-file media keys are
outside scope. The media format must be versioned, authenticate data and use
unique nonces under the shared key; chunked encryption must also detect truncation,
reordering and corruption. Algorithm/format selection belongs to implementation.
Large video/audio files require bounded streaming memory, not whole-file buffers.

Physical objects use `media/objects/<shard>/<random-media-id>.plm`. Shards derive
only from the opaque ID. `.plm` is a common encrypted-object format extension,
not an original MIME extension. Names/directories contain no peerId, groupId,
messageId, original filename, object kind or plaintext SHA-256. Message media,
user avatars, group avatars and persisted image thumbnails share this store;
there are no `avatars/`, `thumbnails/` or `chats/` physical namespaces.

Encrypted SQLite holds content hash/size, original filename/MIME, kind, versions
and ownership. Locators refer to opaque objects relative to the canonical root,
never a sandbox UUID or an absolute persisted path. Directory scans are bounded
migration/recovery/repair operations, not normal runtime ownership lookup.

One plaintext content has one active encrypted local object and multiple typed
attachment/avatar/derived references. Deduplication is local and does not reuse
transport ciphertext or change per-chat encryption. Removing one reference cannot
delete an object still referenced elsewhere; unreferenced objects enter bounded GC.
The database owns reference truth; any cached refcount must be repairable.

Image/video previews use an encrypted thumbnail linked to the full object. Full-image
viewing opens the full object on demand. Thumbnail failure never invalidates full
media or triggers Relay redownload. Video thumbnail generation and history
backfill are best-effort; failure preserves placeholder/play. Plaintext picker/decryption staging
has an explicit bounded owner/lifetime and restart cleanup; it is not a second
durable media store. Files are published and validated before committing usable
references; failures cannot mark missing/partial bytes as durably saved.

## 4. Ownership and lifecycle

| Boundary | Owner / contract |
|---|---|
| Dependency graph and cleanup | Foreground composition root; separately scoped headless owner. Inject dependencies; no second foreground graph or new global locator. |
| Root, physical DB connection and migration gate | Existing storage infrastructure/composition boundary; extend it with narrow adapters. One canonical DB path, compatible encrypted connections per permitted process/isolate. |
| Chat messages/summaries | Existing `ChatMessageStore`, `ChatSummaryStore`, `ChatRepository`; Chat remains domain owner. |
| Contacts, calls, groups, settings and pending state | Corresponding feature repository/store; typed tables or versioned small settings values, no raw SQL in UI/application. |
| Secret operations | Security key-store contracts and platform secure-store adapter; no file fallback. |
| Media objects and references | Media persistence boundary shared by Chat and profile/group avatar workflows; object storage does not own chat/group business logic. |
| OS protection and execution | Native platform adapter; bounded callbacks hand off to existing Dart owners. |

Existing entrypoints remain `StorageService.init()` and `initLightweight()`;
existing feature APIs remain the reuse points. Feature APIs retain their signatures. Physical connections require an explicit
key; plaintext constructors/initialization are named test-only fixtures. Effect chains are:

```text
foreground composition → init → migration gate → validated canonical open
headless owner → initLightweight → open ready canonical storage → durable handling
feature mutation → feature repository/store → encrypted SQLite transaction
media import → encrypted object validation → encrypted DB reference commit
secret read/write → platform secure store → success or explicit failure
```

Runner admits a SQLCipher scope only while its finite UIKit execution lease
and the caller's execution scope are valid. Expiration closes admission.
An accepted transaction finishes with commit or rollback and releases its
connection. Rotation reads canonical authority, checks the prior key and roster
fence, and writes the new epoch and grants in one writer transaction.
Group delivery projections and bounded group metadata reads use
query-only snapshots. The App Group admission lease continues to coordinate
Runner and NSE; SQLite worker handles close after quiescence or scope exit.

Migration serializes with foreground/headless writers before inventory/snapshot;
no writer may continue modifying the legacy source while it is promoted.
Headless/NSE does not independently run destructive migration or create a partial
canonical graph. Storage-unavailable execution defers to the platform execution
contract and next eligible catch-up; delivery must not be ACKed without durable
handling. Each connection, stream, temporary file and migration lease has an owner
and cleanup. Only the foreground migration owner may prepare shared storage; NSE admission
cannot relocate a private canonical store.

iOS keys use `AfterFirstUnlockThisDeviceOnly` or equivalent; DB/media file
protection supports permitted background execution after first unlock. Android
keys use Keystore-backed storage and data stays Credential Encrypted. Before
first unlock after reboot private storage is unavailable. After first unlock,
screen lock alone must not break permitted background catch-up. No Direct Boot
copy of private chat/media, competing full runtime or change to force-stop
semantics is allowed.

## 5. Existing-data migration and cleanup

The first v2 release must support update-only migration from installed
`3.14.3+2026092202`, without uninstall or clear-data. Inventory includes current
Application Support/root data, plaintext SQLite/WAL/SHM, mutable JSON boxes,
`tmp/.peerlink`, `tmp/peerlink`, `Library/Caches/.peerlink`,
`Library/Caches/peerlink`, historical `.peerlink`, `.pre-migration-v1/v2` backups,
`Documents/picked_images`, legacy media/avatars and persisted image thumbnails.
Recovery v3 supplies surviving bytes/discovery rules; it cannot recreate absent
originals. Recoverable, missing and ambiguous sources are counted separately.

```text
not_started → inventory → staging → encrypted DB/media creation
→ typed state/reference migration and local deduplication
→ counts + references + read-back + integrity validation
→ atomic canonical_promoted → legacy_cleanup → complete
```

Before validated promotion, keep source data untouched for migration rollback.
After promotion, encrypted storage is the sole authority. This same application
version must delete validated plaintext legacy SQLite/WAL/SHM, JSON, media,
avatars, imported picker originals, old roots/backups and obsolete staging.
Cleanup resumes after restart without repeating import; the final completion
marker requires both promotion and completed cleanup. Process death at any phase
must not expose empty/partial authoritative state.

Validate each source's canonical bytes and references before deletion. Do not
weaken source validation to recover from a startup failure. Source-change
diagnostics expose only root category/index, source kind, fixed namespace,
allowlisted application artifact and missing/non-regular/digest-mismatch reason;
they exclude paths, arbitrary filenames, digests and contents.
Only missing historical obsolete artifacts may use their committed
encrypted evidence instead of the absent file, after matching its inventoried
digest. Missing state/secrets/databases, changed live files and absent/corrupt
evidence still block promotion; no plaintext artifact is recreated.
Do not delete `picked_images` wholesale: it may hold the only surviving originals.
Unrecoverable/ambiguous sources must explicitly block cleanup or follow an
explicit bounded recovery-evidence policy; never silently discard them or claim
completion with unaccounted plaintext. Diagnostics are aggregate and sanitized.
Keeping plaintext until a later release/device test or for downgrade is forbidden
after validated promotion. Downgrade to storage-incompatible baseline/older builds
is unsupported. Device acceptance validates the migration; it is not permission
to retain promoted plaintext copies indefinitely.

## 6. Acceptance and implementation boundaries

This contract is complete when layout, keys, ownership, platform behavior and
promotion/cleanup invariants are fixed and linked from architecture/API maps.
Runtime completion additionally requires implementation of fail-closed secrets,
encrypted SQLite, typed mutable state, encrypted objects/references, avatar and
picker lifecycle, versioned migration, filesystem protection and device gates.

Required verification for that implementation:

- Unit/contract tests: key failures without fallback, nonce/integrity failures,
  bounded large-media memory, relocatable opaque paths, dedup/reference GC,
  thumbnail failures and atomic persistence failures.
- Integration tests: restart/process death at every migration phase, blocked
  ambiguous sources, cleanup resumption, existing-history counts/read-back,
  foreground/headless writer overlap and ACK only after durable handling.
- Physical iOS/Android update-only acceptance from baseline, then update to N+1:
  direct/group text/media, avatars, contacts/settings/calls, old pagination,
  offline restart, post-first-unlock background catch-up and relay recovery.
- Performance: startup, long histories, burst writes and large video CPU/RAM/
  latency without user-visible regression.
- Container-export privacy: without secure-store secrets, SQLite is unreadable,
  media cannot open as JPEG/HEIC/MOV/audio, paths do not expose ownership/kind/hash,
  keys are absent, and validated legacy plaintext copies/JSON/backups are gone.

The threat model is container extraction without platform secure-store access;
file sizes/counts and access timing are not hidden by this layout. It does not
promise protection against a compromised unlocked process/device. Functional update acceptance is separate from comprehensive container privacy,
reboot/locked-background and interruption verification. Transport protocols and
user privacy policy retain their own contracts.
