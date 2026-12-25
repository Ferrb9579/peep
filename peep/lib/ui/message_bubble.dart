import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../peer.dart';
import 'interaction_feedback.dart';
import 'peep_theme.dart';

/// Offered in every message menu.
const quickReactions = ['👍', '❤️', '😂', '😮', '😢', '🙏'];

class MessageBubble extends StatefulWidget {
  const MessageBubble({
    super.key,
    required this.message,
    required this.showSender,
    required this.last,
    required this.selectable,
    this.username = '',
    this.onQuote,
    this.onReact,
    this.onEdit,
    this.onDelete,
  });

  final ChatMessage message;
  final bool showSender;

  /// Whether this ends a run, and so carries the tail.
  final bool last;

  /// Pointers select text and get a hover button; touch uses a long press.
  final bool selectable;

  /// The signed-in user, to tell their reactions apart.
  final String username;
  final VoidCallback? onQuote;
  final void Function(ChatMessage message, String emoji)? onReact;
  final void Function(ChatMessage message, String text)? onEdit;
  final void Function(ChatMessage message, {required bool forEveryone})?
  onDelete;

  @override
  State<MessageBubble> createState() => _MessageBubbleState();
}

class _MessageBubbleState extends State<MessageBubble> {
  bool _hovered = false;
  bool _focused = false;
  Offset _pressedAt = Offset.zero;

  ChatMessage get message => widget.message;

  List<PopupMenuEntry<VoidCallback>> _actions(BuildContext context) {
    // Messages from before Peep used identifiers cannot be referred to.
    final known = message.id != null && !message.deleted;
    return [
      if (widget.onReact case final onReact? when known)
        _ReactionRow(
          chosen: message.reactions[widget.username],
          onChosen: (emoji) => onReact(message, emoji),
        ),
      if (!message.deleted)
        PopupMenuItem(value: _copy, child: const Text('Copy message')),
      if (widget.onQuote case final onQuote? when !message.deleted)
        PopupMenuItem(value: onQuote, child: const Text('Quote in reply')),
      if (widget.onEdit != null &&
          known &&
          message.isLocal &&
          message.attachment == null)
        PopupMenuItem(value: _edit, child: const Text('Edit')),
      if (widget.onDelete != null)
        PopupMenuItem(value: _delete, child: const Text('Delete')),
    ];
  }

  Future<void> _edit() async {
    final text = await showDialog<String>(
      context: context,
      builder: (_) => _EditMessageDialog(text: message.text),
    );
    if (mounted && text != null && text != message.text) {
      widget.onEdit!(message, text);
    }
  }

