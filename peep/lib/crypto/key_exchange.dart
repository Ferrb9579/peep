import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';
import 'package:pqcrypto/pqcrypto.dart' show PqcKem;

import 'identity.dart';

/// Raised when a payload is malformed, forged or sealed for another key.
class CryptoFailure implements Exception {
  const CryptoFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

/// A 256-bit AES key and the public name both sides derive for it.
class DerivedKey {
  const DerivedKey({required this.id, required this.bytes});
  final String id;
  final Uint8List bytes;
}

/// One-message hybrid key agreement, in the style of PQXDH.
///
/// The key mixes three secrets, so an attacker must defeat all that apply:
///  * an ephemeral X25519 exchange with the recipient's identity,
///  * a static X25519 exchange that only the two identities can compute, which
///    authenticates the sender,
///  * an ML-KEM-768 encapsulation, which protects recorded traffic from a
///    future quantum computer.
///
/// The transcript binds the key to both identities, the direction and the
/// conversation. The recipient does not need to be online.
abstract final class KeyExchange {
  static final _x25519 = DartX25519();

  static Future<(DerivedKey, Map<String, dynamic>)> initiate({
    required IdentityKeys self,
    required PublicIdentity peer,
    required String context,
  }) async {
    final ephemeral = await _x25519.newKeyPairFromSeed(secureRandomBytes(32));
    final ephemeralPublic = Uint8List.fromList(
      (await ephemeral.extractPublicKey()).bytes,
    );
    final (ciphertext, quantumSecret) = PqcKem.kyber768.encapsulate(peer.mlKem);
    final key = await _derive(
      ephemeralSecret: await _agree(ephemeral, peer.x25519),
      staticSecret: await _agree(self.x25519KeyPair, peer.x25519),
      quantumSecret: quantumSecret,
      initiator: self.public,
      responder: peer,
      ephemeral: ephemeralPublic,
      ciphertext: ciphertext,
      context: context,
    );
    return (
      key,
      {
        'from': self.public.fingerprint,
        'to': peer.fingerprint,
        'ephemeral': base64Encode(ephemeralPublic),
        'ciphertext': base64Encode(ciphertext),
      },
    );
  }

  static Future<DerivedKey> accept({
    required IdentityKeys self,
    required PublicIdentity peer,
    required String context,
    required Map<String, dynamic> handshake,
  }) async {
    if (handshake['from'] != peer.fingerprint ||
        handshake['to'] != self.public.fingerprint) {
      throw const CryptoFailure('The handshake was made for a different key.');
    }
    try {
      final ephemeral = base64Decode(handshake['ephemeral'] as String);
      final ciphertext = base64Decode(handshake['ciphertext'] as String);
      return await _derive(
        ephemeralSecret: await _agree(self.x25519KeyPair, ephemeral),
        staticSecret: await _agree(self.x25519KeyPair, peer.x25519),
        quantumSecret: PqcKem.kyber768.decapsulate(
          self.mlKemSecretKey,
          ciphertext,
        ),
        initiator: peer,
        responder: self.public,
        ephemeral: ephemeral,
        ciphertext: ciphertext,
        context: context,
      );
    } on CryptoFailure {
      rethrow;
    } catch (_) {
      throw const CryptoFailure('The handshake was malformed.');
    }
  }

  static Future<List<int>> _agree(
    SimpleKeyPair keyPair,
    List<int> publicKey,
  ) async {
    final shared = await _x25519.sharedSecretKey(
      keyPair: keyPair,
      remotePublicKey: SimplePublicKey(publicKey, type: KeyPairType.x25519),
    );
    final bytes = await shared.extractBytes();
    // Low-order public keys force an all-zero secret an attacker would know.
    if (bytes.every((byte) => byte == 0)) {
      throw const CryptoFailure('The handshake used an unsafe key.');
    }
    return bytes;
  }

  static Future<DerivedKey> _derive({
    required List<int> ephemeralSecret,
    required List<int> staticSecret,
    required List<int> quantumSecret,
    required PublicIdentity initiator,
    required PublicIdentity responder,
    required List<int> ephemeral,
    required List<int> ciphertext,
    required String context,
  }) async {
    final transcript = hashFields('peep pqxdh v1', [
      utf8.encode(context),
      initiator.x25519,
      initiator.mlKem,
      responder.x25519,
      responder.mlKem,
      ephemeral,
      ciphertext,
    ]);
    final output = await DartHkdf(hmac: DartHmac.sha256(), outputLength: 44)
        .deriveKey(
          secretKey: SecretKeyData([
            ...ephemeralSecret,
            ...staticSecret,
            ...quantumSecret,
          ]),
          nonce: transcript,
          info: utf8.encode('peep message key v1'),
        );
    final bytes = Uint8List.fromList(await output.extractBytes());
    return DerivedKey(
      bytes: bytes.sublist(0, 32),
      id: base64UrlEncode(bytes.sublist(32)),
    );
  }
}

/// Encrypts JSON with AES-256-GCM into the envelope fields used everywhere.
Future<Map<String, String>> encryptJson(
  Uint8List key,
  Map<String, dynamic> payload,
) async {
  final iv = secureRandomBytes(12);
  final box = await AesGcm.with256bits().encrypt(
    utf8.encode(jsonEncode(payload)),
    secretKey: SecretKey(key),
    nonce: iv,
  );
  return {
    'iv': base64Encode(iv),
    'ciphertext': base64Encode(box.concatenation(nonce: false)),
  };
}

Future<Map<String, dynamic>> decryptJson(
  Uint8List key,
  Map<String, dynamic> envelope,
) async {
  try {
    final sealed = base64Decode(envelope['ciphertext'] as String);
    final plaintext = await AesGcm.with256bits().decrypt(
      SecretBox(
        sealed.sublist(0, sealed.length - 16),
        nonce: base64Decode(envelope['iv'] as String),
        mac: Mac(sealed.sublist(sealed.length - 16)),
      ),
      secretKey: SecretKey(key),
    );
    return jsonDecode(utf8.decode(plaintext)) as Map<String, dynamic>;
  } catch (_) {
    throw const CryptoFailure('The payload could not be decrypted.');
  }
}
