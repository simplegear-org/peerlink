# SECURITY_MODEL

Last reviewed: 2026-11-14

This documents implemented protections and their limits, not an independent
security certification or release approval.

## Local storage and notification boundary

Canonical messages/state use SQLCipher; managed media uses opaque authenticated
PLM1 objects with an independent platform-only key. Root/key failure has no
empty, temporary or plaintext fallback. Foreground migration validates staged
data and references before promotion and source deletion. NSE/background access
requires existing ready state and never performs destructive migration.
See [canonical storage](CANONICAL_STORAGE_V2.md).

The production iOS extension admits the existing shared App Group root and
read-only key access, then runs bounded authenticated Relay/Chat handling.
Untrusted push IDs can select a bounded search but cannot select a storage root,
supply identity authority or authenticate preview text. Exact verified preview
requires durable Chat plus ledger proof, incoming unread state and current
recipient/sender/scope, membership, contacts-only, block, mute and preview checks.
A local eligible target may still be shown during Relay unavailability; a
different latest message cannot substitute for it. Chat/ledger precede ACK.

Badges combine durable Chat unread and unseen missed calls in an admitted
read-only snapshot. Push-provided counts are not authoritative. Expiry,
cancellation and supersession refuse staged publication. OS execution and
cross-process publication races remain platform limits.

Archive and Ad Hoc share the production storage/NSE runtime. Each final App Store
export requires its own signed entitlement/provisioning audit; an unsigned
Archive or an earlier build's audit does not establish TestFlight readiness.
Protected diagnostics expose typed failures with random operation/run
correlation, without message content or key material. Before storage admission,
native OS diagnostics are the only available refusal channel.

## 1. Threat Model

Assume:
- network observers can see traffic metadata,
- TURN and relay infrastructure is untrusted,
- bootstrap signaling path is untrusted transport,
- replay and MITM attempts are possible.

## 2. AS-IS Security

### 2.1 Identity and Keys

- `IdentityService` manages node identity.
- Signing and key-agreement material uses the platform-only `SecretStore`.
  Secure-store errors propagate; empty values are corruption, with no file
  fallback or error-triggered Android reset. Group-key versions are protected by
  canonical SQLCipher under its platform-only root key. Active legacy secret files are promoted only by foreground migration
  after read-back validation; headless execution requires that migration first.
- Valid signed peer identity bundles propagate durable trust-write failures;
  such failures are not classified as an invalid signature, and an existing
  session is invalidated only after the changed trust record commits.
  An identical serialized durable pin is reused after a successful protected
  read, including in a cold NSE runtime with read-only Keychain access. Denied
  reads propagate; missing or changed pins still require a durable write.
- `SignatureService` supports sign/verify for protocol payloads.
- Runtime identity uses stable `peerId` (v2) derived from signing key + installation id.
- Legacy peer id (hash of signing key only) is retained for compatibility metadata.
- For invisible v2 -> v3 migration, the client publishes a signed identity bundle v3: the old `peerId` remains the routing/id value, while `signingPublicKey` and `agreementPublicKey` are carried as a verifiable bundle signed by the signing key.
- `AccountIdentity` adds an account layer above device identity: `accountId`, `displayName`, device list, and the local `peerlink://pair` QR/deep link pairing flow.

### 2.2 Session Crypto

- `SessionManager` + `SessionCrypto` implement handshake and payload encryption APIs.
- Reliable messaging path is integrated with session APIs.
- Runtime `NetworkDependencies` config enables reliable messaging encryption (`enableEncryption: true`).
- A direct reliable envelope may carry `senderIdentityBundleV3`; the receiver verifies the bundle signature and stores peer keys before decrypt, so a new encrypted session can be established without an online handshake when the bundle was already received through invite/QR or an inbound reliable message.
- Group control distribution (`groupKey`, `groupKeyRequest`, `groupInvite`, `groupMembers`) is sent through encrypted control messages (session E2E path), not plain envelopes.

### 2.3 Group Key Management

- Group keys use immutable canonical SQLCipher `(group_id,key_version)` rows and
  a transactional, foreign-key-backed monotonic current pointer. The v2 logical
  SecretStateBox names are compatibility projections, not Keychain authority.
- Foreground promotion verifies every available legacy pair before removing
  aggregate/v1/recovery aliases. Pending/corrupt promotion denies background.
- Rotation and GC retain history, including after outgoing authority is forgotten.
- Existing ciphertext without a version uses at most eight AEAD-authenticated
  candidates. Missing history defers without ACK; lost secrets are not recreated.
- Group key rotation is triggered on membership changes (add/remove) and at group bootstrap.
- The UI and the outgoing membership service check the same current-member
  capability. Assigning administrators remains an owner action. A new invitee
  obtains missing administrator roles from the authenticated owner. The
  delegated invite alone cannot promote its sender on the recipient's device.
- Only a stored moderator (owner/admin) may rotate a group key. A member with no current
  key requests the current key through E2E control from the known owner and
  known member administrators; only those authorities may answer, and the
  requester's transport identity must match its payload identity. Recovery
  only resends an existing key and never creates a locally generated
  replacement key. Its Push wake-up is silent/data-only.
- A signed requester may identify the sender of unreadable group text. Only
  the foreground owner can use this hint to redistribute its current key to
  that sender after checking current membership. Repeated MAC failures leave
  the message at Relay. Historical keys and membership are never granted by a hint.

Automatic delivery recovery is restricted to the current member owner. A signed
member report can trigger fresh local key generation above both versions when
the report is newer or identifies a different key at the same version. Reports
contain no replacement key. The current runtime allows one recovery rotation
per group per 30 seconds and limits a reported version jump to 1024. Membership
is checked before mutation and each encrypted enqueue. Queue acceptance means
the update is scheduled for delivery.

