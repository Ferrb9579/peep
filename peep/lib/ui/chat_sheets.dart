import 'package:flutter/material.dart';

import '../models/chat_preferences.dart';
import '../peer.dart';
import '../storage/message_history.dart' show FoundMessage;
import 'interaction_feedback.dart';
import 'peep_theme.dart';
import 'time_format.dart';

Future<T?> showPeepSheet<T>(BuildContext context, WidgetBuilder builder) =>
    showModalBottomSheet<T>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      constraints: const BoxConstraints(maxWidth: 480),
      builder: builder,
    );

class SheetBody extends StatelessWidget {
  const SheetBody({
    super.key,
    required this.title,
    required this.children,
    this.note,
  });

  final String title;
  final String? note;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    padding: EdgeInsets.fromLTRB(
      12,
      0,
      12,
      20 + MediaQuery.viewInsetsOf(context).bottom,
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
          child: Text(title, style: Theme.of(context).textTheme.titleLarge),
        ),
        ...children,
        if (note case final note?)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
            child: Text(note, style: Theme.of(context).textTheme.bodySmall),
          ),
      ],
    ),
  );
}

/// Asks before something that cannot be undone.
Future<bool> confirmAction(
  BuildContext context, {
  required String title,
  required String message,
  required String action,
}) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 400),
          child: Text(message),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            style: TextButton.styleFrom(foregroundColor: context.peep.danger),
            child: Text(action),
          ),
        ],
      ),
    ) ??
    false;

/// Asks for a line of text. [onSubmit] returns a problem to show, or null once
/// done.
Future<void> showTextDialog(
  BuildContext context, {
  required String title,
  required String label,
  required String action,
  required Future<String?> Function(String text) onSubmit,
  String initial = '',
  String? helper,
}) => showDialog<void>(
  context: context,
  builder: (_) => _TextDialog(
    title: title,
    label: label,
    action: action,
    onSubmit: onSubmit,
    initial: initial,
    helper: helper,
  ),
);

class _TextDialog extends StatefulWidget {
  const _TextDialog({
    required this.title,
    required this.label,
    required this.action,
    required this.onSubmit,
    required this.initial,
    required this.helper,
  });

  final String title, label, action, initial;
  final String? helper;
  final Future<String?> Function(String text) onSubmit;

  @override
  State<_TextDialog> createState() => _TextDialogState();
}

class _TextDialogState extends State<_TextDialog> {
  late final _text = TextEditingController(text: widget.initial);
  bool _busy = false;
  String? _problem;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy || _text.text.trim().isEmpty) return;
    setState(() {
      _busy = true;
      _problem = null;
    });
    final problem = await widget.onSubmit(_text.text.trim());
    if (!mounted) return;
    if (problem == null) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _busy = false;
      _problem = problem;
    });
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    scrollable: true,
    content: TextField(
      controller: _text,
      autofocus: true,
      enabled: !_busy,
      onSubmitted: (_) => _submit(),
      decoration: InputDecoration(
        labelText: widget.label,
        helperText: widget.helper,
        helperMaxLines: 4,
        errorText: _problem,
        errorMaxLines: 3,
      ),
    ),
    actions: [
      TextButton(
        onPressed: _busy ? null : () => Navigator.of(context).pop(),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: _busy ? null : _submit,
        child: Text(widget.action),
      ),
    ],
  );
}

/// Asks how long new messages are kept. [onChosen] receives null for ever.
Future<void> showTimerSheet(
  BuildContext context, {
  required Duration? chosen,
  required ValueChanged<Duration?> onChosen,
}) => showPeepSheet(
  context,
  (context) => SheetBody(
    title: 'Disappearing messages',
    note:
        'New messages in this chat are erased from everyone’s device this '
        'long after they were sent or received. Someone could still take a '
        'photo or screenshot.',
    children: [
      for (final choice in timerChoices)
        ListTile(
          selected: choice == chosen,
          title: Text(choice == null ? 'Off' : describeDuration(choice)),
          trailing: choice == chosen ? const Icon(Icons.check_rounded) : null,
          onTap: () {
            Navigator.of(context).pop();
            onChosen(choice);
          },
        ),
    ],
  ),
);

/// Asks which conversation to forward to: a username or a group.
Future<({String? contact, GroupSummary? group})?> pickForwardTarget(
  BuildContext context, {
  required List<String> contacts,
  required List<GroupSummary> groups,
}) => showPeepSheet(
  context,
  (context) => SheetBody(
    title: 'Forward to',
    children: [
      if (contacts.isEmpty && groups.isEmpty)
        const ListTile(title: Text('Start a conversation first.')),
      for (final contact in contacts)
        ListTile(
          leading: PeepAvatar(label: contact, radius: 19),
          title: Text(contact, overflow: TextOverflow.ellipsis),
          onTap: () =>
              Navigator.of(context).pop((contact: contact, group: null)),
        ),
      for (final group in groups)
        ListTile(
          leading: PeepAvatar(label: group.name, radius: 19, group: true),
          title: Text(group.name, overflow: TextOverflow.ellipsis),
          onTap: () => Navigator.of(context).pop((contact: null, group: group)),
        ),
    ],
  ),
);

