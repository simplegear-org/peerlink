# Third-Party Notices

PeerLink X uses third-party open-source components. Their licenses remain their
own and are not changed by the PeerLink X MPL-2.0 licensing transition.

## Bundled Source

### file_picker_darwin

- Upstream: file_picker_darwin 2.1.0, https://pub.dev/packages/file_picker_darwin.
- License: MIT; copyright and license preserved in `third_party/file_picker_darwin/LICENSE`.
- Local dependency override gives each returned iOS picker copy a unique
  operation directory, preventing same-name temporary-file overwrite.
- Changes: `third_party/file_picker_darwin/PEERLINK_PATCHES.md`.

### flutter_app_badger

- Source: `third_party/flutter_app_badger`
- License: Apache License 2.0
- Source is bundled as a local Flutter dependency override.
- The Apache-2.0 license text is preserved in
  `third_party/flutter_app_badger/LICENSE`.

### cryptography_flutter

- Upstream: cryptography_flutter 2.3.4, https://pub.dev/packages/cryptography_flutter
- License: Apache-2.0; preserved in `third_party/cryptography_flutter/LICENSE`.
- Local compatibility fork supports AGP 9 built-in Kotlin and removes the Dart registration callback's
  global-provider replacement. PeerLink instantiates AES-GCM only in media workers.
- Native algorithm implementations are the Android/Apple platform APIs.

### firebase_messaging

- Upstream: firebase_messaging 16.5.0, https://pub.dev/packages/firebase_messaging.
- License: BSD-3-Clause, preserved in `third_party/firebase_messaging/LICENSE`.
- Local override encrypts Android notification tap recovery. Dart/Apple behavior
  remains upstream; changes: `third_party/firebase_messaging/PEERLINK_PATCHES.md`.

## Package Dependencies


Flutter, Dart packages, native plugins, and platform SDK components are used
through their normal package distribution mechanisms. Review package metadata in
`pubspec.yaml`, `pubspec.lock`, Android Gradle metadata, CocoaPods metadata, and
platform SDK documentation for the exact versions used by a release.

## Bundled native encryption provider

SQLCipher community 4.17.0 is provisioned by the sqlite3 3.5.1 build hook
(`source: sqlcipher`); its upstream SQLite version is 3.53.3. SQLCipher uses the
BSD-3-Clause license, preserved in `third_party/sqlcipher/LICENSE` and bundled
in the app license registry. Source: https://github.com/sqlcipher/sqlcipher/tree/v4.17.0.

The Android bundled asset includes OpenSSL 3.6.2 (Apache-2.0); its license and
copyright notice are preserved in `third_party/openssl/LICENSE` and the app license
registry. Source: https://github.com/openssl/openssl/tree/openssl-3.6.2.
iOS SQLCipher uses the platform crypto provider. sqlite3 package/hook assets have
SHA-256 verification; exact dependency versions remain in pubspec.lock.
