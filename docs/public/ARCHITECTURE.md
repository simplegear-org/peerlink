# ARCHITECTURE

Last reviewed: 2026-11-14

This describes the current 4.0 runtime. It is a contract reference, not a
release acceptance report. [Network flows](NETWORK_FLOW.md),
[storage](CANONICAL_STORAGE_V2.md), [security](SECURITY_MODEL.md) and
[reliability](RELIABILITY.md) describe the corresponding boundaries.

CI validation policy: pull requests, including updates to `dev` in the release
PR, run Linux Flutter formatting and static analysis only. Before approving a
release merge, run the `Validation` workflow manually on the exact `dev` SHA:
it executes full Linux native/SQLCipher/Flutter regression and macOS Swift/iOS
native host contracts. Pushes to `main` run the same full validation again on
the merged code. macOS does not repeat the Linux Flutter regression suite.
Native host checks do not replace signed-device iOS acceptance.

## Runner suspension and SQLite writer admission

NSE regression follow-up: an authenticated envelope rejected by the
persisted group-membership gate before dispatch is deferred individually.
It is not committed or ACKed; unrelated envelopes still pass their own
admission checks within the original request budget. The exact notification
target can be read from the durable ledger even when another group envelope
was rejected. Unsupported controls, general permission failures, storage
failures and cancellation retain their existing stop behavior. The typed
chat_group_membership / inbound_group_membership_denied checkpoint records
this refusal without exposing IDs. No membership, key or preview policy is
relaxed. Physical direct/group notification acceptance is pending.


Follow-up: keyed schema reads distinguish transient SQLite contention from
unlock failure; Runner state reads retry only schema validation within a
750 ms retry window. Group-key worker operations retain the finite Runner
storage assertion. NSE carries the verified request-local text projection
in its terminal result together with the badge; cancellation, expiry and
noneligible failure still discard it. Relay completion diagnostics report
ACK count even for partial batches, without changing cursor semantics.
Logger archive pruning runs on initialization and rotation, not each line.
Group recovery hydrates existing group metadata before checking authorized
responders; missing historical keys remain deferred, not bypassed.
Physical confirmation and host regression tests remain pending.


The Runner entrypoint alone enables the UIKit storage assertion bridge.
NSE uses its own OS execution deadline and never calls the Runner channel.
A wake arriving during an invalidated foreground poll waits for that
poll to settle and starts a fresh deadline-bound pass if needed. No
parallel Relay owner or unbounded background timer is introduced.
Foreground push hints use ordinary foreground polling without navigation
or a system message banner; actual wake callbacks use the wake route.
Background sync emits a typed start and completion/deferred/failure
diagnostic. A zero count is not evidence of durable message delivery.


iOS Runner lifecycle pauses ordinary Relay polling and scheduled Reliable
outbox dispatch when it leaves `resumed`. OS wakes use the live Runner owner
and a separate bounded admission for due key controls.
Admitted durable operations may finish, but the interrupted poll does not
admit another envelope or advance its cursor after observing cancellation.
Explicit wake requests use cooperative deadline checks at envelope/ACK
boundaries. Existing in-flight network/SQL operations are not forcibly
cancelled; NSE retains its separate bounded runtime. Repeated nonempty
batches without progress use a 30-second iOS periodic interval after five
attempts; explicit wake/resume requests do not wait for that interval.

ChatDatabaseService closes its idle Drift worker in background, after
admitted operations settle. Reopening uses the existing database, same
key, read-write (not create) mode and schema validation, without migration.
The canonical root lease remains held. A finite UIKit assertion is shared
by mutation, canonical application-state and Chat database scopes in the
Runner isolate. A denied or expired assertion closes admission to new scopes.
An admitted scope still unwinds and closes its SQLite connection. Failure to
confirm idle close blocks subsequent admission. Group delivery projections and
bounded application-state reads use query-only snapshots.
STORAGE_CHAT_QUIESCE, STORAGE_CHAT_SUSPEND_AUDIT,
STORAGE_STATE_SUSPEND_AUDIT and RELAY_POLL_LIFECYCLE complement the original
mutation audit; these are isolate-local observations, not a kernel lock
inventory. Repeated unknown-group/no-authorized-responder diagnostics are
coalesced without changing membership or key-recovery authorization.
Physical iOS regression remains mandatory before closing 0xDEAD10CC.


Runner begins a finite UIKit background task before admitting the legacy
`box_mutations.sqlite` cross-isolate `BEGIN IMMEDIATE` writer lease and ends
that task after the connection closes. This reduces the chance of suspension
while that specific SQLite writer lock is active; it does not change transaction
atomicity, persistence authority or the native Runner/NSE shared-root lease.
`STORAGE_EXECUTION_LEASE` correlates admission, expiration and release, with
the number of participating Dart scopes at each boundary.
The background task has an OS deadline and is not a guarantee against
`RUNNINGBOARD / 0xDEAD10CC`: other database/file locks can still be involved.
`STORAGE_SUSPEND_AUDIT` records the local isolate's active writer count and
oldest age when Flutter enters the background. Other isolates are not sampled;
protected-export diagnostics and a physical iOS regression are still required
before treating the termination as fixed. No device install is automatic.

## Production iOS notification delivery

Runner and the notification-service extension use the admitted canonical App
Group root and original shared Keychain group. The extension owns a separate
bounded Flutter engine and extension-local AOT/native assets; it does not create
Runner's UI, calls, TURN, signaling or full network graph. Ordinary device
Release, Archive and Ad Hoc use the same production bounded text pipeline.

Native storage admission checks an existing ready root, identity, file protection
and canonical readiness. NSE never creates a root/key, migrates legacy data,
repairs sidecars or switches to a private fallback. Before first unlock, missing
keys, conflicting roots and failed integrity checks defer delivery.

APNs VoIP is reserved for an incoming call invitation. Call termination uses
signaling, reliable control and a standard data-only wake. On iOS a required
PushKit report completes after CallKit replies. A duplicate reuses the original
UUID. For filtered legacy pushes requiring a report, Runner ends a system-only
call immediately after successful registration. On iOS 26.4 and later it uses
PushKit's `mustReport` for both filtered and valid incoming pushes. iOS 15.0
remains the deployment target: the legacy callback always requires a report.
Foreground signaling and optional foreground VoIP pushes use the in-app
ringing screen without allocating a CallKit UUID. A required report or a
non-interactive incoming call claims native ringing presentation; Flutter
reconciles its route from the native record and suppresses the second set of
answer/decline buttons. Background lifecycle resubmits the live ringing
snapshot. Connecting/active calls still use the normal app route; late native
reports are reconciled to an already-accepted call without accepting twice.
Blocked or malformed invitations do not enter the Flutter call workflow.
The sender's best-effort VoIP fallback is retained: signaling transport success
alone is not a verified foreground presentation receipt. Older iOS versions
may therefore show the required system UI instead of the in-app ringing UI.
No deployment-target or Android call behavior change is intended.

An eligible untrusted push hint selects an exact target, never message text or
identity authority. Existing Relay routing, signature/session verification and
Chat application owners handle the batch. Durable Chat/summary/unread handling
and the replay ledger precede signed ACK to fetched replicas. The bounded path
does not advance the foreground delivery cursor.

Production limits include an 18-second Dart execution deadline, at most ten
handling attempts, 512 KiB cumulative HTTP-body budget, local HTTP timeouts at
most two seconds, and 64 KiB cumulative required group-text ciphertext.
Optional attachment bytes remain deferred for foreground restoration.
Targeted search uses at most three pages per replica, three replicas and thirty
retained unique envelopes under the same byte/deadline budget; skipped items
receive no ledger entry or ACK. Health probes for the selected candidates run
concurrently.

Per-envelope crypto/media deferral, ignored dispatch, group key requests and
group key confirmations can permit later items within the same caps. The batch
remains retry-required. Requests and confirmations stay on Relay without a
ledger entry or transport ACK for handling by the app runtime. Other unsupported
service commands and storage, access, cancellation and deadline failures still
stop the batch.
Authenticated direct username controls use existing Profile/Contacts owners and
commit their effects before ledger/ACK; controls never create visible alerts.

Presentation reads only the exact canonical incoming unread message with durable
ledger proof and matching recipient/sender/conversation. Current membership,
contacts-only, block, mute and preview policy still apply. It never substitutes a
different latest message or trusts push-supplied plaintext. An empty/partial
fetch or relay-unavailable result may still project an already committed eligible
target while execution remains active; this does not change the network result.
Missing/denied targets preserve the original alert.

The icon badge combines durable Chat unread and unseen missed-call counts from
one admitted read-only snapshot. APNs counts and notification-center inventory
are not authoritative. Cancellation, expiry or supersession cannot publish a
staged result; publication across processes still has a race window.
Host integration and signed packaging checks do not guarantee OS execution or
prove a particular TestFlight/App Store export has passed.

## Group key history and automatic recovery

An OS wake with a live InboundExecution waits for an active Reliable retry
to release its slot within the remaining wake budget. Ordinary concurrent
retry ticks still coalesce. Timeout or cancellation leaves durable work for
the next opportunity. TURN health probes limit concurrent alternatives per
configured endpoint, cancel losing probes after success, and cancel active
probes when paused or disposed; late DNS results cannot start new sockets.

Encrypted direct group-key delivery and storage ACK request a signed
30-day Relay TTL. Actual retention depends on each Relay. SQLCipher keeps
delivery obligations after expiry. Transport receipts leave recipients
unconfirmed until the version-specific storage ACK arrives.

The compatible v1 secure text wrapper now carries an optional keyVersion from
the same durable read as the encryption key. Exact local history is preferred;
legacy authenticated candidate selection remains bounded to eight keys for
mixed clients. Group message pushes (including resumed media references) use
the wrapper's captured version, not a fresh mutable key read. Silent key
distribution wakes carry the distributed version via direct_update/wakeUpOnly.
Push hints are parsed but do not authorize key requests, membership, promotion
or ACK. The crypto service supports PLG3 binary blobs with an exact epoch
and AEAD-authenticated group/epoch metadata. All runtimes can read PLG3;
production writes remain PLG2 until mixed-client rollout admission exists.
Foreground group sends recheck the key used for the blob before publishing
its secure reference. Reliable transport checks the current version and
roster again for new and resumed sends. A membership transition fences
publication until an admitted epoch is available. A locally confirmed
membership delta records its action and affected members in SQLCipher before
rotation. Recovery replays that action and reuses an already committed epoch.
Rotation compares the admitted owner, moderator revision, active roster and
current key inside the same SQLCipher transaction that appends the new epoch
and grants. GroupInfo rechecks group authority after reading delivery status.
The local fence applies through the final client admission check. Relay is
transport and does not manage cryptographic epochs. An asynchronous client
that has not yet learned of a membership change may send under the preceding
key, including to a former recipient. This is an explicitly accepted
distributed-system limitation; once the client learns of the change, the
local fence is mandatory. No server epoch revision is required.

Group keys use immutable canonical SQLCipher version rows and a transactional
monotonic current pointer. Logical SecretStateBox names are compatibility
projections, not independent Keychain authority. Missing historical material is
not regenerated. Legacy unversioned ciphertext tries at most eight authenticated
candidates. Exact-version recovery requires an active member and evidence
of that member's authorization for the requested epoch. Older keys remain
available for local decryption when the distribution evidence is absent.

Each locally authorized rotation commits the key, epoch roster and recipient
obligations in one transaction. An authenticated issuer can attach the
roster to the distribution control. A receiver imports grants only for its
current matching roster and otherwise retains the key for local use. The
foreground lifecycle resumes outstanding delivery and ACK obligations after
startup, resume, connectivity recovery or a scheduled backoff. A receiver
owes ACKs to the source and the active moderators in the proven epoch. A
rosterless retry can reuse locally verified epoch evidence. A signed role
update can enqueue a replay to a newly appointed moderator of the current
matching epoch. Bounded receive records obligations before acknowledging the
inbound Relay envelope. Android headless and an OS wake in iOS Runner drain a
bounded slice via the same claims; NSE leaves outgoing controls to Runner.

Reliable keeps one pending key or ACK operation per group, version, kind and
recipient. A duplicate delivery of the same key can reactivate the stored ACK
obligation. The issuer periodically retries unconfirmed key deliveries. A second
moderator may replay the key once after importing its grants to recover
missing acknowledgements. It keeps early authenticated ACKs for up to 30 days
and matches them only to independently established grants for the exact key.
An ACK cannot create a grant.

