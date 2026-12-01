# RELAY_PROTOCOL

## Request-local bounded target paging

No endpoint or wire parameter is added. A validated local push selector may make
the client call existing /relay/fetch(to,limit,cursor) up to three times per relay,
using each relay's own returned cursor and stopping on repetition/exhaustion.
At most three relays and thirty retained unique envelopes share one original
HTTP byte/deadline budget; <=ten selected envelopes enter ordinary handling.
Only a target outside that window is reordered. Scan cursors never become the
committed delivery cursor; skipped content receives no ledger or ACK. Exact
message identity and authenticated durable handling remain independent of hints.

## Encrypted group key control retention

The client requests 2592000 seconds for encrypted direct `groupKey` and
`groupKeyAck`. Requests and ordinary messages keep 86400 seconds. Blob
retention is unchanged. The signature and wire JSON carry the same TTL.
The durable outbox reuses the signed envelope for transport retries. A new
logical attempt creates a fresh transport ID, including after expiry.
The existing Relay health probe caches `features.perEnvelopeTtl` and
`limits.maxMessageTtlSeconds` support for 15 minutes. Legacy Relays
can prune earlier. The local delivery ledger persists beyond Relay expiry.

## Optional group key version hint

Public server releases Push 1.7.18 / Relay 1.7.19 support optional keyVersion
and signed retention. New clients add a positive safe integer keyVersion to
the existing signed group secure text wrapper without changing AEAD or v1
format. Push group_update carries the wrapper version; silent key delivery
uses direct_update, wakeUpOnly=true, purpose=control_wakeup, groupId and the
distributed version. FCM transports decimal strings; native APNs can use an
integer. The receiver treats the field solely as a hint. Legacy payloads omit
it and continue existing catch-up. Membership pushes trigger Relay catch-up.
Authenticated controls carry roster authority.

## Versioned group blob codec (read-ready)

PLG2 remains the production write format for compatibility. The optional
PLG3 codec uses magic PLG3, nonce length (u8), MAC length (u8), group ID byte
length (u16 BE), key version (u64 BE, positive safe integer), UTF-8 group ID,
nonce, MAC and ciphertext. AES-GCM authenticates additional data encoded as
UTF-8 compact JSON array ["PLG3", groupId, keyVersion]. The decoder selects
only the exact local historical key; missing or invalid material never falls
back to plaintext or another epoch. Legacy PLG2 and JSON remain readable.
PLG3 writes are opt-in at the crypto service and not enabled in composition.
No Relay changes are required. Do not enable writes until all recipients
support PLG3 or a compatible distribution strategy is available.

## Optional group recovery observation

The encrypted direct `groupKeyRequest` v1 accepts a positive safe integer
`requestedKeyVersion`. This branch reads only that version and requires a
stored grant for the current requester. The request shares the group's
bounded recovery budget with other versions. Exact requests omit legacy
conflict observations so older responders cannot interpret them as a request
to rotate. A reply with a different version leaves the original ciphertext
deferred. Missing or unproven historical versions remain unavailable over
the network.

The signed, encrypted direct `groupKeyRequest` v1 can carry
`currentKeyVersion` (integer 0 through 9007199254740990) and, for a positive
version, an optional `currentKeyFingerprint` (64 lowercase hex characters
containing SHA-256 of the 32 key bytes). The owner may generate new material
above the local and reported versions on a newer report or a different
fingerprint for the same version. Version jumps above 1024 use ordinary resend.
Absent or zero version also uses ordinary resend. Absent fingerprint supports
legacy requests and provides no evidence of a same-version mismatch. Recovery
uses existing `groupKey` v1 controls, Reliable queue and silent wake-up.

The encrypted v1 request may also carry an optional string `failedSenderPeerId`
from the authenticated group envelope. Only the foreground owner uses that hint
to resend its current key to a distinct, still-enrolled sender. Legacy requests
receive the ordinary reply. Group membership, direct control encryption and
monotonic key admission apply to both recipients.

### Group key storage acknowledgement

