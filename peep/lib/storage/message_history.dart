import 'dart:convert';

import '../models/peer_models.dart';
import 'encrypted_store.dart';

typedef AttachmentRegistrar = AttachmentData Function(AttachmentData);

/// Encrypted on-device history, one record per conversation.
class MessageHistory {
  MessageHistory({required this.registerAttachment, SecretStore? store})
    : _store = store ?? EncryptedStore.instance;

  static const int maxMessages = 500;
  static const String keyPrefix = 'peep:history:';

  final AttachmentRegistrar registerAttachment;
  final SecretStore _store;
  final Map<String, Future<void>> _writes = {};

  String _storageKey(String conversation) =>
      '$keyPrefix${conversation.trim().toLowerCase()}';

  Future<List<ChatMessage>> load(String conversation) async {
    await _writes[_storageKey(conversation)];
    return [
      for (final json in await _read(_storageKey(conversation)))
        _fromJson(json),
    ];
  }

  /// Saves the newest messages. Writes to one conversation never overlap, so
  /// an older snapshot cannot overwrite a newer one.
  Future<void> save(String conversation, List<ChatMessage> messages) {
    final key = _storageKey(conversation);
    final snapshot = List.of(messages);
    final write = (_writes[key] ?? Future.value()).then(
      (_) => _write(key, snapshot),
    );
    return _writes[key] = write.onError((_, _) {});
  }

  Future<List<StoredConversation>> listDirect(String username) async {
    final self = username.trim().toLowerCase();
    final conversations = <StoredConversation>[];
    for (final storageKey in (await _store.readAll()).keys) {
      if (!storageKey.startsWith(keyPrefix)) continue;
      final key = storageKey.substring(keyPrefix.length);
      final parts = key.split(':');
      if (parts.length != 3 || parts.first != 'dm') continue;
      if (parts[1] != self && parts[2] != self) continue;
      final messages = await _read(storageKey);
      if (messages.isEmpty) continue;
      final now = DateTime.now();
      bool waiting(Map<String, dynamic> message) =>
          message['scheduled'] == true && _date(message['sentAt']).isAfter(now);
      final shown = messages
          .where((message) => message['event'] == null)
          .toList(growable: false);
      if (shown.isEmpty) continue;
      final last = shown.lastWhere(
        (message) => !waiting(message),
        orElse: () => shown.first,
      );
      final attachment = last['attachment'];
      final date = _date(last['sentAt']);
      conversations.add(
        StoredConversation(
          conversationKey: key,
          contactUsername: parts[1] == self ? parts[2] : parts[1],
          lastText: waiting(last)
              ? 'Scheduled message'
              : last['deleted'] == true
              ? 'Message deleted'
              : attachment is Map && attachment['name'] is String
              ? attachment['name'] as String
              : last['text'] as String? ?? '',
          updatedAt: date.isAfter(now) ? now : date,
        ),
      );
    }
    conversations.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return conversations;
  }

  Future<List<Map<String, dynamic>>> _read(String storageKey) async {
    try {
      final decoded = jsonDecode(await _store.read(storageKey) ?? '[]');
      return decoded is List
          ? decoded.whereType<Map<String, dynamic>>().toList(growable: false)
          : const [];
    } on FormatException {
      return const [];
    }
  }

  Future<void> _write(String storageKey, List<ChatMessage> messages) async {
    var kept = messages.length > maxMessages
        ? messages.sublist(messages.length - maxMessages)
        : messages;
    while (kept.isNotEmpty) {
      try {
        await _store.write(
          storageKey,
          jsonEncode(kept.map(_toJson).toList(growable: false)),
        );
        return;
      } catch (_) {
        // Browsers cap storage; drop the oldest messages until it fits.
        kept = kept.sublist(kept.length < 20 ? 1 : kept.length ~/ 4);
      }
    }
    await _store.delete(storageKey);
  }

  static DateTime _date(Object? value) =>
      DateTime.tryParse(value is String ? value : '') ?? DateTime.now();

  static Map<String, dynamic> _toJson(ChatMessage message) => {
    'id': ?message.id,
    'text': message.text,
    'isLocal': message.isLocal,
    'sentAt': message.sentAt.toIso8601String(),
    'sender': ?message.sender,
    'status': ?message.status?.name,
    if (message.scheduled) 'scheduled': true,
    if (message.edited) 'edited': true,
    if (message.deleted) 'deleted': true,
    if (message.reactions.isNotEmpty) 'reactions': message.reactions,
    'event': ?message.event?.toJson(),
    if (message.attachment case final attachment?)
      'attachment': {
        'name': attachment.name,
        'mimeType': attachment.mimeType,
        'size': attachment.size,
        'dataUrl': attachment.dataUrl,
      },
  };

  ChatMessage _fromJson(Map<String, dynamic> json) => ChatMessage(
    id: json['id'] as String?,
    text: json['text'] is String ? json['text'] as String : '',
    isLocal: json['isLocal'] == true,
    sentAt: _date(json['sentAt']),
    sender: json['sender'] as String?,
    status: MessageStatus.values.asNameMap()[json['status']],
    scheduled: json['scheduled'] == true,
    edited: json['edited'] == true,
    deleted: json['deleted'] == true,
    reactions: switch (json['reactions']) {
      final Map<String, dynamic> reactions => {
        for (final MapEntry(:key, :value) in reactions.entries)
          if (value is String) key: value,
      },
      _ => const {},
    },
    event: ChatEvent.tryParse(json['event']),
    attachment: switch (json['attachment']) {
      {
        'name': final String name,
        'mimeType': final String mimeType,
        'size': final int size,
        'dataUrl': final String dataUrl,
      } =>
        registerAttachment(
          AttachmentData(
            name: name,
            mimeType: mimeType,
            size: size,
            dataUrl: dataUrl,
          ),
        ),
      _ => null,
    },
  );
}