Reliable dispatches a silent key-delivery wake after Relay quorum, including
after outbox retry. GroupInfo reads the canonical version and matching roster
when the Chat owner invalidates the projection or the screen resumes. Each
read and manual rotation checks current canonical moderator authority. The
projection drops in-flight completions from an earlier lifecycle or group state.

The foreground recovery flow shares one request budget across text and media
for each group. Missing exact versions are deduplicated and served in order
with priority for versions that have yet to be requested. Pending media records
its waiting version and checks canonical history before retrying the download.

The owner's regular Dart runtime handles group-key requests automatically. A
verified current member can report a newer version or a different fingerprint
for the same version. The owner creates a key above both versions via history
CAS and places encrypted controls in the Reliable queue for current members,
followed by silent wakes. If the owner already has a newer key, recovery
can distribute that key, including after a partial enqueue and restart.
Authorization and membership are rechecked before each enqueue. Admins and
legacy requests without a version use ordinary direct resend.

The group screen has no manual recovery action. The iOS NSE and bounded
Android receiver leave owner recovery at Relay for the regular runtime.
Recovery can run while the owner is away from the chat and resumes on the
next normal catch-up if the runtime is stopped.

On foreground group-text authentication failure, a member can name the signed
sender in its key request. The owner can resend the current key to that sender
as well as the requester after checking current membership. The owner's own
receive path can do this directly, including in groups with no administrator.
Repeated failures retain the envelope for replay. A non-owner reads the durable
current key before sending. Missing encryption material stops the group upload
or envelope publication and triggers key recovery.

## Protected diagnostics

Settings shares the current log as `<first 5 PeerID characters>_YYYY-MM-DD_HH-mm-ss.log`
using local export time. Retained logs use the same timestamp with an
`_archive-N` suffix, numbered from oldest to newest.

Foreground 4.0.1 migration isolates invalid legacy content through the existing
StorageService/CanonicalStorageMigration/CanonicalMediaStore owners. Malformed
message JSON stays in encrypted quarantine; unlinked media stays in encrypted
recovery objects. Individual content failures no longer imply failure of the
whole upgrade. Identity, root, write and integrity admission remain mandatory.
See the [storage contract](CANONICAL_STORAGE_V2.md) for the precise boundary.

Dart Flutter/platform/zone error boundaries emit `RUNTIME_FAILURE` with a finite
checkpoint and failure kind. They cannot diagnose native process termination;
that requires the iOS crash report. Repeated foreground Relay batches with no
successful acknowledgement use the existing idle polling interval after five
attempts. Explicit push/resume/recovery polls remain immediate and the uncommitted
cursor and ACK-before-durable-handling prohibition remain unchanged.

Existing centralized diagnostics record typed stage, result and reason with
random operation/run correlation. RELAY_ATTEMPT distinguishes health probes and
HTTP requests using configuration-local endpoint slots. Exact notification
refusals distinguish missing Chat/ledger proof and policy/authority failures.
Exported events contain no message text, keys, tokens, user IDs, endpoint
addresses or raw errors. Protected export begins only after storage admission;
earlier native refusals have an OS-diagnostic visibility gap.

PeerLink is a Flutter messenger with a decentralized core. In practice, the project uses a hybrid architecture:
- decentralized peer transport/overlay components,
- centralized bootstrap signaling for session setup,
- relay-backed message delivery.

## Canonical local storage

[Canonical encrypted storage v2](CANONICAL_STORAGE_V2.md) defines the canonical
layout, independent DB/media keys, opaque shared media objects, feature ownership,
platform unlock behavior and update-only migration/cleanup contract. It specifies implemented fail-closed secrets and SQLCipher-encrypted
`database/peerlink.sqlite`. Foreground validation/promotion deletes active plaintext
DB/sidecars and encrypts historical SQLite recovery snapshots; headless requires
completed foreground readiness. Drift queries run in a storage-owned isolate.
Non-secret mutable state is also stored in canonical SQLCipher nodes. Media uses
StorageService-owned `CanonicalMediaStore`: opaque PLM1 AES-256-GCM objects,
SQLCipher metadata, on-demand `LocalMediaAccess`, bounded temporary leases and
foreground reference promotion/validated source deletion. Local SHA-256+size deduplication, transactional message attachment references,
derived thumbnail reuse and restartable shared-reference GC are implemented.
Versioned cleanup is implemented. Functional update acceptance does not establish
complete container-extraction privacy or protection against a compromised device.

## 2. AS-IS Snapshot

Working now:
- Explicit top-level application composition lives in
  `lib/app/composition`: `AppCompositionRoot` owns creation of shared storage,
  runtime dependencies, and presentation-shell dependencies; `AppDependencies`
  exposes the top-level lifetime-owned dependencies used by bootstrap/UI.
  The loading screen displays the current localized bootstrap stage; it does
  not expose identifiers, tokens or message data.
  Local preparation restores identity, summaries/group keys and cached avatars,
  then creates one persistent `UiShell` and one production `UiApp` graph.
  Android enforces one foreground `MainActivity` with `singleTask`; notification
  intents use `NEW_TASK | CLEAR_TOP | SINGLE_TOP`, forwarding through
  `onNewIntent` to the existing Flutter runtime even when another Activity is
  above it. Foreground runtimes must not multiply within one process: identical
  peer registrations would replace each other's bootstrap session. FlutterFire's
  storage/message-only background engine remains separately owned.
  Chats, Contacts, Calls, Settings and Chat screens/controllers render local
  data before any network graph exists. Airplane mode defers runtime creation;
  connectivity recovery creates it and attaches typed capability ports without
  replacing widgets, routes or controllers. Firebase/FCM, notifications, relay
  catch-up, server health, bootstrap and TURN follow as optional work.
  `NetworkRuntimeState` reports `initializing`, `online`, `degraded`,
  `offline` or `retrying`; creation failure leaves the local graph usable.
  Identity and peer identity stores use injected `SecretStore` adapters with
  platform-only read/write/delete. Group keys use immutable canonical SQLCipher history through
  `GroupKeyStore`; key+version updates commit together before memory changes. Failures propagate, empty values are corruption, and Android
  error-triggered key reset is disabled. Foreground migration promotes old active
  secret files only after secure-store read-back validation; conflicting
  private-key/installation copies block startup. Stale account/peer metadata
  preserves the platform-first authority even for separate historical storage
  roots; differing historical metadata is accepted only when a nonempty current
  platform secret already exists. Identity private-key and canonical group-history conflicts remain fail-closed. Headless startup defers when such
  migration is needed.
  Historical backups are inputs to the versioned migration gate and bounded encrypted recovery policy above.
  Mutable non-secret application boxes use `ApplicationStateBox` through a StorageService-owned `CanonicalApplicationState`
  in the same encrypted DB, updating only changed nodes. `SecureStorageBox` is a deprecated type
  alias; new code uses the non-secret name. A legacy mutable box is imported only
  by the foreground maintenance gate through `read → canonical transaction → semantic read-back
  validation → source deletion`; headless startup never imports it. The
  reliable delivered-envelope replay ledger is a
  bounded SQLite table (5,000 newest IDs), not a Settings collection.
  Runtime progress exposes only a fixed storage/identity/TURN/messaging/node
  stage enum, with no runtime identifiers or payload. Cross-platform startup
  diagnostics additionally emit sanitized, comparable markers for process,
  engine role, storage/SQLite/secure-storage, identity, messaging, node,
  Firebase and background-fetch milestones. Each marker carries platform,
  process/isolate identifiers, monotonic elapsed time and best-effort RSS;
  it never carries peer IDs, content, credentials, tokens or payloads.
  Stored server application/health initialization run in the existing
  post-bootstrap task after local UI readiness; the secondary full-runtime
  cold-start sync configures stored relay endpoints after runtime attach, before
  optional Firebase/FCM/health setup.
- App-level orchestration lives in `lib/app`: `AppUiDependencies` builds
  UI-facing controllers/services, while `AppPushCoordinator`,
  `AppDeepLinkCoordinator`, `AppCallCoordinator`, `AppLifecycleCoordinator`, and
  `AppBadgeCoordinator` own push-open, deep-link, call, lifecycle, and badge
  orchestration behind injected UI callbacks.
  Badge synchronization uses durable reconciliation: durable unread/missed counters are
  reconciled at local startup/foreground resume, after completed push relay
  catch-up, and after explicit chat/call mutations. `AppBadgeCoordinator` has
  no periodic storage poll. SQLite/calls storage remain authoritative;
  UI callbacks are wake-ups only, and the bottom navigation listens to the
  coordinator's narrow `ValueListenable<int>` counters rather than rebuilding
  the root widget tree.
- `BackgroundMessageSyncCoordinator` is owned once per app or headless-isolate
  runtime and serializes its cold-start, resume, and Push Relay catch-ups.
  Queued wake-ups coalesce before admission and retain their caller deadlines.
  A newer wake can authorize a later pass once the active pass finishes cleanup.
  One empty message or control wake can receive a bounded 300 ms visibility retry.
  The request scope carries cancellation through Relay, Chat and storage
  admission. Durable cursors and idempotency coordinate foreground and
  headless-isolate delivery.
