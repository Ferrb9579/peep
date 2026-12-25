import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/appearance.dart';
import '../models/call_session.dart';
import '../models/chat_preferences.dart';
import '../peer.dart';
import '../storage/message_history.dart' show FoundMessage;
import 'appearance_sheet.dart';
import 'chat_sheets.dart';
import 'interaction_feedback.dart';
import 'peep_theme.dart';
import 'time_format.dart';

/// View model for one direct-conversation row in the unified inbox.
class ChatListEntry {
  const ChatListEntry({
    required this.contactUsername,
    required this.lastText,
    required this.updatedAt,
    required this.unreadCount,
    this.displayTime,
  });

  final String contactUsername;
  final String lastText;
  final DateTime updatedAt;
  final int unreadCount;
  final String? displayTime;
}

class MessengerHome extends StatefulWidget {
  const MessengerHome({
    super.key,
    required this.signalingController,
    required this.contactController,
    required this.groupNameController,
    required this.groupMembersController,
    required this.session,
    required this.chatEntries,
    required this.groups,
    required this.callHistory,
    required this.connecting,
    required this.groupsBusy,
    required this.onConnect,
    required this.onOpenChatEntry,
    required this.onCreateGroup,
    required this.onOpenGroup,
    required this.onRefreshGroups,
    required this.onSignOut,
    required this.logs,
    required this.onMediaSettings,
    this.appearance = const Appearance(),
    this.onAppearance,
    this.preferences = const ChatPreferences(),
    this.onPreferences,
    this.onChangePassword,
    this.onServerChanged,
    this.detail,
    this.selectedKey,
    this.chatActions,
    this.onSearchMessages,
    this.onOpenFound,
    this.nameOf,
    this.onShowStarred,
    this.onShowBlocked,
    this.onShowDevices,
    this.onShowBackup,
    this.appLockEnabled = false,
    this.onAppLock,
  });

  final TextEditingController signalingController;
  final TextEditingController contactController;
  final TextEditingController groupNameController;
  final TextEditingController groupMembersController;
  final AuthSession session;
  final List<ChatListEntry> chatEntries;
  final List<GroupSummary> groups;
  final List<CallHistoryEntry> callHistory;
  final bool connecting;
  final bool groupsBusy;
  final VoidCallback onConnect;
  final ValueChanged<ChatListEntry> onOpenChatEntry;
  final ValueChanged<GroupSummary> onOpenGroup;
  final Future<String?> Function() onCreateGroup;
  final Future<void> Function() onRefreshGroups;
  final VoidCallback onSignOut;
  final List<String> logs;
  final VoidCallback onMediaSettings;
  final Appearance appearance;
  final ValueChanged<Appearance>? onAppearance;
  final ChatPreferences preferences;
  final ValueChanged<ChatPreferences>? onPreferences;

  /// Returns a problem to show in the form, or null once changed.
  final Future<String?> Function(String current, String replacement)?
  onChangePassword;

  /// Called after the user saved a different server address.
  final VoidCallback? onServerChanged;

  /// The open conversation. It sits beside the list on wide windows and
  /// covers it on narrow ones.
  final Widget? detail;

  /// The contact username or group id shown in [detail].
  final String? selectedKey;

  /// Further actions for a chat's menu, given its username or `group:<id>`.
  final Map<String, VoidCallback> Function(String chat)? chatActions;

  /// Looks through the messages of every conversation.
  final Future<List<FoundMessage>> Function(String query)? onSearchMessages;
  final ValueChanged<FoundMessage>? onOpenFound;
  final String? Function(String conversation)? nameOf;
  final VoidCallback? onShowStarred;
  final VoidCallback? onShowBlocked;
  final VoidCallback? onShowDevices;
  final VoidCallback? onShowBackup;
  final bool appLockEnabled;
  final VoidCallback? onAppLock;

  @override
  State<MessengerHome> createState() => _MessengerHomeState();
}

enum _Filter { all, unread, groups }

class _MessengerHomeState extends State<MessengerHome> {
  final _searchController = TextEditingController();
  final _searchFocus = FocusNode(debugLabel: 'Search conversations');
  bool _refreshing = false;
  int _tabIndex = 0;
  String _searchQuery = '';
  _Filter _filter = _Filter.all;
  bool _archiveOpen = false;
  List<FoundMessage> _found = const [];
  Timer? _searchDelay;

