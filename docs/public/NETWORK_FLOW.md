# NETWORK_FLOW

Last reviewed: 2026-11-14

This describes the current runtime. [Relay protocol](RELAY_PROTOCOL.md),
[architecture](ARCHITECTURE.md) and [reliability](RELIABILITY.md) define the
corresponding contracts and limits.

## 1. Startup Flow (AS-IS)

```text
main.dart
  -> AppCompositionRoot.createBaseDependencies()
    -> StorageService / local IdentityService / appearance / locale
  -> createLocalDependencies(base)
    -> production AppUiDependencies / controllers / repositories / late-bound ports
    -> local summaries, group keys and avatar cache
  -> UiShell -> persistent UiApp -> production tabs / ChatScreen
  -> first interactive frame -> connectivity observation
  -> online/recovery -> RuntimeBinding.createAndBind(...)
    -> createRuntimeDependencies(base, local)
    -> NetworkDependencies (shared local identity/server-health owner)
    -> bind existing identity/messaging/network/calls/moderation/event ports
    -> same screens, controllers, routes, scroll, drafts and loaded history
  -> optional health/configuration/bootstrap/relay/FCM/TURN setup
```

Airplane mode uses the same production UI and durable local state. Failed
runtime creation is retryable without replacing UI. Inbound attachment retains
awaitable durable handling before relay ACK; normal polling/recovery remains
owned by the existing runtime. Local server configuration is restored without
probes; health/network initialization starts only after bind.


The UI does not wait for bootstrap/relay/TURN/push availability probes. After
the existing foreground runtime binds, stored relay endpoints are configured and
a bounded cold-start catch-up runs before optional Firebase/FCM/health setup.
Full server reconciliation remains post-bootstrap. There is one messaging owner;
no additional foreground headless graph is created. Diagnostic file logging does
not delay `runApp`. Local UI may render before network catch-up completes.

Within one app or headless isolate, the coordinator runs one pass at a time
and coalesces queued wakes. Each OS wake retains its deadline and cancellation.
Later wakes can run after the current pass settles within their own deadline.
Android FCM callbacks share the coordinator retained by
`HeadlessMessageRuntimeOwner`. A nonempty, fully delivered and acknowledged
hinted batch completes the pass without a second full poll. Empty, unavailable
or incompletely handled batches fall back to shared routing within the same
deadline. Relay requests are abortable and bounded by the remaining budget.
A short caller timeout leaves the active pass responsible for settling
admitted transactions and releasing resources.
The headless owner performs a lightweight SQLite schema/secure-storage open;
legacy migration, summary repair and embedded-media pruning stay in the
foreground-controlled versioned maintenance gate.
Foreground and Android headless isolates use separate Drift connections with
SQLite WAL and a bounded 5-second busy timeout. Short transactions serialize
writers while allowing reads, rather than relying on isolate-local static state.
After the Android headless owner has been idle for 30 seconds, its runtime
detaches inbound delivery and disposes reliable relay timers/retries and
streams, avatar updates, and transient inbound state before the next wake can
create a new graph.
Android `background_fetch` headless callbacks use that same owner/coordinator,
and each task finishes through its native completion path. A timeout cancels the
matching wake. Graph disposal waits for admitted operations to settle.
Cold-start catch-up starts before optional Firebase/FCM/health setup, but after
the existing network graph binds. Historical `bootstrap_ready` marks that bind;
marker order alone does not prove pre-UI delivery.
On iOS, a silent APNs `content-available=1` wake-up uses the same no-navigation
catch-up path; if iOS does not grant that execution window, cold start performs
the catch-up after storage, identity, relay configuration, and crypto are ready.
Runner embeds the production bounded text notification-service extension.
After existing-ready App Group/storage/identity admission, it reuses Relay,
session crypto and Chat application owners. Chat/summary/unread plus the
delivery ledger commit before ACK. It has a separate bounded engine, no UI or
full foreground network graph, and never migrates storage or creates keys.
Exact verified preview requires local Chat+ledger proof and current privacy/
membership checks. Partial or unavailable Relay fetch does not forbid a valid
already-committed target; expiry/cancellation and failed admission still refuse
publication. Optional attachments remain durably deferred. Failure preserves
the original alert rather than inventing verified content.
The first Chats frame waits only for local SQLite summaries and group-key state.
Relay catch-up starts independently; each resulting chat/message mutation uses
its granular read-model invalidation and does not rebuild the app shell.
For a user-message wake-up: relay handling durably writes the message and chat
summary before chat-owned local notification effects. iOS OS alerts may still precede
that commit when the system grants no NSE execution or bounded handling defers. A tap catches up first and opens the
local direct/group chat; control wake-ups never navigate.
An empty message-Push catch-up performs one delayed (300 ms) retry for relay object
visibility, subject to the shared execution deadline. Relay unavailability
leaves the committed cursor unchanged, produces no notification, and is
recovered by the independent resume/cold-start catch-up paths.
Sanitized timing diagnostics record `process_start`, `storage_ready`,
`identity_ready`, `relay_catchup_start`, `first_message_persisted`, `ui_ready`,
and `bootstrap_ready`; first durable message persistence may precede bootstrap.