  Future<void> _delete() async {
    final canRecall = message.isLocal && message.id != null && !message.deleted;
    final forEveryone = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete message?'),
        content: Text(
          canRecall
              ? 'Deleting it for everyone also removes it from their devices '
                    'the next time they open this chat. They may have read it '
                    'already.'
              : 'It is only removed from this device.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          // An unsent message has to be recalled, or it would still go out.
          if (message.status != MessageStatus.sending || !canRecall)
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Delete for me'),
            ),
          if (canRecall)
            TextButton(
              onPressed: () => Navigator.of(context).pop(true),
              style: TextButton.styleFrom(foregroundColor: context.peep.danger),
              child: const Text('Delete for everyone'),
            ),
        ],
      ),
    );
    if (mounted && forEveryone != null) {
      widget.onDelete!(message, forEveryone: forEveryone);
    }
  }

  Future<void> _copy() async {
    try {
      await Clipboard.setData(
        ClipboardData(text: message.attachment?.name ?? message.text),
      );
      if (mounted) showPeepFeedback(context, 'Copied to clipboard');
    } catch (_) {
      if (mounted) showPeepFeedback(context, 'Could not copy the message.');
    }
  }

  Future<void> _showActions() async {
    unawaited(HapticFeedback.selectionClick());
    final area = Overlay.of(context).context.findRenderObject()! as RenderBox;
    final action = await showMenu<VoidCallback>(
      context: context,
      position: RelativeRect.fromRect(
        _pressedAt & const Size(1, 1),
        Offset.zero & area.size,
      ),
      items: _actions(context),
    );
    if (mounted) action?.call();
  }

  @override
  Widget build(BuildContext context) {
    final local = message.isLocal;
    const round = Radius.circular(18);
    final tail = widget.last ? const Radius.circular(5) : round;
    final box = Container(
      padding: const EdgeInsets.fromLTRB(14, 9, 12, 9),
      decoration: BoxDecoration(
        color: local ? context.peep.bubble : context.peep.well,
        borderRadius: BorderRadius.only(
          topLeft: round,
          topRight: round,
          bottomLeft: local ? round : tail,
          bottomRight: local ? tail : round,
        ),
      ),
      child: message.deleted ? _deletedNote(context) : _content(context),
    );
    Widget withReactions(Widget bubble) => message.reactions.isEmpty
        ? bubble
        : Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: local
                ? CrossAxisAlignment.end
                : CrossAxisAlignment.start,
            children: [bubble, const SizedBox(height: 4), _reactions(context)],
          );
    return Align(
      alignment: local ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 600),
        child: widget.selectable
            ? MouseRegion(
                onEnter: (_) => setState(() => _hovered = true),
                onExit: (_) => setState(() => _hovered = false),
                child: withReactions(
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (local) _hoverActions(context),
                      Flexible(child: box),
                      if (!local) _hoverActions(context),
                    ],
                  ),
                ),
              )
            : Padding(
                padding: EdgeInsets.only(
                  left: local ? 44 : 0,
                  right: local ? 0 : 44,
                ),
                child: GestureDetector(
                  onTapDown: (details) => _pressedAt = details.globalPosition,
                  onLongPress: _showActions,
                  child: withReactions(box),
                ),
              ),
      ),
    );
  }

  Widget _deletedNote(BuildContext context) => Text(
    'Message deleted',
    style: TextStyle(
      color: message.isLocal
          ? context.peep.onBubble.withValues(alpha: .75)
          : context.peep.muted,
      fontStyle: FontStyle.italic,
    ),
  );

  Widget _reactions(BuildContext context) {
    final people = <String, List<String>>{};
    for (final MapEntry(key: name, value: emoji) in message.reactions.entries) {
      (people[emoji] ??= []).add(name == widget.username ? 'You' : name);
    }
    return Wrap(
      spacing: 4,
      runSpacing: 4,
      children: [
        for (final MapEntry(key: emoji, value: names) in people.entries)
          Semantics(
            container: true,
            button: true,
            label: '$emoji from ${names.join(', ')}',
            onTap: widget.onReact == null
                ? null
                : () => widget.onReact!(message, emoji),
            excludeSemantics: true,
            child: Tooltip(
              message: names.join(', '),
              child: Material(
                color: names.contains('You')
                    ? context.peep.selected
                    : context.peep.well,
                shape: StadiumBorder(
                  side: BorderSide(color: context.peep.border),
                ),
                child: InkWell(
                  customBorder: const StadiumBorder(),
                  onTap: widget.onReact == null
                      ? null
                      : () => widget.onReact!(message, emoji),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 4,
                    ),
                    child: Text(
                      names.length == 1 ? emoji : '$emoji ${names.length}',
                      style: TextStyle(fontSize: 13, color: context.peep.ink),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _hoverActions(BuildContext context) => AnimatedOpacity(
    opacity: _hovered || _focused ? 1 : 0,
    duration: peepMotion(context),
    alwaysIncludeSemantics: true,
    child: Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (focused) => setState(() => _focused = focused),
      child: PopupMenuButton<VoidCallback>(
        tooltip: 'Message actions',
        icon: Icon(
          Icons.more_horiz_rounded,
          size: 20,
          color: context.peep.muted,
        ),
        padding: EdgeInsets.zero,
        style: IconButton.styleFrom(
          minimumSize: const Size(40, 36),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        itemBuilder: _actions,
        onSelected: (action) => action(),
      ),
    ),
  );

  Widget _content(BuildContext context) {
    final local = message.isLocal;
    final ink = local ? context.peep.onBubble : context.peep.ink;
    final attachment = message.attachment;
    final style = TextStyle(
      color: ink,
      fontSize: context.peep.messageSize,
      height: 1.4,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.showSender && !local && message.sender != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 2),
            child: Text(
              message.sender!,
              style: TextStyle(
                color: personTextColor(context, message.sender!),
                fontWeight: FontWeight.w700,
                fontSize: 13,
              ),
            ),
          ),
        // The time sits beside short messages and drops below long ones.
        Wrap(
          alignment: WrapAlignment.end,
          crossAxisAlignment: WrapCrossAlignment.end,
          spacing: 10,
          runSpacing: 2,
          children: [
            if (attachment != null)
              _AttachmentBubble(attachment: attachment, color: ink)
            else
              // On the web, SelectableText exposes an empty field to screen
              // readers, so the text is provided explicitly.
              Semantics(
                container: true,
                label: message.text,
                excludeSemantics: true,
                child: widget.selectable
                    ? SelectableText(message.text, style: style)
                    : Text(message.text, style: style),
              ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Tooltip(
                  message: MaterialLocalizations.of(
                    context,
                  ).formatFullDate(message.sentAt),
                  child: Text(
                    message.edited
                        ? 'Edited ${_compactTime(message.sentAt)}'
                        : _compactTime(message.sentAt),
                    style: TextStyle(
                      color: local
                          ? ink.withValues(alpha: .75)
                          : context.peep.muted,
                      fontSize: 11.5,
                      height: 1.6,
                    ),
                  ),
                ),
                if (local && message.status != null) ...[
                  const SizedBox(width: 4),
                  _DeliveryMark(status: message.status!),
                ],
              ],
            ),
          ],
        ),
      ],
    );
  }
}

/// Emoji side by side in place of a menu item.
class _ReactionRow extends PopupMenuEntry<VoidCallback> {
  const _ReactionRow({required this.chosen, required this.onChosen});

  final String? chosen;
  final ValueChanged<String> onChosen;

  @override
  double get height => 48;

  @override
  bool represents(VoidCallback? value) => false;

  @override
  State<_ReactionRow> createState() => _ReactionRowState();
}

class _ReactionRowState extends State<_ReactionRow> {
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 6),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final emoji in quickReactions)
          IconButton(
            tooltip: emoji == widget.chosen
                ? 'Remove $emoji'
                : 'React with $emoji',
            style: IconButton.styleFrom(
              minimumSize: const Size(40, 40),
              padding: EdgeInsets.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              backgroundColor: emoji == widget.chosen
                  ? context.peep.selected
                  : null,
            ),
            onPressed: () =>
                Navigator.of(context).pop(() => widget.onChosen(emoji)),
            icon: Text(emoji, style: const TextStyle(fontSize: 20)),
          ),
      ],
    ),
  );
}