### 2.4 Relay Envelope Integrity

- Relay envelopes are signed.
- Incoming relay envelopes are signature-verified before processing.
- Relay server validates Ed25519 signature on `/relay/store`.
- Relay server validates Ed25519 signature on `/relay/group/store`.
- Relay server validates Ed25519 signature on `/relay/group/members/update`.
- Relay server validates Ed25519 signature on `/relay/ack`.
- ACK is idempotent through a bounded durable tombstone and deletes only the
  matching message envelope, never an encrypted media blob.
- Relay server validates Ed25519 signatures on blob upload/finalize endpoints.
- Relay enforces server-side membership on group write endpoints.
- The client accepts incoming role changes only from the known owner. A known
  admin may originate `groupMembers(action=add/remove)` only for regular
  members; relay additionally verifies its current owner-signed delegation.
  Owner role changes rotate locally held `delegationVersion` and invalidate all
  old tokens by publishing a replacement owner-signed token snapshot; relay
  does not persist the numeric version.
- `group_remove_member` is accepted only on the signed known-owner/admin path;
  its resulting membership must retain the known owner.
- Replay-window style checks are applied in reliable envelope handling.
- A membership rejection blocks group content and its visible push. Only an
  authenticated direct reply from the known owner can resolve a stale sender's
  explicit self-membership check. The random challenge expires after five minutes,
  a roster replacement, or a process restart.

### 2.5 Call/Signaling Security

- Bootstrap register can include signed auth proof.
- Signaling transport itself is not end-to-end encrypted at signaling layer.
- Media uses WebRTC transport security, currently forced to TURN routing policy in call setup.

### 2.6 Local Protection Against Unwanted Contacts

- The contacts-only privacy setting is enabled by default and is sent to the push server as part of the access-policy snapshot, so the server does not send push from Peer IDs outside local contacts.
- The local `blockedPeers` blacklist is synced to the push server through `/devices/access-policy`; the server drops push fanout from blocked Peer IDs before APNs/FCM, and outgoing calls to blocked Peer IDs do not start locally.
- Notification mute is separate durable local policy: schema-v2 access-policy
  carries independent direct/group message/call lists. It suppresses only the
  matching push fanout; it neither changes `blockedPeers` nor prevents encrypted
  relay message delivery.
- iOS Notification Service Extension and App Group are not part of the server-side push-blocking model.
- Blocking applies only to the specific `peerId`; because identity is decentralized, this is not a lifetime ban of a physical person.
- Push/relay/bootstrap servers do not receive private keys, session keys, or chat history for local blocking.

## 3. What We Can Claim Now

- Cryptographic primitives and verification hooks are present.
- Signed relay envelopes are enforced on receive path.
- Session-based encryption is enabled for reliable peer messaging in runtime config.
- Group control distribution for key/membership/invite runs over E2E session encryption.
- Group media payloads are encrypted before blob upload to relay.
- Group media references use group delivery with relay membership enforcement.
- Contacts-only and local block are available as user-controlled protection against unsolicited push through server-side access-policy; local block also denies outgoing calls to blocked Peer IDs.
- New-client push registration binds `peerId` to `signingPub` through a verifiable v2 identity binding (`peerId = SHA-256(signingPub + identityNonce)`) without an extra request; push/moderation endpoints run soft migration by rejecting mismatches for already bound peer IDs while allowing legacy unbound clients.
- UGC reports are metadata-only: message text/media, chat history, contacts, private keys, and session keys are not sent to moderators. When a message is reported, the client immediately hides it locally for the reporter.
- The moderation HTTP contract is isolated in `ModerationApiClient`; regular push fanout/registration must not grow moderation endpoints, so the new service does not affect the push delivery path.
- Moderator UI shows aggregate lists for reported users and reporters, including total/direct/group counters; moderators manually set `warning` or `ban` without seeing message contents.
- The warning/ban model is ready for the App Store UGC flow: only moderators decide, push sends `moderation_policy` with `messageKey`, `reportCount`, and `reporterCount`, and the client renders fullscreen warning/ban text in the user's locale. Warning closes with `Continue`; banned peers first see an appeal screen, and after appeal submission the app is visible, but outgoing messages and calls stay locally blocked until `unban`. Settings shows the current warning/ban below Peer ID/QR in red. Push also directly blocks device registration, report creation, and signed fanout from a `banned` peer; relay/bootstrap do not need moderation DB access. `/moderation/status` returns `signedStatus` when `MODERATION_STATUS_SIGNING_PRIVATE_KEY` is configured; the client verifies it when `MODERATION_STATUS_SIGNING_PUBLIC_KEY` is set.

## 4. What We Cannot Claim Yet

- Complete container-extraction privacy: canonical DB/media encryption, bounded
  plaintext leases and validated legacy cleanup are implemented, but functional
  migration acceptance does not establish absence of all native SDK/cache
  artifacts or immediate lease deletion after OS termination.
- Protection against a compromised unlocked device/process or access to its
  platform secure-store secrets.
- Complete anti-replay coverage across all control/signaling flows.
- Full ratcheting/session-key rotation strategy across all message classes.
- Strong formal guarantees around metadata privacy (server still sees routing metadata).
- Cryptographically confirmed cross-device enrollment: pairing no longer applies immediately and now requires a local approval step on the receiving device, but it still trusts possession of the QR/deep link and must be hardened with signed approval/handshake before production key sync across devices.

## 5. Required Next Steps

1. Extend replay protection to signaling/control envelopes where appropriate.
2. Add integration tests for invalid signature/replay/tampered payload cases.
3. Extend current group-key rotation to stronger ratcheting/session-key policy.
4. Reduce trust in centralized bootstrap path over time.
