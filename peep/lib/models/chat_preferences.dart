/// Choices for one account that stay on this device. Direct chats are
/// identified by username and groups by `group:<id>`.
class ChatPreferences {
  const ChatPreferences({
    this.pinned = const {},
    this.muted = const {},
    this.readReceipts = true,
    this.typingIndicators = true,
  });

  factory ChatPreferences.fromJson(Map<String, dynamic> json) =>
      ChatPreferences(
        pinned: _names(json['pinned']),
        muted: _names(json['muted']),
        readReceipts: json['readReceipts'] != false,
        typingIndicators: json['typingIndicators'] != false,
      );

  final Set<String> pinned;
  final Set<String> muted;

  /// Whether others learn that their messages were read, or only delivered.
  final bool readReceipts;
  final bool typingIndicators;

  ChatPreferences copyWith({
    Set<String>? pinned,
    Set<String>? muted,
    bool? readReceipts,
    bool? typingIndicators,
  }) => ChatPreferences(
    pinned: pinned ?? this.pinned,
    muted: muted ?? this.muted,
    readReceipts: readReceipts ?? this.readReceipts,
    typingIndicators: typingIndicators ?? this.typingIndicators,
  );

  Map<String, dynamic> toJson() => {
    'pinned': pinned.toList(),
    'muted': muted.toList(),
    'readReceipts': readReceipts,
    'typingIndicators': typingIndicators,
  };

  static Set<String> _names(Object? json) =>
      json is List ? json.whereType<String>().toSet() : const {};
}

/// [names] with [name] added, or removed if it was there.
Set<String> toggled(Set<String> names, String name) =>
    names.contains(name) ? ({...names}..remove(name)) : {...names, name};
