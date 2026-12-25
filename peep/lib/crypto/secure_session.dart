import 'dart:convert';
import 'dart:typed_data';

import 'identity.dart';
import 'key_exchange.dart';
import 'key_vault.dart';

/// Raised when a handshake was made with keys other than the trusted ones.
class IdentityMismatch extends CryptoFailure {
  const IdentityMismatch({required this.ownKeyIsStale})
    : super(
        ownKeyIsStale
            ? 'A message was encrypted for a key this device no longer has.'
            : "A message was signed with a key that isn't trusted yet.",
      );

  final bool ownKeyIsStale;
}

class _SessionKey {
  _SessionKey({
    required this.id,
    required this.bytes,
    required this.peer,
    this.handshake,
  });

  final String id;
  final Uint8List bytes;

  /// Fingerprint of the contact key this session was agreed with.
  final String peer;

  /// Attached to every message until the contact proves they have the key.
  Map<String, dynamic>? handshake;

  bool get confirmed => handshake == null;

  Map<String, dynamic> toJson() => {
    'id': id,
    'key': base64Encode(bytes),
    'peer': peer,
    'handshake': ?handshake,
  };

  static _SessionKey fromJson(Map<String, dynamic> json) => _SessionKey(
    id: json['id'] as String,
    bytes: base64Decode(json['key'] as String),
    peer: json['peer'] as String,
    handshake: json['handshake'] as Map<String, dynamic>?,
  );
}

/// Encrypts one direct conversation.
///
/// The first message carries the handshake, so a conversation can start while
/// the contact is offline. If both people start at once, each keeps both keys
/// and they converge on the one with the lower identifier.
class SecureSession {
  SecureSession({
    required this.vault,
    required this.contact,
    required this.identity,
    required this.peer,
    this.onKey,
  });

  static const _maxKeys = 8;

  final KeyVault vault;
  final String contact;
  final IdentityKeys identity;
  final PublicIdentity peer;

  /// Lets Android decrypt previews ([confirmed] keys may also send replies).
  final void Function(DerivedKey key, {required bool confirmed})? onKey;

  final List<_SessionKey> _keys = [];
  _SessionKey? _current;
  Future<void>? _loading;
  Future<void> _tail = Future.value();

  Future<Map<String, dynamic>> encrypt(Map<String, dynamic> payload) =>
      _exclusive(() async {
        final session = _current ?? await _start();
        return {
          'kind': 'e2ee',
          'v': 2,
          'kid': session.id,
          ...await encryptJson(session.bytes, {
            ...payload,
            'from': vault.username,
          }),
          'handshake': ?session.handshake,
        };
      });

  Future<Map<String, dynamic>> decrypt(Map<String, dynamic> envelope) =>
      _exclusive(() async {
        final id = envelope['kid'];
        final handshake = envelope['handshake'];
        if (envelope['v'] != 2 || id is! String) {
          throw const CryptoFailure('The message format is not supported.');
        }
        final known = _keys.where((key) => key.id == id).firstOrNull;
        final _SessionKey session;
        if (known != null) {
          session = known;
        } else if (handshake is Map<String, dynamic>) {
          session = await _accept(id, handshake);
        } else {
          throw const CryptoFailure(
            'A message used a session this device does not have.',
          );
        }
        final payload = await decryptJson(session.bytes, envelope);
        // Both directions share a key. Without this check the server could
        // reflect our own messages back to us as if the contact wrote them.
        if (payload['from'] != contact) {
          throw const CryptoFailure('A message had the wrong sender.');
        }
        await _received(session, isNew: known == null);
        return payload;
      });

  Future<T> _exclusive<T>(Future<T> Function() action) {
    final result = _tail.then((_) async {
      await (_loading ??= _load());
      return action();
    });
    _tail = result.then((_) {}, onError: (_) {});
    return result;
  }

  String _context(String from, String to) => 'dm:$from>$to';

  Future<_SessionKey> _start() async {
    final (key, handshake) = await KeyExchange.initiate(
      self: identity,
      peer: peer,
      context: _context(vault.username, contact),
    );
    final session = _SessionKey(
      id: key.id,
      bytes: key.bytes,
      peer: peer.fingerprint,
      handshake: handshake,
    );
    _keys.add(session);
    _current = session;
    await _save();
    onKey?.call(key, confirmed: false);
    return session;
  }

  Future<_SessionKey> _accept(String id, Map<String, dynamic> handshake) async {
    if (handshake['to'] != identity.public.fingerprint) {
      throw const IdentityMismatch(ownKeyIsStale: true);
    }
    if (handshake['from'] != peer.fingerprint) {
      throw const IdentityMismatch(ownKeyIsStale: false);
    }
    final key = await KeyExchange.accept(
      self: identity,
      peer: peer,
      context: _context(contact, vault.username),
      handshake: handshake,
    );
    if (key.id != id) throw const CryptoFailure('The handshake was forged.');
    return _SessionKey(id: id, bytes: key.bytes, peer: peer.fingerprint);
  }

  Future<void> _received(_SessionKey session, {required bool isNew}) async {
    final current = _current;
    if (isNew) {
      _keys.add(session);
      if (current == null ||
          current.confirmed ||
          session.id.compareTo(current.id) < 0) {
        _current = session;
      }
    } else if (session.confirmed) {
      return;
    }
    // Hearing back under our own key proves the contact completed it.
    session.handshake = null;
    await _save();
    onKey?.call(
      DerivedKey(id: session.id, bytes: session.bytes),
      confirmed: identical(session, _current),
    );
  }

  Future<void> _load() async {
    final json = await vault.readSessions(contact);
    // Keys agreed with a replaced identity must never be used again.
    if (json == null || json['self'] != identity.public.fingerprint) return;
    for (final entry in (json['keys'] as List).cast<Map<String, dynamic>>()) {
      final key = _SessionKey.fromJson(entry);
      if (key.peer != peer.fingerprint) continue;
      _keys.add(key);
      if (key.id == json['current']) _current = key;
      onKey?.call(
        DerivedKey(id: key.id, bytes: key.bytes),
        confirmed: identical(key, _current) && key.confirmed,
      );
    }
  }

  Future<void> _save() {
    while (_keys.length > _maxKeys) {
      _keys.remove(_keys.firstWhere((key) => !identical(key, _current)));
    }
    return vault.writeSessions(contact, {
      'self': identity.public.fingerprint,
      'current': _current?.id,
      'keys': [for (final key in _keys) key.toJson()],
    });
  }
}
