import 'package:flutter/material.dart';

import '../peer.dart';
import 'interaction_feedback.dart';
import 'peep_theme.dart';
import 'time_format.dart';

/// A date, by name if it is a day before or after today, followed by the time.
String describeMoment(BuildContext context, DateTime moment) {
  final localizations = MaterialLocalizations.of(context);
  final time = clockTime(context, moment);
  final now = DateTime.now();
  final days = DateUtils.dateOnly(
    moment,
  ).difference(DateUtils.dateOnly(now)).inHours;
  final day = switch (days) {
    >= 36 || < -36 => localizations.formatMediumDate(moment),
    >= 12 => 'Tomorrow',
    < -12 => 'Yesterday',
    _ => 'Today',
  };
  return '$day, $time';
}

/// Common choices that are still ahead of [now].
List<(String, DateTime)> scheduleSuggestions(DateTime now) {
  DateTime at(int daysAhead, int hour) =>
      DateTime(now.year, now.month, now.day + daysAhead, hour);
  final untilMonday = DateTime.monday + 7 - now.weekday;
  return [
    ('In one hour', now.add(const Duration(hours: 1))),
    if (now.hour < 17) ('This evening', at(0, 19)),
    ('Tomorrow morning', at(1, 9)),
    if (untilMonday > 1) ('Monday morning', at(untilMonday, 9)),
  ];
}

/// Asks when to send a message. Returns null if the user changes their mind.
Future<DateTime?> pickScheduleTime(BuildContext context) =>
    showModalBottomSheet<DateTime>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      constraints: const BoxConstraints(maxWidth: 480),
      builder: (context) => SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: Text(
                'Send later',
                style: Theme.of(context).textTheme.titleLarge,
              ),
            ),
            for (final (label, moment) in scheduleSuggestions(DateTime.now()))
              ListTile(
                title: Row(
                  children: [
                    Expanded(child: Text(label)),
                    const SizedBox(width: 12),
                    // Wraps when large text leaves too little room.
                    Flexible(
                      child: Text(
                        describeMoment(context, moment),
                        textAlign: TextAlign.end,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: context.peep.muted,
                        ),
                      ),
                    ),
                  ],
                ),
                onTap: () => Navigator.of(context).pop(moment),
              ),
            ListTile(
              title: const Text('Pick a date and time'),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: () => _pickExactTime(context),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
              child: Text(
                'Your server keeps the encrypted message and delivers it on '
                'time, even when Peep is closed.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          ],
        ),
      ),
    );

Future<void> _pickExactTime(BuildContext context) async {
  final now = DateTime.now();
  final date = await showDatePicker(
    context: context,
    firstDate: now,
    lastDate: now.add(const Duration(days: 364)),
  );
  if (date == null || !context.mounted) return;
  final time = await showTimePicker(
    context: context,
    initialTime: TimeOfDay.fromDateTime(now.add(const Duration(hours: 1))),
  );
  if (time == null || !context.mounted) return;
  final moment = DateTime(
    date.year,
    date.month,
    date.day,
    time.hour,
    time.minute,
  );
  if (moment.isAfter(DateTime.now())) {
    Navigator.of(context).pop(moment);
  } else {
    showPeepFeedback(context, 'That time has already passed.');
  }
}

/// Lists what is waiting. [messages] is read again whenever [changes] fires.
Future<void> showScheduledMessages(
  BuildContext context, {
  required Listenable changes,
  required List<ChatMessage> Function() messages,
  required Future<void> Function(ChatMessage message, {bool send}) onCancel,
}) => showModalBottomSheet<void>(
  context: context,
  useSafeArea: true,
  isScrollControlled: true,
  constraints: const BoxConstraints(maxWidth: 560),
  builder: (context) => ListenableBuilder(
    listenable: changes,
    builder: (context, _) {
      final waiting = messages();
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: Text(
                'Scheduled messages',
                style: Theme.of(context).textTheme.titleLarge,
              ),
            ),
            if (waiting.isEmpty)
              Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  'Nothing is waiting to be sent.',
                  style: TextStyle(color: context.peep.muted),
                ),
              ),
            for (final message in waiting)
              ListTile(
                key: ValueKey(message.id),
                contentPadding: const EdgeInsets.only(left: 16, right: 4),
                leading: message.attachment == null
                    ? null
                    : const Icon(Icons.attach_file_rounded),
                title: Text(
                  message.summary,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  message.status == MessageStatus.sending
                      ? '${describeMoment(context, message.sentAt)} · not on '
                            'the server yet'
                      : describeMoment(context, message.sentAt),
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: 'Send now',
                      onPressed: () => onCancel(message, send: true),
                      icon: const Icon(Icons.send_rounded),
                    ),
                    IconButton(
                      tooltip: 'Delete scheduled message',
                      onPressed: () => onCancel(message),
                      icon: Icon(
                        Icons.delete_outline_rounded,
                        color: context.peep.danger,
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      );
    },
  ),
);
