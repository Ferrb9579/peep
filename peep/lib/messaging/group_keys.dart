import 'dart:convert';
import 'dart:typed_data';

import '../crypto/identity.dart';
import '../crypto/key_exchange.dart';
import '../crypto/key_vault.dart';
import '../models/peer_models.dart';
import '../services/peep_api.dart';

/// Distributes each group's message key, sealed separately for every member.
class GroupKeys {
  const GroupKeys({required this.api, required this.vault});

  final PeepApi api;
  final KeyVault vault;

  String _context(String groupId, String from, String to) =>
      'group:$groupId:$from>$to';

  /// Returns the group's key, creating it if this account owns the group.
  Future<Uint8List> load(GroupSummary group) async {
    final stored = await vault.groupKey(group.id);
    if (stored != null) return stored;

    final envelope = await api.fetchGroupKeyEnvelope(group.id);
    final sealed = _decodeEnvelope(envelope);
    if (sealed == null) {
      if (group.owner == vault.username) {
        await create(group);
        return (await vault.groupKey(group.id))!;
      }
      throw StateError(
        'Waiting for ${group.owner ?? 'the group owner'} to open Peep and '
        'share this group’s encryption key.',
      );
    }
    final key = await _open(group, sealed);
    await vault.saveGroupKey(group.id, key);
    return key;
  }

  Future<void> create(GroupSummary group) async {
    if (await vault.groupKey(group.id) == null) {
      await vault.saveGroupKey(group.id, secureRandomBytes(32));
    }
    await share(group);
  }

  /// Seals the key, if this device has it, for every member's current identity
  /// and returns the members whose changed identity must be reviewed first.
  Future<List<String>> share(GroupSummary group) async {
    final key = await vault.groupKey(group.id);
    if (key == null) return const [];
    final identity = await vault.identity();
    final needsReview = <String>[];
    final envelopes = <String, String>{};
    final members = await api.groupMemberIdentities(group.id);
    for (final MapEntry(key: member, value: offered) in members.entries) {
      if (offered == null) continue;
      // Sealing a copy for this account marks the key as created, so a fresh
      // install never mistakes the group for one without a key.
      var recipient = identity.public;
      if (member != vault.username) {
        final trust = await vault.observe(member, offered);
        if (trust.changed) {
          needsReview.add(member);
          continue;
        }
        recipient = trust.identity;
      }
      final (sealingKey, handshake) = await KeyExchange.initiate(
        self: identity,
        peer: recipient,
        context: _context(group.id, vault.username, member),
      );
      envelopes[member] = jsonEncode({
        'v': 2,
        'from': vault.username,
        'handshake': handshake,
        ...await encryptJson(sealingKey.bytes, {'key': base64Encode(key)}),
      });
    }
    if (envelopes.isNotEmpty) {
      await api.publishGroupKeyEnvelopes(group.id, envelopes);
    }
    return needsReview;
  }

  Future<Uint8List> _open(
    GroupSummary group,
    Map<String, dynamic> sealed,
  ) async {
    final from = sealed['from'];
    final handshake = sealed['handshake'];
    if (from is! String ||
        !group.members.contains(from) ||
        handshake is! Map<String, dynamic>) {
      throw const CryptoFailure('The group key did not come from a member.');
    }
    final offered = await api.fetchIdentity(from);
    if (offered == null) throw StateError('$from has no encryption key.');
    final trust = await vault.observe(from, offered);
    if (trust.changed) {
      throw StateError(
        'The security key for $from changed. Open your chat with them to '
        'review it, then try again.',
      );
    }
    try {
      final key = await KeyExchange.accept(
        self: await vault.identity(),
        peer: trust.identity,
        context: _context(group.id, from, vault.username),
        handshake: handshake,
      );
      final opened = await decryptJson(key.bytes, sealed);
      final bytes = base64Decode(opened['key'] as String);
      if (bytes.length != 32) throw const FormatException();
      return bytes;
    } catch (_) {
      throw StateError(
        'This group’s key was shared with another device. Ask a member to '
        'open Peep, then try again.',
      );
    }
  }

  static Map<String, dynamic>? _decodeEnvelope(String? envelope) {
    if (envelope == null) return null;
    try {
      final json = jsonDecode(envelope);
      return json is Map<String, dynamic> && json['v'] == 2 ? json : null;
    } on FormatException {
      return null; // A pre-post-quantum RSA envelope.
    }
  }
}