  @override
  void dispose() {
    _searchDelay?.cancel();
    _searchController.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_refreshing || widget.groupsBusy) return;
    setState(() => _refreshing = true);
    try {
      await widget.onRefreshGroups();
    } catch (_) {
      if (mounted) {
        showPeepFeedback(context, 'Could not refresh. Please try again.');
      }
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  void _focusSearch() {
    setState(() => _tabIndex = 0);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _searchFocus.requestFocus();
    });
  }

  void _showNewChat() {
    showDialog<void>(
      context: context,
      builder: (_) => _NewMessageDialog(
        controller: widget.contactController,
        username: widget.session.username,
        busy: widget.connecting,
        onConnect: widget.onConnect,
      ),
    );
  }

  void _showNewGroup() {
    showDialog<void>(
      context: context,
      builder: (context) => _NewGroupDialog(
        groupNameController: widget.groupNameController,
        groupMembersController: widget.groupMembersController,
        onCreate: widget.onCreateGroup,
      ),
    );
  }

  Future<void> _showConnectionSettings() async {
    final before = widget.signalingController.text;
    await showDialog<void>(
      context: context,
      builder: (_) =>
          _ConnectionSettingsDialog(controller: widget.signalingController),
    );
    if (mounted && widget.signalingController.text != before) {
      widget.onServerChanged?.call();
    }
  }

  void _showChangePassword() {
    showDialog<void>(
      context: context,
      builder: (_) => ChangePasswordDialog(onSubmit: widget.onChangePassword!),
    );
  }

  bool _matchesSearch(String title, String subtitle) {
    final query = _searchQuery.trim().toLowerCase();
    if (query.isEmpty) return true;
    return title.toLowerCase().contains(query) ||
        subtitle.toLowerCase().contains(query);
  }

  void _clearSearch() {
    _searchController.clear();
    _search('');
  }

  void _search(String query) {
    setState(() {
      _searchQuery = query;
      if (query.trim().length < 2) _found = const [];
    });
    _searchDelay?.cancel();
    final search = widget.onSearchMessages;
    if (search == null || query.trim().length < 2) return;
    _searchDelay = Timer(const Duration(milliseconds: 250), () async {
      try {
        final found = await search(query);
        if (mounted && _searchQuery == query) {
          setState(() => _found = found.take(30).toList());
        }
      } catch (_) {
        if (mounted) showPeepFeedback(context, 'Could not search messages.');
      }
    });
  }

  /// Archived chats come back while they have something new to read.
  bool _archived(String chat, int unread) =>
      widget.preferences.archived.contains(chat) &&
      (unread == 0 || widget.preferences.muted.contains(chat));

  /// Whether the current list includes a chat. A search finds all of them.
  bool _inList(String chat, int unread) =>
      _searchQuery.trim().isNotEmpty || _archived(chat, unread) == _archiveOpen;

  void _resetFilters() {
    _clearSearch();
    setState(() => _filter = _Filter.all);
  }

  /// The search text, if it could be the username of someone new.
  String? get _newContact {
    final query = _searchQuery.trim().toLowerCase().replaceFirst('@', '');
    final known =
        query == widget.session.username.toLowerCase() ||
        widget.chatEntries.any(
          (entry) => entry.contactUsername.toLowerCase() == query,
        );
    return known || !RegExp(r'^[a-z0-9_-]{3,32}$').hasMatch(query)
        ? null
        : query;
  }

  Widget _inbox() {
    final entries = [
      if (_filter != _Filter.groups)
        for (final entry in widget.chatEntries)
          if ((_filter == _Filter.all || entry.unreadCount > 0) &&
              _inList(entry.contactUsername, entry.unreadCount) &&
              _matchesSearch(entry.contactUsername, entry.lastText))
            entry,
    ];
    final groups = [
      for (final group in widget.groups)
        if ((_filter != _Filter.unread || group.unreadCount > 0) &&
            _inList(_groupKey(group), group.unreadCount) &&
            _matchesSearch(group.name, group.members.join(' ')))
          group,
    ];
    final newContact = _newContact;
    final isNew = widget.chatEntries.isEmpty && widget.groups.isEmpty;
    final pinned = widget.preferences.pinned;
    final archivedCount =
        widget.chatEntries
            .where((e) => _archived(e.contactUsername, e.unreadCount))
            .length +
        widget.groups
            .where((g) => _archived(_groupKey(g), g.unreadCount))
            .length;
    bool entryPinned(ChatListEntry entry) =>
        pinned.contains(entry.contactUsername);
    bool groupPinned(GroupSummary group) => pinned.contains(_groupKey(group));
    final rows = [
      if (entries.any(entryPinned) || groups.any(groupPinned)) ...[
        _sectionLabel('Pinned'),
        for (final entry in entries.where(entryPinned)) _entryTile(entry),
        for (final group in groups.where(groupPinned)) _groupTile(group),
        if (!entries.every(entryPinned)) _sectionLabel('Chats'),
      ],
      for (final entry in entries)
        if (!entryPinned(entry)) _entryTile(entry),
      if (entries.isNotEmpty && !groups.every(groupPinned))
        _sectionLabel('Groups'),
      for (final group in groups)
        if (!groupPinned(group)) _groupTile(group),
      if (newContact != null) ...[
        if (entries.isNotEmpty || groups.isNotEmpty)
          _sectionLabel('Someone new'),
        ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 12),
          horizontalTitleGap: 12,
          leading: PeepAvatar(label: newContact, radius: 23),
          title: Text('Message @$newContact'),
          onTap: widget.connecting
              ? null
              : () {
                  widget.contactController.text = newContact;
                  _clearSearch();
                  widget.onConnect();
                },
        ),
      ],
      if (_found.isNotEmpty) ...[
        _sectionLabel('Messages'),
        for (final found in _found)
          FoundMessageTile(
            inset: 12,
            found: found,
            conversation: widget.nameOf?.call(found.conversation) ?? '',
            onTap: () => widget.onOpenFound?.call(found),
          ),
      ],
      if (archivedCount > 0 && !_archiveOpen && _searchQuery.trim().isEmpty)
        ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 12),
          horizontalTitleGap: 12,
          leading: SizedBox(
            width: 46,
            child: Icon(Icons.archive_outlined, color: context.peep.muted),
          ),
          title: Text(
            'Archived',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          trailing: Text(
            '$archivedCount',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          onTap: () => setState(() {
            _archiveOpen = true;
            _filter = _Filter.all;
          }),
        ),
    ];
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
          child: TextField(
            controller: _searchController,
            focusNode: _searchFocus,
            onChanged: _search,
            textInputAction: TextInputAction.search,
            decoration: InputDecoration(
              hintText: 'Search or enter a username',
              filled: true,
              fillColor: context.peep.well,
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(vertical: 12),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide.none,
              ),
              prefixIcon: const Icon(Icons.search_rounded, size: 20),
              suffixIcon: _searchQuery.isEmpty
                  ? null
                  : IconButton(
                      tooltip: 'Clear search',
                      onPressed: _clearSearch,
                      icon: const Icon(Icons.close_rounded, size: 20),
                    ),
            ),
          ),
        ),
        if (_archiveOpen)
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 0, 16, 6),
            child: Row(
              children: [
                IconButton(
                  tooltip: 'Back to chats',
                  onPressed: () => setState(() => _archiveOpen = false),
                  icon: const Icon(Icons.arrow_back_rounded),
                ),
                const SizedBox(width: 4),
                Text(
                  'Archived',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ],
            ),
          )
        else
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 8, 6),
            child: Row(
              children: [
                Expanded(
                  child: Wrap(
                    spacing: 6,
                    children: [
                      for (final (filter, label) in const [
                        (_Filter.all, 'All'),
                        (_Filter.unread, 'Unread'),
                        (_Filter.groups, 'Groups'),
                      ])
                        ChoiceChip(
                          label: Text(label),
                          selected: _filter == filter,
                          onSelected: (_) => setState(() => _filter = filter),
                        ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: 'Refresh conversations',
                  onPressed: widget.groupsBusy || _refreshing ? null : _refresh,
                  icon: Icon(
                    Icons.refresh_rounded,
                    size: 20,
                    color: context.peep.muted,
                  ),
                ),
              ],
            ),
          ),
        SizedBox(
          height: 2,
          child: widget.connecting || widget.groupsBusy || _refreshing
              ? const LinearProgressIndicator(minHeight: 2)
              : null,
        ),
        Expanded(
          child: rows.isEmpty
              ? PeepEmpty(
                  title: isNew
                      ? 'No messages yet'
                      : _archiveOpen
                      ? 'No archived chats'
                      : 'Nothing here',
                  message: isNew
                      ? 'You need a friend’s username to write to them.'
                      : _archiveOpen
                      ? 'Archive a chat from its menu to keep it here.'
                      : 'No conversation matches this search and filter.',
                  action: isNew
                      ? FilledButton(
                          onPressed: _showNewChat,
                          child: const Text('Start a conversation'),
                        )
                      : _archiveOpen
                      ? null
                      : TextButton(
                          onPressed: _resetFilters,
                          child: const Text('Reset filters'),
                        ),
                )
              : RefreshIndicator(
                  onRefresh: _refresh,
                  child: ListView.separated(
                    physics: const AlwaysScrollableScrollPhysics(),
                    keyboardDismissBehavior:
                        ScrollViewKeyboardDismissBehavior.onDrag,
                    padding: const EdgeInsets.fromLTRB(8, 4, 8, 16),
                    itemCount: rows.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 2),
                    itemBuilder: (_, index) => rows[index],
                  ),
                ),
        ),
      ],
    );
  }

  static String _groupKey(GroupSummary group) => 'group:${group.id}';

  Widget _entryTile(ChatListEntry entry) => _ConversationTile.direct(
    entry: entry,
    selected: widget.selectedKey == entry.contactUsername,
    muted: widget.preferences.muted.contains(entry.contactUsername),
    actions: _chatActions(entry.contactUsername),
    onTap: widget.connecting ? null : () => widget.onOpenChatEntry(entry),
  );

  Widget _groupTile(GroupSummary group) => _ConversationTile.group(
    group: group,
    selected: widget.selectedKey == group.id,
    muted: widget.preferences.muted.contains(_groupKey(group)),
    actions: _chatActions(_groupKey(group)),
    onTap: widget.groupsBusy ? null : () => widget.onOpenGroup(group),
  );

  Map<String, VoidCallback> _chatActions(String chat) {
    final further = widget.chatActions?.call(chat) ?? const {};
    final onPreferences = widget.onPreferences;
    if (onPreferences == null) return further;
    final chosen = widget.preferences;
    return {
      chosen.pinned.contains(chat) ? 'Unpin' : 'Pin': () =>
          onPreferences(chosen.copyWith(pinned: toggled(chosen.pinned, chat))),
      chosen.muted.contains(chat) ? 'Unmute' : 'Mute': () =>
          onPreferences(chosen.copyWith(muted: toggled(chosen.muted, chat))),
      chosen.archived.contains(chat) ? 'Unarchive' : 'Archive': () =>
          onPreferences(
            chosen.copyWith(archived: toggled(chosen.archived, chat)),
          ),
      ...further,
    };
  }

  Widget _sectionLabel(String label) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 14, 12, 6),
    child: Text(
      label,
      style: Theme.of(
        context,
      ).textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w600),
    ),
  );

  Widget _calls() {
    if (widget.callHistory.isEmpty) {
      return const PeepEmpty(
        title: 'No calls yet',
        message: 'Open a chat and tap the phone to call.',
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 16),
      itemCount: widget.callHistory.length,
      itemBuilder: (context, index) {
        final call = widget.callHistory[index];
        return ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 12),
          horizontalTitleGap: 12,
          leading: PeepAvatar(label: call.title, radius: 23),
          title: TitleWithTime(call.title, call.startedAt),
          subtitle: Row(
            children: [
              Icon(
                call.outgoing
                    ? Icons.call_made_rounded
                    : Icons.call_received_rounded,
                size: 15,
                color: context.peep.muted,
                semanticLabel: call.outgoing ? 'Outgoing' : 'Incoming',
              ),
              const SizedBox(width: 5),
              Flexible(
                child: Text(call.subtitle, overflow: TextOverflow.ellipsis),
              ),
            ],
          ),
        );
      },
    );
  }

  void _showSettingsInfo(String title, String message) {
    showDialog<void>(
      context: context,
      builder: (context) => _MessengerDialog(
        title: title,
        actionLabel: 'Done',
        onAction: () => Navigator.of(context).pop(),
        child: Text(message),
      ),
    );
  }

  void _showActivity() => showDialog<void>(
    context: context,
    builder: (context) => _MessengerDialog(
      title: 'Connection activity',
      actionLabel: 'Done',
      onAction: () => Navigator.of(context).pop(),
      child: SizedBox(
        width: 400,
        height: 220,
        child: ListView(
          children: [
            for (final log in widget.logs.reversed)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Text(log, style: const TextStyle(fontSize: 13)),
              ),
          ],
        ),
      ),
    ),
  );

  Widget _settings() => ListView(
    padding: const EdgeInsets.fromLTRB(8, 4, 8, 24),
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
        child: Row(
          children: [
            PeepAvatar(label: widget.session.username, radius: 30),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '@${widget.session.username}',
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  Text(
                    widget.session.email,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: context.peep.muted),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
      if (widget.onAppearance case final onAppearance?)
        _SettingsTile(
          icon: Icons.palette_outlined,
          title: 'Appearance',
          onTap: () => showAppearanceSheet(
            context,
            appearance: widget.appearance,
            onChanged: onAppearance,
          ),
        ),
      if (widget.onShowStarred case final onShowStarred?)
        _SettingsTile(
          icon: Icons.star_outline_rounded,
          title: 'Starred messages',
          onTap: onShowStarred,
        ),
      if (widget.onShowDevices case final onShowDevices?)
        _SettingsTile(
          icon: Icons.devices_rounded,
          title: 'Devices',
          onTap: onShowDevices,
        ),
      if (widget.onShowBackup case final onShowBackup?)
        _SettingsTile(
          icon: Icons.cloud_upload_outlined,
          title: 'Backup',
          onTap: onShowBackup,
        ),
      _sectionLabel('Privacy and account'),
      _SettingsTile(
        icon: Icons.lock_outline_rounded,
        title: 'How Peep protects you',
        onTap: () => _showSettingsInfo(
          'How Peep protects you',
          'Messages, attachments and group chats are end-to-end encrypted with '
              'X25519 and post-quantum ML-KEM-768 keys that only your '
              'devices have.\n\n'
              'One-to-one calls are encrypted between the two devices. Group '
              'call audio and video passes through your Peep server, which '
              'could access it.\n\n'
              'Open a chat and tap the lock to verify a contact.',
        ),
      ),
      if (widget.onPreferences case final onPreferences?) ...[
        SwitchListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 12),
          secondary: const Icon(Icons.done_all_rounded),
          title: const Text('Read receipts'),
          subtitle: const Text('Let people see what you have read'),
          value: widget.preferences.readReceipts,
          onChanged: (value) =>
              onPreferences(widget.preferences.copyWith(readReceipts: value)),
        ),
        SwitchListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 12),
          secondary: const Icon(Icons.keyboard_outlined),
          title: const Text('Typing indicator'),
          subtitle: const Text('Let people see when you are typing'),
          value: widget.preferences.typingIndicators,
          onChanged: (value) => onPreferences(
            widget.preferences.copyWith(typingIndicators: value),
          ),
        ),
      ],
      if (widget.onAppLock case final onAppLock?)
        SwitchListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 12),
          secondary: const Icon(Icons.pin_outlined),
          title: const Text('App lock'),
          subtitle: const Text('Ask for a PIN to open Peep'),
          value: widget.appLockEnabled,
          onChanged: (_) => onAppLock(),
        ),
      if (widget.onShowBlocked case final onShowBlocked?)
        _SettingsTile(
          icon: Icons.block_rounded,
          title: 'Blocked people',
          onTap: onShowBlocked,
        ),
      if (widget.onChangePassword != null)
        _SettingsTile(
          icon: Icons.key_outlined,
          title: 'Change password',
          onTap: _showChangePassword,
        ),
      _sectionLabel('Calls and connection'),
      _SettingsTile(
        icon: Icons.tune_rounded,
        title: 'Call & media quality',
        onTap: widget.onMediaSettings,
      ),
      _SettingsTile(
        icon: Icons.dns_outlined,
        title: 'Connection settings',
        onTap: _showConnectionSettings,
      ),
      _SettingsTile(
        icon: Icons.receipt_long_outlined,
        title: 'Connection activity',
        onTap: _showActivity,
      ),
      const Padding(
        padding: EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Divider(),
      ),
      _SettingsTile(
        icon: Icons.logout_rounded,
        title: 'Sign out',
        destructive: true,
        onTap: widget.connecting ? null : widget.onSignOut,
      ),
    ],
  );

  static const _tabs = [
    (Icons.chat_bubble_outline_rounded, Icons.chat_bubble_rounded, 'Chats'),
    (Icons.call_outlined, Icons.call_rounded, 'Calls'),
    (Icons.settings_outlined, Icons.settings_rounded, 'Settings'),
  ];

  bool get _hasUnread =>
      widget.chatEntries.any(
        (entry) =>
            entry.unreadCount > 0 &&
            !widget.preferences.muted.contains(entry.contactUsername),
      ) ||
      widget.groups.any(
        (group) =>
            group.unreadCount > 0 &&
            !widget.preferences.muted.contains(_groupKey(group)),
      );

  Widget _tabIcon(int index, {required bool selected}) {
    final (outlined, filled, _) = _tabs[index];
    return Badge(
      isLabelVisible: index == 0 && _hasUnread,
      backgroundColor: context.peep.danger,
      smallSize: 8,
      child: Icon(selected ? filled : outlined),
    );
  }

  /// The header and content of the current tab.
  Widget _pane() => Column(
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 14, 12, 10),
        child: SizedBox(
          height: 44,
          child: Row(
            children: [
              Expanded(
                child: Text(
                  _tabs[_tabIndex].$3,
                  style: Theme.of(context).textTheme.headlineSmall,
                ),
              ),
              if (_tabIndex == 0)
                PopupMenuButton<VoidCallback>(
                  tooltip: 'New conversation',
                  icon: const Icon(Icons.edit_square),
                  style: IconButton.styleFrom(
                    backgroundColor: context.peep.accent,
                    foregroundColor: PeepColors.ink,
                    iconSize: 20,
                  ),
                  position: PopupMenuPosition.under,
                  onSelected: (action) => action(),
                  itemBuilder: (_) => [
                    PopupMenuItem(
                      value: _showNewChat,
                      enabled: !widget.connecting,
                      child: const Text('New message'),
                    ),
                    PopupMenuItem(
                      value: _showNewGroup,
                      enabled: !widget.groupsBusy,
                      child: const Text('New group'),
                    ),
                  ],
                ),
            ],
          ),
        ),
      ),
      Expanded(
        child: AnimatedSwitcher(
          duration: peepMotion(context),
          child: KeyedSubtree(
            key: ValueKey(_tabIndex),
            child: switch (_tabIndex) {
              0 => _inbox(),
              1 => _calls(),
              _ => _settings(),
            },
          ),
        ),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final wide = constraints.maxWidth >= 860;
      final detail = widget.detail;
      return CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.keyK, control: true):
              _focusSearch,
          const SingleActivator(LogicalKeyboardKey.keyK, meta: true):
              _focusSearch,
          const SingleActivator(LogicalKeyboardKey.escape): () {
            _clearSearch();
            _searchFocus.unfocus();
          },
        },
        child: Focus(
          autofocus: true,
          child: Material(
            color: context.peep.surface,
            child: wide
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _rail(),
                      SizedBox(
                        width: (constraints.maxWidth * .3).clamp(300, 380),
                        child: _pane(),
                      ),
                      const VerticalDivider(width: 1),
                      Expanded(
                        child:
                            detail ??
                            const PeepEmpty(
                              title: 'No chat open',
                              message: 'Pick one from the list to read it.',
                            ),
                      ),
                    ],
                  )
                : detail ??
                      Column(
                        children: [
                          Expanded(child: _pane()),
                          const Divider(height: 1),
                          NavigationBar(
                            selectedIndex: _tabIndex,
                            onDestinationSelected: (index) =>
                                setState(() => _tabIndex = index),
                            destinations: [
                              for (final (index, tab) in _tabs.indexed)
                                NavigationDestination(
                                  icon: _tabIcon(index, selected: false),
                                  selectedIcon: _tabIcon(index, selected: true),
                                  label: tab.$3,
                                ),
                            ],
                          ),
                        ],
                      ),
          ),
        ),
      );
    },
  );

  Widget _rail() => Container(
    width: 84,
    color: context.peep.well,
    padding: const EdgeInsets.symmetric(vertical: 20),
    // Scrolls when large text or a short window leaves too little room.
    child: SingleChildScrollView(
      child: Column(
        children: [
          const PeepMark(width: 44),
          const SizedBox(height: 24),
          for (final (index, tab) in _tabs.indexed)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 8),
              child: Semantics(
                selected: _tabIndex == index,
                button: true,
                child: InkWell(
                  borderRadius: BorderRadius.circular(14),
                  onTap: () => setState(() => _tabIndex = index),
                  child: SizedBox(
                    width: double.infinity,
                    child: Column(
                      children: [
                        AnimatedContainer(
                          duration: peepMotion(context),
                          width: 52,
                          height: 34,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: _tabIndex == index
                                ? context.peep.accent
                                : context.peep.accent.withValues(alpha: 0),
                            borderRadius: BorderRadius.circular(17),
                          ),
                          child: IconTheme.merge(
                            data: IconThemeData(
                              size: 21,
                              color: _tabIndex == index
                                  ? PeepColors.ink
                                  : context.peep.muted,
                            ),
                            child: _tabIcon(
                              index,
                              selected: _tabIndex == index,
                            ),
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          tab.$3,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: _tabIndex == index
                                ? context.peep.ink
                                : context.peep.muted,
                          ),
                        ),
                        const SizedBox(height: 4),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    ),
  );
}

class _NewMessageDialog extends StatefulWidget {
  const _NewMessageDialog({
    required this.controller,
    required this.username,
    required this.busy,
    required this.onConnect,
  });
  final TextEditingController controller;
  final String username;
  final bool busy;
  final VoidCallback onConnect;
  @override
  State<_NewMessageDialog> createState() => _NewMessageDialogState();
}

class _NewMessageDialogState extends State<_NewMessageDialog> {
  final _form = GlobalKey<FormState>();
  void _connect() {
    if (widget.busy || !_form.currentState!.validate()) return;
    Navigator.of(context).pop();
    widget.onConnect();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('New message'),
    scrollable: true,
    content: Form(
      key: _form,
      child: TextFormField(
        controller: widget.controller,
        autofocus: true,
        enabled: !widget.busy,
        autocorrect: false,
        textInputAction: TextInputAction.done,
        onFieldSubmitted: (_) => _connect(),
        validator: (value) {
          final username = value?.trim().toLowerCase() ?? '';
          if (!RegExp(r'^[a-z0-9_-]{3,32}$').hasMatch(username)) {
            return 'Enter a valid username (3–32 characters).';
          }
          if (username == widget.username.toLowerCase()) {
            return 'Choose someone other than yourself.';
          }
          return null;
        },
        decoration: const InputDecoration(
          labelText: 'Username',
          hintText: 'e.g. alex',
          prefixIcon: Icon(Icons.alternate_email_rounded),
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: widget.busy ? null : _connect,
        child: Text(widget.busy ? 'Connecting…' : 'Next'),
      ),
    ],
  );
}

class _NewGroupDialog extends StatefulWidget {
  const _NewGroupDialog({
    required this.groupNameController,
    required this.groupMembersController,
    required this.onCreate,
  });

  final TextEditingController groupNameController;
  final TextEditingController groupMembersController;
  final Future<String?> Function() onCreate;

  @override
  State<_NewGroupDialog> createState() => _NewGroupDialogState();
}

class _NewGroupDialogState extends State<_NewGroupDialog> {
  bool _creating = false;
  String? _error;

  Future<void> _create() async {
    if (_creating) return;
    setState(() {
      _creating = true;
      _error = null;
    });
    String? error;
    try {
      error = await widget.onCreate();
    } catch (_) {
      error = 'Could not create the group. Please try again.';
    }
    if (!mounted) return;
    if (error == null) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _creating = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('New group'),
    scrollable: true,
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        TextField(
          controller: widget.groupNameController,
          autofocus: true,
          enabled: !_creating,
          textInputAction: TextInputAction.next,
          decoration: const InputDecoration(labelText: 'Group name'),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: widget.groupMembersController,
          minLines: 2,
          maxLines: 3,
          enabled: !_creating,
          decoration: const InputDecoration(
            labelText: 'Member usernames',
            hintText: 'alex, maya, sam',
            helperText: 'Separate usernames with commas',
          ),
        ),
        if (_error != null) ...[
          const SizedBox(height: 12),
          Semantics(
            liveRegion: true,
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          ),
        ],
      ],
    ),
    actions: [
      TextButton(
        onPressed: _creating ? null : () => Navigator.of(context).pop(),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: _creating ? null : _create,
        child: Text(_creating ? 'Creating…' : 'Create'),
      ),
    ],
  );
}

class ChangePasswordDialog extends StatefulWidget {
  const ChangePasswordDialog({super.key, required this.onSubmit});

  final Future<String?> Function(String current, String replacement) onSubmit;

  @override
  State<ChangePasswordDialog> createState() => _ChangePasswordDialogState();
}

class _ChangePasswordDialogState extends State<ChangePasswordDialog> {
  final _form = GlobalKey<FormState>();
  final _current = TextEditingController();
  final _replacement = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _current.dispose();
    _replacement.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy || !_form.currentState!.validate()) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final error = await widget.onSubmit(_current.text, _replacement.text);
    if (!mounted) return;
    if (error == null) {
      showPeepFeedback(context, 'Password changed. Other devices signed out.');
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _busy = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Change password'),
    scrollable: true,
    content: Form(
      key: _form,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextFormField(
            controller: _current,
            autofocus: true,
            obscureText: true,
            enabled: !_busy,
            textInputAction: TextInputAction.next,
            autofillHints: const [AutofillHints.password],
            validator: (value) =>
                value == null || value.isEmpty ? 'Enter your password.' : null,
            decoration: const InputDecoration(labelText: 'Current password'),
          ),
          const SizedBox(height: 12),
          TextFormField(
            controller: _replacement,
            obscureText: true,
            enabled: !_busy,
            textInputAction: TextInputAction.done,
            onFieldSubmitted: (_) => _submit(),
            autofillHints: const [AutofillHints.newPassword],
            validator: (value) => value == null || value.length < 8
                ? 'Use at least 8 characters.'
                : null,
            decoration: const InputDecoration(labelText: 'New password'),
          ),
          if (_error case final error?) ...[
            const SizedBox(height: 12),
            Semantics(
              liveRegion: true,
              child: Text(error, style: TextStyle(color: context.peep.danger)),
            ),
          ],
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: _busy ? null : () => Navigator.of(context).pop(),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: _busy ? null : _submit,
        child: Text(_busy ? 'Saving…' : 'Change'),
      ),
    ],
  );
}

class _ConnectionSettingsDialog extends StatefulWidget {
  const _ConnectionSettingsDialog({required this.controller});
  final TextEditingController controller;

  @override
  State<_ConnectionSettingsDialog> createState() =>
      _ConnectionSettingsDialogState();
}

class _ConnectionSettingsDialogState extends State<_ConnectionSettingsDialog> {
  final _formKey = GlobalKey<FormState>();
  late final _draft = TextEditingController(text: widget.controller.text);

  @override
  void dispose() {
    _draft.dispose();
    super.dispose();
  }

  void _save() {
    if (!_formKey.currentState!.validate()) return;
    widget.controller.text = _draft.text.trim();
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) => _MessengerDialog(
    title: 'Connection settings',
    actionLabel: 'Done',
    onAction: _save,
    child: Form(
      key: _formKey,
      child: TextFormField(
        controller: _draft,
        keyboardType: TextInputType.url,
        textInputAction: TextInputAction.done,
        onFieldSubmitted: (_) => _save(),
        decoration: const InputDecoration(
          labelText: 'Server address',
          prefixIcon: Icon(Icons.dns_outlined),
        ),
        validator: (value) {
          final uri = Uri.tryParse(value?.trim() ?? '');
          if (uri == null ||
              !['ws', 'wss'].contains(uri.scheme) ||
              uri.host.isEmpty) {
            return 'Enter a ws:// or wss:// server address.';
          }
          return null;
        },
      ),
    ),
  );
}

class _MessengerDialog extends StatelessWidget {
  const _MessengerDialog({
    required this.title,
    required this.actionLabel,
    required this.onAction,
    required this.child,
  });
  final String title;
  final String actionLabel;
  final VoidCallback onAction;
  final Widget child;
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(title),
    scrollable: true,
    content: child,
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('Cancel'),
      ),
      FilledButton(onPressed: onAction, child: Text(actionLabel)),
    ],
  );
}