`groupKey` v1 may carry `requestAck: true` and the issuer's optional
`epochMembers` roster. The receiver validates the moderator and the local
group authority. After committing the key, a separate canonical SQLCipher
read of the exact version checks its bytes and persists ACK obligations for
the source and active moderators covered by verified epoch evidence.
Dart submits the encrypted direct `groupKeyAck` v1 payload
with `groupId`, `keyVersion`, `keyFingerprint` and `senderPeerId`. The
fingerprint is lowercase SHA-256 over the raw key bytes. The issuer and
eligible moderators validate the authenticated sender and match the ACK to a
delivery row for the exact version and fingerprint. A moderator may retain
an early ACK while the version or its grants arrive. Only an independently
established, unrevoked grant can be marked confirmed. Old clients ignore the
non-displayable control kind. Both controls use silent wake-only pushes with
the version hint after Reliable reports Relay quorum to the Push owner. A failed
or interrupted wake leaves the accepted envelope available for the next catch-up.
A verified owner role update records storage ACK obligations for newly appointed
moderators in the proven current epoch before transport ACK. NSE leaves role
updates on Relay for Runner. Direct delivery retry rechecks current authority.

`groupKey` and `groupKeyAck` request 2592000 seconds of retention. Key
requests and ordinary messages request 86400 seconds. Reliable transport
retries preserve the original signed envelope, ID and TTL until expiry.
The Relay write receipt establishes queue acceptance. The key issuer waits
for the authenticated storage ACK and can retry an unconfirmed key with a
new transport ID, including when an older Relay retained the envelope for
only 24 hours. A duplicate key triggers another exact read-back and can
reactivate the recipient's ACK obligation. No additional wire control is
needed to acknowledge a storage ACK.

A signed chat membership notice can carry `membershipKeyVersion`, the
minimum admitted epoch for its roster. It does not change the Relay
membership endpoint or request signature.

## Mixed bounded batch continuation

Per-envelope crypto/media deferral may leave an item unacknowledged while later
items in the same capped fetch are durably handled. Every attempt charges the
message limit. Batch status remains partial/retry-required; no committed cursor
advance, new Relay endpoint or wire format is introduced. Exact-target verified
notification projection is separate from completion of unrelated batch items.

## Cumulative bounded group text downloads — 2026-11-02

Multiple required text blobs share the existing 64 KiB ciphertext budget. Each
download reserves its cap; a fully completed bounded download returns unused
capacity and charges actual ciphertext size. Failed/in-flight reservations stay
charged. Chat passes the remaining cap to the next download and staging read.
No wire/API or replica HTTP-body budget increase; oversize, exhausted budget,
deadline and authentication failures retain deferred/no-ACK behavior for the
uncommitted envelope. Successful earlier envelopes remain durable and ACKed.

## Bounded Profile control before user content — 2026-11-02

Authenticated direct-scope username controls can precede direct/group content in
the bounded NSE batch. Existing Profile/Contacts owners commit metadata and a final
completion timestamp before the delivery ledger and signed ACK. Invalid control,
policy/scope denial, write failure, cancellation or deadline defer without ACK;
partial effects replay safely. Controls produce no user notification. Existing
exact Chat+ledger projection after empty fetch remains unchanged; no fake ACK or
unread increment is introduced. No wire/server change.

## Exact local preview after an empty bounded fetch

The existing push lastSeq/sender/scope fields may select a committed local
notification target after ordinary NSE admission and a bounded run.
They do not authenticate the message: an exact canonical Chat row and durable
delivery-ledger proof plus current notification/privacy checks are required.
This read-only path neither redelivers nor ACKs a message and never changes the
foreground cursor, Relay wire contract or existing HTTP/blob/deadline budgets.
Partial/retry batches and relay-unavailable runs may use the same exact local
projection while execution remains active; the original batch/network status is
retained. Missing/denied local records preserve the original alert. Bounded health
probes run concurrently for at most three selected candidates under the existing
per-request timeout, total-byte and execution-deadline caps. Correlated protected
`RELAY_ATTEMPT` events distinguish health and HTTP requests by checkpoint and
configuration-local endpoint slot, with typed timeout/HTTP/cancellation reasons.
Final device acceptance is separate from host cached-projection tests.

## Production bounded execution

Device Release, Archive and Ad Hoc use the same production text NSE pipeline
after existing-ready shared-storage admission. It reuses the Relay contract
below with an 18-second Dart deadline, at most ten handling attempts and
512 KiB cumulative HTTP-body traffic. Local HTTP timeouts are at most two
seconds; optional attachments remain deferred. No separate server endpoint,
foreground cursor, key authority or plaintext preview cache is introduced.
Signed packaging and physical execution are separate verification boundaries.

Last reviewed: 2026-11-14

## Capability negotiation

`GET /relay/capabilities` is backward-compatible. A legacy relay may omit the
new routing fields; clients must then continue normal store/fetch and treat
routing as unavailable. The current relay reports durable
`multiReplicaSafe=true`, while routed message/blob transfer, streaming transfer
and authority discovery remain unavailable (`routing.ready=false`).

