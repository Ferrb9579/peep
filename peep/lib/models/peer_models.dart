/// Plain data shared by every platform, screen and service.
library;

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

  final String name;
  final String mimeType;
  final int size;
  final String dataUrl;

  /// Identifies the platform player registered for this attachment.
  final String? viewType;

  bool get isAudio => mimeType.startsWith('audio/');
  bool get isVideo => mimeType.startsWith('video/');

  AttachmentData withViewType(String viewType) => AttachmentData(
    name: name,
    mimeType: mimeType,
    size: size,
    dataUrl: dataUrl,
    viewType: viewType,
  );
}

enum ChatEventKind { react, edit, delete }

/// A change to an earlier message. [value] is the emoji (empty to take a
/// reaction back) or the new text.
class ChatEvent {
  const ChatEvent(this.kind, {required this.target, this.value = ''});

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

  /// Whether this is scheduled for later than now.
  bool get isWaiting => scheduled && sentAt.isAfter(DateTime.now());
  bool get isVisible => event == null && !isWaiting;

  /// One line that stands for the message in the inbox.
  String get summary => deleted ? 'Message deleted' : attachment?.name ?? text;

  ChatMessage withStatus(MessageStatus status) => _copy(status: status);

  /// A scheduled message whose time has come.
  ChatMessage released() => _copy(scheduled: false);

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
    if (deleted || event != null) return this;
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

  ChatMessage asDeleted() => ChatMessage(
    id: id,
    text: '',
    isLocal: isLocal,
    sentAt: sentAt,
    sender: sender,
    status: status,
    deleted: true,
  );

  ChatMessage _copy({
    String? text,
    MessageStatus? status,
    bool? scheduled,
    bool? edited,
    Map<String, String>? reactions,
  }) => ChatMessage(
    id: id,
    text: text ?? this.text,
    isLocal: isLocal,
    sentAt: sentAt,
    sender: sender,
    attachment: attachment,
    status: status ?? this.status,
    scheduled: scheduled ?? this.scheduled,
    edited: edited ?? this.edited,
    deleted: deleted,
    reactions: reactions ?? this.reactions,
    event: event,
  );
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
