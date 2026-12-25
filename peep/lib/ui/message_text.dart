import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models/message_format.dart';
import 'interaction_feedback.dart';
import 'peep_theme.dart';

final _link = RegExp(r'https?://[^\s<>"]+', caseSensitive: false);

/// Punctuation after a link belongs to the sentence around it.
String _trimLink(String link) {
  var end = link.length;
  while (end > 0) {
    final last = link[end - 1];
    final closesOutside = last == ')' && !link.substring(0, end).contains('(');
    if (!'.,!?;:\'*_~'.contains(last) && !closesOutside) break;
    end--;
  }
  return link.substring(0, end);
}

List<Uri> linksIn(String text) => [
  for (final match in _link.allMatches(text))
    if (Uri.tryParse(_trimLink(match[0]!)) case final link?
        when link.host.isNotEmpty)
      link,
];

Future<void> openLink(BuildContext context, Uri link) async {
  var opened = false;
  try {
    opened = await launchUrl(link, mode: LaunchMode.externalApplication);
  } catch (_) {
    // Reported below.
  }
  if (!opened && context.mounted) {
    showPeepFeedback(context, 'Could not open the link.');
  }
}

/// Splits [text] into styled pieces. [linkTo] provides what a tap does.
List<InlineSpan> formatMessage(
  String text, {
  required GestureRecognizer Function(Uri link) linkTo,
}) {
  List<InlineSpan> format(String text, TextStyle style) {
    final spans = <InlineSpan>[];
    var end = 0;
    for (final match in messageFormat.allMatches(text)) {
      if (match.start > end) {
        spans.add(
          TextSpan(text: text.substring(end, match.start), style: style),
        );
      }
      final (inner, change) = switch (match) {
        _ when match[1] != null => (
          match[1]!,
          const TextStyle(fontWeight: FontWeight.w700),
        ),
        _ when match[2] != null => (
          match[2]!,
          const TextStyle(fontStyle: FontStyle.italic),
        ),
        _ when match[3] != null => (
          match[3]!,
          const TextStyle(decoration: TextDecoration.lineThrough),
        ),
        _ => (match[4]!, null),
      };
      change == null
          ? spans.add(
              TextSpan(
                text: inner,
                style: style.merge(const TextStyle(fontFamily: 'monospace')),
              ),
            )
          : spans.addAll(format(inner, style.merge(change)));
      end = match.end;
    }
    if (end < text.length) {
      spans.add(TextSpan(text: text.substring(end), style: style));
    }
    return spans;
  }

  final spans = <InlineSpan>[];
  var end = 0;
  for (final match in _link.allMatches(text)) {
    final shown = _trimLink(match[0]!);
    final link = Uri.tryParse(shown);
    if (link == null || link.host.isEmpty) continue;
    spans
      ..addAll(format(text.substring(end, match.start), const TextStyle()))
      ..add(
        TextSpan(
          text: shown,
          style: const TextStyle(decoration: TextDecoration.underline),
          recognizer: linkTo(link),
          mouseCursor: SystemMouseCursors.click,
        ),
      );
    end = match.start + shown.length;
  }
  return spans..addAll(format(text.substring(end), const TextStyle()));
}

/// The words of a message, with links and simple formatting.
class MessageText extends StatefulWidget {
  const MessageText(
    this.text, {
    super.key,
    required this.color,
    required this.selectable,
  });

  final String text;
  final Color color;
  final bool selectable;

  @override
  State<MessageText> createState() => _MessageTextState();
}

class _MessageTextState extends State<MessageText> {
  final _recognizers = <GestureRecognizer>[];
  late TextSpan _span = _format();

  TextSpan _format() => TextSpan(
    children: formatMessage(
      widget.text,
      linkTo: (link) {
        final tap = TapGestureRecognizer()
          ..onTap = () => openLink(context, link);
        _recognizers.add(tap);
        return tap;
      },
    ),
  );

  void _release() {
    for (final recognizer in _recognizers) {
      recognizer.dispose();
    }
    _recognizers.clear();
  }

  @override
  void didUpdateWidget(MessageText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text) {
      _release();
      _span = _format();
    }
  }

  @override
  void dispose() {
    _release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(
      color: widget.color,
      fontSize: context.peep.messageSize,
      height: 1.4,
    );
    // On the web, SelectableText exposes an empty field to screen readers, so
    // the text is provided explicitly. The message menu opens links.
    return Semantics(
      container: true,
      label: widget.text,
      excludeSemantics: true,
      child: widget.selectable
          ? SelectableText.rich(_span, style: style)
          : Text.rich(_span, style: style),
    );
  }
}