For the forthcoming routed-transfer protocol, a Push authority may expose
`GET /routing/descriptor`. The descriptor binds an `authorityId` and Push
origin, and carries up to three overlapping Ed25519 routing public keys with
validity windows. Clients may accept it only after the same Push has passed an
encrypted APNs/FCM delivery self-check, then verify origin binding and validity
fail-closed. This endpoint does not yet enable routed transfer or alter normal
relay store/fetch behavior.

## 1. Purpose

Defines the relay-backed delivery contract used by the current runtime.

## 2. Roles

- Client node: stores/fetches/acks envelopes.
- Relay server: stores encrypted/signed envelopes and serves fetch/ack API.

## 3. Envelope Model

Client sends relay envelope with fields:
- `id`
- `from`
- `to`
- `timestampMs`
- `ttlSeconds`
- `payload` (bytes)
- `signature`
- `senderSigningPublicKey`

Runtime behavior:
- envelope payload itself contains a reliable envelope (`plainMessage`, `secureMessage`, handshake types),
- receive path verifies signature before processing.
- Group fanout uses its group signature header (`id|from|groupId|recipients|ts|ttl|`
  plus payload), with recipients in their signed wire order. Missing recipients
  or invalid group/direct signatures fail closed; no application delivery, ACK
  or committed cursor progression is allowed for that batch.
- relay server verifies signatures on relay API endpoints (`store`, `group/store`, `group/members/update`, `ack`, blob upload/finalize).

Signature payload for envelope verification:

- `id|from|to|timestampMs|ttlSeconds|` + raw `payload` bytes

## 4. HTTP API (used by client)

- `POST /relay/store` — store envelope
- `POST /relay/group/store` — store one signed group envelope and fan-out to listed recipients
- `POST /relay/group/members/update` — update authoritative group membership on relay
- `GET /relay/fetch?to=<peerId>&limit=<n>&cursor=<optional>` — fetch envelopes
- `POST /relay/ack` — acknowledge delivered envelope
- `POST /relay/blob/upload` — upload encrypted blob payload (single-shot)
- `GET /relay/blob/:blobId` — fetch blob payload by id
- `POST /relay/blob/upload/chunk` — upload one chunk of large blob
- `POST /relay/blob/upload/complete` — finalize chunked upload and materialize blob

Blob GET returns the complete JSON/base64 object with `id` and ciphertext
`sizeBytes`. Chunk endpoints are upload-only: there is no download chunk addressing,
HTTP Range/Content-Range, immutable validator or full-object digest in this API.
`HttpRelayClient.downloadBlobBounded` streams JSON/base64 into a canonical-owned
ciphertext lease with byte/deadline/idle limits and parallel candidate fallback.
All replica traffic shares the execution budget. Interrupted partial data restarts
from zero; completed canonical objects can be authenticated and reused locally.
Transport completion is not authentication: existing direct/group AEAD and canonical
PLM1/digest/size verification precede publication. No wire/server changes.

`/relay/ack` request body now includes:

- `id`
- `from`
- `to`
- `timestampMs` (`ts`)
- `signature` (`sig`)
- `senderSigningPublicKey` (`signingPub`)

Ack signature payload:

- `id|from|to|timestampMs`

ACK semantics:

- the client targets every exact relay replica returned by multi-relay fetch;
- partial cleanup is best-effort and retried later without failing durable
  delivery;
- ACK deletes only the matching message envelope, never a media blob;
- relay stores a bounded, durable `(recipient, messageId, ackedAt, expiresAt)`
  tombstone to make repeated ACK/store handling idempotent within retention.

Blob upload signature payload:

- `id|from|groupId|fileName|mimeType|timestampMs|ttlSeconds|` + raw blob payload bytes

Direct media note:

- personal media uses the same blob upload contract,
- client derives a deterministic direct blob scope in `groupId` form: `dm:<peerA>|<peerB>` (sorted peer ids),
- actual chat delivery of personal media happens through encrypted `direct_blob_ref` metadata sent over the normal personal reliable-message channel.

Group membership update signature payload:

- `id|from|groupId|ownerPeerId|member1,member2,...|timestampMs|ttlSeconds`
- Owner delegation rotation: `v3|...|delegationVersion`; it atomically
  replaces the relay's current administrator token snapshot with owner-signed
  tokens of that version. The owner stores and advances the numeric version;
  relay only verifies the signed embedded value and does not persist or compare
  it.
- Administrator membership delta: `v2|...|add/remove|changedPeerIds|`
  `delegationVersion|delegationExpiresAtMs|ownerTokenSignature`.