Future<void> showBlockedPeople(
  BuildContext context, {
  required Listenable changes,
  required Set<String> Function() blocked,
  required ValueChanged<String> onUnblock,
}) => showPeepSheet(
  context,
  (context) => ListenableBuilder(
    listenable: changes,
    builder: (context, _) => SheetBody(
      title: 'Blocked people',
      note: 'They cannot message or call you, and are not told about it.',
      children: [
        if (blocked().isEmpty)
          const ListTile(title: Text('You have not blocked anyone.')),
        for (final contact in blocked().toList()..sort())
          ListTile(
            leading: PeepAvatar(label: contact, radius: 19),
            title: Text(contact, overflow: TextOverflow.ellipsis),
            contentPadding: const EdgeInsets.only(left: 16, right: 4),
            trailing: TextButton(
              onPressed: () => onUnblock(contact),
              child: const Text('Unblock'),
            ),
          ),
      ],
    ),
  ),
);

/// Members of a group and what can be changed about it. Only the owner can
/// remove others.
Future<void> showGroupInfo(
  BuildContext context, {
  required Listenable changes,
  required GroupSummary? Function() group,
  required String username,
  required Future<String?> Function(String name) onRename,
  required Future<String?> Function(List<String> members) onAdd,
  required Future<String?> Function(String member) onRemove,
  required VoidCallback onLeave,
}) => showPeepSheet(
  context,
  (context) => ListenableBuilder(
    listenable: changes,
    builder: (context, _) {
      final current = group();
      if (current == null) {
        return const SheetBody(
          title: 'Group',
          children: [ListTile(title: Text('This group is no longer open.'))],
        );
      }
      final owned = current.owner == username;
      final members = [...current.members]
        ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
      return SheetBody(
        title: current.name,
        children: [
          ListTile(
            leading: const Icon(Icons.edit_outlined),
            title: const Text('Rename group'),
            onTap: () => showTextDialog(
              context,
              title: 'Rename group',
              label: 'Group name',
              action: 'Rename',
              initial: current.name,
              onSubmit: onRename,
            ),
          ),
          ListTile(
            leading: const Icon(Icons.person_add_alt_outlined),
            title: const Text('Add people'),
            onTap: () => showTextDialog(
              context,
              title: 'Add people',
              label: 'Usernames',
              helper: 'Separate usernames with commas',
              action: 'Add',
              onSubmit: (text) => onAdd([
                for (final name in text.split(RegExp(r'[\s,]+')))
                  if (name.isNotEmpty) name.toLowerCase().replaceFirst('@', ''),
              ]),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
            child: Text(
              current.memberCount,
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w600),
            ),
          ),
          for (final member in members)
            ListTile(
              // Puts the icon, not its larger tap area, at the edge.
              contentPadding: owned && member != current.owner
                  ? const EdgeInsets.only(left: 16, right: 4)
                  : null,
              leading: PeepAvatar(label: member, radius: 19),
              title: Text(
                member == username ? '$member (you)' : member,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: member == current.owner
                  ? const Text('Owner')
                  : owned
                  ? IconButton(
                      tooltip: 'Remove $member',
                      color: context.peep.muted,
                      icon: const Icon(Icons.person_remove_outlined),
                      onPressed: () async {
                        if (!await confirmAction(
                          context,
                          title: 'Remove $member?',
                          message:
                              'They will not see anything that is written '
                              'from now on.',
                          action: 'Remove',
                        )) {
                          return;
                        }
                        final problem = await onRemove(member);
                        if (problem != null && context.mounted) {
                          showPeepFeedback(context, problem);
                        }
                      },
                    )
                  : null,
            ),
          ListTile(
            leading: Icon(Icons.logout_rounded, color: context.peep.danger),
            title: Text(
              'Leave group',
              style: TextStyle(color: context.peep.danger),
            ),
            onTap: () {
              Navigator.of(context).pop();
              onLeave();
            },
          ),
        ],
      );
    },
  ),
);

/// A name with a time at the end of its line, as in the list of chats.
class TitleWithTime extends StatelessWidget {
  const TitleWithTime(this.title, this.time, {super.key});

  final String title;
  final DateTime time;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(
        child: Text(
          title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.titleMedium,
        ),
      ),
      const SizedBox(width: 8),
      Text(
        compactTime(context, time),
        style: Theme.of(context).textTheme.bodySmall,
      ),
    ],
  );
}

/// A message found by searching or by its star.
class FoundMessageTile extends StatelessWidget {
  const FoundMessageTile({
    super.key,
    required this.found,
    required this.conversation,
    required this.onTap,
    this.inset = 16,
  });

  final FoundMessage found;
  final double inset;
  final String conversation;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => ListTile(
    contentPadding: EdgeInsets.symmetric(horizontal: inset),
    horizontalTitleGap: 12,
    leading: PeepAvatar(
      radius: 23,
      label: conversation,
      group: found.conversation.startsWith('group:'),
    ),
    title: TitleWithTime(conversation, found.message.sentAt),
    subtitle: Text(
      '${found.message.isLocal ? 'You: ' : ''}${found.message.summary}',
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    ),
    onTap: onTap,
  );
}

Future<void> showStarredMessages(
  BuildContext context, {
  required Future<List<FoundMessage>> messages,
  required String? Function(String conversation) nameOf,
  required ValueChanged<FoundMessage> onOpen,
}) => showPeepSheet(
  context,
  (context) => FutureBuilder(
    future: messages,
    builder: (context, result) => SheetBody(
      title: 'Starred messages',
      children: [
        if (result.hasError)
          const ListTile(title: Text('Could not read your messages.'))
        else if (!result.hasData)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (result.data!.isEmpty)
          const ListTile(
            title: Text('Star a message from its menu to find it here.'),
          )
        else
          for (final found in result.data!)
            FoundMessageTile(
              found: found,
              conversation: nameOf(found.conversation) ?? '',
              onTap: () {
                Navigator.of(context).pop();
                onOpen(found);
              },
            ),
      ],
    ),
  ),
);
