import 'package:flutter/material.dart';

/// A time of day, the way this device shows them.
String clockTime(BuildContext context, DateTime time) =>
    MaterialLocalizations.of(context).formatTimeOfDay(
      TimeOfDay.fromDateTime(time),
      alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
    );

/// The time today, otherwise the day.
String compactTime(BuildContext context, DateTime time) {
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final date = DateTime(time.year, time.month, time.day);
  // Rounded, because days can be an hour shorter or longer.
  final days = (today.difference(date).inHours / 24).round();
  if (days <= 0) return clockTime(context, time);
  if (days == 1) return 'Yesterday';
  if (days < 7) {
    return ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'][time.weekday - 1];
  }
  return '${time.day}/${time.month}';
}
