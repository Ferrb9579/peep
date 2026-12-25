import 'dart:typed_data';

import '../crypto/identity.dart' show secureRandomBytes;

/// Secrets people read and type: Crockford's base 32, which has no letters
/// that are easily confused, in groups of four.
abstract final class SecretCode {
  static const _alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

  /// Sixty bits; short enough to type, and only valid for minutes.
  static const linkLength = 12;

  /// 160 bits, which stay out of reach of guessing forever.
  static const recoveryLength = 32;

  static String generate(int length) => [
    for (final byte in secureRandomBytes(length)) _alphabet[byte % 32],
  ].join();

  static String format(String code) => [
    for (var i = 0; i < code.length; i += 4)
      code.substring(i, i + 4 > code.length ? code.length : i + 4),
  ].join(' ');

  /// Corrects what people commonly mistype. Returns null unless the result is
  /// a possible code of [length].
  static String? parse(String input, int length) {
    final code = input
        .toUpperCase()
        .replaceAll(RegExp(r'[\s\-]'), '')
        .replaceAll('O', '0')
        .replaceAll(RegExp('[IL]'), '1');
    return code.length == length &&
            code.split('').every((letter) => _alphabet.contains(letter))
        ? code
        : null;
  }

  static Uint8List bytes(String code) => Uint8List.fromList(code.codeUnits);
}
