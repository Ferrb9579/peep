import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../peer.dart';
import 'chat_backdrop.dart';
import 'interaction_feedback.dart';
import 'message_bubble.dart';
import 'peep_theme.dart';

class ConversationHeader extends StatelessWidget {
  const ConversationHeader({
    super.key,
    required this.room,
    required this.peer,
    required this.statusLabel,
    required this.statusColor,
    required this.encryptionReady,
    required this.canReconnect,
    required this.onBack,
    required this.onReconnect,
    required this.onStartCall,
    required this.onMediaSettings,
    this.canCall = true,
    this.verified = false,
    this.group = false,
    this.besideList = false,
    this.onSecurity,
    this.onSearch,
    this.pinned = false,
    this.muted = false,
    this.onTogglePin,
    this.onToggleMute,
  });

  final String room;
  final String peer;
  final String statusLabel;
  final Color statusColor;
  final bool encryptionReady;
  final bool canReconnect;
  final bool canCall;
  final bool group;

  /// Whether the conversation list is visible too, so no back button is needed.
  final bool besideList;

  /// Whether the user compared safety numbers with this contact.
  final bool verified;

  /// Opens encryption details; null where there is no single contact.
  final VoidCallback? onSecurity;
  final VoidCallback? onSearch;
  final bool pinned;
  final bool muted;
  final VoidCallback? onTogglePin;
  final VoidCallback? onToggleMute;
  final VoidCallback onBack;
  final VoidCallback onReconnect;
  final VoidCallback onStartCall;
  final VoidCallback onMediaSettings;

