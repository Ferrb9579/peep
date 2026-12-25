import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../app/app_preferences.dart';
import '../crypto/identity.dart';
import '../crypto/key_exchange.dart' show CryptoFailure;
import '../crypto/key_vault.dart';
import '../storage/message_history.dart';

/// Everything that makes up an account on a device: its identity, what it
/// knows about contacts and groups, preferences and message history. Used for
/// backups and to set up another device.
class AccountArchive {
  const AccountArchive({
    required this.vault,
    required this.history,
    required this.preferences,
  });

  /// Files beyond this many characters are left out, oldest first.
  static const maxFileChars = 40 * 1024 * 1024;

  final KeyVault vault;
  final MessageHistory history;
  final AppPreferences preferences;

  String get _username => vault.username;

  /// [groups] are the ids of the groups the account is in now.
  Future<Uint8List> export({required Set<String> groups}) async {
    final conversations = await history.export(_username, groups: groups);
    _dropOldFiles(conversations);
    final archive = {
      'v': 1,
      'username': _username,
      'identity': (await vault.identity()).encode(),
      'records': {
        for (final MapEntry(:key, :value)
            in (await vault.exportRecords()).entries)
          if (!key.startsWith('peep:group-keys') ||
              groups.contains(key.split(':').last))
            key: value,
      },
      'preferences': await preferences.export(_username),
      'conversations': conversations,
    };
    return utf8.encode(jsonEncode(archive));
  }

  static void _dropOldFiles(
    Map<String, List<Map<String, dynamic>>> conversations,
  ) {
    final files = [
      for (final messages in conversations.values)
        for (final message in messages)
          if (message['attachment'] case final Map<String, dynamic> file)
            (message, file),
    ]..sort((a, b) => '${b.$1['sentAt']}'.compareTo('${a.$1['sentAt']}'));
    var room = maxFileChars;
    for (final (message, file) in files) {
      room -= '${file['dataUrl']}'.length;
      if (room < 0) message['attachment'] = {...file, 'dataUrl': ''};
    }
  }

  static Map<String, dynamic> _decode(Uint8List bytes) {
    final json = jsonDecode(utf8.decode(bytes));
    if (json is! Map<String, dynamic> || json['v'] != 1) {
      throw StateError('This copy was made by a newer version of Peep.');
    }
    return json;
  }

  /// The identity inside, which has to be checked before importing the rest.
  static Future<IdentityKeys> identityIn(Uint8List bytes) =>
      IdentityKeys.decode(_decode(bytes)['identity'] as String);

  /// Adds the contents to what is on this device, and adopts the identity.
  /// A [current] archive wins where the two disagree; a backup may be old.
  Future<void> import(Uint8List bytes, {required bool current}) async {
    final json = _decode(bytes);
    if (json['username'] != _username) {
      throw StateError('This copy belongs to another account.');
    }
    await vault.importRecords(
      (json['records'] as Map<String, dynamic>).cast<String, String>(),
      current: current,
    );
    await preferences.import(
      _username,
      json['preferences'] as Map<String, dynamic>,
      replace: current,
    );
    final conversations = json['conversations'] as Map<String, dynamic>;
    for (final MapEntry(:key, :value) in conversations.entries) {
      await history.merge(
        key,
        (value as List).cast<Map<String, dynamic>>(),
        preferImported: current,
      );
    }
    // Last, so that an interrupted import can simply be repeated.
    await vault.adoptIdentity(
      await IdentityKeys.decode(json['identity'] as String),
    );
  }
}

/// Encrypts an archive in parts that fit into one request each.
abstract final class ArchiveCipher {
  static const partBytes = 256 * 1024;

  static final _cipher = AesGcm.with256bits();

  static int partCount(Uint8List archive) =>
      max(1, (archive.length / partBytes).ceil());

  /// Binds a part to its archive and place, so that the server cannot mix,
  /// reorder or leave out any.
  static List<int> _place(String id, int part, int parts) =>
      utf8.encode('peep archive v1|$id|$part|$parts');

  static Stream<String> seal(
    Uint8List archive, {
    required Uint8List key,
    required String id,
  }) async* {
    final parts = partCount(archive);
    for (var part = 0; part < parts; part++) {
      final start = part * partBytes;
      final box = await _cipher.encrypt(
        Uint8List.sublistView(
          archive,
          start,
          min(start + partBytes, archive.length),
        ),
        secretKey: SecretKey(key),
        nonce: secureRandomBytes(12),
        aad: _place(id, part, parts),
      );
      yield base64Encode(box.concatenation());
    }
  }

  static Future<Uint8List> open(
    Future<String> Function(int part) fetch, {
    required Uint8List key,
    required String id,
    required int parts,
    void Function(double progress)? onProgress,
  }) async {
    final archive = BytesBuilder(copy: false);
    for (var part = 0; part < parts; part++) {
      final sealed = await fetch(part);
      try {
        archive.add(
          await _cipher.decrypt(
            SecretBox.fromConcatenation(
              base64Decode(sealed),
              nonceLength: 12,
              macLength: 16,
            ),
            secretKey: SecretKey(key),
            aad: _place(id, part, parts),
          ),
        );
      } catch (_) {
        throw const CryptoFailure('The copy is damaged and cannot be read.');
      }
      onProgress?.call((part + 1) / parts);
    }
    return archive.takeBytes();
  }
}
