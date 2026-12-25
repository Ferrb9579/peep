import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/dart.dart';
import 'package:cryptography/cryptography.dart';
import 'package:pqcrypto/pqcrypto.dart' show PqcKem;

const int _x25519KeyBytes = 32;
const int _mlKemPublicKeyBytes = 1184;
const int _mlKemSeedBytes = 64;

final _x25519 = DartX25519();

Uint8List secureRandomBytes(int length) {
  final random = Random.secure();
  return Uint8List.fromList(
    List<int>.generate(length, (_) => random.nextInt(256)),
  );
}

/// Hashes [fields] with length prefixes, so no two lists share an encoding.
Uint8List hashFields(String label, List<List<int>> fields) {
  final bytes = BytesBuilder(copy: false);
  for (final field in [utf8.encode(label), ...fields]) {
    bytes
      ..add((ByteData(4)..setUint32(0, field.length)).buffer.asUint8List())
      ..add(field);
  }
  return Uint8List.fromList(hash.sha256.convert(bytes.takeBytes()).bytes);
}

/// The hybrid public key an account publishes: X25519 for today's attackers,
/// ML-KEM-768 (FIPS 203) for future quantum ones.
class PublicIdentity {
  PublicIdentity({required this.x25519, required this.mlKem}) {
    if (x25519.length != _x25519KeyBytes ||
        mlKem.length != _mlKemPublicKeyBytes) {
      throw const FormatException('Identity key has an unexpected size.');
    }
  }

  final Uint8List x25519;
  final Uint8List mlKem;

  /// Identifies this exact key pair in handshakes and trust records.
  late final String fingerprint = base64Encode(
    hashFields('peep identity v2', [x25519, mlKem]),
  );

  String encode() => jsonEncode({
    'v': 2,
    'x25519': base64Encode(x25519),
    'mlKem768': base64Encode(mlKem),
  });

  /// Returns null for missing, malformed and pre-post-quantum keys.
  static PublicIdentity? tryDecode(Object? encoded) {
    if (encoded is! String) return null;
    try {
      final json = jsonDecode(encoded);
      if (json is! Map<String, dynamic> || json['v'] != 2) return null;
      return PublicIdentity(
        x25519: base64Decode(json['x25519'] as String),
        mlKem: base64Decode(json['mlKem768'] as String),
      );
    } catch (_) {
      return null;
    }
  }
}

/// The account's long-term keys, stored as the seeds they expand from. All of
/// its devices share them.
class IdentityKeys {
  IdentityKeys._({
    required this.public,
    required this.x25519KeyPair,
    required this.mlKemSecretKey,
    required this._x25519Seed,
    required this._mlKemSeed,
  });

  final PublicIdentity public;
  final SimpleKeyPair x25519KeyPair;
  final Uint8List mlKemSecretKey;
  final Uint8List _x25519Seed;
  final Uint8List _mlKemSeed;

  static Future<IdentityKeys> generate() => _fromSeeds(
    secureRandomBytes(_x25519KeyBytes),
    secureRandomBytes(_mlKemSeedBytes),
  );

  static Future<IdentityKeys> decode(String encoded) {
    final json = jsonDecode(encoded) as Map<String, dynamic>;
    return _fromSeeds(
      base64Decode(json['x25519'] as String),
      base64Decode(json['mlKem768'] as String),
    );
  }

  String encode() => jsonEncode({
    'x25519': base64Encode(_x25519Seed),
    'mlKem768': base64Encode(_mlKemSeed),
  });

  /// A symmetric key that only this account's devices can derive.
  Uint8List ownKey(String purpose) => hashFields('peep own key v1', [
    _x25519Seed,
    _mlKemSeed,
    utf8.encode(purpose),
  ]);

  static Future<IdentityKeys> _fromSeeds(
    Uint8List x25519Seed,
    Uint8List mlKemSeed,
  ) async {
    final keyPair = await _x25519.newKeyPairFromSeed(x25519Seed);
    final publicKey = await keyPair.extractPublicKey();
    final (mlKemPublic, mlKemSecret) = PqcKem.kyber768.generateKeyPair(
      mlKemSeed,
    );
    return IdentityKeys._(
      public: PublicIdentity(
        x25519: Uint8List.fromList(publicKey.bytes),
        mlKem: mlKemPublic,
      ),
      x25519KeyPair: keyPair,
      mlKemSecretKey: mlKemSecret,
      x25519Seed: x25519Seed,
      mlKemSeed: mlKemSeed,
    );
  }
}

/// Sixty digits both people can compare out loud. They match only when each
/// device holds the other's genuine key.
String safetyNumber({
  required String firstUsername,
  required PublicIdentity first,
  required String secondUsername,
  required PublicIdentity second,
}) {
  String half(String username, PublicIdentity identity) {
    final digest = hashFields('peep safety number v1', [
      utf8.encode(username.toLowerCase()),
      identity.x25519,
      identity.mlKem,
    ]);
    return [
      for (var group = 0; group < 6; group++)
        (digest
                .skip(group * 5)
                .take(5)
                .fold<int>(
                  0,
                  // Reduce as we go: 40-bit shifts are unsafe on the web.
                  (value, byte) => (value * 256 + byte) % 100000,
                ))
            .toString()
            .padLeft(5, '0'),
    ].join(' ');
  }

  final halves = [half(firstUsername, first), half(secondUsername, second)]
    ..sort();
  return halves.join(' ');
}
