import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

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

/// A group's message keys. The key is replaced when someone leaves; earlier
/// ones still open messages that were on their way at the time.
class GroupKeyRing {
  GroupKeyRing({
    required this.epoch,
    required this.keys,
    this.members = const {},
  });

  factory GroupKeyRing.fromJson(Map<String, dynamic> json) => GroupKeyRing(
    epoch: json['epoch'] as int,
    keys: [for (final key in json['keys'] as List) base64Decode(key as String)],
    members: {...(json['members'] as List).whereType<String>()},
  );

  static const _kept = 8;

  /// How often the key was replaced.
  final int epoch;

  /// Newest first.
  final List<Uint8List> keys;

  /// Who has the newest key, as far as the owner's device knows.
  final Set<String> members;

  Uint8List get current => keys.first;
  String get currentId => idOf(current);

  static String idOf(Uint8List key) =>
      base64UrlEncode(sha256.convert(key).bytes.sublist(0, 9));

  GroupKeyRing replacedBy(
    Uint8List key, {
    required int epoch,
    Set<String> members = const {},
  }) => GroupKeyRing(
    epoch: epoch,
    keys: [key, ...keys.take(_kept - 1)],
    members: members,
  );

  GroupKeyRing withMembers(Set<String> members) =>
      GroupKeyRing(epoch: epoch, keys: keys, members: members);

  Map<String, dynamic> toJson() => {
    'epoch': epoch,
    'keys': keys.map(base64Encode).toList(),
    'members': members.toList(),
  };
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

  String get _identityKey => 'peep:identity-v2:$username';

  Future<IdentityKeys> _loadIdentity() async {
    final stored = await storedIdentity();
    if (stored != null) return stored;
    final created = await IdentityKeys.generate();
    await _store.write(_identityKey, created.encode());
    return created;
  }

  /// The identity on this device, without creating one.
  Future<IdentityKeys?> storedIdentity() async {
    final stored = await _store.read(_identityKey);
    return stored == null || stored.isEmpty
        ? null
        : IdentityKeys.decode(stored);
  }

  /// Uses the identity of the account's other devices from now on.
  Future<void> adoptIdentity(IdentityKeys identity) async {
    await _store.write(_identityKey, identity.encode());
    _identity = Future.value(identity);
  }

  /// Gives up the account's keys for new ones.
  Future<void> replaceIdentity() async =>
      adoptIdentity(await IdentityKeys.generate());

  static const _contactPrefix = 'peep:contact:';
  static const _groupKeysPrefix = 'peep:group-keys-v3:';

  /// What this account knows about contacts and groups, for its other devices.
  Future<Map<String, String>> exportRecords() async => {
    for (final MapEntry(:key, :value) in (await _store.readAll()).entries)
      if (value.isNotEmpty)
        for (final prefix in const [_contactPrefix, _groupKeysPrefix])
          if (key.startsWith('$prefix$username:'))
            key.replaceFirst('$prefix$username:', prefix): value,
  };

  /// Adds records from [exportRecords] elsewhere. What this device already
  /// knows about a contact is kept, unless the copy is [current].
  Future<void> importRecords(
    Map<String, String> records, {
    required bool current,
  }) async {
    for (final MapEntry(:key, :value) in records.entries) {
      if (key.startsWith(_contactPrefix)) {
        final contact = key.substring(_contactPrefix.length);
        if (current || await trust(contact) == null) {
          await _store.write(_contactKey(contact), value);
        }
      } else if (key.startsWith(_groupKeysPrefix)) {
        final group = key.substring(_groupKeysPrefix.length);
        final ring = GroupKeyRing.fromJson(
          jsonDecode(value) as Map<String, dynamic>,
        );
        final known = await groupKeys(group);
        if (known == null || known.epoch < ring.epoch) {
          await saveGroupKeys(group, ring);
        }
      }
    }
  }

  String _contactKey(String contact) => '$_contactPrefix$username:$contact';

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

  Future<GroupKeyRing?> groupKeys(String groupId) async {
    final json = await _readJson('$_groupKeysPrefix$username:$groupId');
    if (json != null) return GroupKeyRing.fromJson(json);
    // Before groups could change, they had a single key.
    final stored = await _store.read('peep:group-key-v2:$username:$groupId');
    return stored == null || stored.isEmpty
        ? null
        : GroupKeyRing(epoch: 0, keys: [base64Decode(stored)]);
  }

  Future<void> saveGroupKeys(String groupId, GroupKeyRing ring) => _store.write(
    'peep:group-keys-v3:$username:$groupId',
    jsonEncode(ring.toJson()),
  );

  Future<void> forgetGroupKeys(String groupId) async {
    await _store.delete('peep:group-keys-v3:$username:$groupId');
    await _store.delete('peep:group-key-v2:$username:$groupId');
  }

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
