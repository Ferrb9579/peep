import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'interaction_feedback.dart';
import '../peer.dart';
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
                child: _MessageBubble(
                  message: message,
                  showSender: widget.group && first,
                  last: next == null || !_sameRun(message, next),
                  selectable: _desktop,
                  onQuote: widget.canType ? () => _quote(message) : null,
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
                    Positioned.fill(child: _messageList(visible)),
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
        ValueListenableBuilder<TextEditingValue>(
          valueListenable: widget.messageController,
          builder: (context, value, _) {
            final ready =
                widget.canType &&
                value.text.trim().isNotEmpty &&
                value.composing.isCollapsed;
            return PeepPress(
              enabled: ready,
              child: IconButton(
                tooltip: widget.canSend ? 'Send' : 'Queue until connected',
                onPressed: ready ? _send : null,
                style: IconButton.styleFrom(
                  backgroundColor: PeepColors.yellow,
                  foregroundColor: PeepColors.ink,
                  disabledBackgroundColor: Colors.transparent,
                  disabledForegroundColor: context.peep.muted,
                ),
                icon: const Icon(Icons.arrow_upward_rounded),
              ),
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

class _MessageBubble extends StatefulWidget {
  const _MessageBubble({
    required this.message,
    required this.showSender,
    required this.last,
    required this.selectable,
    this.onQuote,
  });

  final ChatMessage message;
  final bool showSender;

  /// Whether this ends a run, and so carries the tail.
  final bool last;

  /// Pointers select text and get a hover button; touch uses a long press.
  final bool selectable;
  final VoidCallback? onQuote;

  @override
  State<_MessageBubble> createState() => _MessageBubbleState();
}

class _MessageBubbleState extends State<_MessageBubble> {
  bool _hovered = false;
  bool _focused = false;
  Offset _pressedAt = Offset.zero;

  ChatMessage get message => widget.message;

  List<PopupMenuEntry<VoidCallback>> _actions(BuildContext context) => [
    PopupMenuItem(value: _copy, child: const Text('Copy message')),
    if (widget.onQuote case final onQuote?)
      PopupMenuItem(value: onQuote, child: const Text('Quote in reply')),
  ];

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
    action?.call();
  }

  @override
  Widget build(BuildContext context) {
    final local = message.isLocal;
    const round = Radius.circular(18);
    final tail = widget.last ? const Radius.circular(5) : round;
    final bubble = Container(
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
      child: _content(context),
    );
    return Align(
      alignment: local ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 600),
        child: widget.selectable
            ? MouseRegion(
                onEnter: (_) => setState(() => _hovered = true),
                onExit: (_) => setState(() => _hovered = false),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  textDirection: local ? TextDirection.rtl : TextDirection.ltr,
                  children: [
                    Flexible(
                      child: Directionality(
                        textDirection: TextDirection.ltr,
                        child: bubble,
                      ),
                    ),
                    _hoverActions(context),
                  ],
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
                  child: bubble,
                ),
              ),
      ),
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
    final style = TextStyle(color: ink, fontSize: 15, height: 1.4);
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
                    _compactTime(message.sentAt),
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