- Android incoming-call heads-up notifications keep the native call title free of the app name because Android renders the application label separately; this prevents duplicated `PeerLink X` while preserving the visible call label above the caller name.
- On Android, FlutterFire is the sole registered FCM delivery owner; FCM data
  wake-ups enter its Dart isolate-local headless composition (there is no
  competing native `MESSAGING_EVENT` service). An isolate-owned
  `HeadlessMessageRuntimeOwner` lazily creates one minimal graph, reuses it
  through the active background execution window, and disposes it after a
  bounded 30-second idle period. Thus concurrent FCM callbacks use the same
  `BackgroundMessageSyncCoordinator`, with one active catch-up. Disposal first
  cancels the pass and waits for admitted storage and cleanup, then detaches the inbound callback,
  then closes reliable streams/timers/retries, the avatar stream, and retained
  headless inbound state; partial runtime creation follows the same cleanup:
  durable push metadata is applied, relay catch-up persists incoming envelopes,
  and only a durably delivered user message may create a local notification or
  badge update. It owns only the inbound-chat pipeline and minimal
  contacts/profile adapters; calls, settings, presence, moderation lifecycle,
  screen controllers, and the widget tree are excluded.
  Control wake-ups never create notifications, badges, sounds, or navigation.
  The Android call-decline Job and the full foreground messaging graph also
  share a process-wide native runtime-ownership lease. Foreground runtime
  creation acquires this lease before `NetworkDependencies`/reliable messaging
  are built; if the decline Job currently owns it, foreground network creation
  is deferred and retried without replacing the local UI. Conversely, a Job
  cannot create its bounded Dart messaging engine while the foreground lease is
  held. A decline action received while the foreground graph is still being
  constructed remains in the native durable queue and is handed to the existing
  Dart `AppCallCoordinator` as soon as its decline listener subscribes. Failed
  foreground creation or engine detachment releases the lease and makes queued
  Job fallback work eligible again. Thus the Job sender is strictly a process-dead/
  pre-runtime fallback, never a second messaging graph beside the foreground
  owner.
  Call invites use a separate storage-only lease (`useStorage`): persisted
  contacts-only/block policy and invite freshness are checked before
  `AndroidCallNotificationService` invokes the existing headless-capable plugin.
  Its native renderer owns the HIGH `peerlink_calls` notification channel,
  foreground visibility seam, and bounded call-ID/end-tombstone bookkeeping
  (64 entries, two-minute expiry). Native calls execute on a background task
  queue. Android 12+ incoming alerts use system CallStyle answer/decline
  controls; older versions use notification actions. Answer uses an immutable
  activity PendingIntent through singleTask `MainActivity` and
  `AppDeepLinkCoordinator` to the existing `CallsApi`, scoped to the matching
  incoming peer/call. Full-screen presentation targets the same singleTask
  `MainActivity` and uses the existing Flutter `CallScreen`. Native code
  admits the launch only while the matching system alert is live, covers app
  content while Flutter loads and releases lock-screen visibility on matching
  termination or handoff expiry. Once the call route renders, it dismisses the
  matching system alert; repeated delivery cannot repost it over the visible
  Flutter call. When Android withholds full-screen access, the CallStyle
  notification remains available. Only a resumed Flutter host with an unlocked
  keyguard can claim foreground FCM delivery.
  Decline uses an explicit immutable broadcast PendingIntent
  to a non-exported receiver and never starts an Activity. The receiver cancels
  the alert and persists a bounded action queue (64, two-minute TTL, three
  attempts). Queue ownership is explicit and durable: each action is either
  `pending` or `foreground_claimed` with a bounded lease. When a foreground
  call coordinator is subscribed, the receiver atomically claims the matching
  action before dispatching it. A matching live ring uses
  `CallsApi.rejectIncomingCall`. With only a persisted invite, the same
  foreground messaging owner uses `CallNotificationDeclineService` and ACKs
  after the signed Relay write completes. A foreground failure releases the claim
  back to `pending`. If the process dies, the lease expires and the action
  becomes pending again. The JobService claims only pending actions, so it never
  starts a second decline executor while an unexpired foreground claim owns the
  action. A JobService owns a bounded 25-second Dart action engine for fallback
  process-dead delivery. This engine disables plugin auto-registration and explicitly attaches
  only the credential-encrypted storage gate, secure storage and JNI/path
  support; WebRTC/audio plugins are excluded
  because their native process-global audio manager must stay foreground-owned.
  `CallNotificationDeclineService` atomically claims only a known
  unanswered invite, commits one declined history entry/end tombstone, and sends
  the existing signed reliable `call_reject`. Background notification retries
  use one deterministic relay/message operation ID derived from `peerId + callId`
  (`call_reject:<urlencoded-peerId>:<urlencoded-callId>`), so replay of the same decline never creates
  a second logical reliable envelope. A separate bounded durable pending-decline
  registry in the Calls store survives the native Job queue's two-minute/three-
  attempt window and process restart. It is capped at 64 entries with a 24-hour
  expiry. Foreground network startup/resume and the minimal headless message
  runtime replay this registry through their already-owned
  `ReliableMessagingService`; failed replay remains pending, while relay success
  clears it. Recovery never creates a second messaging graph. Its relay sender
  has no node, signaling, TURN, UI or shared messaging-outbox writes; the native
  action queue owns only the immediate bounded retry window. The foreground
  coordinator consumes matching declines
  without navigation and reconciles declined history on resume. Both receiver
  and JobService are app-private; each engine releases its event subscription.
  The call title remains above caller display metadata. No second FCM service
  is created. Call-end pushes and active/terminal foreground call states cancel
  the matching alert;
  displaying or cancelling an alert does not mark missed calls as seen.
  Protected log export includes `CALL_NOTIFICATION_DECLINE` operation,
  admission, dispatch, persistence and acknowledgement, and
  `CALL_NOTIFICATION_PRESENTATION` for the native post outcome. Posting is
  observable separately from actual system display.
  Android incoming-push lifecycle is persisted by `CallLogRepository` in the
  calls box (64 recent states, two-minute TTL). Remote end atomically commits
  its tombstone and, for a known unanswered invite, one missed history entry;
  answered/terminal history is preserved. Foreground invite/end deduplication
  includes the call action. Accepting dismisses the alert and marks the invite
  handled, including when the push arrives after signaling. `CallsApi`'s
  implementation checks committed end/history before push or signaling invites;
  the check runs inside `CallSignalTransitionSerializer`, reserving FIFO order
  before storage awaits so later media/control signals cannot overtake an invite.
  Duplicate invites for the current non-idle call skip this storage lookup.
  Native dismissal and persisted handled-state writes run once per call at
  lifecycle transitions, never on byte/statistics updates; an operation failure
  permits retry at a subsequent phase transition.
  `AppCallCoordinator` reconciles a paused incoming call on attach/resume.
  Background end updates the OS badge from durable counts through lightweight
  storage reads, without foreground migration/maintenance or a call network graph.
  Android `background_fetch` headless execution enters this same owner and
  runs a bounded coordinator catch-up; it never constructs the foreground node
  or UI graph and always finishes its platform task. A timeout disposes an idle
  graph without interrupting another active callback lease; for an active graph
  disposal is requested immediately after its final lease.
  `HeadlessMessageRuntime` builds only storage, identity/session crypto, relay
  client and reliable messaging; its validated reliable callback calls
  `ChatInboundApplicationService` directly. It does not construct the
  foreground node, chat controller, calls, DHT, overlay, bootstrap signaling
  or TURN graph.
  Before building that graph, the headless owner validates the SQLite schema,
  opens secure storage, and loads encrypted mutable state needed by runtime
  configuration (including relay, Push and peer-relay-directory state). Legacy
  migration, chat-summary repair and embedded-media pruning run through a
  foreground-controlled, versioned maintenance gate; its completion marker is
  written only after every idempotent step succeeds, so an interrupted upgrade
  is retried safely.
  Foreground and headless isolates deliberately use independent Drift
  connections to the same chat SQLite file. Each native connection enables WAL,
  has a 5-second SQLite busy timeout, and keeps writes in short atomic
  transactions; SQLite serializes writers while readers remain available.
  A foreground process owns one `NetworkDependencies` messaging/relay graph.
  It does not construct a second foreground headless runtime; its normal
  post-attach/pre-optional-setup catch-up uses that owner. Android FCM and background-fetch
  callbacks retain their separate isolate-local `HeadlessMessageRuntimeOwner`.
  `NetworkDependencies.dispose()` is single-flight and closes health,
  signaling, calls, TURN, reliable messaging, transport, streams and event
  resources, including a partially initialized graph.
  Foreground and headless delivery use the same
  `ChatInboundApplicationComposition`: it constructs the real direct/group
  handlers, group key/crypto services, membership/admin controls, tombstones,
  media metadata, receipts and durable chat-summary/unread adapters. There are
  no headless group stubs or a second group processor. Group persistence
  and control failures propagate to reliable delivery, retaining the
  envelope and cursor until handling succeeds. Headless media placeholders
  enter the durable resumable byte-download queue before delivery succeeds;
  foreground byte restoration keeps its existing media lifecycle.
  Endpoint normalization is a pure shared helper, so parsing persisted server
  metadata does not import node, TURN or bootstrap service owners into this
  graph. Architecture tests traverse the complete headless import/export graph.
- On iOS, an APNs `content-available=1` wake-up uses a no-navigation relay
  catch-up fast path. The native `AppDelegate` background callback keeps its
  iOS execution completion open until the Dart background handler finishes the
  bounded durable catch-up. Early wakes are bounded/queued until
  `AppPushCoordinator` registers; if the Flutter bridge is not ready, the
  existing FlutterFire background entrypoint remains the fallback. No second
  full foreground network/UI graph is created. Correctness still does not
  depend on iOS granting that execution window: cold start begins the same
  catch-up once durable storage, identity, relay configuration, and crypto are
  ready.
- Incoming message notification effects occur only after durable message and
  chat-summary persistence. Push metadata explicitly distinguishes message
  wake-ups, control wake-ups, and calls; opening a message wake-up resolves its
  local chat after relay catch-up without waiting for bootstrap. An Android
  message-notification tap carries only the stable local chat ID and opens it
  only when that chat summary already exists locally.
- `UiPerformanceTelemetry` is an app-owned, bounded diagnostic seam: it is
  active only in debug/profile builds, aggregates frame and screen metrics,
  and emits no peer identifiers, message content, paths, or media payloads.
- DI assembly via `NetworkDependencies.create(storage: ...)`; the app/bootstrap
  root owns the shared `StorageService` instance and injects it into the
  runtime graph. `NetworkDependencies.create` builds an owned graph per call and
  no longer keeps singleton runtime state.
- App startup orchestration via `AppBootstrapCoordinator`.
- Persisted server configuration is applied before the UI becomes available, but
  bootstrap/relay/TURN/push availability probing is scheduled in the background
  and cannot delay the first usable UI.
- `ServerAvailabilityService` is the canonical runtime snapshot for configured
  Bootstrap, Relay, Push, and TURN endpoints. It distinguishes configured from
  enabled endpoints, retains disabled endpoints only for diagnostics, consumes
  probe observations and Relay operation outcomes, and prefers healthy or
  degraded candidates over known-unhealthy endpoints.
- `InfrastructureRoutingService` provides typed candidate plans for Relay,
  Push, Bootstrap, and TURN. Operation contexts centralize compatibility,
  priority, latency, previous-route hints, failover, and quorum/replication
  policy; feature and UI layers do not select concrete endpoints.
- `ServerHealthCoordinator.diagnosticSnapshot()` provides a sanitized,
  in-memory operational view of configured/enabled health, latency, exclusion
  reason, circuit state, selected routing candidates, and the successful Relay
  replicas of the latest writes. It never retains or emits message contents,
  object IDs, credentials, cryptographic material, or FCM/APNs tokens.
- Relay message writes return an authoritative `RelayWriteReceipt`: object ID,
  attempted and exact successful replicas, sanitized failures, required quorum,
  outcome, and completion time. Chat marks a message as sent only after this
  receipt confirms the required Relay quorum; downstream relay hints use exact
  successful replicas only.
- Direct text and media outbound paths do not mark a message as sent, remove
  its recoverable media state, or emit a Push wake-up until `ChatSendReceipt`
  confirms Relay quorum. A Push failure after that confirmation is independent
  from the first sent state.
- An outgoing media upload interrupted solely by Relay unavailability remains a
  persisted recoverable transfer rather than a terminal failure. It is queued
  again on app resume or restored connectivity, for direct and group chats;
  missing local source files remain terminal. Push diagnostics log schema-only
  metadata and never tokens, signatures, or payload values.
- Push events use availability-aware ordered failover. Known unhealthy,
  disabled, or circuit-open endpoints are excluded before a request when a
  healthy candidate exists; each request outcome updates shared availability,
  and an accepted endpoint stops delivery of that logical event.
- Relay hints in message and blob wake-up Push metadata are derived solely from
  the exact successful replicas in `RelayWriteReceipt`, never from configured
  topology or a pre-write candidate list. If an explicit relay ID is absent,
  the runtime derives it only from those successful replicas and leaves it
  absent when there is no receipt evidence.
- Bootstrap and TURN protocol services consume typed routing candidates from
  the shared availability layer. Bootstrap connection outcomes and TURN
  allocation outcomes feed health observations back to that layer; protocol
  reconnect and ICE mechanics remain feature-specific.
- Architecture tests prevent UI/features from importing concrete infrastructure
  endpoint selectors, keep `HttpRelayClient` construction in runtime
  composition, and prevent `PushEventService` from reading persisted Push
  configuration to choose an event destination.
- `NodeFacade` as the internal aggregate/core entrypoint during migration, with
  narrow capability contracts in `lib/core/node/node_capability_apis.dart`
  (`MessagingApi`, `CallsApi`, `IdentityApi`, `NetworkApi`, `ModerationApi`,
  `PresenceApi`, `RuntimeEventsApi`) for consumers that do not need the whole
  runtime surface.
- `MeshNode` as runtime orchestrator.
- `PushApiClient` for signed requests to `push.js` (`/devices/register`, `/devices/unregister`, `/devices/access-policy`, `/events/push`), with higher-level event construction delegated to `PushEventFactory`, `PushRuntimeMetadataBuilder`, and `PushEventService`; moderation HTTP lives separately in `ModerationApiClient`.
  The response deadline covers headers and the entire body. Expiry closes the
  connection and records `PUSH_HTTP_RESPONSE` with `network_timeout` in the
  protected diagnostic export. A stalled Push response therefore has a bounded
  wait in the group membership queue.
- Push availability is verified by an encrypted, silent self-check in
  background, foreground and restored native FCM/APNs callbacks: the server relays opaque
  X25519 ciphertext and the client marks only a matching, unexpired response
  as a working delivery channel. A failed Push endpoint does not prevent
  registration and self-check of other configured endpoints; the failed
  endpoint remains eligible for bounded retry.
- A Push event uses ordered endpoint failover: after one endpoint accepts the
  event, remaining endpoints are not sent the same payload. This prevents
  duplicate FCM/APNs delivery when endpoints hold the same device token.
- Routing authority admission is tied to the encrypted Push delivery
  self-check: only a Push that returns the opaque challenge through APNs/FCM
  may supply its routing descriptor. The descriptor carries up to three
  overlapping Ed25519 public keys, is bound to its Push origin, and is accepted
  only while an active key exists. No operator root key or Push key pin is
  compiled into the app; routing discovery and transfer tickets are not wired
  into normal relay traffic yet.
