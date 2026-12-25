import 'dart:convert';
import 'dart:typed_data';

import '../storage/encrypted_store.dart';
import 'identity.dart';

/// What this device believes about a contact's identity key.
class ContactTrust {
  const ContactTrust({
    required this.identity,
    this.verified = false,
    this.replacement,
  });

  /// The accepted key: the first one seen, or the last one approved.
  final PublicIdentity identity;

  /// Whether the user compared safety numbers for [identity].
  final bool verified;

  /// A different key the server now offers. Nothing is encrypted to it, and
  /// nothing from it is shown, until the user accepts it.
  final PublicIdentity? replacement;

  bool get changed => replacement != null;
}

/// Keystore-backed home of private keys, contact trust and session keys.
/// Records are scoped by account, so two accounts can share a device.
class KeyVault {
  KeyVault(this.username, {SecretStore? store})
    : _store = store ?? EncryptedStore.instance;

  final String username;
  final SecretStore _store;
  Future<IdentityKeys>? _identity;

  Future<IdentityKeys> identity() =>
      _identity ??= _loadIdentity().onError((Object error, StackTrace stack) {
        _identity = null; // Let the next caller retry.
        Error.throwWithStackTrace(error, stack);
      });

  Future<IdentityKeys> _loadIdentity() async {
    final key = 'peep:identity-v2:$username';
    final stored = await _store.read(key);
    if (stored != null && stored.isNotEmpty) return IdentityKeys.decode(stored);
    final created = await IdentityKeys.generate();
    await _store.write(key, created.encode());
    return created;
  }

  String _contactKey(String contact) => 'peep:contact:$username:$contact';

  Future<ContactTrust?> trust(String contact) async {
    final json = await _readJson(_contactKey(contact));
    final identity = PublicIdentity.tryDecode(json?['identity']);
    if (json == null || identity == null) return null;
    return ContactTrust(
      identity: identity,
      verified: json['verified'] == true,
      replacement: PublicIdentity.tryDecode(json['replacement']),
    );
  }

  /// Records the key the server currently serves for [contact]. The first one
  /// is trusted; a different one is only kept as a pending replacement.
  Future<ContactTrust> observe(String contact, PublicIdentity offered) async {
    final known = await trust(contact);
    final ContactTrust updated;
    if (known == null) {
      updated = ContactTrust(identity: offered);
    } else if (known.identity.fingerprint == offered.fingerprint) {
      if (!known.changed) return known;
      updated = ContactTrust(identity: offered, verified: known.verified);
    } else {
      updated = ContactTrust(
        identity: known.identity,
        verified: known.verified,
        replacement: offered,
      );
    }
    await _saveTrust(contact, updated);
    return updated;
  }

  Future<ContactTrust> acceptReplacement(String contact) async {
    final known = await trust(contact);
    if (known == null) throw StateError('This contact has no key yet.');
    final accepted = ContactTrust(
      identity: known.replacement ?? known.identity,
      verified: !known.changed && known.verified,
    );
    await _saveTrust(contact, accepted);
    return accepted;
  }

  Future<ContactTrust> setVerified(String contact, bool verified) async {
    final known = await trust(contact);
    if (known == null) throw StateError('This contact has no key yet.');
    final updated = ContactTrust(
      identity: known.identity,
      verified: verified,
      replacement: known.replacement,
    );
    await _saveTrust(contact, updated);
    return updated;
  }

  Future<void> _saveTrust(String contact, ContactTrust trust) => _store.write(
    _contactKey(contact),
    jsonEncode({
      'identity': trust.identity.encode(),
      'verified': trust.verified,
      'replacement': ?trust.replacement?.encode(),
    }),
  );

  Future<Map<String, dynamic>?> readSessions(String contact) =>
      _readJson('peep:sessions-v2:$username:$contact');

  Future<void> writeSessions(String contact, Map<String, dynamic> value) =>
      _store.write('peep:sessions-v2:$username:$contact', jsonEncode(value));

  Future<Uint8List?> groupKey(String groupId) async {
    final stored = await _store.read('peep:group-key-v2:$username:$groupId');
    return stored == null || stored.isEmpty ? null : base64Decode(stored);
  }

  Future<void> saveGroupKey(String groupId, Uint8List key) =>
      _store.write('peep:group-key-v2:$username:$groupId', base64Encode(key));

  Future<Map<String, dynamic>?> _readJson(String key) async {
    final stored = await _store.read(key);
    if (stored == null || stored.isEmpty) return null;
    try {
      final json = jsonDecode(stored);
      return json is Map<String, dynamic> ? json : null;
    } on FormatException {
      return null;
    }
  }
}