class _EditMessageDialog extends StatefulWidget {
  const _EditMessageDialog({required this.text});

  final String text;

  @override
  State<_EditMessageDialog> createState() => _EditMessageDialogState();
}

class _EditMessageDialogState extends State<_EditMessageDialog> {
  late final _text = TextEditingController(text: widget.text);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Edit message'),
    content: SizedBox(
      width: 400,
      child: TextField(
        controller: _text,
        autofocus: true,
        minLines: 1,
        maxLines: 8,
        textCapitalization: TextCapitalization.sentences,
        decoration: const InputDecoration(labelText: 'Message text'),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('Cancel'),
      ),
      ValueListenableBuilder(
        valueListenable: _text,
        builder: (context, value, _) => FilledButton(
          onPressed: value.text.trim().isEmpty
              ? null
              : () => Navigator.of(context).pop(_text.text.trim()),
          child: const Text('Save'),
        ),
      ),
    ],
  );
}

class _DeliveryMark extends StatelessWidget {
  const _DeliveryMark({required this.status});

  final MessageStatus status;

  @override
  Widget build(BuildContext context) {
    final (icon, label) = switch (status) {
      MessageStatus.sending => (Icons.schedule_rounded, 'Waiting to send'),
      MessageStatus.sent => (Icons.done_rounded, 'Sent'),
      MessageStatus.delivered => (Icons.done_all_rounded, 'Delivered'),
      MessageStatus.read => (Icons.done_all_rounded, 'Read'),
    };
    return Tooltip(
      message: label,
      child: Icon(
        icon,
        size: 15,
        semanticLabel: label,
        color: status == MessageStatus.read
            ? context.peep.read
            : context.peep.onBubble.withValues(alpha: .7),
      ),
    );
  }
}

class _AttachmentBubble extends StatelessWidget {
  const _AttachmentBubble({required this.attachment, required this.color});

  final AttachmentData attachment;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final mediaHeight = attachment.isVideo ? 220.0 : 48.0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              attachment.isVideo
                  ? Icons.movie_outlined
                  : Icons.audio_file_outlined,
              size: 20,
              color: color,
            ),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                attachment.name,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: color, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          '${attachment.mimeType} • ${_formatBytes(attachment.size)}',
          style: TextStyle(color: color.withValues(alpha: 0.82)),
        ),
        if (attachment.viewType != null) ...[
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: SizedBox(
              width: 460,
              height: mediaHeight,
              child: buildPlatformMediaView(attachment.viewType!),
            ),
          ),
        ],
      ],
    );
  }

  static String _formatBytes(int bytes) {
    if (bytes < 1024) {
      return '$bytes B';
    }
    final kb = bytes / 1024;
    if (kb < 1024) {
      return '${kb.toStringAsFixed(1)} KB';
    }
    final mb = kb / 1024;
    return '${mb.toStringAsFixed(1)} MB';
  }
}

String _compactTime(DateTime time) =>
    '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