`MeshNode.initialize()` subscribes to signaling streams and peer discovery stream.

## 2. Connection Flow (Messages)

`NodeFacade.sendPayload(targetKind: ChatPayloadTargetKind.direct)` remains the
compatibility entrypoint. New or migrated consumers should depend on narrow
capability contracts such as `MessagingApi`/`NetworkApi` where practical.

Direct send path:
1. `MeshNode.connectTo(peerId)`
2. `MeshNode` waits for signaling readiness.
3. Ensures a `PeerSession` exists for peer.
4. `PeerSession.connect()` currently tries **direct WebRTC only**.

There is no active direct->turn->relay failover in message `PeerSession` now.

`NodeFacade.sendPayload(targetKind: ChatPayloadTargetKind.group)` uses the same entry API, but the runtime path switches to relay group fanout with explicit `recipients`.

## 3. Message Send Flow

```text
ChatController
  -> ChatRuntimeApi.sendPayload
    -> ChatRuntimeNodeAdapter / NodeFacade
    -> MeshNode.connectTo(peerId)
    -> ChatService.sendMessage
      -> ReliableMessagingService.send
        -> RelayEnvelope sign/store via HttpRelayClient
```

Important:
- message delivery is relay-based in current runtime,
- reliable-message encryption is active in runtime (`enableEncryption: true`),
- UI send status is separate from relay ack: `sendReceipt.sent=true` gives 1 check, incoming `message_receipt delivered` gives 2 checks, and incoming `message_receipt read` gives 3 checks,
- relay runtime now prefers live relays and keeps the working set small, so dead relay entries should not dominate user-visible send latency when healthy relays are available.

Relay discovery and object routing are intentionally different:

- configured relay servers are the local Settings-owned pool;
- a peer's advertised relay topology is stored separately in
  `PeerRelayDirectory` (TTL 30 days) and may prioritize a healthy sender/
  receiver intersection for a new direct store;
- successful writes return exact relay locations; `blobRelayServers` is carried
  in direct/group media references and is used first for targeted blob fetch;
- incoming `ChatService` metadata updates only the peer directory. It never
  merges foreign relay endpoints into the persistent configured pool.

Message receipt path:
- after durably saving an incoming direct/group message or media placeholder, the receiver best-effort sends the author a direct reliable `__peerlink_message_receipt_v1__` payload with status `delivered`;
- after `ChatReadStateService.markChatAsRead(...)`, the receiver sends `read` receipts for the incoming messages that were actually marked read;
- for groups, receipts are sent to the message author and sender UI aggregates by `at least one member`: non-empty `deliveredAtByPeer` = 2 checks, non-empty `readAtByPeer` = 3 checks;
- receipt payloads are classified as service events and are not rendered in chat history.

Group-specific path (current):
- group text and group media are sent through group relay messaging,
- media uses blob indirection (`upload blob -> send group metadata`),
- media payload encryption uses compact binary `PLG2` format (legacy format decode is still supported),
- large media encryption/decryption is offloaded to background isolate to keep UI responsive,
- large group media prefers chunked blob upload (`/relay/blob/upload/chunk` + `/complete`) with fallback to single upload endpoint.
- group owner synchronizes current membership via `/relay/group/members/update`;
  a current delegated admin may submit only an exact add/remove regular-member
  delta, and owner role changes rotate/reissue delegation tokens,
- an owner invitation includes the current administrator list and delegation
  version. A delegated invitation carries a signed add capability. When the
  recipient needs to verify the inviter's role, it sends `request_inviter`
  directly to the known owner. The owner confirms to a current participant
  through `confirm_inviter`, also sent when processing the administrator's
  add. The recipient then requests the current key from the confirmed inviter.
- delegation recovery republishes the exact tokens before replying. An explicit
  quorum rejection of a revoked or expired administrator token allows one
  refresh and retry of the membership update.
- relay validates membership for group write-path calls,
- receivers apply role changes only when their transport sender matches the
  pre-existing local group owner. A known administrator may apply an
  `add`/`remove` change only for a regular member; owner/admin fields in the
  payload are not an authorization source, and `leave` stays member-originated,
- group key rotates on add/remove participant events.
- Group invite, key and membership controls use legacy-compatible direct
  reliable delivery with a silent/data-only `direct_update` wake-up marked
  `wakeUpOnly=true` per recipient; Push rejects any visible alert for it.
  Visible Push is reserved exclusively for newly arrived direct and group chat
  messages. Adding participants waits until these controls are queued; after a
  relay-confirmed removal, local state updates first. The operation waits for
  removal notices to excluded peers, then remaining-member fan-out continues
  on the per-group background queue.
