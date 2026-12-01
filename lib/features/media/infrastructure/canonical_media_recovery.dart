// SPDX-License-Identifier: MPL-2.0
part of 'canonical_media_store.dart';

class _ArchiveMediaFailure extends StateError implements DiagnosticFailure {
  _ArchiveMediaFailure(this.diagnosticReason)
    : super('Archive media unavailable');
  @override
  final DiagnosticReason diagnosticReason;
}

extension CanonicalMediaArchiveRecovery on CanonicalMediaStore {
  /// Matches the explicit rollback archive's per-file cap. Ordinary receive
  /// remains limited to 8 MiB. Ciphertext, digest and read-back rules are shared.
  Future<String> saveAuthenticatedRecoveryBytes({
    required String peerId,
    required String messageId,
    required String fileName,
    required Uint8List bytes,
    required String expectedDigest,
  }) async {
    if (bytes.length > 16 * 1024 * 1024 ||
        sha256.convert(bytes).toString() != expectedDigest) {
      throw _ArchiveMediaFailure(DiagnosticReason.integrityMismatch);
    }
    return _saveAuthenticatedBytes(
      peerId: peerId,
      messageId: messageId,
      fileName: fileName,
      bytes: bytes,
      maxBytes: 16 * 1024 * 1024,
    );
  }

  Future<String> _authenticateArchiveRow(Row row) async {
    final id = row['id'] as String;
    final file = _object(id);
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await file.resolveSymbolicLinks() != file.absolute.path) {
      throw _ArchiveMediaFailure(DiagnosticReason.recoveryMediaUnavailable);
    }
    try {
      final digest = await EncryptedMediaFormat.decrypt(
        source: file.path,
        objectId: id,
        key: _key!,
        expectedSize: row['size'] as int,
        nativeCrypto: nativeCrypto,
      );
      if (digest != row['digest']) {
        throw _ArchiveMediaFailure(DiagnosticReason.integrityMismatch);
      }
    } on UnsupportedError {
      throw _ArchiveMediaFailure(DiagnosticReason.nativeRuntimeUnavailable);
    } on MissingPluginException {
      throw _ArchiveMediaFailure(DiagnosticReason.nativeRuntimeUnavailable);
    } on PlatformException {
      throw _ArchiveMediaFailure(DiagnosticReason.nativeWorkloadFailed);
    }
    return file.path;
  }

  /// Recovery may use the object's original typed owner/attachment index when
  /// its historical path alias no longer exists. Ambiguous candidates deny.
  Future<String?> recoverIndexedArchiveAttachment({
    required String peerId,
    required String messageId,
    int? expectedSize,
  }) => _locked((db) async {
    final rows = db.select(
      'SELECT id,size,digest FROM media_objects WHERE owner=? AND attachment=?',
      [peerId, messageId],
    );
    if (rows.isEmpty) return null;
    if (rows.length != 1 ||
        expectedSize != null && rows.single['size'] != expectedSize) {
      throw _ArchiveMediaFailure(DiagnosticReason.recoveryMediaUnavailable);
    }
    return _authenticateArchiveRow(rows.single);
  });

  /// Explicit recovery uses existing migrated provenance; no arbitrary file
  /// import, ownership mutation or selection from ambiguous historical paths.
  Future<String?> recoverLegacyMedia(String legacy) => _locked((db) async {
    final marker = legacy.lastIndexOf('/media/');
    final relative = legacy.startsWith(MediaPathCodec.prefix)
        ? legacy.substring(MediaPathCodec.prefix.length)
        : marker < 0
        ? null
        : legacy.substring(marker + 7);
    final matches = db.select(
      'SELECT DISTINCT o.id,o.size,o.digest FROM media_legacy_sources l '
      'JOIN media_objects o ON o.id=l.object_id '
      'WHERE l.source=? ${relative != null && relative.contains('/') ? 'OR substr(l.source,-?)=?' : ''}',
      [
        legacy,
        if (relative != null && relative.contains('/')) ...[
          '/media/$relative'.length,
          '/media/$relative',
        ],
      ],
    );
    if (matches.isEmpty) return null;
    if (matches.length != 1) {
      throw _ArchiveMediaFailure(DiagnosticReason.recoveryMediaUnavailable);
    }
    return _authenticateArchiveRow(matches.single);
  });
}
