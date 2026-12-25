import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../media/voice_recorder.dart';
import '../models/call_session.dart' show formatCallDuration;
import '../models/chat_preferences.dart' show describeDuration;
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
    this.menu = const {},
    this.onDetails,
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

  /// Further actions for the options menu.
  final Map<String, VoidCallback> menu;

  /// Opens what there is to know about the group.
  final VoidCallback? onDetails;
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
          child: InkWell(
            onTap: onDetails,
            borderRadius: BorderRadius.circular(10),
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
            for (final MapEntry(:key, :value) in menu.entries)
              PopupMenuItem(value: value, child: Text(key)),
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
    this.actions = const MessageActions(),
    this.replyTo,
    this.replyAuthor = '',
    this.onCancelReply,
    this.onAttachMedia,
    this.onVoice,
    this.keepFor,
    this.reveal,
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
  final MessageActions actions;

  /// The message that the next one answers, if the user chose one.
  final ChatMessage? replyTo;
  final String replyAuthor;
  final VoidCallback? onCancelReply;

  /// Offers photos and videos separately from other files.
  final VoidCallback? onAttachMedia;

  /// Receives a finished voice message.
  final ValueChanged<AttachmentData>? onVoice;

  /// How long messages sent now are kept, if they disappear.
  final Duration? keepFor;

  /// Scrolls to a message each time this changes.
  final RevealRequest? reveal;

  @override
  State<ConversationPanel> createState() => _ConversationPanelState();
}

class _ConversationPanelState extends State<ConversationPanel> {
  final _composerFocus = FocusNode(debugLabel: 'Message composer');
  final _highlightKey = GlobalKey();
  String? _highlighted;
  Timer? _highlightTimer;

  /// Rows of the message list that are laid out right now.
  final _rows = <_RowState>{};