- Clients issue delegation tokens with a 999-day lifetime. The owner may still
  revoke them immediately by publishing a replacement token snapshot with its
  locally advanced `delegationVersion`.

## 5. Group Messaging over Relay

Current group runtime uses relay for encrypted delivery and server-side membership enforcement:

- group text and group media are delivered through group relay path,
- group media is uploaded once as blob and distributed through group message metadata,
- group media encrypted payload is packed in compact binary format (`PLG2`) with legacy decode fallback on client side,
- large media crypto operations are executed in background isolate on client side,
- for large blobs client attempts chunked upload first (`/chunk` + `/complete`), then falls back to single-shot `/relay/blob/upload` if chunk API is unavailable.
  Compatibility fallback requires a chunk-endpoint 404 from every candidate.
  Chunk/finalization failures retain the original quorum receipt, without a
  whole-blob resend. Each chunk/finalization has at most three attempts for
  timeout or HTTP 408/429/500/502/503/504; other rejections are terminal.
  A finalization 404 is a failed upload session, not proof of a missing chunk API.
- group membership is synchronized by the owner, or by an administrator using
  a current owner-signed delegation token through `/relay/group/members/update`,
- relay enforces membership on group delivery path (`/relay/group/store`);
  blob upload endpoints are storage-only signed writes,
- group key rotates when membership changes (add/remove participants).

## 5.1 Personal Media over Relay

Current personal media runtime uses relay as blob storage:

- file payload is uploaded once through `/relay/blob/upload` (or chunked blob upload when available),
- before upload, a health-aware working set of at most 3 relays is selected; the
  blob uses the shared durable quorum: 1/1, 2/2, or 2/3 successful replicas,
- one-shot upload runs in parallel, while large chunked upload runs sequentially
  per relay (with up to 5 chunks in parallel within one relay); a relay that
  times out during upload is excluded from the current operation; successful
  completion still requires the original receipt's durable quorum,
- visible replication progress is one monotonic scale and reaches 100% only
  after the required durable upload result,
- upload receipt contains the immutable `blobId` and exact successful relay
  locations; it does not alter encryption, signature, or blob-id semantics,
- sender then delivers encrypted `direct_blob_ref` metadata through the normal
  personal relay message path, including optional `blobRelayServers`,
- receiver first resolves a blob from `blobRelayServers` without adding those
  endpoints to its configured relay pool; a legacy reference without locations
  uses the configured local pool,
- direct personal media receive now uses only encrypted `direct_blob_ref` plus relay blob download; legacy `fileMeta/fileChunk` receive has been removed.

## 6. Multi-Server Behavior

Configured relay servers are a local Settings-owned pool. Peer-advertised
relay topology is held separately in a TTL-bounded `PeerRelayDirectory`; it
may prioritize a healthy shared relay for a new direct store operation, but it
never mutates the persistent configured pool. Exact write locations are object
routing metadata, not discovery data.

Client keeps the configured relay list, but runtime no longer treats every server as equally active.

Current multi-server behavior:
1. run a fast health-aware selection step,
2. prefer only live relays for runtime operations,
3. keep the active working set small (up to 3 relays),
4. use the shared 1/1, 2/2, or 2/3 quorum for envelope/blob writes; ACK cleanup
   targets every known fetched replica and is best-effort,
5. run selected relay operations in parallel so one dead relay does not add full sequential delay.

Fetch-specific stabilization:
- client GET fetch uses transient retry/backoff for connection-drop/timeout transport errors before marking server unhealthy.

Operational note:
- on timeout/http errors for all servers, client degrades gracefully instead of hard-crashing,
- relay status is exposed to migrated UI through `NetworkApi`,
- `HttpRelayClient` classifies HTTP rejection separately from transport failure
  in sanitized diagnostics; neither proves durable delivery.

## 7. Security Notes

- Envelopes are signed and verified on receive.
- Relay server verifies signatures for store/group-store/group-members-update/ack/blob upload/finalize.
- Relay server enforces server-side membership for group write endpoints.
- Replay checks are applied in reliable envelope handling.
- Runtime reliable-message encryption path is active (`enableEncryption: true`).

## 8. Open Items

- strict server-side schema/validation specification,
- retention and deletion guarantees,
- authenticated relay access control beyond signature + membership checks,
- stronger metadata privacy strategy.

### Client-side epoch boundary

Relay remains transport and does not manage cryptographic key epochs. A client
unaware of a membership change may send with the previous key, including to a
former recipient; this is accepted. The local publication fence is mandatory
once the client learns the change. No server epoch revision is required.