  @override
  Widget build(BuildContext context) => Container(
    height: 64,
    padding: const EdgeInsets.symmetric(horizontal: 8),
    decoration: BoxDecoration(
      border: Border(bottom: BorderSide(color: context.peep.border)),
    ),
    child: Row(
      children: [
        if (besideList)
          const SizedBox(width: 12)
        else
          IconButton(
            tooltip: 'Back to conversations',
            onPressed: onBack,
            icon: const Icon(Icons.arrow_back_rounded),
          ),
        const SizedBox(width: 4),
        PeepAvatar(label: room, radius: 19, group: group),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                room,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              Row(
                children: [
                  Container(
                    width: 7,
                    height: 7,
                    margin: const EdgeInsets.only(right: 6),
                    decoration: BoxDecoration(
                      color: statusColor,
                      shape: BoxShape.circle,
                    ),
                  ),
                  Flexible(
                    child: Text(
                      peer.isEmpty ? statusLabel : '$peer · $statusLabel',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        if (onSecurity != null)
          IconButton(
            tooltip: !encryptionReady
                ? 'Preparing encryption'
                : verified
                ? 'Verified · encryption details'
                : 'Encryption details',
            onPressed: onSecurity,
            icon: Icon(
              !encryptionReady
                  ? Icons.lock_clock_outlined
                  : verified
                  ? Icons.verified_user
                  : Icons.lock_outline_rounded,
              color: verified ? context.peep.success : null,
            ),
          ),
        IconButton(
          tooltip: canCall ? 'Start call' : 'Connect to start a call',
          onPressed: canCall ? onStartCall : null,
          icon: const Icon(Icons.call_outlined),
        ),
        PopupMenuButton<VoidCallback>(
          tooltip: 'Conversation options',
          icon: const Icon(Icons.more_vert_rounded),
          onSelected: (action) => action(),
          itemBuilder: (_) => [
            if (onSearch case final onSearch?)
              PopupMenuItem(
                value: onSearch,
                child: const Text('Search messages'),
              ),
            if (onTogglePin case final onTogglePin?)
              PopupMenuItem(
                value: onTogglePin,
                child: Text(pinned ? 'Unpin chat' : 'Pin chat'),
              ),
            if (onToggleMute case final onToggleMute?)
              PopupMenuItem(
                value: onToggleMute,
                child: Text(muted ? 'Unmute chat' : 'Mute chat'),
              ),
            if (canReconnect)
              PopupMenuItem(
                value: onReconnect,
                child: const Text('Reconnect chat'),
              ),
            PopupMenuItem(
              value: onMediaSettings,
              child: const Text('Call & media quality'),
            ),
            if (besideList)
              PopupMenuItem(value: onBack, child: const Text('Close chat')),
          ],
        ),
      ],
    ),
  );
}

class ConversationPanel extends StatefulWidget {
  const ConversationPanel({
    super.key,
    required this.messages,
    required this.scrollController,
    required this.messageController,
    required this.canType,
    required this.canSend,
    required this.canAttach,
    required this.onSend,
    required this.onAttach,
    this.attachmentBusy = false,
    this.typingUser,
    this.queueNotice,
    this.banner,
    this.searchRequests,
    this.group = false,
    this.username = '',
    this.scheduledCount = 0,
    this.onSchedule,
    this.onShowScheduled,
    this.onReact,
    this.onEdit,
    this.onDelete,
  });

  final List<ChatMessage> messages;
  final ScrollController scrollController;
  final TextEditingController messageController;
  final bool canType, canSend, canAttach, attachmentBusy;
  final VoidCallback onSend, onAttach;

  /// Who is typing, if anyone.
  final String? typingUser;

  /// Explains why messages are being queued, when it isn't the connection.
  final String? queueNotice;

  /// Shown above the messages.
  final Widget? banner;

  /// Opens or closes message search whenever it notifies.
  final Listenable? searchRequests;

  /// Whether to name the sender of received messages.
  final bool group;

  /// The signed-in user, to tell their reactions apart.
  final String username;

  /// How many messages wait to be delivered later.
  final int scheduledCount;

  /// Asks when to send the text in the composer.
  final VoidCallback? onSchedule;
  final VoidCallback? onShowScheduled;
  final void Function(ChatMessage message, String emoji)? onReact;
  final void Function(ChatMessage message, String text)? onEdit;
  final void Function(ChatMessage message, {required bool forEveryone})?
  onDelete;

  @override
  State<ConversationPanel> createState() => _ConversationPanelState();
}

class _ConversationPanelState extends State<ConversationPanel> {
  final _composerFocus = FocusNode(debugLabel: 'Message composer');
  final _searchFocus = FocusNode(debugLabel: 'Search messages');
  final _search = TextEditingController();
  bool _searching = false;
  bool _awayFromLatest = false;
  int _unseen = 0;
  late int _messageCount;
  double _beforeSearch = 0;

  bool get _desktop => switch (Theme.of(context).platform) {
    TargetPlatform.linux ||
    TargetPlatform.macOS ||
    TargetPlatform.windows => true,
    _ => false,
  };

  @override
  void initState() {
    super.initState();
    _messageCount = widget.messages.length;
    widget.scrollController.addListener(_onScroll);
    widget.searchRequests?.addListener(_toggleSearch);
    _scrollLatest(animate: false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // Ready to type, without raising a phone's keyboard.
      if (mounted && _desktop) _composerFocus.requestFocus();
    });
  }

  @override
  void didUpdateWidget(ConversationPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.scrollController != widget.scrollController) {
      oldWidget.scrollController.removeListener(_onScroll);
      widget.scrollController.addListener(_onScroll);
    }
    if (widget.messages.length > _messageCount) {
      final added = widget.messages.skip(_messageCount);
      if (!_searching && (!_awayFromLatest || added.any((m) => m.isLocal))) {
        _scrollLatest();
      } else {
        _unseen += added.where((m) => !m.isLocal).length;
      }
    }
    _messageCount = widget.messages.length;
  }

  @override
  void dispose() {
    widget.scrollController.removeListener(_onScroll);
    widget.searchRequests?.removeListener(_toggleSearch);
    _composerFocus.dispose();
    _searchFocus.dispose();
    _search.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!widget.scrollController.hasClients || _searching) return;
    final away = widget.scrollController.position.extentAfter > 100;
    if (away != _awayFromLatest || (!away && _unseen > 0)) {
      setState(() {
        _awayFromLatest = away;
        if (!away) _unseen = 0;
      });
    }
  }

  void _scrollLatest({bool animate = true}) {
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted || !widget.scrollController.hasClients) return;
      final scroll = widget.scrollController;
      if (animate && !MediaQuery.disableAnimationsOf(context)) {
        await scroll.animateTo(
          scroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
        );
      } else {
        scroll.jumpTo(scroll.position.maxScrollExtent);
      }
      _settleAtLatest();
    });
  }

  /// The end of the list is an estimate until the last rows are laid out, so
  /// one scroll can stop short of it.
  void _settleAtLatest([int attempts = 5]) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !widget.scrollController.hasClients) return;
      final position = widget.scrollController.position;
      final remaining = position.extentAfter;
      // Further away means that someone scrolled up in the meantime.
      if (remaining < 1 || remaining > position.viewportDimension) return;
      if (position.isScrollingNotifier.value) return;
      position.jumpTo(position.maxScrollExtent);
      if (attempts > 1) _settleAtLatest(attempts - 1);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _toggleSearch() {
    final opening = !_searching;
    if (opening && widget.scrollController.hasClients) {
      _beforeSearch = widget.scrollController.offset;
    }
    setState(() {
      _searching = opening;
      _search.clear();
    });
    if (opening) {
      _searchFocus.requestFocus();
    } else {
      _composerFocus.requestFocus();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !widget.scrollController.hasClients) return;
        widget.scrollController.jumpTo(
          _beforeSearch.clamp(
            0.0,
            widget.scrollController.position.maxScrollExtent,
          ),
        );
      });
    }
  }

  void _send() {
    final value = widget.messageController.value;
    if (!widget.canType ||
        value.text.trim().isEmpty ||
        !value.composing.isCollapsed) {
      return;
    }
    widget.onSend();
    _composerFocus.requestFocus();
  }

  KeyEventResult _composerKey(FocusNode node, KeyEvent event) {
    if (!_desktop ||
        event is! KeyDownEvent ||
        !widget.messageController.value.composing.isCollapsed) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter) {
      if (HardwareKeyboard.instance.isShiftPressed && widget.canType) {
        final value = widget.messageController.value;
        final selection = value.selection.isValid
            ? value.selection
            : TextSelection.collapsed(offset: value.text.length);
        final text = value.text.replaceRange(
          selection.start,
          selection.end,
          '\n',
        );
        widget.messageController.value = TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: selection.start + 1),
        );
      } else {
        _send();
      }
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      _composerFocus.unfocus();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _quote(ChatMessage message) {
    final text = message.attachment?.name ?? message.text;
    final quote = text.split('\n').map((line) => '> $line').join('\n');
    final previous = widget.messageController.text;
    final next = '$quote\n\n$previous';
    widget.messageController.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
    _composerFocus.requestFocus();
  }

  Widget _messageList(List<ChatMessage> messages) {
    if (messages.isEmpty) {
      return _searching && _search.text.trim().isNotEmpty
          ? PeepEmpty(
              title: 'No matching messages',
              message: 'Try a different word or a sender’s name.',
              action: TextButton(
                onPressed: () => setState(_search.clear),
                child: const Text('Clear message search'),
              ),
            )
          : const PeepEmpty(
              title: 'Say hello',
              message:
                  'Only the people in this chat can read it. Everything is '
                  'end-to-end encrypted.',
            );
    }
    return LayoutBuilder(
      builder: (context, constraints) => ListView.builder(
        controller: widget.scrollController,
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        padding: EdgeInsets.symmetric(
          horizontal: _gutter(constraints.maxWidth),
          vertical: 16,
        ),
        itemCount: messages.length,
        itemBuilder: (context, index) {
          final message = messages[index];
          final previous = index == 0 ? null : messages[index - 1];
          final next = index + 1 < messages.length ? messages[index + 1] : null;
          final newDay =
              previous == null || !_sameDay(previous.sentAt, message.sentAt);
          final first = newDay || !_sameRun(previous, message);
          return Column(
            children: [
              if (newDay)
                Padding(
                  padding: EdgeInsets.only(
                    top: previous == null ? 0 : 20,
                    bottom: 4,
                  ),
                  child: Text(
                    _dateLabel(context, message.sentAt),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              Padding(
                padding: EdgeInsets.only(top: first ? 12 : 2),
                child: MessageBubble(
                  key: message.id == null ? null : ValueKey(message.id),
                  message: message,
                  username: widget.username,
                  showSender: widget.group && first,
                  last: next == null || !_sameRun(message, next),
                  selectable: _desktop,
                  onQuote: widget.canType ? () => _quote(message) : null,
                  onReact: widget.onReact,
                  onEdit: widget.onEdit,
                  onDelete: widget.onDelete,
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  /// Keeps lines readable on wide windows.
  static double _gutter(double width) => width > 852 ? (width - 820) / 2 : 16;

  @override
  Widget build(BuildContext context) {
    final query = _search.text.trim().toLowerCase();
    final visible = !_searching || query.isEmpty
        ? widget.messages
        : widget.messages
              .where(
                (m) =>
                    m.text.toLowerCase().contains(query) ||
                    (m.attachment?.name.toLowerCase().contains(query) ??
                        false) ||
                    (m.sender?.toLowerCase().contains(query) ?? false),
              )
              .toList();
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): () {
          if (!_searching) {
            _toggleSearch();
          } else {
            _searchFocus.requestFocus();
          }
        },
        const SingleActivator(LogicalKeyboardKey.keyF, meta: true): () {
          if (!_searching) {
            _toggleSearch();
          } else {
            _searchFocus.requestFocus();
          }
        },
        if (_searching)
          const SingleActivator(LogicalKeyboardKey.escape): _toggleSearch,
      },
      child: Focus(
        autofocus: true,
        child: Container(
          color: context.peep.surface,
          child: Column(
            children: [
              if (_searching)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      TextField(
                        controller: _search,
                        focusNode: _searchFocus,
                        onChanged: (_) => setState(() {}),
                        decoration: InputDecoration(
                          hintText: 'Search this conversation',
                          prefixIcon: const Icon(Icons.search_rounded),
                          suffixIcon: query.isEmpty
                              ? IconButton(
                                  tooltip: 'Close message search',
                                  onPressed: _toggleSearch,
                                  icon: const Icon(Icons.close_rounded),
                                )
                              : IconButton(
                                  tooltip: 'Clear message search',
                                  onPressed: () => setState(_search.clear),
                                  icon: const Icon(Icons.clear_rounded),
                                ),
                        ),
                      ),
                      const SizedBox(height: 6),
                      Semantics(
                        liveRegion: true,
                        child: Text(
                          '${visible.length} ${visible.length == 1 ? 'message' : 'messages'}${query.isEmpty ? '' : ' found'}',
                          style: TextStyle(
                            fontSize: 12,
                            color: context.peep.muted,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ?widget.banner,
              Expanded(
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: ChatBackdrop(child: _messageList(visible)),
                    ),
                    if (!_searching && (_awayFromLatest || _unseen > 0))
                      Positioned(
                        right: 16,
                        bottom: 12,
                        child: FilledButton.tonalIcon(
                          onPressed: () {
                            setState(() {
                              _unseen = 0;
                              _awayFromLatest = false;
                            });
                            _scrollLatest();
                          },
                          icon: const Icon(
                            Icons.arrow_downward_rounded,
                            size: 18,
                          ),
                          label: Text(
                            _unseen > 0
                                ? '$_unseen new ${_unseen == 1 ? 'message' : 'messages'}'
                                : 'Jump to latest',
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              if (widget.scheduledCount > 0)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: widget.onShowScheduled,
                      icon: const Icon(Icons.schedule_rounded, size: 18),
                      label: Text(
                        '${widget.scheduledCount} scheduled '
                        '${widget.scheduledCount == 1 ? 'message' : 'messages'}',
                      ),
                    ),
                  ),
                ),
              if (widget.typingUser != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Semantics(
                      liveRegion: true,
                      child: Text(
                        '${widget.typingUser} is typing…',
                        style: TextStyle(
                          fontSize: 12,
                          color: context.peep.muted,
                        ),
                      ),
                    ),
                  ),
                ),
              if (!widget.canSend)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      widget.queueNotice != null
                          ? widget.queueNotice!
                          : widget.canType
                          ? 'Waiting for connection · messages will be queued'
                          : 'Connect to start messaging',
                      style: TextStyle(
                        fontSize: 12,
                        color: context.peep.warning,
                      ),
                    ),
                  ),
                ),
              LayoutBuilder(
                builder: (context, constraints) => Padding(
                  padding: EdgeInsets.fromLTRB(
                    _gutter(constraints.maxWidth) - 4,
                    4,
                    _gutter(constraints.maxWidth) - 4,
                    12,
                  ),
                  child: _composer(context),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _composer(BuildContext context) => Container(
    padding: const EdgeInsets.all(4),
    decoration: BoxDecoration(
      color: context.peep.well,
      borderRadius: BorderRadius.circular(26),
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        IconButton(
          tooltip: widget.attachmentBusy
              ? 'Preparing attachment…'
              : 'Attach audio or video',
          onPressed: widget.canAttach && !widget.attachmentBusy
              ? widget.onAttach
              : null,
          color: context.peep.muted,
          icon: Icon(
            widget.attachmentBusy
                ? Icons.hourglass_top_rounded
                : Icons.add_rounded,
          ),
        ),
        Expanded(
          // As tall as the buttons, with a single line centred between them.
          child: Container(
            constraints: const BoxConstraints(
              minHeight: kMinInteractiveDimension,
            ),
            alignment: Alignment.center,
            child: Focus(
              onKeyEvent: _composerKey,
              child: TextField(
                controller: widget.messageController,
                focusNode: _composerFocus,
                enabled: widget.canType,
                minLines: 1,
                maxLines: 6,
                textCapitalization: TextCapitalization.sentences,
                textInputAction: _desktop
                    ? TextInputAction.newline
                    : TextInputAction.send,
                onSubmitted: (_) => _send(),
                decoration: const InputDecoration(
                  hintText: 'Message',
                  filled: false,
                  isDense: true,
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  disabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  contentPadding: EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 12,
                  ),
                ),
              ),
            ),
          ),
        ),
        ValueListenableBuilder<TextEditingValue>(
          valueListenable: widget.messageController,
          builder: (context, value, _) {
            final ready =
                widget.canType &&
                value.text.trim().isNotEmpty &&
                value.composing.isCollapsed;
            final send = PeepPress(
              enabled: ready,
              child: IconButton(
                tooltip: widget.canSend ? 'Send' : 'Queue until connected',
                onPressed: ready ? _send : null,
                style: IconButton.styleFrom(
                  backgroundColor: context.peep.accent,
                  foregroundColor: PeepColors.ink,
                  disabledBackgroundColor: Colors.transparent,
                  disabledForegroundColor: context.peep.muted,
                ),
                icon: const Icon(Icons.arrow_upward_rounded),
              ),
            );
            if (!ready || widget.onSchedule == null) return send;
            return Row(
              children: [
                IconButton(
                  tooltip: 'Schedule message',
                  onPressed: widget.onSchedule,
                  color: context.peep.muted,
                  icon: const Icon(Icons.schedule_rounded),
                ),
                send,
              ],
            );
          },
        ),
      ],
    ),
  );
}

/// Messages in a run share one tail and one sender name.
bool _sameRun(ChatMessage first, ChatMessage second) =>
    first.isLocal == second.isLocal &&
    first.sender == second.sender &&
    _sameDay(first.sentAt, second.sentAt) &&
    second.sentAt.difference(first.sentAt) < const Duration(minutes: 5);

bool _sameDay(DateTime first, DateTime second) =>
    first.year == second.year &&
    first.month == second.month &&
    first.day == second.day;
String _dateLabel(BuildContext context, DateTime time) {
  final now = DateTime.now();
  if (_sameDay(now, time)) return 'Today';
  if (_sameDay(now.subtract(const Duration(days: 1)), time)) return 'Yesterday';
  return MaterialLocalizations.of(context).formatMediumDate(time);
}