- The FCM runtime module in `lib/core/firebase` is decomposed into:
  - `FirebaseMessagingService` as the coordinator and external API,
  - `FirebasePushTokenLifecycle` for permission/token lifecycle and APNS/FCM sync,
  - `FirebasePushInboundService` for inbound orchestration,
  - `FirebasePushPayloadProcessor` for push payload processing, server-config merge, and account/group update handling,
  - `FirebasePushPayloadParsers`, `FirebasePushServerStorageMerger`, `FirebasePushServerUpdateParser`, and `FirebasePushLogFormatter` for payload normalization, server-config merge/update parsing, and diagnostics formatting,
  - `FirebasePushPresentationHandler` for foreground/open/native-fallback handling and local notifications,
  - `FirebasePushCallbackRegistry` / `firebase_push_models.dart` for callback registry and shared push models.
- The internal push/call payload model is unified through `FirebasePushPayload`: the UI open path, FCM foreground/open/native-fallback handling, and the iOS CallKit path should not keep parallel call-payload DTOs.
- `AppBadgeService` owns app icon badge state and combines unread messages with missed-call counts before syncing the platform badge.
- `PeerAccessControlService` owns local privacy/block rules: contacts-only is enabled by default, `blockedPeers` is stored locally, and outgoing calls to blocked peers are denied in `CallService`.
- `PushAccessPolicySyncService` sends the schema-v2 privacy/block and
  notification-mute snapshot (`allowMessagesOnlyFromContacts`, contacts,
  `blockedPeerIds`, four direct/group message/call mute lists, `policyVersion`,
  `updatedAt`, `snapshotHash`) to `push.js` through `/devices/access-policy`.
  Mute changes use the same sync path, but remain independent from block state.
  On a `stale` response it retries above `effectivePolicyVersion`; the server
  filters only matching push fanout before APNs/FCM and never relay delivery.
  iOS Notification Service Extension and App Group are not used for this scheme.
- Profile metadata broadcast and notification-mute policy sync remain
  best-effort after their local durable writes. A failure does not roll back the
  local value or add a retry loop; it records one sanitized diagnostic event
  without profile text, identifiers, tokens, or payload data.
- `AccountIdentity` above device identity: `accountId`, `displayName`, device list, and a `peerlink://pair` QR/deep link for pairing a second device without changing the current device-based routing.
- Overlay router + message dedup cache.
- HTTP relay client with live-relay preselection, bounded active pool, quorum
  writes, exact-replica best-effort ACK, and status tracking.
- Relay topology and object routing are separate: configured relays remain the
  local Settings-owned pool, peer-advertised relays are held in the
  TTL-bounded `PeerRelayDirectory`, and exact successful message/blob locations
  are used for targeted operations. Incoming chat metadata never merges foreign
  relays into the persistent configured pool.
- Reliable messaging envelopes, relay poll loop, ack flow.
- Incoming text and media retain the sender-created timestamp from the reliable
  payload; legacy payloads fall back to the signed envelope timestamp.
- Group chat delivery via relay group envelopes.
- Personal media delivery via relay blob + encrypted direct blob-reference metadata.
- Direct media bytes in personal chats are encrypted before relay upload; `direct_blob_ref` metadata is marked with `mediaCipher=direct_session_v1`.
- Chat owns image/video thumbnail generation and history backfill. Thumbnails are stored as shared encrypted canonical media and opened through LocalMediaAccess for rendering; video bubbles show the frame with a play overlay, falling back to a black placeholder when unavailable. Android uses MediaMetadataRetriever; iOS/macOS use AVAssetImageGenerator through MediaThumbnailChannel. macOS encodes JPEG with NSBitmapImageRep, samples up to five frames (including zero for short clips), and atomically writes the temporary output from a utility queue. The channel belongs to the foreground Flutter window; no headless decoder or independent retry is created. On iOS, SceneDelegate connects this channel after the Flutter window is created; AppDelegate retains the legacy launch registration. Thumbnail failures remain best-effort and never trigger a media download. iOS frame rendering was confirmed by the user; macOS full bubble/restart acceptance remains pending.
- Group media and group text blob transport path (single upload + metadata fan-out).
- macOS registers MediaThumbnailChannel in MainFlutterWindow.awakeFromNib on
  the newly created FlutterViewController, before super.awakeFromNib; relying
  only on AppDelegate.applicationDidFinishLaunching can leave the release
  window without a method handler. AppDelegate registration is idempotent fallback.
- Explicit gallery export keeps the decrypted source lease until the platform
  writer completes. CanonicalMediaStore derives allowlisted image/video suffixes
  from authenticated filename metadata; opaque image `.bin` paths cannot be used
  with Android MediaStore because SaverGallery determines MIME from the source
  extension. Android saves through SaverGallery with `skipIfExists=false`;
  iOS uses `MediaGalleryService.saveMedia → MediaGalleryChannel.saveMedia →
  PHPhotoLibrary.performChanges`, requesting add-only authorization. Each user
  action saves a new copy; matching filenames never count as proof of a prior
  export. iOS returns success only after Photos completes, and permission/write
  errors propagate to the chat snackbar. No full-library scan, background export
  or automatic retry is used; the source remains encrypted in managed storage.
  Physical iOS/Android gallery acceptance remains pending.
- Incoming relay-media restore uses persisted retry state and can continue on chat reopen, app resume, and connectivity restoration; Android foreground service is not used for this.
- Automatic media prefetch accepts image/audio/video blobs with a known size
  up to 32 MiB. Larger, unsupported, or unknown-size blobs remain in a
  persisted deferred queue until explicit user action; local media writes
  use temp-file flush followed by atomic rename.
  Android headless runtimes keep optional media
  prefetch disabled (zero concurrent downloads, blobs and bytes per wake).
  Media metadata and deferred-restore state are durable before ACK; required
  group text/avatar blobs retain their existing inbound handling.
- Server-side group membership enforcement in relay write path.
- Group membership sync via `/relay/group/members/update`.
- Group roles are persisted as `owner`, `admin`, and `member`: only the known
  owner may change administrator assignments. An owner role change increments
  `delegationVersion`, reissues signed relay tokens to remaining admins, and
  invalidates all previous tokens. The version is owned only by the owner's
  local group state; relay verifies it inside signed tokens but does not persist
  or compare it. Relay retains only the owner-published current token snapshot
  required to reject a revoked admin. Tokens expire after 999 days. Admins may
  use a current token only for add/remove of regular members.
- An administrator's own owner-signed delegation is additionally retained in a
  dedicated secure group-delegation record and restored only after membership,
  role and monotonic `delegationVersion` checks. Expired, revoked, malformed or
  signature-invalid capabilities are removed; owner recovery remains an
  emergency path rather than a restart dependency.
- Administrator-delegation recovery is bounded by its requested timeout: each
  poll waits no longer than the remaining deadline before a relay membership
  mutation is rejected.
- The owner publishes the exact signed token snapshot that was delivered to
  administrators; relay rotation must not mint a second, different snapshot
  for the same `delegationVersion`.
- A `set_admin` control from the known owner may fill this device's missing
  delegation when it has the same locally recorded `delegationVersion` (for
  example after a Push state update arrived first); older versions are ignored
  and an existing local token is never replaced by that path.
- Group creation is staged locally and persisted only after mandatory relay
  membership registration and initial control dispatch succeed. A failure
  removes the staged chat and generated group key, preventing a ghost group
  summary from surviving restart.
- The group overflow menu exposes an owner-only administrator list. Checkbox
  changes are saved as one role update; administrators are listed before other
  members, with each section sorted by display name.
- Group information shows whether the local peer is currently in the persisted
  membership; a non-member state is shown in the error color.
- Sending preserves the persisted roster. Group text, file references and their
  visible pushes require group-store confirmation. When a relay quorum explicitly
  rejects the sender, a stale client can verify its own absence with the known
  owner through the direct reliable controls described in NETWORK_FLOW.md.
- Administrators may add members and remove regular members, but cannot change
  roles or remove the owner or another administrator.
- Owner and administrator actions enter the same per-group queue in
  `ChatGroupService`. It checks the actor's current membership and role,
  submits the proposed delta to Relay, persists the confirmed change and rotates
  the key. A subsequent local role change also waits for the outgoing controls.
  The administrator authenticates the delta with an owner-signed delegation.
- A foreground client that receives conflicting key material at the current
  version starts the existing owner recovery workflow. A verified newer current
  version lets it discard an obsolete conflicting control without replacing a
  historical key.
- Before deriving recipients for an outbound group message, a returning client
  polls reliable relay controls. An owner never republishes a local membership
  snapshot as a side effect of sending, so an offline owner cannot overwrite a
  relay-confirmed administrator membership change with stale state.
- After relay confirmation and local key rotation, the group UI updates.
  The removal action waits for the reliable control to each excluded peer.
  Distribution to remaining members continues on the per-group background queue.
- Group invite, key and membership controls use the legacy-compatible direct
  reliable path plus a silent/data-only `direct_update` wake-up with
  `wakeUpOnly=true` for each participant; Push rejects any visible alert for it.
  Visible Push is limited to new user messages in direct and group chats.
  Adding participants waits until these controls have been queued durably;
  removal prioritizes excluded peers before distributing the new key to remaining members.
- Push presentation classifies explicit control/wake-up payloads (including
  group-membership and delegation controls) as internal on both normal and
  opened-push paths: they run sync/fetch side effects only and never create a
  notification or pending navigation.
- Silent group-membership wake-ups carry the control sender identity so a
  client can apply the same owner/admin authority check when Push arrives
  before the reliable control fetch; the reliable control remains authoritative.
- A group ciphertext decrypt failure requests key recovery over the E2E direct
  control path from the known owner and member administrators. The transport
  sender must equal the requester in the payload. Admins can resend the current
  key. The owner can rotate automatically on a qualifying report. Wake-ups
  remain silent/data-only.
- Incoming role controls are accepted only from the known owner. Membership
  controls may also originate from a known admin, but admin cannot remove an
  owner or another admin; relay authorization additionally requires its token.
- `group_remove_member` is the signed group control for an owner/admin removal
  of a regular member. The legacy `remove` control remains readable for
  compatibility; neither control may remove the owner.
- Admin-originated group invites carry a cryptographically verified owner
  delegation, so a recipient protected by contacts-only can safely accept the
  invitation. Invite delivery precedes group-key delivery for a new member.
- Outbound group-control operations are ordered per group: an add participant
  distribution (invite, key, membership) completes before a following
  `set_admin` control is sent, so a newly added participant cannot discard its
  role assignment as an update for an unknown group.
- Chunked blob upload support in relay protocol (`chunk` + `complete`) with client fallback.
- Group media encrypted bytes use compact binary `PLG2` payload format (legacy decode path remains).
- Group media crypto for large payloads is offloaded from UI isolate to background isolate.
- Relay fetch GET path includes transient retry/backoff on connection-drop errors, including premature connection close before HTTP headers.
- Relay runtime paths now prefer only live relay servers, capped at 3 selected servers for message/media operations.
- Relay control writes, fetch, and blob fetch are parallelized across selected relays to avoid cumulative timeout delays from dead servers.
- Relay HTTP `4xx` responses are request-level rejections, not availability
  failures: the responsive relay remains in the active pool. Only transport
  failures, timeouts, and `5xx` responses enter the relay health cooldown. If
  there is exactly one configured relay, an operation failure does not impose
  the multi-relay cooldown: the next operation performs a bounded health probe
  so a transient timeout cannot stall all delivery for two minutes.
- Blob fetch expands beyond the current live shortlist after all shortlist candidates return `404`, before declaring a blob missing.
- Call stack is decomposed into bounded controllers/orchestrators for peer bootstrap, connection, negotiation, media readiness, video signaling/transceivers/quality, remote control, terminal lifecycle, runtime tracking, epoch timers, and diagnostics.
- Calls now own call history persistence and native call bridge adapters under
  `lib/features/calls`: `infrastructure/call_log_repository.dart` and
  `platform/*call*_service.dart`. The old `lib/core/runtime/*call*` paths are
  temporary compatibility exports.
- Call push lifecycle uses distinct event identities: incoming invite is
  `type=call_invite`, while terminal cancellation/end is `type=call_end`
  with compatibility markers `callAction=end` and `mediaType=end`. This keeps
  push-server dedup from collapsing terminal end into the earlier invite for the
  same `callId`; killed/background Android can therefore receive the high-
  priority end wake-up, cancel the native call alert, persist missed history and
  refresh the badge.
- The call-control layer uses two channels for critical commands (`call_invite`, `call_accept`, `call_reject`, `call_end`): fast bootstrap signaling with bounded retries and a fallback direct reliable control payload `__peerlink_call_control_v1__`, so lost signaling packets or temporarily divergent bootstrap state do not leave the other side ringing indefinitely. Duplicate delivery of `call_invite` for the already current `peerId/callId` is idempotent in every non-idle phase and is not converted into `call_busy`. Terminal lifecycle also emits a final `call_end` through the same dual path before local runtime reset.
- Calls no longer depend on concrete Chat fallback wiring inside `MeshNode`:
  `CallService` consumes the `CallControlTransport` port, and
  `NetworkDependencies` wires `ReliableCallControlAdapter` over `ChatService`
  for the reliable fallback path.