  VoiceRecorder? _recorder;
  Timer? _recordingTimer;
  DateTime? _recordingSince;
  bool _startingRecording = false;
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
    widget.reveal == null ? _scrollLatest(animate: false) : _reveal();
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
    if (widget.reveal != null && widget.reveal != oldWidget.reveal) _reveal();
    if (widget.replyTo != null && widget.replyTo?.id != oldWidget.replyTo?.id) {
      _composerFocus.requestFocus();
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
    _highlightTimer?.cancel();
    _recordingTimer?.cancel();
    unawaited(_recorder?.dispose());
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

  /// Scrolls until the wanted message is laid out. Only then is its exact
  /// position known, so this approaches it step by step.
  Future<void> _reveal() async {
    final id = widget.reveal!.message;
    _highlightTimer?.cancel();
    _highlightTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _highlighted = null);
    });
    // The caller may be building right now.
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    if (_searching) _toggleSearch();
    setState(() => _highlighted = id);
    var limit = double.maxFinite;
    bool? wasBelow;
    for (var attempt = 0; attempt < 60; attempt++) {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || !widget.scrollController.hasClients) return;
      final target = _highlightKey.currentContext;
      if (target != null && target.mounted) {
        await Scrollable.ensureVisible(target, alignment: .4);
        return;
      }
      final index = widget.messages.indexWhere((m) => m.id == id);
      if (index < 0) {
        showPeepFeedback(context, 'That message is no longer here.');
        return;
      }
      final position = widget.scrollController.position;
      final shown = [for (final row in _rows) row.widget.index];
      if (shown.isEmpty) return;
      // As far as the rows in between would take if they were like these, but
      // half as far each time that turned out to be too much.
      final below = index > shown.reduce(max);
      final rows = below
          ? index - shown.reduce(max)
          : shown.reduce(min) - index;
      final screen = position.viewportDimension * .9;
      if (wasBelow != null && below != wasBelow) limit = max(screen, limit / 2);
      wasBelow = below;
      final step = (rows * position.viewportDimension / shown.length).clamp(
        screen,
        limit,
      );
      final next = position.pixels + (below ? step : -step);
      position.jumpTo(
        next.clamp(position.minScrollExtent, position.maxScrollExtent),
      );
      WidgetsBinding.instance.ensureVisualUpdate();
    }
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
          return _Row(
            index: index,
            rows: _rows,
            child: Column(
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
                if (message.notice)
                  _NoticeLine(message.text)
                else
                  Padding(
                    key: message.id != null && message.id == _highlighted
                        ? _highlightKey
                        : null,
                    padding: EdgeInsets.only(top: first ? 12 : 2),
                    child: MessageBubble(
                      key: message.id == null ? null : ValueKey(message.id),
                      highlighted:
                          message.id != null && message.id == _highlighted,
                      message: message,
                      username: widget.username,
                      showSender: widget.group && first,
                      last: next == null || !_sameRun(message, next),
                      selectable: _desktop,
                      actions: widget.actions,
                    ),
                  ),
              ],
            ),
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

  Future<void> _startRecording() async {
    if (_startingRecording) return;
    _startingRecording = true;
    final recorder = _recorder ??= VoiceRecorder();
    try {
      await recorder.start();
    } catch (error) {
      debugPrint('Recording failed: $error');
      if (mounted) {
        showPeepFeedback(
          context,
          error is StateError
              ? error.message
              : 'Could not record. Check that Peep may use the microphone.',
        );
      }
      return;
    } finally {
      _startingRecording = false;
    }
    if (!mounted) return;
    setState(() => _recordingSince = DateTime.now());
    _recordingTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (_recorded >= VoiceRecorder.longest) {
        unawaited(_finishRecording(send: true));
      } else {
        setState(() {});
      }
    });
  }

  Duration get _recorded => _recordingSince == null
      ? Duration.zero
      : DateTime.now().difference(_recordingSince!);

  Future<void> _finishRecording({required bool send}) async {
    if (_recordingSince == null) return;
    // A tap that ended at once was a mistake.
    final worthSending = send && _recorded >= const Duration(milliseconds: 600);
    final onVoice = widget.onVoice;
    _recordingTimer?.cancel();
    setState(() => _recordingSince = null);
    try {
      if (!worthSending) {
        await _recorder?.cancel();
        return;
      }
      final voice = await _recorder?.stop();
      // Never into another chat that was opened in the meantime.
      if (voice != null && mounted) onVoice?.call(voice);
    } catch (_) {
      if (mounted) {
        showPeepFeedback(context, 'Could not record the voice message.');
      }
    }
  }

  Widget _recordingBar(BuildContext context) => Row(
    children: [
      IconButton(
        tooltip: 'Discard recording',
        onPressed: () => _finishRecording(send: false),
        color: context.peep.danger,
        icon: const Icon(Icons.delete_outline_rounded),
      ),
      const SizedBox(width: 6),
      Icon(Icons.mic_rounded, size: 20, color: context.peep.danger),
      const SizedBox(width: 8),
      Expanded(child: Text('Recording ${formatCallDuration(_recorded)}')),
      IconButton(
        tooltip: 'Send voice message',
        onPressed: () => _finishRecording(send: true),
        style: IconButton.styleFrom(
          backgroundColor: context.peep.accent,
          foregroundColor: PeepColors.ink,
        ),
        icon: const Icon(Icons.arrow_upward_rounded),
      ),
    ],
  );

  Widget _replyPreview(BuildContext context, ChatMessage message) => Padding(
    padding: const EdgeInsets.fromLTRB(8, 4, 0, 4),
    child: Row(
      children: [
        Expanded(
          child: QuoteCard(
            author: widget.replyAuthor,
            text: message.summary,
            color: context.peep.ink,
            // Follows the corners of the field around it.
            radius: 12,
          ),
        ),
        IconButton(
          tooltip: 'Cancel reply',
          onPressed: widget.onCancelReply,
          color: context.peep.muted,
          icon: const Icon(Icons.close_rounded),
        ),
      ],
    ),
  );

  Widget _attachButton(BuildContext context) {
    final busy = widget.attachmentBusy;
    final icon = Icon(
      busy ? Icons.hourglass_top_rounded : Icons.add_rounded,
      color: context.peep.muted,
    );
    final enabled = widget.canAttach && !busy;
    final tooltip = busy ? 'Preparing attachment…' : 'Attach a file';
    final onMedia = widget.onAttachMedia;
    if (onMedia == null) {
      return IconButton(
        tooltip: tooltip,
        onPressed: enabled ? widget.onAttach : null,
        icon: icon,
      );
    }
    return PopupMenuButton<VoidCallback>(
      tooltip: tooltip,
      enabled: enabled,
      icon: icon,
      position: PopupMenuPosition.over,
      onSelected: (action) => action(),
      itemBuilder: (_) => [
        PopupMenuItem(value: onMedia, child: const Text('Photo or video')),
        PopupMenuItem(value: widget.onAttach, child: const Text('File')),
      ],
    );
  }

  Widget _composer(BuildContext context) => Container(
    padding: const EdgeInsets.all(4),
    decoration: BoxDecoration(
      color: context.peep.well,
      borderRadius: BorderRadius.circular(26),
    ),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.replyTo case final message?) _replyPreview(context, message),
        _recordingSince == null ? _inputRow(context) : _recordingBar(context),
      ],
    ),
  );

  Widget _inputRow(BuildContext context) => Row(
    crossAxisAlignment: CrossAxisAlignment.end,
    children: [
      _attachButton(context),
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
              decoration: InputDecoration(
                hintText: widget.keepFor == null || !widget.canType
                    ? 'Message'
                    : 'Disappears after '
                          '${describeDuration(widget.keepFor!)}',
                hintMaxLines: 1,
                filled: false,
                isDense: true,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                disabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                contentPadding: const EdgeInsets.symmetric(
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
          if (value.text.isEmpty && widget.canType && widget.onVoice != null) {
            return IconButton(
              tooltip: 'Record a voice message',
              onPressed: _startRecording,
              color: context.peep.muted,
              icon: const Icon(Icons.mic_none_rounded),
            );
          }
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
  );
}

/// Keeps itself in [rows] while the list has it laid out.
class _Row extends StatefulWidget {
  const _Row({required this.index, required this.rows, required this.child});

  final int index;
  final Set<_RowState> rows;
  final Widget child;

  @override
  State<_Row> createState() => _RowState();
}

class _RowState extends State<_Row> {
  @override
  void initState() {
    super.initState();
    widget.rows.add(this);
  }

  @override
  void dispose() {
    widget.rows.remove(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Something that happened to the conversation, such as a new timer.
class _NoticeLine extends StatelessWidget {
  const _NoticeLine(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 24),
    child: Center(
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: Theme.of(context).textTheme.bodySmall,
      ),
    ),
  );
}

/// Messages in a run share one tail and one sender name.
bool _sameRun(ChatMessage first, ChatMessage second) =>
    !first.notice &&
    !second.notice &&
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