- Verified participant key requests can trigger automatic redistribution by the
  owner while the regular runtime handles Relay. The bounded receivers retain
  the request for this runtime when it next polls. A partial enqueue leaves
  the request eligible for replay with the already committed key.
- A non-owner without a current key requests it from the owner and holds the
  outgoing message; it never creates a competing group key.
- Per-group control operations preserve causal order: invite/key/membership
  distribution for a new participant precedes a subsequent role update.
- text and media require a confirmed group store before visible push. A matching
  quorum of explicit sender/recipient membership denials terminates that write
  and its durable retry. Transport failures retain the normal group retry path.
- after sender denial, a client with stale membership may send a direct reliable
  `groupMembers(check_self)` to the known owner. An owner who confirms absence
  replies with `self_absent` and the request nonce. Both controls carry an empty
  member list. The live requester accepts a reply for its unchanged roster and
  its outstanding five-minute nonce, then persists its own removal. A subsequent
  send can request a fresh check after expiry or restart.
- `group-members-update owner mismatch` is not retried indefinitely: it is a terminal state for the pending membership update.
- personal avatar sync path: sender uploads avatar blob to relay and sends control event `kind=profileAvatar` with `blobId`; receiver fetches blob and updates local avatar cache.
- group avatar sync path: owner uploads avatar blob to relay and sends service control `groupMembers` payload with `action=avatar` and `avatarBlobId`; receivers fetch blob and update local group avatar cache.
- group avatar updates are intentionally out-of-band (service path), so they are not rendered as regular text/media messages on legacy clients.
- owner-initiated group chat deletion is propagated as service control `groupChatDelete` to all known members before local cleanup; receivers accept it only from the known owner, delete the local chat, and keep a group tombstone so older relay/invite events do not recreate it. Non-owners send `groupMembers` with `action=leave`, the owner removes them from relay membership and rotates the group key, then the leaver deletes the local copy.
- empty relay configuration is treated as relay polling disabled/empty; startup and background polling must not throw when there are no configured relay servers.
- push event path:
  - after a successful runtime action, the app may emit signed `/events/push` to `push.js`,
  - the event includes `recipientUserIds`, arbitrary app-defined `payload`, optional `notification`, and optional `delivery`,
  - the server validates the signature and performs fanout by recipient device tokens without rewriting `payload`,
  - access-policy schema v2 carries separate direct/group message/call mute
    lists; the server suppresses only matching notification fanout, while the
    reliable relay envelope is still stored and fetched normally,
  - visible user-message push may contain alert and data fields; control wakes
    remain strictly silent/data-only,
  - the client uses such push as an accelerator, but still runs `pollRelay()` on startup, resume, and connectivity restore.

- incoming group relay payload path:
  - `ReliableRelayCatchUp` forwards `groupId` into the inbound pipeline,
  - `ReliableInboundProcessor` stores `groupId` in `ReliableMessageEnvelope`,
  - `ChatService` publishes `messageReceived` into the group chat target when `groupId` is present instead of routing it to the sender peer.

Personal media path (current):
- direct chat media uploads the file to relay blob storage first,
- before upload, a health-aware working set of up to three relays is selected;
  success requires the shared durable quorum: 1/1, 2/2 or 2/3,
- one-shot uploads use parallel replicas; large chunked uploads proceed per
  relay with bounded chunk concurrency. Retry/failover retain the original
  quorum receipt; a failed endpoint does not redefine success. Progress remains
  monotonic and reaches completion only after the required durable result,
- sender then delivers encrypted `direct_blob_ref` metadata, including the
  exact `blobRelayServers` when available, through the normal personal reliable-message channel,
- receiver resolves the blob reference and restores media from relay blob storage,
- direct personal media receive now uses only encrypted `direct_blob_ref` plus relay blob download; legacy `fileMeta/fileChunk` receive has been removed,
- direct blob download first uses `blobRelayServers` without changing local
  relay configuration, then keeps the legacy configured-pool fallback for old
  references; it also uses retry/timeout protection,
- if the current live relay shortlist returns only `404` for a blob, blob fetch expands to the remaining configured relays before declaring the blob missing,
- if incoming media restore fails during a transient network switch or temporary relay unavailability, the client keeps retrying later while the app is active,
- if the app is backgrounded/killed during incoming relay media restore, the persisted placeholder can resume when the chat opens again, when the app resumes, or when connectivity returns,
- automatic prefetch accepts image/audio/video blobs with a known size up to
  32 MiB; larger, unsupported, and unknown-size blobs are persisted as deferred and download
  only after an explicit user action,
