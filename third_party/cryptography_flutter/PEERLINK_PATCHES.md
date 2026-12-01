# PeerLink scoped crypto adapter

Upstream: cryptography_flutter 2.3.4, Apache-2.0; source obtained from the
published pub.dev package. LICENSE and upstream copyright headers are retained.

Local changes:
- Android uses the host AGP 9 built-in Kotlin when enabled; legacy hosts retain KGP.
- Remove automatic Dart registration; media workers explicitly register only the existing availability flag: PeerLink instantiates FlutterAesGcm only in
  media workers. The plugin must not replace the process-wide Cryptography instance
  or change transport/session/group cryptography ownership.

- Android AES key specs use the standard AES key algorithm; decrypt authenticates ciphertext/tag in one bounded doFinal operation.
- Android handles bounded calls on the engine background task queue, keeping AES off the OS UI thread.

- Allow explicitly native-only AES instances: mobile media must fail explicitly when OS AES is unavailable instead of silently accepting a software performance regression.

Native APIs handle only bounded AES-GCM chunk operations. Format, keys, metadata,
reference commit, migration and temporary lifetime stay with the Dart media owner.
