/// Plain data shared by every platform, screen and service.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'message_format.dart';

enum PeerStatus {
  idle,
  signaling,
  waitingForPeer,
  connecting,
  connected,
  disconnected,
  failed,
}

enum CallState { idle, outgoing, incoming, active }

/// How far a message sent from this device has travelled.
enum MessageStatus {
  /// Not yet known to have left this device; sent again after a reconnect.
  sending,

  /// Accepted for delivery, but not yet confirmed by the recipient.
  sent,
  delivered,
  read,
}

class AuthSession {
  const AuthSession({
    required this.token,
    required this.username,
    required this.email,
  });

  final String token;
  final String username;
  final String email;

  factory AuthSession.fromJson(Map<String, dynamic> json) => AuthSession(
    token: json['token'] as String,
    username: json['username'] as String,
    email: json['email'] as String,
  );

  Map<String, dynamic> toJson() => {
    'token': token,
    'username': username,
    'email': email,
  };
}

class GroupSummary {
  const GroupSummary({
    required this.id,
    required this.name,
    required this.members,
    this.owner,
    this.unreadCount = 0,
  });

  final String id;
  final String name;
  final List<String> members;

  String get memberCount =>
      '${members.length} ${members.length == 1 ? 'member' : 'members'}';
  final String? owner;
  final int unreadCount;

  factory GroupSummary.fromJson(Map<String, dynamic> json) => GroupSummary(
    id: json['id'] as String,
    name: json['name'] as String,
    members: (json['members'] as List<dynamic>).whereType<String>().toList(
      growable: false,
    ),
    owner: json['owner'] as String?,
    unreadCount: json['unreadCount'] as int? ?? 0,
  );

  GroupSummary withUnreadCount(int count) => GroupSummary(
    id: id,
    name: name,
    members: members,
    owner: owner,
    unreadCount: count,
  );
}

class AttachmentData {
  const AttachmentData({
    required this.name,
    required this.mimeType,
    required this.size,
    required this.dataUrl,
    this.viewType,
  });

  factory AttachmentData.fromBytes({
    required String name,
    required String mimeType,
    required Uint8List bytes,
  }) => AttachmentData(
    name: name,
    mimeType: mimeType,
    size: bytes.length,
    dataUrl: 'data:$mimeType;base64,${base64Encode(bytes)}',
  );

  final String name;
  final String mimeType;
  final int size;
  final String dataUrl;

  /// Identifies the platform player registered for this attachment.
  final String? viewType;

  bool get isAudio => mimeType.startsWith('audio/');
  bool get isVideo => mimeType.startsWith('video/');

  /// Formats Flutter can draw. Others, such as SVG, could carry scripts and
  /// are only offered for saving.
  bool get isImage => const {
    'image/png',
    'image/jpeg',
    'image/gif',
    'image/webp',
    'image/bmp',
  }.contains(mimeType);

  bool get isVoiceMessage => isAudio && name.startsWith(voiceMessageName);

  static const voiceMessageName = 'Voice message';

  /// False once the file was dropped to make room for newer messages.
  bool get isStored => dataUrl.isNotEmpty;

  /// The file itself, without the `data:` prefix.
  Uint8List get bytes =>
      base64Decode(dataUrl.substring(dataUrl.indexOf(',') + 1));

  /// What stands for the attachment in lists and replies.
  String get label => isVoiceMessage
      ? voiceMessageName
      : isImage
      ? 'Photo'
      : isVideo
      ? 'Video'
      : name;

  AttachmentData withViewType(String viewType) => AttachmentData(
    name: name,
    mimeType: mimeType,
    size: size,
    dataUrl: dataUrl,
    viewType: viewType,
  );
}

enum ChatEventKind { react, edit, delete, timer }

/// A change to an earlier message, or to how long new ones are kept. [value]
/// is the emoji (empty to take a reaction back), the new text, or a number of
/// seconds. Only a [ChatEventKind.timer] has no target.
class ChatEvent {
  const ChatEvent(this.kind, {this.target = '', this.value = ''});

  final ChatEventKind kind;
  final String target;
  final String value;

  Map<String, dynamic> toJson() => {
    'kind': kind.name,
    'target': target,
    'value': value,
  };

  static ChatEvent? tryParse(Object? json) => switch (json) {
    {
      'kind': final String kind,
      'target': final String target,
      'value': final String value,
    }
        when ChatEventKind.values.asNameMap().containsKey(kind) =>
      ChatEvent(
        ChatEventKind.values.byName(kind),
        target: target,
        value: value,
      ),
    _ => null,
  };
}

/// The message that another one answers, as its author saw it.
class Quote {
  const Quote({required this.id, required this.author, required this.text});

  static const _maxText = 160;

  factory Quote.of(ChatMessage message, {required String author}) => Quote(
    id: message.id!,
    author: author,
    text: message.summary.length > _maxText
        ? '${message.summary.substring(0, _maxText)}…'
        : message.summary,
  );

  final String id;
  final String author;
  final String text;

  Map<String, dynamic> toJson() => {'id': id, 'author': author, 'text': text};

  static Quote? tryParse(Object? json) => switch (json) {
    {
      'id': final String id,
      'author': final String author,
      'text': final String text,
    }
        when id.length <= 128 && author.length <= 64 && text.length <= 400 =>
      Quote(id: id, author: author, text: text),
    _ => null,
  };
}