class _ConversationTile extends StatelessWidget {
  const _ConversationTile.direct({
    required ChatListEntry this.entry,
    required this.selected,
    required this.muted,
    required this.actions,
    required this.onTap,
  }) : group = null;
  const _ConversationTile.group({
    required GroupSummary this.group,
    required this.selected,
    required this.muted,
    required this.actions,
    required this.onTap,
  }) : entry = null;

  final ChatListEntry? entry;
  final GroupSummary? group;
  final bool selected;
  final bool muted;

  /// Offered on a long press or right click.
  final Map<String, VoidCallback> actions;
  final VoidCallback? onTap;

  Future<void> _showActions(BuildContext context, Offset position) async {
    if (actions.isEmpty) return;
    final area = Overlay.of(context).context.findRenderObject()! as RenderBox;
    final action = await showMenu<VoidCallback>(
      context: context,
      position: RelativeRect.fromRect(
        position & const Size(1, 1),
        Offset.zero & area.size,
      ),
      items: [
        for (final MapEntry(:key, :value) in actions.entries)
          PopupMenuItem(value: value, child: Text(key)),
      ],
    );
    action?.call();
  }

  @override
  Widget build(BuildContext context) {
    final entry = this.entry;
    final group = this.group;
    final title = entry?.contactUsername ?? group!.name;
    final unread = entry?.unreadCount ?? group!.unreadCount;
    final subtitle =
        entry?.lastText ??
        switch (unread) {
          0 => group!.memberCount,
          1 => 'New encrypted message',
          _ => '$unread new encrypted messages',
        };
    return Semantics(
      selected: selected,
      child: Material(
        color: selected ? context.peep.selected : Colors.transparent,
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          onLongPress: actions.isEmpty
              ? null
              : () => _showActions(
                  context,
                  (context.findRenderObject()! as RenderBox).localToGlobal(
                    const Offset(72, 40),
                  ),
                ),
          onSecondaryTapUp: actions.isEmpty
              ? null
              : (details) => _showActions(context, details.globalPosition),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
            child: Row(
              children: [
                PeepAvatar(label: title, group: group != null, radius: 23),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                          ),
                          if (muted)
                            Icon(
                              Icons.notifications_off_outlined,
                              size: 16,
                              color: context.peep.muted,
                              semanticLabel: 'Muted',
                            ),
                          if (entry != null) ...[
                            const SizedBox(width: 8),
                            Text(
                              entry.displayTime ??
                                  compactTime(context, entry.updatedAt),
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 2),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 14,
                                color: unread > 0
                                    ? context.peep.ink
                                    : context.peep.muted,
                                fontWeight: unread > 0
                                    ? FontWeight.w600
                                    : FontWeight.w400,
                              ),
                            ),
                          ),
                          if (unread > 0)
                            Container(
                              margin: const EdgeInsets.only(left: 8),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                              ),
                              constraints: const BoxConstraints(
                                minWidth: 20,
                                minHeight: 20,
                              ),
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: muted
                                    ? context.peep.border
                                    : context.peep.accent,
                                borderRadius: const BorderRadius.all(
                                  Radius.circular(10),
                                ),
                              ),
                              child: Text(
                                unread > 99 ? '99+' : '$unread',
                                style: TextStyle(
                                  color: muted
                                      ? context.peep.ink
                                      : PeepColors.ink,
                                  fontSize: 12,
                                  height: 1.2,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SettingsTile extends StatelessWidget {
  const _SettingsTile({
    required this.icon,
    required this.title,
    this.onTap,
    this.destructive = false,
  });
  final IconData icon;
  final String title;
  final VoidCallback? onTap;
  final bool destructive;
  @override
  Widget build(BuildContext context) => ListTile(
    contentPadding: const EdgeInsets.symmetric(horizontal: 12),
    leading: Icon(icon, color: destructive ? context.peep.danger : null),
    title: Text(
      title,
      style: TextStyle(color: destructive ? context.peep.danger : null),
    ),
    onTap: onTap,
  );
}