- TURN allocator and TURN server configuration from settings.

Current constraints:
- Bootstrap signaling remains centralized by contract, but runtime now keeps multiple bootstrap WebSocket channels alive through an aggregator.
- DHT layer is skeletal (`KademliaProtocol` pass-through API).
- Runtime reliable-message encryption is enabled by config (`enableEncryption: true`).
- `PeerSession` currently manages only direct transport mode.

## 3. Current Dependency Graph

```text
main.dart / app bootstrap
  -> AppCompositionRoot
    -> AppBaseDependencies
      -> StorageService / local IdentityService / appearance / locale
    -> AppLocalDependencies
      -> AppUiDependencies / production controllers / late-bound ports
      -> local chat summaries/history / contacts / call log / cached avatars
      -> UiShell / UiApp (one persistent production graph)
    -> NetworkDependencies (after first interactive frame)
      -> AppDependencies / RuntimeBinding.attach existing local ports
        -> AppPushCoordinator / AppDeepLinkCoordinator
        -> AppCallCoordinator / AppLifecycleCoordinator / AppBadgeCoordinator
UI
  -> local presentation APIs / attached network capability APIs
    -> MeshNode
      -> Identity / Session / Signature
      -> TransportManager
        -> PeerSession
          -> WebRtcTransport (direct)
      -> OverlayRouter
      -> RelayClient (HTTP)
      -> PushApiClient (HTTP)
      -> ModerationDeliveryService -> ModerationApiClient (HTTP)
      -> FirebaseMessagingService
      -> ReliableMessagingService
      -> ChatService
      -> CallService
      -> BootstrapSignalingService
      -> TurnAllocator
      -> RoutingTable / RecordStore / DhtTransport / KademliaProtocol
      -> NetworkEventBus
```

## 3.1 Application Composition (`lib/app`)

- `AppCompositionRoot` is the top-level composition root for the Flutter
  application process.
- It creates one shared storage and local identity owner. `createLocalDependencies`
  composes production controllers, repositories, cached profiles/avatars and
  typed late-bound ports, then waits for local history/key/cache restoration.
  `createRuntimeDependencies(base, local)` creates only the network graph,
  reusing that identity and the locally composed server-health owner.
- `UiShell` always builds the same `UiApp`. An `IndexedStack` retains tab states;
  only the active tab enables Hero transitions. Bind changes capabilities rather
  than the Navigator, screen subtree, loaded history, scroll, draft or reply.
  Process-local drafts/reply targets also survive leaving and reopening a chat
  (bounded to 100 chats); they are not persisted across process termination.
- `RuntimeBinding.createAndBind` joins concurrent callers and transitions through
  `notBound → binding → bound`. Binding the same runtime again is a no-op;
  another runtime is rejected. Failure returns to `notBound/degraded`, with up
  to three delayed creation retries; connectivity recovery can trigger another
  attempt. No retry rebuilds the presentation graph.
- Offline local settings restore configured server lists without starting
  probes. Runtime attachment enables existing server-health initialization,
  chat lifecycle subscriptions, presence, moderation, calls and push/deep-link
  coordinators. Send/redial before bind reports offline without clearing drafts.
- Awaitable inbound event forwarding preserves durable chat handling before
  ACK. The local graph owns ports/bridges and server health; its disposal closes
  awaitable inbound handlers (including in-flight persistence), subscriptions,
  controllers and capability stream bridges before disposing
  network and base dependencies. A failed partial network graph never disposes
  the retained local server-health owner.
- Android foreground startup markers are also emitted to release logcat by a
  bounded platform sink accepting only validated diagnostic fields.
- `LocalAvatarCache` restores bounded embedded avatar backups through an injected
  composition callback; profile application code does not create that adapter.
- `AppDependencies` is an owned dependency container, not a global service
  locator. Bootstrap/UI receive concrete dependencies explicitly from it.
- `AppPushCoordinator` owns app-level FCM callback registration, opened-push
  call handling, moderation/group callback dispatch, and relay polling for
  opened message pushes; UI keeps tab navigation ownership through injected
  callbacks.
- `AppDeepLinkCoordinator` owns app deep-link parsing and dispatch for
  invite/config/pair/call links.
- `AppCallCoordinator` owns call-state subscriptions, terminal call-log
  recording, CallKit open-call events, and missed-call badge refresh triggers.
  It subscribes before handling the current runtime snapshot, so a terminal
  state reached before UI attachment is recorded too; duplicate terminal events
  are suppressed, and persistence failure permits a later replay. Call pushes,
  CallKit route opening, terminal recording and runtime attachment refresh counts
  without marking history seen. Seen state changes on explicit history opening
  or a history action, rather than automatic navigation to the call surface.
- `AppLifecycleCoordinator` owns app resume orchestration.
- `AppBadgeCoordinator` owns durable unread/missed-call navigation listenables
  and app-icon badge sync. It restores counts at local UI startup and resume,
  and joins concurrent refresh requests in one single-flight drain.
  Independent headless SQLite connections do not share Drift watch events;
  resume and completed catch-up explicitly request durable reconciliation.
  Message callbacks request storage reconciliation rather than supplying counts.
  Both navigation destinations rebuild independently of the presentation shell.
  `AppUiDependencies` owns coordinator/notifier cleanup.
- Chat SQLite schema v4 maintains unread counters with INSERT/UPDATE/DELETE
  triggers in the message transaction; upgrade repairs counts from durable
  messages. Summary saves recompute their count from storage and cannot restore
  a stale UI count. Replay/upsert preserves an existing read flag. Loaded-history
  saves upsert their window, and mark-read covers all durable unread messages,
  including messages outside a paginated window; explicit deletes own removal.
- `CallLogRepository` atomically mutates bounded history through the box lock,
  reads committed values across isolates, and records seen incoming missed-call
  IDs rather than a wall-clock cutoff. Late persisted calls stay unseen; existing
  timestamp markers remain a compatibility fallback until a seen-ID snapshot
  is recorded. `CallsController` and `AppBadgeService` share this persistence API.
- The FCM background handler remains a separate background isolate composition
  root where platform constraints require an independent lifecycle. On Android,
  its registered native message-notification port may publish a visible message
  alert only after catch-up has durably stored the message and summary; control
  wake-ups remain data-only. The headless isolate does not use the foreground
  UI lifecycle filter when publishing that durable alert. It composes the
  existing durable chat inbound owner (without a widget tree) before polling,
  then disposes it after the bounded catch-up. Notification sender labels use
  the local contact name, then stored PeerLink profile name, then peer ID;
  encrypted/control group envelopes never produce user-visible alerts. Native
  message notification ownership is always the stable chat ID, so reading a
  direct or group chat cancels only that chat's alerts.

## 4. Layer Boundaries

### 4.1 UI (`lib/ui`)

- Screens, widgets, state controllers.
- Existing broad consumers may still use `NodeFacade` during migration; new or
  migrated consumers should depend on narrow node capability contracts. App
  push/deep-link/call coordinators, active/call-history call surfaces,
  presence, restriction, Settings, and Chat presentation/application seams now
  avoid unrestricted `NodeFacade` imports.
- Runtime localization lives in `lib/ui/localization`: `AppLocaleController` persists the selected language in settings storage, `AppStrings` provides the lookup/formatting API and Flutter localization delegates for `MaterialApp`, and per-language dictionaries live in `lib/ui/localization/dictionaries`.
- Screen composition pattern is standardized:
  - `*_screen.dart` for orchestration/state wiring,
  - `*_view.dart` for layout widgets,
  - `*_styles.dart` for design constants.
- Chat modules are split into focused units (`chat_screen_view`, `chat_screen_helpers`, `chat_screen_unread_divider`, `chat_screen_media_actions`, `chat_screen_app_bar`, `chat_screen_message_list`, `chat_screen_audio_actions`, `chat_screen_actions`, `chat_screen_mime_type`, `chat_screen_scroll_coordinator`, `chat_screen_unread_target_resolver`, `chat_screen_lifecycle`, `chat_screen_viewport_state`, `chat_screen_presenter`, `chat_screen_back_swipe_coordinator`, `chat_screen_composer_coordinator`, `chat_controller_parts`, `chat_controller_media`).
- Chat vertical ownership has started in `lib/features/chat`: `domain`
  owns `Chat`/`Message`, `infrastructure` owns `ChatRepository`, and
  `application` owns chat payload models, outbound codec, receipt handling,
  read-state handling, and message mutation. Chat SQLite/Drift storage is now
  owned by `lib/features/chat/infrastructure/chat_database.dart`, with the old
  `lib/core/runtime/chat_database.dart` path kept as a temporary compatibility
  export. Chat message persistence is behind `ChatMessageStore` /
  `ChatDatabaseChatMessageStore`, and summary persistence is behind
  `ChatSummaryStore` / `ChatDatabaseSummaryStore`, so `StorageService` no
  longer exposes public chat message/summary business APIs. The old
  `lib/ui/models` and selected `lib/ui/state/chat_*` paths are temporary
  compatibility exports.
- `ChatScreen` now keeps only orchestration/state wiring; the AppBar, message-list overlays, voice-recording flow, dialog/action flow, lifecycle wiring, viewport state, presentation logic, composer/send/reply flow, and back-swipe gesture are moved into dedicated screen modules.
- Message forwarding lives in `ChatForwardService`; `ChatScreen` only opens the target sheet and calls the service through `sendMessage`/`sendFile` callbacks.
- `ChatController` decomposition is extended through dedicated services and bounded coordinators/handlers for repository access, summary, file queue/send/progress/transfer, direct lifecycle, direct/group inbound/outbound, group control/content/crypto, cleanup, history load, message mutation/send, incoming media restore, outgoing relay-media resume, account payloads, reply metadata, contacts, read state, message receipts, and group flow; the controller should stay an orchestration/facade layer.
- Base chat-state dependency assembly lives in `features/chat/application/chat_controller_dependencies.dart` and is built by `lib/app/composition/chat_controller_composition.dart`. `ChatController` receives the Chat-owned `ChatRuntimeApi`; production adapts the temporary `NodeFacade` through `ChatRuntimeNodeAdapter`, and architecture tests prevent `ChatController` / `features/chat/application` from importing unrestricted `NodeFacade`.
- `ChatControllerComposition.create()` receives cohesive presentation/application
  ports (`ChatMessageStatePort`, `ChatMediaStatePort`, group, lifecycle,
  notification, inbound, and account-payload ports) instead of a giant list of
  `ChatController` callbacks. `ChatController` provides private local adapters
  for those ports, while application/composition code depends only on the port
  contracts.
- `ChatControllerDependencies` exposes grouped dependencies for persistence,
  messaging, groups, media/lifecycle, and safety instead of a flat bag of
  individual implementation services; architecture tests guard the grouped
  top-level surface.
- Message workflow entrypoints used by `ChatController` are behind
  `ChatMessagesApi`: text send, retry, mark-read, receipt application, delivery
  status updates, and message mutation helpers are delegated to the chat
  application layer instead of individual internal services.
- Group workflow entrypoints used by `ChatController` are behind
  `ChatGroupsApi`: group creation, participant changes, metadata/avatar
  updates, membership synchronization, key rotation, deleted-group state, and
  incoming membership updates are delegated to the chat application layer.
- Media workflow entrypoints used by `ChatController` are behind
  `ChatMediaApi`: file send/cancel, queue drain/resume, outgoing relay-media
  resume, incoming media restore/resume, embedded media restore, thumbnails,
  transfer progress/status helpers, and media lifecycle disposal are delegated
  to the chat application layer.
- History workflows used by `ChatController` are behind `ChatHistoryApi`:
  initial load, pagination, unread anchors, loaded-history persistence,
  unload, message-offset lookup, and group-key initialization.
- Cleanup and safety workflows are behind `ChatCleanupApi` and `ChatSafetyApi`;
  presentation state must not import cleanup, moderation, access-control,
  group-key, or relay-transfer implementations.