- Android headless delivery defers all optional
  media bytes to the durable restore queue: prefetch concurrency, blob count
  and byte budget are zero until the Android delivery device gate passes.
  Required group text/avatar handling keeps its existing delivery semantics,
- media writes use `temp -> flush -> atomic rename` after download verification
  and decryption,
- Android foreground service is not used for media restore, so `FOREGROUND_SERVICE_DATA_SYNC` is not required,
- if the user taps an incoming file while its relay restore is active, the existing restore remains the only active download for that message,
- visible incoming relay-media progress is monotonic, because several relay candidates may report progress for the same blob fetch,
- incoming relay media rejects delayed outgoing (`transfer.outgoing.*`) progress
  statuses, so it cannot show `Sending 100%` after download,
- after download reaches 100%, the visible stage advances through download, decrypt, and save; successful message persistence clears the transfer status,
- only download/relay availability failures are retryable; decrypt, save, and message-update failures are terminal and have distinct UI statuses,
- `localFilePath` is persisted before thumbnail generation; thumbnails are best-effort and cannot restart relay download or invalidate restored media,
- relay media upload/download retry, incoming retry state, timers, and result handling are centralized in `RelayMediaTransferService` / `RelayMediaRetryCoordinator`.

## 4. Message Receive Flow

```text
ReliableMessagingService -> ReliableRelayCatchUp (poll every 2s)
  -> HttpRelayClient.fetch(/relay/fetch)
    -> transient retry/backoff on GET connection drop/timeout
    -> live-relay selection + bounded working set
  -> signature verification + envelope validation
  -> ChatService
  -> NetworkEventBus
  -> UI controllers
```

Ack path:
- successful durable processing triggers `HttpRelayClient.ack(/relay/ack)`.
- the relay cursor is durably committed only after delivery and ACK handling;
  a bounded persistent envelope-ID ledger makes a restart replay idempotent.
- for chat messages, relay ack is deferred until `ChatController` handles the message event and persists the local message/placeholder; this prevents media metadata loss if the app is closed during incoming relay-media restore.
- multi-relay fetch retains exact envelope locations. ACK is sent in parallel to
  every known replica, even if it is outside the local configured relay pool.
  A partial ACK does not invalidate delivery or the committed cursor; failed
  cleanup is retried on a later poll/reconnect and replica TTL is the fallback.
- ACK removes the message envelope only. A referenced media blob remains until
  its independent blob TTL expires.
- ack request is signed and includes `from` + `signingPub`.
- ack signature payload format: `id|from|to|timestampMs`.
- relay `401 invalid signature` is explicitly logged by `HttpRelayClient`.
- relay fetch treats premature HTTP connection close before headers as a transient relay failure: the failed relay is marked unhealthy and the poll returns an empty batch/falls back to other relays instead of surfacing the exception to UI.
- selected relay operations are parallelized so one dead relay does not add a full sequential delay.
- on startup, contact avatars use encrypted canonical objects; bounded legacy embedded backups are converted and removed only after validated promotion. Network avatar sync then requests missing objects.
- Avatar source blobs are never rendered directly: `AvatarService` derives a bounded static display preview before notifying UI; invalid or oversized legacy sources remain synchronized but render as the initials fallback.

Android registers a local alert for an incoming direct media message under
the sender's canonical chat ID and the stored media message ID after saving
the message placeholder. Reading that chat uses the same chat ID to clear
its message alerts. The contact name is used for display.

## 5. Signaling Flow

Bootstrap signaling is used for:
- WebRTC transport signaling,
- call signaling (`call_invite`, `call_accept`, `offer`, `answer`, `ice`, and call media control frames).

`BootstrapSignalingService` provides:
- reconnect/backoff,
- network-change fast reconnect,
- register/register_ack handshake,
- heartbeat (`ping`/`pong`).

## 6. Call Flow

Current policy in `CallService`:
- mode is always TURN (independent of Wi-Fi/4G),
- call media setup uses `AudioCallPeer` + extracted negotiation/video controllers,
- media-ready and video-state acks are exchanged via signaling messages.
- if multiple TURN servers are configured, ICE checks candidates from available servers and uses the first successful route.

## 7. DHT/Overlay Flow

- Overlay router and DHT transport exist and are wired.
- `KademliaProtocol` currently forwards incoming RPC to callback; full iterative lookup workflow is not implemented.

## 8. Operational Gaps

- Centralized bootstrap signaling is still required.
- Message transport session failover stack is not active.
- Reliable-message and direct-media encryption are enabled; stronger ratcheting
  and broader control/signaling replay coverage remain separate work.
- Group message fan-out still uses `/relay/group/store` recipient list path (not yet topic-log with server-side sequence stream).
- Integration tests for reconnect/failover/call regressions are still needed.
