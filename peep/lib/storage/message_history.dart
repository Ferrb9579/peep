import 'dart:convert';

import '../models/peer_models.dart';
import 'encrypted_store.dart';

typedef AttachmentRegistrar = AttachmentData Function(AttachmentData);

/// A message together with the conversation it is in.
class FoundMessage {
  const FoundMessage({required this.conversation, required this.message});

  final String conversation;
  final ChatMessage message;
}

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
    final now = DateTime.now();
    return [
      for (final json in await _read(_storageKey(conversation)))
        if (_fromJson(json) case final message when !message.isExpired(now))
          message,
    ];
  }

  Future<void> delete(String conversation) async {
    final key = _storageKey(conversation);
    await _writes[key];
    await _store.delete(key);
  }

  /// Every conversation of [username] on this device. Attachments are not
  /// registered for playback.
  Future<Map<String, List<ChatMessage>>> _loadAll(String username) async {
    final self = username.trim().toLowerCase();
    final now = DateTime.now();
    return {
      for (final storageKey in (await _store.readAll()).keys)
        if (_belongsTo(storageKey, self))
          storageKey.substring(keyPrefix.length): [
            for (final json in await _read(storageKey))
              if (_fromJson(json, register: false) case final message
                  when !message.isExpired(now))
                message,
          ],
    };
  }

  /// Group records do not name an account, so callers check membership.
  static bool _belongsTo(String storageKey, String self) {
    if (!storageKey.startsWith(keyPrefix)) return false;
    final parts = storageKey.substring(keyPrefix.length).split(':');
    return parts.first == 'group' ||
        parts.length == 3 &&
            parts.first == 'dm' &&
            (parts[1] == self || parts[2] == self);
  }

  /// Visible messages in any conversation that pass [test], newest first.
  Future<List<FoundMessage>> find(
    String username,
    bool Function(ChatMessage message) test,
  ) async {
    final all = await _loadAll(username);
    return [
      for (final MapEntry(key: conversation, value: messages) in all.entries)
        for (final message in messages)
          if (message.isVisible &&
              !message.deleted &&
              !message.notice &&
              test(message))
            FoundMessage(conversation: conversation, message: message),
    ]..sort((a, b) => b.message.sentAt.compareTo(a.message.sentAt));
  }

  /// Erases disappearing messages in conversations other than [open].
  Future<void> purgeExpired(String username, {String? open}) async {
    final now = DateTime.now();
    final self = username.trim().toLowerCase();
    for (final key in (await _store.readAll()).keys) {
      if (!_belongsTo(key, self)) continue;
      if (open != null && key == _storageKey(open)) continue;
      if (!(await _store.read(key) ?? '').contains('"expiresAt"')) continue;
      final write = (_writes[key] ?? Future.value()).then((_) async {
        final messages = [
          for (final json in await _read(key)) _fromJson(json, register: false),
        ];
        final kept = messages.where((m) => !m.isExpired(now)).toList();
        if (kept.length < messages.length) await _write(key, kept);
      });
      await (_writes[key] = write.onError((_, _) {}));
    }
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
    final now = DateTime.now();
    final conversations = <StoredConversation>[];
    final all = await _loadAll(username);
    for (final MapEntry(:key, value: messages) in all.entries) {
      final parts = key.split(':');
      if (parts.first != 'dm') continue;
      final last = messages.where((message) => message.isVisible).lastOrNull;
      if (last == null && !messages.any((message) => message.isWaiting)) {
        continue;
      }
      final date = last?.sentAt ?? now;
      conversations.add(
        StoredConversation(
          conversationKey: key,
          contactUsername: parts[1] == self ? parts[2] : parts[1],
          lastText: last?.summary ?? 'Scheduled message',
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
        // Browsers cap storage. Files take up nearly all of it, so give those
        // up first, oldest first, and then the oldest messages.
        final file = kept.indexWhere((m) => m.attachment?.isStored ?? false);
        if (file >= 0) {
          kept = [...kept]..[file] = kept[file].withoutFile();
        } else {
          kept = kept.sublist(kept.length < 20 ? 1 : kept.length ~/ 4);
        }
      }
    }
    await _store.delete(storageKey);
  }

  static AttachmentData _keep(AttachmentData attachment) => attachment;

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
    'replyTo': ?message.replyTo?.toJson(),
    if (message.forwarded) 'forwarded': true,
    if (message.starred) 'starred': true,
    if (message.notice) 'notice': true,
    'keepFor': ?message.keepFor?.inSeconds,
    'expiresAt': ?message.expiresAt?.toIso8601String(),
    if (message.attachment case final attachment?)
      'attachment': {
        'name': attachment.name,
        'mimeType': attachment.mimeType,
        'size': attachment.size,
        'dataUrl': attachment.dataUrl,
      },
  };

  ChatMessage _fromJson(Map<String, dynamic> json, {bool register = true}) =>
      ChatMessage(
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
        replyTo: Quote.tryParse(json['replyTo']),
        forwarded: json['forwarded'] == true,
        starred: json['starred'] == true,
        notice: json['notice'] == true,
        keepFor: switch (json['keepFor']) {
          final int seconds => Duration(seconds: seconds),
          _ => null,
        },
        expiresAt: DateTime.tryParse('${json['expiresAt']}'),
        attachment: switch (json['attachment']) {
          {
            'name': final String name,
            'mimeType': final String mimeType,
            'size': final int size,
            'dataUrl': final String dataUrl,
          } =>
            (register ? registerAttachment : _keep)(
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
