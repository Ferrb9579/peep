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

class ChatMessage {
  const ChatMessage({
    required this.text,
    required this.isLocal,
    required this.sentAt,
    this.id,
    this.sender,
    this.attachment,
    this.status,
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

  ChatMessage withStatus(MessageStatus status) => ChatMessage(
    id: id,
    text: text,
    isLocal: isLocal,
    sentAt: sentAt,
    sender: sender,
    attachment: attachment,
    status: status,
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
