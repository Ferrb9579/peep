import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';

import '../crypto/identity.dart' show secureRandomBytes;
import '../storage/encrypted_store.dart';

/// Asks for a PIN before showing anything. It keeps people who pick up an
/// unlocked device out of Peep; the stored data is protected by the device.
class AppLock extends ChangeNotifier {
  AppLock({SecretStore? store, this.iterations = 100000})
    : _store = store ?? EncryptedStore.instance;

  static const _key = 'peep:app-lock';
  static const lockAfter = Duration(minutes: 1);
  static final validPin = RegExp(r'^\d{4,12}$');

  final SecretStore _store;
  final int iterations;

  Map<String, dynamic>? _record;
  bool _locked = false;
  int _failures = 0;
  DateTime? _retryAt;
  DateTime? _hiddenSince;

  bool get enabled => _record != null;
  bool get locked => _locked;

  Future<void> load() async {
    try {
      final stored = await _store.read(_key);
      if (stored == null || stored.isEmpty) return;
      _record = jsonDecode(stored) as Map<String, dynamic>;
      _locked = true;
      notifyListeners();
    } on FormatException {
      await _store.delete(_key);
    }
  }

  Future<void> enable(String pin) async {
    if (!validPin.hasMatch(pin)) throw StateError('Use 4 to 12 digits.');
    final salt = secureRandomBytes(16);
    final record = {
      'salt': base64Encode(salt),
      'iterations': iterations,
      'hash': base64Encode(await _hash(pin, salt, iterations)),
    };
    await _store.write(_key, jsonEncode(record));
    _record = record;
    notifyListeners();
  }

  /// Returns a problem to show, or null once the PIN was correct.
  Future<String?> _check(String pin) async {
    final record = _record!;
    final wait = _retryAt?.difference(DateTime.now()) ?? Duration.zero;
    if (wait > Duration.zero) {
      return 'Too many attempts. Try again in ${wait.inSeconds + 1} seconds.';
    }
    final hash = await _hash(
      pin,
      base64Decode(record['salt'] as String),
      record['iterations'] as int,
    );
    if (listEquals(hash, base64Decode(record['hash'] as String))) {
      _failures = 0;
      return null;
    }
    _failures++;
    if (_failures >= 5) {
      _retryAt = DateTime.now().add(const Duration(seconds: 30));
    }
    return 'That PIN is not right.';
  }

  Future<String?> unlock(String pin) async {
    final problem = await _check(pin);
    if (problem == null) {
      _locked = false;
      notifyListeners();
    }
    return problem;
  }

  Future<String?> disable(String pin) async {
    final problem = await _check(pin);
    if (problem == null) await reset();
    return problem;
  }

  /// Removes the lock without a PIN, for someone who signs out instead.
  Future<void> reset() async {
    await _store.delete(_key);
    _record = null;
    _locked = false;
    notifyListeners();
  }

  /// Locks after Peep was out of sight for a while.
  void setForeground(bool foreground) {
    if (!foreground) {
      _hiddenSince ??= DateTime.now();
      return;
    }
    final since = _hiddenSince;
    _hiddenSince = null;
    if (enabled &&
        since != null &&
        DateTime.now().difference(since) >= lockAfter) {
      _locked = true;
      notifyListeners();
    }
  }

  static Future<List<int>> _hash(
    String pin,
    List<int> salt,
    int iterations,
  ) async => (await Pbkdf2.hmacSha256(
    iterations: iterations,
    bits: 256,
  ).deriveKeyFromPassword(password: pin, nonce: salt)).extractBytes();
}
