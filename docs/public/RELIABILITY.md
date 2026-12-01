# Reliability and Delivery Resilience

Last reviewed: 2026-11-28

PeerLink uses durable local state and bounded Relay failover. These are
implementation properties, not an availability SLA.

## Relay-backed delivery

- Health-aware routing selects up to three live relays. Envelope/blob writes
  require the shared durable quorum: 1/1, 2/2 or 2/3. An unreachable endpoint
  does not turn an unconfirmed write into a successful send.
- Selected fetch/control/blob operations use parallel candidates and bounded
  timeouts. A single configured relay can be probed on the next operation rather
  than waiting for multi-relay cooldown. Foreground operations can refresh
  health when every configured relay is locally unavailable.
  When that pool is empty, a positive shared check dated after the endpoint's
  transport failure clears its cooldown. A working pool keeps its healthy route.
- HTTP 4xx is a request rejection; transport failures, timeouts and 5xx affect
  endpoint health. Blob 404 on the live shortlist expands search to other
  configured relays before declaring absence.
- Write receipts retain exact successful replicas. Incoming object locations
  do not change the user's persistent configured relay pool.
- Sent state and visible message push require confirmed Relay quorum.
  Subsequent push failure does not roll back a confirmed send. Outbound pending
  operations survive restart and retry when eligible connectivity returns.
- Empty Relay configuration is valid. Local UI/history remains usable during
  outages; network availability checks do not gate the first interactive frame.

## Durable receive and replay

Chat application handling durably persists the message or media placeholder,
summary and unread effects before the delivery ledger and ACK. Known fetched
replicas receive best-effort cleanup; failed cleanup retries and replica TTL is
the fallback. ACK deletes the envelope, not its media blob.

Foreground and Android headless delivery reuse the same direct/group handlers,
membership/key history, deletion controls and media metadata. Failed persistence
does not complete delivery or advance a cursor. Replay repairs partially applied
state without duplicating messages or unread counts. The replay ledger is
bounded; this is not an unlimited historical deduplication guarantee.

Startup, resume and connectivity restoration poll Relay independently of push.
One coordinator per app or headless runtime serializes passes and coalesces
queued wakes. Each caller retains its deadline and cancellation. An empty
message or control wake can trigger one bounded visibility retry. Expiration
stops new Relay requests, retries and storage admission. Already admitted
transactions retain ownership through commit or rollback and cleanup.
Android headless owns a minimal inbound graph and cleanup;
it does not construct foreground UI, calls, TURN, overlay, DHT or signaling.

In an admitted OS wake, Android headless and iOS Runner catch up Relay,
handle encrypted group-key storage acknowledgements and attempt a bounded
drain of due ACK obligations. SQLCipher claims prevent duplicate work across
runtimes. The Reliable outbox keeps deferred sends for a subsequent wake or
foreground retry. Key-control wake-ups follow Relay quorum and carry no
notification or badge. Push owns the wire payload and dispatch. A crash after
Relay acceptance can skip the best-effort wake. The accepted envelope remains
fetchable until Relay expiry. Background delivery depends on OS admission and available
protected storage. Force quit on iOS and force stop on Android suppress normal
background entry. Android Doze and battery policy can delay it.

## iOS bounded text and badge

The production notification-service extension uses admitted existing App Group
storage and read-only key access. It cannot migrate roots, create keys or use a
private fallback. The bounded Relay/crypto/Chat path uses an 18-second Dart
deadline, at most ten handling attempts, 512 KiB cumulative HTTP-body traffic,
local HTTP timeouts at most two seconds and 64 KiB cumulative required group-text
ciphertext. Optional attachments remain deferred.

Target search retains at most thirty unique envelopes from three pages on each
of three replicas under the same budget. Scan cursors stay transient; skipped
items are not ACKed. The extension defers group key requests and confirmations
without a ledger entry or transport ACK and can continue to the message
selected for the notification. The batch remains retry-required so the app
runtime can handle these controls during an admitted silent push or regular
catch-up. NSE can commit a supported key and its local ACK obligations under
existing storage admission.
Storage, access, cancellation and deadline failures still stop the batch.
The bounded path never advances the foreground delivery cursor.

Only an exact incoming unread canonical message with ledger proof and current
recipient/sender/conversation, membership and privacy checks supplies verified
text. Empty/partial batches or Relay unavailability may still use an eligible
already committed local target while the run remains active. This read does not
create messages, ACKs or a substitute latest-message preview. Missing/denied data
preserves the original alert. Host cached-preview tests do not establish that a
particular physical all-relay-down repeated-push scenario was exercised.

Badge reads combine durable unread Chat and unseen missed-call counts in one
admitted snapshot. Foreground startup/resume, explicit mutations, completed
catch-up reconcile counts written by other processes; there is no periodic
badge storage poll. Reading messages does not mark missed calls seen. Calls seen state
records observed IDs so a later missed call remains unseen. Failed snapshot reads
preserve the existing OS value; cancellation/expiry cannot publish staged values.

## Media restoration

Durable placeholders and retry state resume on chat open, app resume or
connectivity restoration. A user tap joins the existing active transfer instead
of starting a duplicate. Local recovery precedes network lookup; a missing
thumbnail alone does not redownload the original.

Network/Relay availability can retry. Decrypt, local save and message-publication
errors are terminal. Media imports authenticate encrypted objects and commit
references before publication. Shared-reference GC preserves reused objects.
See [canonical storage](CANONICAL_STORAGE_V2.md).

Automatic foreground prefetch accepts supported image/audio/video blobs of known
size up to 32 MiB; larger, unknown-size and unsupported blobs await user action.
Android headless disables optional media byte prefetch and persists restore work.
No Android media foreground service is required.

The client download policy expires missing media at 24 hours from initial local
receipt (legacy/outgoing rows use message time). Local bytes remain usable at
any age. Server TTL begins at blob insertion; the client window cannot guarantee
a remote copy still exists. Partial blob HTTP downloads restart from zero; the
wire API has no Range/chunk download contract.

## Storage, diagnostics and platform limits

Foreground migration owns key creation, validated promotion and source cleanup.
Missing promoted storage or unavailable keys fails explicitly; there is no
empty/plaintext/cache fallback. Headless/NSE requires completed readiness.
Mobile data requires first unlock after reboot; force-stop and OS execution
restrictions are not bypassed. Desktop polling works while its process runs,
with recovery on launch; there is no background service after process exit.

AppFileLogger records sanitized structured stages/results/reasons under the
admitted protected root with bounded rotation. Correlated RELAY_ATTEMPT events
distinguish health probes, HTTP responses, timeouts and cancellation without
logging endpoints, user IDs, tokens or payloads. NSE admission failure cannot
enable a private file fallback; pre-admission failures remain in native OS
diagnostics. Logging failure cannot establish delivery or bypass security.

Relay reachability, configured infrastructure, OS-granted execution and centralized
bootstrap signaling remain dependencies. Direct message-session transport has no
general direct-to-TURN-to-Relay failover stack; reliable chat delivery uses Relay.
Call media uses the separate TURN-only policy and signed reliable call-control
fallback. Signed packaging, functional device acceptance and comprehensive
container/privacy verification are separate forms of evidence. No unconditional
delivery, crash-proof temporary-file deletion or metadata anonymity is promised.