- Account pairing/membership payload decoding lives in `chat_account_payload_decoder.dart`, and reply metadata creation lives in `chat_reply_metadata_resolver.dart`; `ChatController` must not absorb these responsibilities back into its body.
- Group crypto is moved out of `ChatController` into `lib/core/security/group_message_crypto_service.dart` next to `group_key_service.dart`; UI/state code must not keep its own pack/unpack or encrypt/decrypt implementation for group payloads.
- Group `memberPeerIds` must be kept in canonical form (`trim + unique + sort`) in both runtime state and persisted group meta, so equivalent membership sets do not create fake persistence churn due only to ordering.
- `groupMembers` must resolve authorization from pre-existing local ownership
  and known administrator state before mutating `memberPeerIds`; payload-
  declared owner or admin metadata cannot grant that authority. An
  administrator may mutate only regular membership, while `leave` remains a
  separate member-originated flow.
- Local group avatar path should be committed only after successful `groupMembers(action=avatar)` broadcast; a failed fan-out must not leave the local group state partially updated with a new avatar path.
- Top-level Contacts/Chats/Settings pages use compact AppBar-led layouts without descriptive page-copy headers; contact, chat, and call-history rows share the same tight spacing/internal-padding constants via `CompactCardTileStyles`.
- `MessageBubbleStatusRow` renders outgoing receipt checks as overlapping marks: 1 check for sent, 2 for delivered, 3 for read.
- PeerLink contacts are internal app contacts keyed by Peer ID; system Contacts/address-book access is not used and should not be requested in platform permissions.
- Contact domain and persistence ownership now lives under
  `lib/features/contacts`: `domain/contact.dart` plus
  `infrastructure/contacts_repository.dart` and
  `contact_name_resolver.dart`. The old `lib/ui/models/contact.dart` and
  `lib/core/runtime/contacts_repository.dart` paths are temporary compatibility
  exports.
- `PeerAvatar` uses square thumbnails with 8 px rounded corners; profile/group
  cards use 22 px corners matching message bubbles. Image and fallback shapes
  match. Avatar cropping uses a square frame with 22 px rounded corners and
  localized frame instructions; the stored output remains a full 320×320 PNG,
  with corner clipping owned by presentation. Avatar ownership/media access are unchanged.
- Contact rows show avatar, one display label (contact name or short peer id), and last-seen text; chat rows show avatar, chat title, last message, and unread badge without last-seen text.
- Contact rows mark locally blocked Peer IDs with a `block` icon; the long-press contact menu supports rename and block/unblock.
- Chat rows show top-right receipt checks for the last outgoing message. Chat rows and message timestamps share local calendar formatting: today `HH:MM`, another day this year `DD.MM`, another year `DD.MM.YYYY`.
- The chat attachment sheet shows only implemented actions `Gallery` and `Paste` plus `Cancel`; placeholder `File`/`Location` actions are removed from the UI.
- Contact rows expose a long-press action menu for renaming the saved display name while preserving the peer ID.
- Contacts ordinary sharing is a single tap: `InviteFlowCoordinator.createInviteUrl()` signs a manifest with the local identity, posts it to `https://tangash.org/invites`, and the UI immediately opens the system share sheet with `https://simplegear.org/i/<token>`. Payload links remain only for backward-compatible QR/import.
- Profile display name is owned by typed `Profile` / `ProfileStore` persistence;
  `SettingsController` uses the narrow `ProfileMetadataApi` and no longer owns
  the legacy username key. `SettingsProfileStore` migrates
  `peerlink.profile.invite_username.v1` to `peerlink.profile.v1`. Display-name
  updates reuse the shared Profile control-message transport: they fan out to
  known peers, and QR scan sends the scanner profile to the QR owner. Inbound
  updates preserve manual contact aliases. User QR carries display name only as
  display metadata for the `Name` field.
- Local Profile also owns the typed `about` field in the same store: its value
  is trimmed, may be empty and is limited to 160 Unicode characters. The
  existing `profileUsername` control message carries optional `about` metadata
  additively; legacy username-only payloads remain valid.
- Settings renders the editable local `About me` field immediately below the
  display-name field through `ProfileMetadataApi`; the presentation path has no
  direct storage dependency.
- `InviteFlowCoordinator` is the single application owner for both creation and application: it creates a manifest from local identity/name/server metadata, and on `/i/<token>` resolves the validated manifest → ensures default configuration through `InitialServerConfigBootstrapper` → merges optional custom servers → verifies `peerId + identityBundle` → upserts contact → ensures direct chat → emits navigation intent. `AppDeepLinkCoordinator` remains transport-only; UI owns only the share-sheet presentation.
- Invite ownership is explicit: `InviteManifest` validation is domain,
  `InviteApi` and `PendingInviteStore` are application contracts, and HTTP plus
  Android Install Referrer are infrastructure. Retryable failures persist only
  a validated token through the Invite-owned store and resume at startup/app
  resume. `[invite]` diagnostics record lifecycle event names without tokens,
  identities, manifests, or error details.
- `username` is display metadata only. Contacts persist name provenance (`manual`, `inviteUsername`, `peerIdFallback`) so manual names are preserved and an invite username can replace/update non-manual names.
- On successful short-invite acceptance, the accepting peer best-effort sends
  its configured display name, about and avatar to the inviter over the profile
  transport; profile sync failure never rolls back the accepted invite.
- The Settings `Share configuration` action produces text with direct app link `peerlink://config?payload=...` plus fallback `https://simplegear.org/config?payload=...`, containing only currently available server config. App-side config deep links merge `bootstrap/relay/turn/push` directly, while QR scan/import still uses the explicit import-mode dialog.
- macOS deep-link delivery is native: `MainFlutterWindow` configures `DeepLinkChannel` with the created `FlutterViewController`, `AppDelegate` registers URL handlers early, and both custom scheme (`peerlink://invite|pair|config|call`) and supported web links are forwarded to Flutter. Android handles the same custom/web link families through the native runner and app links.
- The Settings `Account and devices` block shows the current `accountId`, known device count, a `peerlink://pair` QR for pairing another owned device, and a scan flow for importing a pairing payload.
- Call history rows use compact internal padding, smaller status-icon blocks, and tight separators between rows; display names resolve from current contacts with a short peer-id fallback.
- Shared typography is centralized through `AppTheme.fontFamily` and applied to app text styles, AppBar, NavigationBar, inputs, dialogs, and snackbars.
- Chat opening scroll positioning is single-flight: `ChatScreen` schedules only one initial bottom/unread viewport pass at a time to avoid duplicate startup jumps, and initial bottom mode keeps settling across several frames while restored media can still change list height.
- First-unread positioning probes the lazy list until the divider or message key is mounted, avoiding index-ratio fallback errors caused by tall failed media placeholders.
- Reply navigation uses a monotonic smooth scan to mount the target message before final `ensureVisible`, instead of alternating visible probe jumps.
- Open-chat read marking uses throttled single-flight scheduling and the actual newest-row viewport clip on the current route in a resumed app; cached/offscreen rows retain unread state. Wheel/trackpad and ballistic scrolling are supported without a drag-only gate.
- Chat opening initial history selection and unread anchoring skip failed incoming media placeholders, so old download-error items do not pull the loaded window or viewport away from newer content.
- Video-file bubbles render a compact black placeholder with a play overlay; `video_player` is not initialized inside message bubbles.
- Message file/audio/video previews use asynchronous cached local-file availability checks instead of synchronous `existsSync()` calls in build paths.
- Media viewer shows a user-friendly fallback for Android codec errors such as `video/dolby-vision` / HDR 10-bit and lets the user open the original file in another app.
- Settings uses aggregated bootstrap/relay/turn cards on the main screen and dedicated list screens for managing each server group.
- Settings contains `Privacy & Safety` above self-hosted/server sections: contacts-only switch, user-facing safety policy summary, and a dedicated blocked Peer ID screen with contact-name resolution.
- The app version is shown in Settings only inside About/Legal, without a separate top footer before the first card.
- Settings server summary cards subscribe to availability streams, and exported server-config QR payloads refresh when bootstrap/relay/turn/push availability changes.
- Settings initialization is single-flight: reopening the screen reuses the
  completed initialization rather than restarting health/storage/read-model
  work. Pairing polling runs only while an outgoing request or active pairing
  session exists; avatar and server availability updates stay scoped to their
  respective sections.
- `SettingsController` in `lib/ui/state` is now decomposed: server-status presentation is in `settings_server_status_presenter.dart`, invite encode/parse is in `settings_invite_codec.dart`, and pairing flow logic is in `settings_pairing_flow_service.dart`. It receives `IdentityApi`, `NetworkApi`, and `MessagingApi` instead of unrestricted `NodeFacade`; settings application services live under `lib/features/settings/application`, and the old `lib/ui/state/settings_*` paths are temporary compatibility exports.
- `UiApp` owns presentation-shell state, screen composition, tab selection, and
  Navigator/UI effects. It receives dependencies from `AppDependencies` and
  delegates non-presentation orchestration to app-level coordinators. Message
  and receipt updates do not rebuild the shell: `AppBadgeCoordinator` exposes
  durable unread/missed-count listenables and only the affected badge rebuilds.
- `ChatListReadModel` is the Chats presentation projection: it caches the
  ordered visible chat IDs and exposes peer-scoped row listenables. A message
  update refreshes its own preview/unread snapshot and changes list structure
  only if the chat must move; `ChatTile.build` never scans message history.
  `PeerAvatar` filters avatar updates by peer ID, so an avatar change updates
  only that avatar subtree.
- `ChatMessageFeedReadModel` is the open-chat projection: it keeps ordered
  visible message IDs and row-scoped listenables. Append and pagination update
  only their affected ranges; a receipt/status replacement rebuilds only its
  bubble. Resume and group message push catch-up reconcile committed messages
  from independent background writers into a loaded group history window.
  The history coordinator keeps the live rows and publishes the group's update
  to the feed without moving the viewport. Chat lifecycle refreshes feed,
  chrome, composer, and viewport scopes independently. Closing a chat
  preserves Flutter's shared image cache;
  frame-timing diagnostics are active only in debug/profile builds.
- `PresenceService` owns one app-lifetime minute clock and peer-scoped presence
  snapshots. Contacts rows listen only to their peer snapshot, while
  `PeerAvatar` filters avatar updates by peer ID; neither event rebuilds the
  whole Contacts screen.

### 4.2 Core Entry (`lib/core/node`)

- `NodeFacade`: compatibility aggregate during migration.
- `node_capability_apis.dart`: narrow public contracts for messaging, calls,
  identity, network, moderation, presence, and runtime events. `NodeFacade`
  implements these contracts while the broad facade remains available
  internally during migration.
- Unified messaging/blob entrypoints live here: `sendPayload(...)`, `uploadBlob(...)`, `downloadBlob(...)`.
- `MeshNode`: composition/lifecycle/signaling routing.
- `MeshSignalRouter`: the extracted routing seam for the signaling -> `CallService` / peer-transport boundary inside `MeshNode`.

### 4.3 Runtime (`lib/core/runtime`)

- `NetworkDependencies`: dependency graph builder.
- `AppBootstrapCoordinator`: post-bootstrap wiring (servers, background tasks).
- Storage runtime (`StorageService` as facade, `storage_service_paths`, `storage_service_migrations`, `storage_service_media`). Production storage ownership is explicit in app/bootstrap entrypoints; the Android FCM background handler creates isolate-local storage for its lifecycle; iOS fallback joins the existing Runner owner. Feature repositories/database implementations should live under their owning feature modules; legacy `core/runtime` import paths remain only as temporary forwarding exports where needed.
- `ApplicationPersistence` owns only the bootstrap mutation lease;
  `CanonicalApplicationState` rejects secret keys and has no generic secret API. `PlatformSecretStore` has no filesystem fallback, cache or mutable global
  state. Group-secret mutations share the existing SQLite writer lock; platform
  secure storage owns encrypted bytes, not `box_mutations.sqlite`.
- Mutable application state uses versioned `application_state_nodes` in the same
  canonical SQLCipher database/key as Chat. Contacts/calls/settings/groups and
  nested collection values are normalized into typed nodes; only changed nodes
  are written. `put/delete/clear/update/updateAll` read committed state and mutate
  atomically; synchronous getters retain local snapshots, `readLatest` reads DB.
  Foreground imports active non-secret JSON in one transaction, validates typed
  values and encrypted source digests, then deletes sources. Headless requires
  completed readiness and cleanup. Existing SQLite lease/queue serializes writers;
  BUSY/LOCKED BEGIN/COMMIT retry yields every 20 ms for at most 5 s, without
  repeating the callback. Each instance-owned adapter closes connections after
  operations and releases key/path state at StorageService disposal. No new
  mutable global or feature ownership is introduced. Large boxes still load and
  traverse in memory; typed domain query tables remain a future specialization.