class ChatMessage {
  const ChatMessage({
    required this.text,
    required this.isLocal,
    required this.sentAt,
    this.id,
    this.sender,
    this.attachment,
    this.status,
    this.scheduled = false,
    this.edited = false,
    this.deleted = false,
    this.reactions = const {},
    this.event,
    this.replyTo,
    this.forwarded = false,
    this.starred = false,
    this.notice = false,
    this.keepFor,
    this.expiresAt,
  });

  /// Shared by sender and recipient. Null only for history saved before
  /// messages had identifiers.
  final String? id;
  final String text;
  final bool isLocal;
  final DateTime sentAt;
  final String? sender;
  final AttachmentData? attachment;

  /// Null for received messages and for history without delivery tracking.
  final MessageStatus? status;

  /// Whether the user chose [sentAt] in advance.
  final bool scheduled;
  final bool edited;
  final bool deleted;

  /// One emoji for each username that reacted.
  final Map<String, String> reactions;

  /// Set on entries that only wait to be sent and are never shown.
  final ChatEvent? event;
  final Quote? replyTo;
  final bool forwarded;

  /// Kept by this user to find it again. Never leaves the device.
  final bool starred;

  /// A line about the conversation instead of something somebody wrote.
  final bool notice;

  /// How long everyone keeps a disappearing message, and until when that is
  /// on this device.
  final Duration? keepFor;
  final DateTime? expiresAt;

  /// Whether to remove this now. Messages still on their way are kept.
  bool isExpired(DateTime now) =>
      expiresAt != null &&
      !expiresAt!.isAfter(now) &&
      status != MessageStatus.sending;

  /// Whether this is scheduled for later than now.
  bool get isWaiting => scheduled && sentAt.isAfter(DateTime.now());
  bool get isVisible => event == null && !isWaiting;

  /// One line that stands for the message in the inbox.
  String get summary => deleted
      ? 'Message deleted'
      : attachment?.label ?? withoutFormatting(text);

  ChatMessage withStatus(MessageStatus status) => _copy(status: status);

  /// A scheduled message whose time has come.
  ChatMessage released() => _copy(scheduled: false);

  ChatMessage withStar(bool starred) => _copy(starred: starred);

  ChatMessage withText(String text) => _copy(text: text, edited: true);

  ChatMessage withReaction(String username, String emoji) => _copy(
    reactions: {
      for (final entry in reactions.entries)
        if (entry.key != username) entry.key: entry.value,
      if (emoji.isNotEmpty) username: emoji,
    },
  );

  /// This message once [author] made a change to it. Only its [sender] can
  /// edit or delete a message; everyone in the conversation can react.
  ChatMessage after(
    ChatEvent change, {
    required String author,
    required String sender,
  }) {
    if (deleted || notice || event != null) return this;
    return switch (change.kind) {
      ChatEventKind.react when change.value.length <= 32 => withReaction(
        author,
        change.value,
      ),
      ChatEventKind.edit
          when author == sender &&
              attachment == null &&
              change.value.trim().isNotEmpty =>
        withText(change.value),
      ChatEventKind.delete when author == sender => asDeleted(),
      _ => this,
    };
  }

  /// This message after its file was given up to save space.
  ChatMessage withoutFile() => _copy(
    attachment: AttachmentData(
      name: attachment!.name,
      mimeType: attachment!.mimeType,
      size: attachment!.size,
      dataUrl: '',
    ),
  );

  ChatMessage asDeleted() => ChatMessage(
    id: id,
    text: '',
    isLocal: isLocal,
    sentAt: sentAt,
    sender: sender,
    status: status,
    deleted: true,
    keepFor: keepFor,
    expiresAt: expiresAt,
  );

  ChatMessage _copy({
    String? text,
    MessageStatus? status,
    AttachmentData? attachment,
    bool? scheduled,
    bool? edited,
    bool? starred,
    Map<String, String>? reactions,
  }) => ChatMessage(
    id: id,
    text: text ?? this.text,
    isLocal: isLocal,
    sentAt: sentAt,
    sender: sender,
    attachment: attachment ?? this.attachment,
    status: status ?? this.status,
    scheduled: scheduled ?? this.scheduled,
    edited: edited ?? this.edited,
    deleted: deleted,
    reactions: reactions ?? this.reactions,
    event: event,
    replyTo: replyTo,
    forwarded: forwarded,
    starred: starred ?? this.starred,
    notice: notice,
    keepFor: keepFor,
    expiresAt: expiresAt,
  );
}

/// Asks for a message to be brought into view. Each request is a new object,
/// so that the same message can be asked for twice.
class RevealRequest {
  RevealRequest(this.message);

  final String message;
}

class MediaView {
  const MediaView({required this.title, required this.viewType});

  final String title;
  final String? viewType;
}

class StoredConversation {
  const StoredConversation({
    required this.conversationKey,
    required this.contactUsername,
    required this.lastText,
    required this.updatedAt,
  });

  final String conversationKey;
  final String contactUsername;
  final String lastText;
  final DateTime updatedAt;
}

class MailboxSummary {
  const MailboxSummary({
    required this.room,
    required this.contactUsername,
    required this.unreadCount,
    required this.updatedAt,
  });

  final String room;
  final String contactUsername;
  final int unreadCount;
  final DateTime updatedAt;

  factory MailboxSummary.fromJson(Map<String, dynamic> json) => MailboxSummary(
    room: json['room'] as String,
    contactUsername: json['contactUsername'] as String,
    unreadCount: json['unreadCount'] as int,
    updatedAt: DateTime.fromMillisecondsSinceEpoch(
      (json['updatedAt'] as int) * 1000,
    ),
  );
}
