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

  /// Returns the group's keys, creating them if this account owns the group,
  /// and adopts a newer key that another member shared.
  Future<GroupKeyRing> load(GroupSummary group) async {
    final known = await vault.groupKeys(group.id);
    try {
      final sealed = _decodeEnvelope(await api.fetchGroupKeyEnvelope(group.id));
      if (sealed == null) {
        if (known != null) return known;
        if (group.owner == vault.username) return create(group);
        throw StateError(
          'Waiting for ${group.owner ?? 'the group owner'} to open Peep and '
          'share this group’s encryption key.',
        );
      }
      bool isNewer(int epoch, Object? id) =>
          known == null ||
          epoch > known.epoch ||
          // Two of the owner's devices replaced the key at the same time, and
          // the server kept the other one's.
          epoch == known.epoch && id is String && id != known.currentId;
      if (!isNewer(_epoch(sealed), sealed['keyId'])) return known!;
      final (key, epoch) = await _open(group, sealed);
      if (!isNewer(epoch, GroupKeyRing.idOf(key))) return known!;
      final ring =
          known?.replacedBy(key, epoch: epoch) ??
          GroupKeyRing(epoch: epoch, keys: [key]);
      await vault.saveGroupKeys(group.id, ring);
      return ring;
    } catch (_) {
      // Without a connection, earlier messages are still readable.
      if (known != null) return known;
      rethrow;
    }
  }

  Future<GroupKeyRing> create(GroupSummary group) async {
    var ring = await vault.groupKeys(group.id);
    if (ring == null) {
      ring = GroupKeyRing(
        epoch: 0,
        keys: [secureRandomBytes(32)],
        members: {...group.members},
      );
      await vault.saveGroupKeys(group.id, ring);
    }
    await share(group);
    return ring;
  }

  /// Follows changes to the group. Its owner replaces the key after someone
  /// left, so that they cannot read what is written from then on.
  Future<List<String>> maintain(GroupSummary group) async {
    if (await vault.groupKeys(group.id) == null) return const [];
    // Another of the owner's devices may have done this already.
    final ring = await load(group);
    final members = {...group.members};
    if (group.owner == vault.username &&
        (ring.members.length != members.length ||
            !ring.members.containsAll(members))) {
      final someoneLeft = ring.members.difference(members).isNotEmpty;
      await vault.saveGroupKeys(
        group.id,
        someoneLeft
            ? ring.replacedBy(
                secureRandomBytes(32),
                epoch: ring.epoch + 1,
                members: members,
              )
            : ring.withMembers(members),
      );
    }
    return share(group);
  }

  /// Seals the key, if this device has it, for every member's current identity
  /// and returns the members whose changed identity must be reviewed first.
  Future<List<String>> share(GroupSummary group) async {
    final ring = await vault.groupKeys(group.id);
    if (ring == null) return const [];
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
        'epoch': ring.epoch,
        'keyId': ring.currentId,
        ...await encryptJson(sealingKey.bytes, {
          'key': base64Encode(ring.current),
          'epoch': ring.epoch,
        }),
      });
    }
    if (envelopes.isNotEmpty) {
      try {
        await api.publishGroupKeyEnvelopes(
          group.id,
          envelopes,
          epoch: ring.epoch,
          keyId: ring.currentId,
        );
      } on ApiException catch (error) {
        if (!error.isConflict) rethrow;
        await load(group);
      }
    }
    return needsReview;
  }

  static int _epoch(Map<String, dynamic> json) => switch (json['epoch']) {
    final int epoch when epoch >= 0 => epoch,
    _ => 0,
  };

  Future<(Uint8List, int)> _open(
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
      return (bytes, _epoch(opened));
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
