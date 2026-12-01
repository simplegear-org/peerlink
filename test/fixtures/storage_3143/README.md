# Deterministic 3.14.3 migration fixtures

2026-11-08: device acceptance targets живут в `tool/legacy_upgrade_seed.dart`
(компилировать против frozen 3.14.3 tree) и `tool/legacy_upgrade_verify.dart`
(против dev). Оба требуют явный `RC001_DISPOSABLE=true`; это отдельные
storage-only entrypoints, не исторические Store binaries и не ordinary main.
Seed отказывается от существующего root/native identity. Verifier использует
production admission + обычный storage.init, существующие APIs для RAM/media
lease, затем закрывает owner до отдельного native read-only audit lease.
`tool/check_legacy_upgrade_result.py` ограничен именем Simulator `PeerLink-RC001-*`
или явно выбранным V2207. `--restart` требует обновления результата новым процессом;
`--baseline` проверяет реальную legacy SQLite и исходные media files в выбранном
Simulator до candidate launch. Проверять до и после install; одного manifest
недостаточно. Не редактировать старые storage-файлы для исправления fixture.
Физический ordinary candidate всегда собирается штатным production builder;
diagnostic target не заменяет real UI/codec/Keychain acceptance.

Подробности и границы: [IOS-LEGACY-MIGRATION-RC-001](../../../docs/internal/architecture/IOS_LEGACY_MIGRATION_RC_001_2026-11-08.md).

2026-10-25: process worker additionally accepts `MIGRATION_FIXTURE_SHARED_ROOT`.
Four host SIGKILL cases import actual-format legacy sources directly into a
separate canonical destination (before media write, after promotion, during
source cleanup, before complete), preserving the existing SQLCipher/PLM1 journal
and verified read-back assertions. This tests source/destination separation with
real owners; the host directory is not an iOS App Group or physical Keychain.
Production route/lease/key/readiness integration lives in
`test/app/composition/production_shared_storage_test.dart`.

2026-10-20: finalization tests add frozen source/digest inventory, shared-path
references, fail-closed orphan/unknown originals, zero legacy snapshots/evidence,
headless denial before key reads and certificate repair after complete. Host
SIGKILL matrix now includes before/after unlink, snapshot removal and before
complete plus before/after encrypted write and object commit (20 boundaries).
This is recovery of one interrupted migration, not
reimport on ordinary startup. Historical permanent archives are no longer a
successful-completion expectation; active sdk-picker-v1 runtime tests are separate.

Источник: локальный Git object `ac44c31b4b1a0354c072aad5b596802a74af7513`.
Его `pubspec.yaml` задаёт **3.14.3+2026092202**. Данные вымышленные;
устройства, их контейнеры и секреты не использовались.

- `schema.sql`: две таблицы, constraints/defaults и `user_version=2` из
  `lib/features/chat/infrastructure/chat_database.dart` и `.g.dart` этого commit.
  Fixture не вызывает текущий Drift schema/codegen.
- `legacy_fixture.dart`: старые SQLite rows и JSON keys из `Message.toJson`,
  `StorageService` и `SecureStorageWrapper`; старые `sqlite/`, `secure_storage/`,
  `media/<peer>/<file>` paths из `StorageServicePaths` того же commit. Pending
  operation fields из `ReliablePendingOperation.toJson`, delivered ledger key
  из `ReliableMessagingService` того же commit.
- Direct/group text, unread, pending failed media/transfer IDs, thumbnail,
  image/video/audio/voice-file extensions, local-avatar base64, contacts/manual
  name, group membership, calls, identity/group-secret sources, direct/group/
  membership pending operations и delivered-envelope recovery ledger.
- Каждая проверка создаёт независимый временный root. Большой вариант:
  10 000 text + 128 media messages, 128 source files по 4 KiB, отдельный group
  avatar и embedded local/peer avatars с предсказуемыми байтами. Одинаковые
  content безопасно дедуплицируются штатным owner.
- Отдельная проверка оставляет committed WAL до реального encrypted export.
  После `database_prepared` тест закрывает старый connection до cleanup.

Повтор:

```sh
flutter test test/core/runtime/storage_3143_migration_test.dart
flutter test test/core/runtime/canonical_storage_migration_test.dart
flutter test test/ui/storage_startup_gate_test.dart test/ui/storage_migration_integration_test.dart
flutter test test/core/runtime/storage_migration_process_test.dart
```

Это source-derived format-compatible fixtures, а не архив установленного
3.14.3, не выполнение исторического бинарника и не физический update.
Медиа — непрозрачные synthetic bytes, не проверка декодирования/повреждения
исторического codec payload. SecretStore — fake, не Keychain/Keystore.
ENOSPC инъецируется как FileSystemException в checkpoint; реальный полный
filesystem не эмулируется. Process suite запускает отдельный Flutter tester,
получает его PID через isolated marker и посылает SIGKILL: database stage export
(наблюдается реальный `.stage`), database prepared, inventory, staging, encryption,
references, validation, promotion, media/legacy cleanup и complete. Затем тот же
root/fixture-only secret file открывается новым owner, проверяются counts/bytes/
cleanup/headless readiness. Для native assets/compiler worker использует отдельный
temporary Flutter project с resolved package config/graph; shared build output
родительской suite не перезаписывается. Secrets вымышленные, file adapter вне migration root
не является production SecretStore. Это реальная смерть процесса на POSIX host,
не Android/iOS lifecycle, power loss или физический update. Никакие пользовательские
каталоги не очищаются. Baseline phone остаётся для единственной RC-приёмки.