- SQLite provisioning uses the default `sqlite3` 3.x native-assets build hook
  for both Drift and the direct `box_mutations.sqlite` connection. Drift has
  a minimum supported version of 2.34.3; no `sqlite3_flutter_libs`, SQLite pod,
  or `source: system` override is used. Android and Apple release builds bundle
  SQLite instead of depending on an OS-installed library. Desktop uses the
  same hook; the current `dart:io`/`NativeDatabase` storage is not a web backend.
  A cold CI build needs access to the package's GitHub release assets, whose
  SHA-256 hashes are verified by the hook.
- Moderation belongs to `lib/features/moderation`: domain owns report models,
  application owns policy/report/access workflows and narrow contracts, and
  infrastructure owns HTTP, delivery, and the persistent outbox. Related
  `core/runtime/*` paths remain compatibility exports only.
- `ModerationLifecycleService` retries pending reports on startup, resume, and
  connectivity recovery; Chat lifecycle does not own the moderation outbox.
- SQLite chat storage keeps message uniqueness scoped to a chat through `(peerId, messageId)`, so the same message id in different chats cannot overwrite another chat's row.
- Real SQLite chat persistence coverage exists in `test/core/runtime/storage_service_chat_messages_test.dart` through `ChatDatabaseChatMessageStore` and should be kept for chat-message persistence changes.
- `StorageService` now acts as an orchestration/facade layer over storage helper modules, owns instance-scoped runtime state, and should not grow back into a monolith.
- Calls history persistence is owned by `lib/features/calls/infrastructure/call_log_repository.dart`; `StorageService` only exposes the raw calls box needed by that repository and cross-cutting badge logic.
- Storage runtime is decomposed into:
  - `storage_service_paths.dart` for root/media path resolution and shared path helpers,
  - `storage_service_migrations.dart` for application/group-secret load, legacy migrations, summary repair, and embedded-media pruning,
  - `storage_service_media.dart` for file/media persistence, legacy media restore, cleanup, and storage size helpers.
  - on iOS, `IosMediaReconciliation` runs before runtime SQLite opens and
    non-destructively unions media that survived in every known legacy
    tmp/cache/pre-migration root into the durable Application Support media
    root. It then scans the full chat message table and repairs recoverable
    paths to relocatable `media:v1:` locators; a unique cross-peer legacy match
    and strictly validated outgoing `Documents/picked_images` original may also
    be recovered. Source roots/backups are retained and conflicting canonical
    bytes are never overwritten.
- Runtime storage cleanup is explicit-only:
  - users can clear concrete categories (`Media files`, `Messages database`, `Logs`, `Settings and service data`) from Settings,
  - heuristic orphan-media cleanup is intentionally removed because it is unsafe with legacy media recovery paths.
- The `Storage` block in Settings now follows the same navigation pattern as the server cards: tap the whole card and use the chevron to open details.
- `IdentityService` provides stable `peerId` (v2) plus legacy id metadata for compatibility.
- The identity/security layer is decomposed: `IdentityService` should remain an orchestration/facade layer, `identity_key_store.dart` owns the key-store abstraction and secure-storage bridge, `identity_storage_support.dart` owns storage/keypair/install-id helpers, and `identity_membership_crypto.dart` owns membership/update signing and verification payload logic.
  Initialization can report a fixed `IdentityInitializationStage` enum to app
  bootstrap (key restoration, bundle signing, endpoint/account restoration);
  progress callbacks expose no key bytes, token, identifiers or payload and
  do not alter crypto or persistence semantics.
- `SelfHostedDeployService`: SSH deployment orchestration for personal server stack, staged progress (`1/14 ... 14/14`), post-deploy connectivity checks, and fixed self-hosted endpoints `wss://<ip>:443` / `https://<ip>:444`.
- `AvatarService` now lives in `lib/features/profile/application`: it owns
  encrypted local avatar cache, legacy embedded restore, blob download, and best-effort
  avatar announce/remove/query flow. The old `lib/core/runtime/avatar_service.dart`
  path is a temporary compatibility export. Chat consumes combined inbound
  profile handling through `ProfileInboundHandler`; profile sync uses
  `ProfileTransport` / `ProfileAvatarNodeAdapter` instead of depending on
  unrestricted `NodeFacade`. Remote display name/about cache lives in typed
  `PeerProfileStore`, independently of Contacts, so an inbound update never
  turns an unknown peer into a contact.
- `PeerProfileReadService` composes remote profile, contact and moderation
  contracts into a presentation-ready peer-card snapshot. `PeerProfileScreen`
  consumes only that API and `AvatarService`; notification and add-contact
  actions are injected by the entry point rather than assembled in the widget.
  Its display-name precedence is local contact name, then remote PeerLink
  profile, then a safe short Peer ID. The peer card keeps that preferred label
  as its heading and separately exposes the remote PeerLink username (or the
  local Profile name for self); a contact alias never substitutes that field.
- Network peer discovery is not a contact source: seeing a peer online,
  including a participant in a shared group, never creates a Contact.
- Direct chat headers open the reusable peer card. Its add-contact action
  delegates to the established chat contact scenario, then re-reads the
  snapshot so the action disappears without reopening the page.
- Group chat headers open `GroupInfoScreen`, which presents confirmed key delivery
  and manual rotation to active owners/admins through ChatGroupsApi, below
  notification controls. Unknown confirmation counts never show as complete.
  The screen also presents the group avatar,
  name and members. Member rows use `PeerProfileReadApi` plus `AvatarService`,
  so presentation never reads or mutates Contacts directly. Their display-name
  precedence is local contact name, then remote PeerLink profile, then a safe
  short Peer ID. Rows reuse compact card/swipe-delete presentation from the
  Chats/Contacts lists. Group owners and known admins can use the existing
  participant add/remove workflows from this page; an owner and the local peer
  cannot be removed through that action. A swipe removal requires explicit
  confirmation before the workflow starts.
- Selecting a group member opens the same `PeerProfileScreen` used by Direct
  chat. Its non-contact action keeps delegating to the established chat contact
  scenario, so group members do not introduce a second contact workflow.
- Peer-profile reads recognize the current peer and use its local Profile name
  and about; self cards omit peer-only notification/contact actions. Group
  metadata persists additive `adminPeerIds`, and group rows render owner/admin
  roles when present.
- Profile metadata is sent after a local change as best-effort reliable
  control traffic: an offline recipient can receive a queued update after
  startup, but the profile layer has no end-to-end acknowledgement or automatic
  full-profile re-send on every later startup.
- Server-health services share the `ServerAvailabilityProvider` contract so future runtime orchestration can work with bootstrap/relay/turn probing through one interface.
- `ServerHealthCoordinator` owns the shared bootstrap/relay/turn health services and starts them after app bootstrap, so runtime and Settings use the same availability state instead of duplicate probe loops. On dispose it releases its transitional singleton reference only when it owns it, allowing a recreated runtime to build a fresh coordinator without duplicate observers. The coordinator and bootstrap/relay/TURN support services depend on `NetworkApi`, not unrestricted `NodeFacade`.
- When local server configuration is completely empty, `ServerHealthCoordinator` runs `InitialServerConfigBootstrapper`: it best-effort fetches `https://simplegear.org/config/initial-server-config.json`, validates `ServerConfigPayload`, and merges bootstrap/relay/TURN/push. Site unavailability or malformed responses are logged and do not stop startup.
- Those health services also share a common polling/backoff engine, so retry cadence is unified across bootstrap/relay/turn and repeated failures automatically widen the probe interval.
- `TurnPriorityFailurePolicy` owns only transient TURN failure statistics and
  the bounded priority penalty; `TurnServersService` retains TURN persistence,
  runtime configuration and reachability probing.
- Initial configuration applies before the UI, while the explicit shared health
  refresh runs in the background; unavailable endpoints therefore update
  availability state without extending startup latency.
- Bootstrap health refresh is single-flight and converts WebSocket connect timeouts into `unavailable` availability snapshots instead of bubbling timeout exceptions from periodic probes.
- `HttpRelayClient` and `TurnAllocator` are wired to coordinator-backed relay/turn availability lookups, so runtime routing decisions can reuse the same shared health snapshots that drive Settings.
- The coordinator pauses periodic health probes while the app is inactive or in
  background. Resume/connectivity only schedule one delayed single-flight
  recovery; they do not synchronously construct or refresh the network graph
  from a lifecycle callback. Bootstrap, Relay and Push socket probes run in a
  Dart worker isolate, so their connect operations do not block the foreground
  Android UI isolate.
- A shared refresh starts Bootstrap, Relay, TURN and Push checks concurrently.
  Each configured endpoint publishes its result independently and concurrent
  refreshes join an existing check for the same endpoint. Relay shortlists
  without a shared snapshot also probe candidates in parallel.
- Bootstrap bounds connection and WebSocket close. Relay shares one budget
  across health, the messaging probe and optional capabilities. Push bounds
  connection, headers and body. An HTTP rejection completes on the status.
  TURN starts transport alternatives together and accepts the first response.
  A TURN deadline covers DNS and socket setup as well as the response.
  `SERVER_HEALTH_REFRESH` records the provider refresh and `PUSH_HEALTH_PROBE`
  records per-endpoint timing and failure phase with a random operation ID.
- Relay critical paths can request a selective coordinator-backed refresh for just the current relay shortlist when the shared relay snapshot is stale, keeping send/blob decisions fresh without refreshing the whole relay set.
- TURN call setup can request a selective coordinator-backed refresh for just the current TURN shortlist when shared TURN health is stale, so TURN-backed `rtcConfig` stays fresh without reprobeing the full TURN set.
- Application versioning is sourced from `pubspec.yaml` (`version: x.y.z+n`) and propagated to Android/iOS through Flutter build variables.
- Runner embeds the production bounded notification-service extension described
  above, with extension-local AOT/assets and native dependencies. Completion and
  expiry use exactly-once native ownership. Packaging checks cover Runner,
  extension, framework signatures and production entitlements; each final
  distribution export requires its own audit.
- iOS deployment target and Flutter framework `MinimumOSVersion` should remain `15.0`.
- macOS builds require macOS `12.0` or newer.

### 4.4 Messaging (`lib/core/messaging`, `lib/core/relay`)

- `ReliableMessagingService` is the messaging facade. `ReliableRelayCatchUp`
  owns the reusable relay fetch/validate/durable-delivery/ACK/cursor operation
  for foreground, resume and future headless/cold-start composition. It has no
  UI, bootstrap, TURN, DHT or presence dependency and uses `HttpRelayClient`'s
  shared availability-aware routing.
- Relay cursor state and the bounded ledger of durably delivered envelope IDs
  are persisted. The cursor advances only after delivery and ACK handling;
  a replay after restart is acknowledged without redelivering the envelope.
- Relay ack is tied to durable delivery: direct/group chat envelopes are
  acknowledged only after the awaitable `NetworkEventBus` path lets
  `ChatController` persist the local message or media placeholder. Each ACK is
  targeted to all exact fetched replicas; partial cleanup is retried and never
  marks the delivered envelope failed.
- `HttpRelayClient`: `/relay/store`, `/relay/group/store`, `/relay/group/members/update`, `/relay/fetch`, `/relay/ack`, blob APIs.
- `RelayMediaTransferService` and `RelayMediaRetryCoordinator` now live in `lib/core/relay`: relay media upload/download, restore result models, and persisted retry orchestration no longer live in `ui/state`.
- Relay strategy:
  - active relay pool is capped,
  - runtime operations preselect only live relays and use at most 3 servers,
  - writes use quorum; ACK is best-effort to all exact message replicas,
  - fetch aggregates across the active pool and commits its cursor only after
    durable local processing,
  - dead relays are excluded from the active path whenever healthy relays are available.
- Push fanout path:
  - all app push events are emitted as signed `/events/push` requests,
  - the app defines the full `payload` (`type`, `relay`, `servers`, `priority_servers`, and other fields), while `push.js` only validates the signature and fans out to recipient devices,
  - `push.js` sends both `notification` and `data/payload` for iOS-friendly background visibility.
  - in `background/killed` states, system push-alert text is not rewritten by the client: the OS shows exactly `notification.title/body` as authored by the sender and transit-forwarded by `push.js` through the push provider.
