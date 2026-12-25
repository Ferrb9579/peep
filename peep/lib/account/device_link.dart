import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../crypto/identity.dart';
import '../crypto/key_exchange.dart';
import '../models/device_models.dart';
import '../services/peep_api.dart';
import 'archive.dart';
import 'codes.dart';

/// Moves an account to a new device without trusting the server.
///
/// The new device shows a code and publishes a one-time key, authenticated
/// with the code. The user types the code on a device they already use, which
/// thereby knows the key is genuine, and seals the account for it. The code
/// goes into that key too, so only a device that was told the code can answer.
abstract final class DeviceLink {
  static const validFor = Duration(minutes: 10);

  static String _context(String username) => 'link:$username';

  /// Slow on purpose: the server sees a value it could test guesses against.
  static Future<Uint8List> _stretch(
    String code, {
    required String username,
    required PublicIdentity key,
  }) async {
    final secret = await Pbkdf2.hmacSha256(iterations: 100000, bits: 256)
        .deriveKey(
          secretKey: SecretKey(SecretCode.bytes(code)),
          nonce: hashFields('peep link salt v1', [
            utf8.encode(username),
            key.x25519,
            key.mlKem,
          ]),
        );
    return Uint8List.fromList(await secret.extractBytes());
  }

  static String _proof(Uint8List secret) =>
      base64Encode(hashFields('peep link request v1', [secret]));

  static Uint8List _answerKey(DerivedKey key, Uint8List secret) =>
      hashFields('peep link answer v1', [key.bytes, secret]);

  /// Finds the waiting device that shows [code] and hands it the account.
  /// Returns null if none does.
  static Future<LinkedDevice?> answer(
    String code, {
    required PeepApi api,
    required AccountArchive archive,
    required Set<String> groups,
    void Function(double progress)? onProgress,
  }) async {
    final username = archive.vault.username;
    for (final (device, request) in await api.pendingLinks()) {
      final (key, proof) = _parseRequest(request);
      if (key == null) continue;
      final secret = await _stretch(code, username: username, key: key);
      if (_proof(secret) != proof) continue;

      // From here on the server also keeps new messages for the new device,
      // so it misses nothing that is not in the archive.
      await api.acceptLink(device.id);
      final contents = await archive.export(groups: groups);
      final archiveKey = secureRandomBytes(32);
      final id = base64UrlEncode(secureRandomBytes(12));
      final parts = ArchiveCipher.partCount(contents);
      var part = 0;
      await for (final data in ArchiveCipher.seal(
        contents,
        key: archiveKey,
        id: id,
      )) {
        await api.uploadLinkPart(device.id, part++, data);
        onProgress?.call(part / parts);
      }
      final identity = await archive.vault.identity();
      final (sealingKey, handshake) = await KeyExchange.initiate(
        self: identity,
        peer: key,
        context: _context(username),
      );
      await api.answerLink(
        device.id,
        jsonEncode({
          'v': 1,
          'identity': identity.public.encode(),
          'handshake': handshake,
          ...await encryptJson(_answerKey(sealingKey, secret), {
            'key': base64Encode(archiveKey),
            'id': id,
            'parts': parts,
          }),
        }),
      );
      return device;
    }
    return null;
  }

  static (PublicIdentity?, Object?) _parseRequest(String request) {
    try {
      final json = jsonDecode(request) as Map<String, dynamic>;
      return (PublicIdentity.tryDecode(json['key']), json['proof']);
    } catch (_) {
      return (null, null);
    }
  }
}

/// The new device's side: shows [code] until another device answers.
class LinkRequest {
  LinkRequest._(this._api, this.code, this._key, this._secret)
    : expiresAt = DateTime.now().add(DeviceLink.validFor);

  static Future<LinkRequest> start(PeepApi api, String username) async {
    final code = SecretCode.generate(SecretCode.linkLength);
    final key = await IdentityKeys.generate();
    final secret = await DeviceLink._stretch(
      code,
      username: username,
      key: key.public,
    );
    await api.requestLink(
      jsonEncode({
        'v': 1,
        'key': key.public.encode(),
        'proof': DeviceLink._proof(secret),
      }),
    );
    return LinkRequest._(api, code, key, secret);
  }

  final PeepApi _api;
  final String code;
  final DateTime expiresAt;
  final IdentityKeys _key;
  final Uint8List _secret;
  bool _cancelled = false;

  void cancel() => _cancelled = true;

  /// Waits for the account's contents. Returns null once cancelled.
  Future<Uint8List?> receive(
    String username, {
    Duration interval = const Duration(seconds: 2),
    void Function(double progress)? onProgress,
  }) async {
    while (true) {
      await Future<void>.delayed(interval);
      if (_cancelled) return null;
      final String? answer;
      try {
        answer = await _api.linkAnswer();
      } on ApiException catch (error) {
        // Keep the code through a lost connection.
        if (error.statusCode == null) continue;
        rethrow;
      }
      if (_cancelled) return null;
      if (answer == null) continue;
      final json = jsonDecode(answer) as Map<String, dynamic>;
      final sender = PublicIdentity.tryDecode(json['identity']);
      final handshake = json['handshake'];
      if (sender == null || handshake is! Map<String, dynamic>) {
        throw const CryptoFailure('The other device sent an invalid answer.');
      }
      final key = await KeyExchange.accept(
        self: _key,
        peer: sender,
        context: DeviceLink._context(username),
        handshake: handshake,
      );
      final opened = await decryptJson(
        DeviceLink._answerKey(key, _secret),
        json,
      );
      final contents = await ArchiveCipher.open(
        _api.fetchLinkPart,
        key: base64Decode(opened['key'] as String),
        id: opened['id'] as String,
        parts: opened['parts'] as int,
        onProgress: onProgress,
      );
      final identity = await AccountArchive.identityIn(contents);
      if (identity.public.fingerprint != sender.fingerprint) {
        throw const CryptoFailure('The other device sent different keys.');
      }
      return _cancelled ? null : contents;
    }
  }
}
