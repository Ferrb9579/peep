import 'dart:convert';
import 'dart:typed_data';

import 'identity.dart';
import 'key_exchange.dart';
import 'key_vault.dart';
import 'own_copies.dart';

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

  /// Set for sessions this device started, which are the ones it may use.
  final Map<String, dynamic>? handshake;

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

/// What Android needs, besides the message key, to reply from a notification.
class ReplyKeys {
  const ReplyKeys({required this.handshake, required this.own});

  final Map<String, dynamic> handshake;
  final Uint8List own;
}

typedef KeyListener = void Function(DerivedKey key, {ReplyKeys? reply});

/// Encrypts one direct conversation.
///
/// Each device writes with a key it agreed on by itself, and attaches the
/// handshake to every message. So a conversation can start while the contact
/// is offline, and any of their devices can read any message.
class SecureSession {
  SecureSession({
    required this.vault,
    required this.contact,
    required this.identity,
    required this.peer,
    this.onKey,
  });

  static const _maxKeys = 16;

  final KeyVault vault;
  final String contact;
  final IdentityKeys identity;
  final PublicIdentity peer;

  /// Lets Android decrypt previews, and send replies with the current key.
  final KeyListener? onKey;

  late final _own = OwnCopies(identity, 'dm:$contact');

  final List<_SessionKey> _keys = [];
  _SessionKey? _current;
  Future<void>? _loading;
  Future<void> _tail = Future.value();

  /// With [withCopy], the user's other devices can read the message too.
  Future<Map<String, dynamic>> encrypt(
    Map<String, dynamic> payload, {
    bool withCopy = false,
  }) => _exclusive(() async {
    final session = _current ?? await _start();
    final envelope = {
      'kind': 'e2ee',
      'v': 2,
      'kid': session.id,
      ...await encryptJson(session.bytes, {...payload, 'from': vault.username}),
      'handshake': session.handshake,
    };
    return {
      ...envelope,
      if (withCopy) 'own': await _own.seal(envelope, messageKey: session.bytes),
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
        if (known == null) {
          _keys.add(session);
          await _save();
          onKey?.call(DerivedKey(id: session.id, bytes: session.bytes));
        }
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
    onKey?.call(key, reply: _replyKeys(session));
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

  ReplyKeys? _replyKeys(_SessionKey key) => identical(key, _current)
      ? ReplyKeys(handshake: key.handshake!, own: _own.key)
      : null;

  Future<void> _load() async {
    final json = await vault.readSessions(contact);
    // Keys agreed with a replaced identity must never be used again.
    if (json == null || json['self'] != identity.public.fingerprint) return;
    for (final entry in (json['keys'] as List).cast<Map<String, dynamic>>()) {
      final key = _SessionKey.fromJson(entry);
      if (key.peer != peer.fingerprint) continue;
      _keys.add(key);
      // Earlier versions could also settle on a key the contact started.
      if (key.id == json['current'] && key.handshake != null) _current = key;
      onKey?.call(
        DerivedKey(id: key.id, bytes: key.bytes),
        reply: _replyKeys(key),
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

/// Opens a message to [contact] that the user wrote on another device.
Future<Map<String, dynamic>> openOwnCopy(
  Map<String, dynamic> envelope, {
  required KeyVault vault,
  required String contact,
}) async {
  final copies = OwnCopies(await vault.identity(), 'dm:$contact');
  final key = await copies.verify(envelope);
  if (key == null) throw const CryptoFailure('A copy had no message key.');
  final payload = await decryptJson(key, envelope);
  if (payload['from'] != vault.username) {
    throw const CryptoFailure('A copy had the wrong sender.');
  }
  return payload;
}
