/// Choices for one account that stay on this device. Direct chats are
/// identified by username and groups by `group:<id>`.
class ChatPreferences {
  const ChatPreferences({
    this.pinned = const {},
    this.muted = const {},
    this.archived = const {},
    this.timers = const {},
    this.readReceipts = true,
    this.typingIndicators = true,
  });

  factory ChatPreferences.fromJson(Map<String, dynamic> json) =>
      ChatPreferences(
        pinned: _names(json['pinned']),
        muted: _names(json['muted']),
        archived: _names(json['archived']),
        timers: switch (json['timers']) {
          final Map<String, dynamic> timers => {
            for (final MapEntry(:key, :value) in timers.entries)
              if (value is int && value > 0) key: Duration(seconds: value),
          },
          _ => const {},
        },
        readReceipts: json['readReceipts'] != false,
        typingIndicators: json['typingIndicators'] != false,
      );

  final Set<String> pinned;
  final Set<String> muted;

  /// Kept out of the list until something new arrives.
  final Set<String> archived;

  /// How long new messages are kept in each chat that has such a limit.
  final Map<String, Duration> timers;

  /// Whether others learn that their messages were read, or only delivered.
  final bool readReceipts;
  final bool typingIndicators;

  ChatPreferences copyWith({
    Set<String>? pinned,
    Set<String>? muted,
    Set<String>? archived,
    Map<String, Duration>? timers,
    bool? readReceipts,
    bool? typingIndicators,
  }) => ChatPreferences(
    pinned: pinned ?? this.pinned,
    muted: muted ?? this.muted,
    archived: archived ?? this.archived,
    timers: timers ?? this.timers,
    readReceipts: readReceipts ?? this.readReceipts,
    typingIndicators: typingIndicators ?? this.typingIndicators,
  );

  Map<String, dynamic> toJson() => {
    'pinned': pinned.toList(),
    'muted': muted.toList(),
    'archived': archived.toList(),
    'timers': timers.map((chat, time) => MapEntry(chat, time.inSeconds)),
    'readReceipts': readReceipts,
    'typingIndicators': typingIndicators,
  };

  static Set<String> _names(Object? json) =>
      json is List ? json.whereType<String>().toSet() : const {};
}

/// [names] with [name] added, or removed if it was there.
Set<String> toggled(Set<String> names, String name) =>
    names.contains(name) ? ({...names}..remove(name)) : {...names, name};

/// Offered for disappearing messages; null keeps messages.
const timerChoices = <Duration?>[
  null,
  Duration(minutes: 5),
  Duration(hours: 1),
  Duration(hours: 8),
  Duration(days: 1),
  Duration(days: 7),
  Duration(days: 30),
];

String describeDuration(Duration duration) {
  final (count, unit) = switch (duration) {
    Duration(:final inDays) when inDays > 0 && inDays % 7 == 0 => (
      inDays ~/ 7,
      'week',
    ),
    Duration(:final inDays) when inDays > 0 => (inDays, 'day'),
    Duration(:final inHours) when inHours > 0 => (inHours, 'hour'),
    Duration(:final inMinutes) when inMinutes > 0 => (inMinutes, 'minute'),
    _ => (duration.inSeconds, 'second'),
  };
  return '$count ${count == 1 ? unit : '${unit}s'}';
}
