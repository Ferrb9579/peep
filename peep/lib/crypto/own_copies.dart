import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;

import 'identity.dart';
import 'key_exchange.dart';

/// Lets the user's other devices read, and trust, what this one sends.
///
/// Every device of an account holds the same identity, so a key derived from
/// it is known to all of them and to nobody else. It seals the message key,
/// and a digest of the message: the contact knows the message key too, and
/// could otherwise write messages that seem to come from the user.
class OwnCopies {
  OwnCopies(IdentityKeys identity, this.conversation)
    : key = identity.ownKey('copies:$conversation');

  final String conversation;
  final Uint8List key;

  static List<int> _digest(Map<String, dynamic> envelope) => sha256
      .convert(
        utf8.encode(
          '${envelope['kid']}.${envelope['iv']}.${envelope['ciphertext']}',
        ),
      )
      .bytes;

  /// Returns the `own` field to add to [envelope]. Group members already have
  /// the message key, so there it is left out.
  Future<Map<String, String>> seal(
    Map<String, dynamic> envelope, {
    Uint8List? messageKey,
  }) => encryptJson(key, {
    'digest': base64Encode(_digest(envelope)),
    if (messageKey != null) 'key': base64Encode(messageKey),
  });

  /// Checks that one of the user's devices wrote [envelope]. Returns the
  /// message key if it was included.
  Future<Uint8List?> verify(Map<String, dynamic> envelope) async {
    final own = envelope['own'];
    if (own is! Map<String, dynamic>) {
      throw const CryptoFailure('A copy of a sent message was not signed.');
    }
    final opened = await decryptJson(key, own);
    if (opened['digest'] != base64Encode(_digest(envelope))) {
      throw const CryptoFailure('A copy of a sent message was forged.');
    }
    final messageKey = opened['key'];
    return messageKey is String ? base64Decode(messageKey) : null;
  }
}