- Personal media/blob strategy:
  - upload once to relay blob storage using deterministic direct scope,
  - encrypt direct media bytes with session crypto before relay upload,
  - deliver encrypted `direct_blob_ref` over the normal personal reliable-message path,
  - receive personal media only through `direct_blob_ref` plus relay blob download,
  - direct blob restore now wraps download with retry/timeout protection,
  - if the current live relay shortlist returns only `404` for a blob, the client retries against the remaining configured relays before declaring the blob missing,
  - after transient network errors or temporary relay unavailability, incoming media restore keeps retrying later while the app is active, on chat open, app resume, or connectivity restoration,
  - `blob not found` remains a terminal stop to prevent infinite restore loops,
  - interrupted incoming relay-media placeholders can resume on chat load, app resume, or connectivity return through persisted retry metadata,
  - Android foreground service is not used for media restore, so `FOREGROUND_SERVICE_DATA_SYNC` is not needed,
  - incoming relay-media restore is single-flight per `peerId::messageId`, so manual taps and background retry do not launch competing blob downloads or conflicting progress updates,
  - incoming relay-media progress is monotonic to hide parallel relay-candidate progress races,
  - post-download processing is ordered as decrypt, save, durable message/SQLite
    persistence, retry-state cleanup, UI notification, and best-effort thumbnail;
    successful persistence clears the transfer status,
  - retry classification is stage-aware: only download or relay availability
    failures may retry, while decrypt, save, and message-update failures expose
    distinct terminal statuses,
  - relay media upload/download mechanics and incoming retry state/timers are isolated in `lib/core/relay/relay_media_transfer_service.dart`; `ChatController` owns message state and UI orchestration.
  - message ACK never deletes a referenced media blob; blob retention is owned
    by its own TTL so repeat opening, a second device and cache recovery remain
    possible.
- Group media/text blob strategy:
  - preferred for large payloads: chunked upload (`/relay/blob/upload/chunk`, `/relay/blob/upload/complete`),
  - fallback: single-shot upload (`/relay/blob/upload`),
  - receive path fetches `/relay/blob/:blobId`,
  - media/blob receive path should not stall on sequential waits for unavailable relays when live relay candidates exist.
- Group chat deletion for everyone is owner-only: the owner uses direct service-control fan-out (`groupChatDelete`) to known members and stores a local group tombstone after cleanup so stale group messages/invites cannot recreate the chat; non-owners send a `groupMembers` leave event, are removed from membership by the owner path, and then delete the local copy.

### 4.5 Calls (`lib/core/calls`)

- `CallService` should remain a thin orchestration/facade layer over call helper modules and peer/runtime callback wiring.
- `CallControlTransport` is the Calls-owned port for reliable call-control
  fallback. `ReliableCallControlAdapter` is the current integration adapter over
  Chat control messages; `MeshNode` must not wire `ChatService` and
  `CallService` callbacks directly.
- `MeshNodeRuntimeAdapterFactory` owns construction of MeshNode integration
  helpers for push, moderation and signal routing. `MeshNode` supplies runtime
  callbacks/state through `MeshNodeRuntimeAdapterContext` and keeps the returned
  `MeshNodeRuntimeAdapters`.
- `CallCommandHelper`, control-signal helpers/routers, connect orchestration, network policy, peer binding/lifecycle, lifecycle reset, media readiness/timeout, state update, and pending remote-end helpers own bounded call-flow responsibilities outside `CallService`.
- Incoming timestamp-based call IDs older than the 30-second ringing window are rejected before call UI in push and signaling paths; Android records admitted expired invites as missed. Legacy non-timestamp IDs remain compatible.
- `AudioCallPeer` is now a thin orchestration/facade layer over call controllers and should not grow back into a god object.
- `CallPeerSessionController` owns peer bootstrap, incoming/outgoing session flow, and cleanup/reset.
- `CallPeerSessionController.disposePeerConnection()` is the single terminal cleanup path for peer-runtime timers/pollers; timer cancellation must not be duplicated higher in the call stack.
- `CallNegotiationController` owns `rtcConfig`, renegotiation, ICE restart, and recovery policy.
- Android offer/answer guards must not call `RTCPeerConnection.getLocalDescription()` before local SDP is known; infer the local description type from `getSignalingState()` to avoid `flutter_webrtc` native null-SDP crashes in release builds.
- Live media stall after an active call is no longer diagnostic-only: inbound-only/full media stall moves the call to `recovering`, resets media-flow baselines, and initiates an ICE restart offer; recovery clears only after new inbound media stats arrive.
- `CallVideoController` owns the video state machine, transceiver/video-handle sync, and quality policy.
- An audio-only peer with no video transceivers completes video-handle refresh
  with empty handles; equality of two absent handles must not enter the shared
  transceiver selection branch or dereference a null receive handle.
- `CallMediaFlowController` owns audio/video flow detection, stats polling, and media-flow fallback logic.
- On Android, a synthetic remote render stream remains a Dart-side selection of
  receiver tracks with its original peer owner, while a native incoming video
  stream is passed to `RTCVideoRenderer` as a whole stream without `trackId`.
  This prevents a renderer bind to a stale native receiver wrapper after
  renegotiation.
- `CallMediaReadinessController`, `CallLiveMediaStallDetector`, `CallPostIceRecoveryFlowWatch`, stats/recovery trackers, and diagnostics formatter own media readiness/recovery observation outside the core facade.
- Remote control, renegotiation, video signaling/transceiver/quality, camera flip, runtime snapshot/tracking, signal transition serialization, terminal lifecycle, and epoch-safe timer logic live in dedicated `call_*` modules.
- `CallPeerEventController` owns WebRTC peer-event binding into runtime state updates.
- `CallLocalMediaController` owns local mute/speaker/camera/media-type toggles.
- Local self-preview in the call UI is transparent while local video is off and uses an opaque black background only while video is being sent.
- `CallConnectionStateController` owns connected-state policy and the transition point to connected transport.
- `IosCallkitService` should remain a native bridge layer and must not absorb server-merge orchestration or payload normalization back into itself.
- Current call policy: TURN-only for all network types.
- Android release policy: R8 minify and resource shrinking are enabled with explicit keep rules for `flutter_webrtc`, native `org.webrtc`, and `org.jni_zero`. The build stack uses Flutter 3.47.5, AGP 9.0.1, Gradle 9.1, and AGP built-in Kotlin; the app module does not apply the legacy Kotlin Gradle Plugin. `android.newDsl=false` remains a temporary opt-out because Flutter Gradle Plugin 3.47.5 still accesses the legacy AGP application extension under the new DSL.

### 4.6 Signaling (`lib/core/signaling`)

- `BootstrapSignalingService` over WebSocket.
- `BootstrapSignalingRuntimeState` stores the shared mutable runtime state of the signaling module.
- `BootstrapSignalingSessionController` owns the `setServer`/connect/register flow.
- `BootstrapSignalingConnectivityController` owns connectivity watch logic and fast-reconnect policy.
- `BootstrapSignalingReconnectController` owns retry/backoff/circuit-breaker policy and reconnect trace.
- `BootstrapSignalingProtocolController` owns register/signal/ping/peers protocol flow, retry queue, and inbound frame handling.
- `BootstrapSignalingModels` contains shared signaling value objects (`BootstrapPendingSignal`, `BootstrapReadyTimeout`, `BootstrapRegisterProof`).
- `MultiBootstrapSignalingService` aggregates multiple bootstrap connections into a single runtime signaling surface.
- Handles reconnect, registration, signal frames, optional peer discovery.
- Outgoing signaling (`call_invite`, `offer`, `answer`, `ice`) is sent to every bootstrap channel where the target peer is visible through `peers` snapshots; if there is no match, fallback is all connected bootstrap channels.
- Registration uses stable `peerId` (v2); auth proof includes `identityProfile`.
- For self-hosted IP endpoints, runtime accepts self-signed TLS certs in bootstrap and relay clients (IP-host only).
- In self-hosted topology, HAProxy terminates only `signal` (`:443`) and `relay` (`:444`); TURN/TURNS is served directly by `coturn` on `3478/5349`.
- Inside signaling, the target decomposition has already been moved away from `part` into separate import-based controller/model modules with explicit dependencies.

### 4.7 Transport + Overlay + DHT

- `TransportManager` routes bytes through registered `PeerSession`.
- `PeerSession` currently direct-only.
- Overlay and DHT components exist, with DHT still minimal.
- `AvatarService` keeps encrypted canonical contact avatars with durable typed ownership; restart reads local objects before requesting missing avatars from the network. Legacy embedded backups are migration sources only.

### Relocatable managed media

Managed references use `media:v2:<random-id>`; their encrypted objects resolve
relative to the current admitted root. Absolute and v1 paths are legacy migration
inputs. SQLCipher stores filename/MIME, ownership, digest and typed references;
filesystem names expose only opaque IDs. One local object can serve several
messages, avatars and thumbnails. Reference-aware GC preserves shared objects.

Chat/profile owners open media through LocalMediaAccess leases. Local recovery
precedes Relay restoration; missing thumbnails alone never cause a redownload.
Before first canonical promotion, foreground migration discovers legacy roots,
validates durable rows/references/bytes and promotes encrypted storage. Sources
are removed only after validated promotion. NSE/headless never performs this
migration, and downgrade after canonical promotion is unsupported.
See the [storage contract](CANONICAL_STORAGE_V2.md) for staging and cleanup.

## 5. Architectural Rules

- UI must not directly depend on transport/security internals.
- `NodeFacade` remains the compatibility UI/core aggregate during migration;
  new and migrated consumers should prefer narrow capability contracts.
- Top-level app composition belongs to `AppCompositionRoot`; runtime graph
  composition remains delegated to `NetworkDependencies`.
- Any new call/media logic should be extracted from `AudioCallPeer` (controller/state style).
- Inside `lib/core/calls`, prefer extending existing `Call*Controller` modules first; introduce a new controller only when the responsibility is genuinely new.
- Documentation must track runtime truth (not target-only intent).
- Large files must not grow unchecked: for files above `~800` lines in UI/state and `~500` lines in runtime, new features should be implemented via extracted modules (service/controller/helper) or at minimum dedicated domain parts.
- Before creating a new service, always inspect the existing services in the same bounded context; duplicated service responsibilities are not allowed.
- If a suitable service already exists but lacks some required behavior, extend that service instead of introducing a parallel duplicate.
- Before adding functionality to a large file, an explicit decomposition plan is required (responsibility boundaries + test seams).
- For god-object-like modules, decomposition is the priority; adding more logic without extraction is treated as architecture debt and should be blocked in code review.

## 6. Near-Term Architectural Priorities

1. Harden the enabled encrypted messaging path and expand adversarial coverage.
2. Decide and implement transport strategy for message sessions (direct-only vs failover stack).
3. Expand group transport from recipient fan-out to server-side sequence log (topic style).
4. Expand DHT from skeleton to working lookup/RPC workflows.
5. Reduce bootstrap centrality (move signaling toward overlay/DHT).
6. Add integration tests for signaling/reconnect/call stability.

### Relay media download window

Chat owns `RelayMediaRetentionPolicy`. Manual/background/direct restoration
recovers local bytes before route parsing and before checking the 24-hour
window. Existing local files remain usable regardless of age. Missing files
at age >=24 hours become `transfer.relay.expired`, clear persisted retry and
progress, and do not trigger blob fetches on tap/resume/restart. Incoming
placeholders persist initial `Message.mediaReceivedAt` across SQLite JSON,
summaries and copies; duplicate delivery does not reset it. Legacy/outgoing
rows use `timestamp`. Server TTL starts at blob insertion, so this receipt-based
client policy is not a guarantee of remote availability. No SQLite schema bump.


### iOS post-rollback history delta recovery (2026-10-09)

A durable-root v2 marker does not prove that an older build has stopped writing
its legacy root: downgrade to `3.14.3+2026092202` can append later messages there.
`IosStorageRootMigration.resolve` now checks fixed legacy DB/WAL sources modified
after that root marker before the runtime opens SQLite. Chat-owned
`mergeChatRecoverySnapshot(onlyNewerMessagesInExistingChats: true)` attaches the
source read-only, freezes current per-chat tails, adds only newer missing rows
for existing non-empty chats and updates last-message/unread summaries transactionally.
Current payloads/names and deleted chats are preserved. A bounded fingerprint
marker makes unchanged-source retries no-ops and permits a later legacy write to
be checked again. No secret/box/root replacement or second runtime is created.
The confirmed legacy platform maintenance marker is promoted to non-secret
persistence rather than rerunning completed legacy maintenance. This salvage path precedes canonical-v2 promotion; it does not support downgrade
after encrypted canonical promotion.
