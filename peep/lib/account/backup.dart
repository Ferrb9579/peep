import 'dart:convert';
import 'dart:typed_data';

import '../crypto/identity.dart';
import '../models/device_models.dart';
import '../services/peep_api.dart';
import 'archive.dart';
import 'codes.dart';

/// The key that opens a backup, which only the user has.
class RecoveryKey {
  RecoveryKey(this.code);

  factory RecoveryKey.generate() =>
      RecoveryKey(SecretCode.generate(SecretCode.recoveryLength));

  /// Returns null if [input] cannot be a recovery key.
  static RecoveryKey? tryParse(String input) =>
      switch (SecretCode.parse(input, SecretCode.recoveryLength)) {
        final String code => RecoveryKey(code),
        null => null,
      };

  final String code;

  /// Tells the server and other devices which key a backup needs, without
  /// saying anything about the key itself.
  late final String id = base64UrlEncode(
    hashFields('peep backup key id v1', [
      SecretCode.bytes(code),
    ]).sublist(0, 12),
  );

  late final Uint8List _key = hashFields('peep backup key v1', [
    SecretCode.bytes(code),
  ]);
}

abstract final class Backups {
  /// How old the backup may get before it is replaced.
  static const interval = Duration(days: 1);

  static Future<void> upload(
    RecoveryKey key, {
    required PeepApi api,
    required AccountArchive archive,
    required Set<String> groups,
    void Function(double progress)? onProgress,
  }) async {
    final contents = await archive.export(groups: groups);
    final upload = base64UrlEncode(secureRandomBytes(12));
    final parts = ArchiveCipher.partCount(contents);
    var part = 0;
    await for (final data in ArchiveCipher.seal(
      contents,
      key: key._key,
      id: key.id,
    )) {
      await api.uploadBackupPart(upload, part++, data);
      onProgress?.call(part / parts);
    }
    await api.commitBackup(upload, parts: parts, keyId: key.id);
  }

  static Future<Uint8List> download(
    RecoveryKey key, {
    required PeepApi api,
    required BackupInfo backup,
    void Function(double progress)? onProgress,
  }) {
    if (key.id != backup.keyId) {
      throw StateError(
        'This recovery key does not open your latest backup. Check it for '
        'typing mistakes.',
      );
    }
    return ArchiveCipher.open(
      (part) => api.fetchBackupPart(backup, part),
      key: key._key,
      id: key.id,
      parts: backup.parts,
      onProgress: onProgress,
    );
  }
}
