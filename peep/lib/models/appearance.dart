import 'package:flutter/material.dart';

/// The color of buttons, highlights and sent messages. All are light enough
/// for dark text.
enum Accent {
  yellow('Yellow', Color(0xffffd02f)),
  coral('Coral', Color(0xffff9d8a)),
  pink('Pink', Color(0xffffa9d0)),
  lilac('Lilac', Color(0xffc3b1ff)),
  sky('Sky', Color(0xff8cc8ff)),
  mint('Mint', Color(0xff8fddb0));

  const Accent(this.label, this.color);
  final String label;
  final Color color;
}

enum MessageSize {
  small('Small', 13.5),
  normal('Normal', 15),
  large('Large', 18),
  huge('Huge', 21);

  const MessageSize(this.label, this.points);
  final String label;
  final double points;
}

/// What is drawn behind messages.
enum Backdrop {
  plain('Plain'),
  dots('Dots'),
  peeps('Peeps');

  const Backdrop(this.label);
  final String label;
}

class Appearance {
  const Appearance({
    this.themeMode = ThemeMode.system,
    this.accent = Accent.yellow,
    this.messageSize = MessageSize.normal,
    this.backdrop = Backdrop.plain,
  });

  factory Appearance.fromJson(Map<String, dynamic> json) => Appearance(
    themeMode:
        ThemeMode.values.asNameMap()[json['themeMode']] ?? ThemeMode.system,
    accent: Accent.values.asNameMap()[json['accent']] ?? Accent.yellow,
    messageSize:
        MessageSize.values.asNameMap()[json['messageSize']] ??
        MessageSize.normal,
    backdrop: Backdrop.values.asNameMap()[json['backdrop']] ?? Backdrop.plain,
  );

  final ThemeMode themeMode;
  final Accent accent;
  final MessageSize messageSize;
  final Backdrop backdrop;

  Appearance copyWith({
    ThemeMode? themeMode,
    Accent? accent,
    MessageSize? messageSize,
    Backdrop? backdrop,
  }) => Appearance(
    themeMode: themeMode ?? this.themeMode,
    accent: accent ?? this.accent,
    messageSize: messageSize ?? this.messageSize,
    backdrop: backdrop ?? this.backdrop,
  );

  Map<String, dynamic> toJson() => {
    'themeMode': themeMode.name,
    'accent': accent.name,
    'messageSize': messageSize.name,
    'backdrop': backdrop.name,
  };
}
