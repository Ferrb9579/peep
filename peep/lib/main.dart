import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'app/app_preferences.dart';
import 'app/peep_controller.dart';
import 'models/appearance.dart';
import 'models/chat_preferences.dart';
import 'models/conversation_drafts.dart';
import 'peer.dart';
import 'ui/account_screen.dart';
import 'ui/call_screen.dart';
import 'ui/conversation_screen.dart';
import 'ui/media_settings_sheet.dart';
import 'ui/messenger_home.dart';
import 'ui/peep_theme.dart';
import 'ui/schedule_sheet.dart';
import 'ui/security_sheet.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initializePlatformServices();
  runApp(const MainApp());
}

class MainApp extends StatefulWidget {
  const MainApp({super.key});

  @override
  State<MainApp> createState() => _MainAppState();
}

class _MainAppState extends State<MainApp> {
  final _preferences = AppPreferences();
  Appearance _appearance = const Appearance();

  @override
  void initState() {
    super.initState();
    unawaited(
      _preferences.loadAppearance().then((appearance) {
        if (mounted) setState(() => _appearance = appearance);
      }, onError: (_) {}),
    );
  }

  void _setAppearance(Appearance appearance) {
    setState(() => _appearance = appearance);
    unawaited(_preferences.saveAppearance(appearance).onError((_, _) {}));
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Peep',
    debugShowCheckedModeBanner: false,
    theme: buildPeepTheme(Brightness.light, _appearance),
    darkTheme: buildPeepTheme(Brightness.dark, _appearance),
    themeMode: _appearance.themeMode,
    home: PeepShell(appearance: _appearance, onAppearance: _setAppearance),
  );
}

/// Chooses the screen for the controller's state and owns the text fields.
class PeepShell extends StatefulWidget {
  const PeepShell({
    super.key,
    required this.appearance,
    required this.onAppearance,
  });

  final Appearance appearance;
  final ValueChanged<Appearance> onAppearance;

  @override
  State<PeepShell> createState() => _PeepShellState();
}

class _PeepShellState extends State<PeepShell> with WidgetsBindingObserver {
  final _controller = PeepController();
  final _server = TextEditingController(text: _defaultSignalingUrl());
  final _email = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _contact = TextEditingController();
  final _groupName = TextEditingController();
  final _groupMembers = TextEditingController();
  final _message = TextEditingController();
  final _scroll = ScrollController();
  final _drafts = ConversationDrafts();
  final _searchRequests = _SearchRequests();

  /// Keeps the open chat's state when the window changes layout.
  final _chatKey = GlobalKey();
  late final List<StreamSubscription<String>> _subscriptions;
  bool _restoring = true;
  bool _authBusy = false;
  bool _attachmentBusy = false;
  String? _authError;
  String? _pendingContact;
  String? _openKey;
  String _lastDraft = '';

  Uri get _serverUri => Uri.parse(_server.text.trim());

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _controller.addListener(_controllerChanged);
    _message.addListener(_draftChanged);
    _subscriptions = [
      _controller.notices.listen(_showNotice),
      _controller.returnedDrafts.listen((text) {
        if (_message.text.isEmpty) _message.text = text;
      }),
      messageNotificationTaps.listen(_openFromNotification),
    ];
    unawaited(_start());
  }

  Future<void> _start() async {
    final server = await _controller.restore();
    if (!mounted) return;
    setState(() {
      if (server != null) _server.text = '$server';
      _restoring = false;
    });
    try {
      final contact = await takeInitialMessageNotificationContact();
      if (contact != null && contact.isNotEmpty) _openFromNotification(contact);
    } catch (error) {
      _controller.log('Could not read the tapped notification: $error');
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _controller
      ..removeListener(_controllerChanged)
      ..dispose();
    for (final field in [
      _server,
      _email,
      _username,
      _password,
      _contact,
      _groupName,
      _groupMembers,
      _message,
    ]) {
      field.dispose();
    }
    _scroll.dispose();
    _searchRequests.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) =>
      _controller.setForeground(state == AppLifecycleState.resumed);

  void _controllerChanged() {
    if (!mounted) return;
    final key = _controller.conversation?.key;
    if (key != _openKey) {
      _openKey = key;
      if (_controller.session == null) {
        _drafts.clear(_message);
      } else {
        _drafts.open(key, _message);
      }
      _lastDraft = _message.text;
    }
    setState(() {});
  }

  void _draftChanged() {
    final text = _message.text;
    if (text == _lastDraft) return;
    _lastDraft = text;
    if (text.trim().isNotEmpty) _controller.notifyTyping();
  }

  void _showNotice(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  void _openFromNotification(String contact) {
    if (_controller.session == null) {
      _pendingContact = contact;
    } else {
      unawaited(_controller.openDirect(contact));
    }
  }

  Future<void> _authenticate(Future<void> Function() action) async {
    FocusScope.of(context).unfocus();
    if (_authBusy) return;
    setState(() {
      _authBusy = true;
      _authError = null;
    });
    try {
      await action();
      _password.clear();
      final contact = _pendingContact;
      _pendingContact = null;
      if (contact != null) unawaited(_controller.openDirect(contact));
    } catch (error) {
      _authError = readableError(error);
    } finally {
      if (mounted) setState(() => _authBusy = false);
    }
  }

  void _send() {
    final text = _message.text.trim();
    if (text.isEmpty) return;
    _controller.sendText(text);
    _message.clear();
  }

  Future<void> _schedule() async {
    final target = _controller.conversation;
    final at = await pickScheduleTime(context);
    final text = _message.text.trim();
    if (!mounted || at == null || text.isEmpty) return;
    if (_controller.conversation != target) return;
    _controller.scheduleText(text, at);
    _message.clear();
    _showNotice('Scheduled for ${describeMoment(context, at)}');
  }

  void _showScheduled() => unawaited(
    showScheduledMessages(
      context,
      changes: _controller,
      messages: () => _controller.conversation?.scheduled ?? const [],
      onCancel: _controller.cancelScheduled,
    ),
  );

  Future<void> _attach() async {
    if (_attachmentBusy) return;
    setState(() => _attachmentBusy = true);
    try {
      await _controller.sendAttachment();
    } catch (error) {
      _showNotice(readableError(error));
    } finally {
      if (mounted) setState(() => _attachmentBusy = false);
    }
  }

  void _showMediaSettings({bool screenOnly = false}) => unawaited(
    showMediaSettings(
      context,
      settings: _controller.mediaSettings,
      loadCodecs: discoverMediaCodecs,
      inCall: _controller.inCall,
      screenOnly: screenOnly,
      onSave: _controller.saveMediaSettings,
    ),
  );

  void _showSecurity() {
    final conversation = _controller.conversation;
    if (conversation == null || conversation.isGroup) return;
    final trust = _controller.contactTrust;
    unawaited(
      showSecuritySheet(
        context,
        contact: conversation.title,
        safetyNumber: _controller.safetyNumber(),
        verified: trust?.verified ?? false,
        changed: trust?.changed ?? false,
        onVerified: _controller.setVerified,
        onAccept: _controller.acceptNewKey,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wide = constraints.maxWidth >= 860;
          if (_restoring) {
            return const Center(child: CircularProgressIndicator());
          }
          if (_controller.session == null) return _account(wide);
          if (_controller.conversation == null) return _home(null);
          if (_controller.callState != CallState.idle) return _call();
          final summary = _controller.callSession.summary;
          if (_controller.showCallSummary && summary != null) {
            return CallEndedScreen(
              summary: summary,
              onDone: _controller.dismissCallSummary,
              onCallAgain: _controller.canCall ? _controller.startCall : null,
            );
          }
          return _home(_chat(wide));
        },
      ),
    ),
  );

  Widget _account(bool wide) => Center(
    child: SingleChildScrollView(
      padding: EdgeInsets.all(wide ? 32 : 16),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: AccountScreen(
          signalingController: _server,
          emailController: _email,
          usernameController: _username,
          passwordController: _password,
          busy: _authBusy,
          onCreateAccount: () => _authenticate(
            () => _controller.register(
              _serverUri,
              email: _email.text.trim(),
              username: _username.text.trim(),
              password: _password.text,
            ),
          ),
          onSignIn: () => _authenticate(
            () => _controller.signIn(
              _serverUri,
              username: _username.text.trim(),
              password: _password.text,
            ),
          ),
          error: _authError,
        ),
      ),
    ),
  );

  Widget _home(Widget? detail) => MessengerHome(
    detail: detail,
    selectedKey:
        _controller.conversation?.group?.id ?? _controller.conversation?.title,
    signalingController: _server,
    contactController: _contact,
    groupNameController: _groupName,
    groupMembersController: _groupMembers,
    session: _controller.session!,
    chatEntries: _controller.chatEntries,
    groups: _controller.groups,
    callHistory: _controller.callHistory,
    connecting: _controller.opening,
    groupsBusy: _controller.groupsBusy || _controller.opening,
    onConnect: () => unawaited(_controller.openDirect(_contact.text)),
    onOpenChatEntry: (entry) =>
        unawaited(_controller.openDirect(entry.contactUsername)),
    onCreateGroup: () async {
      final problem = await _controller.createGroup(
        _groupName.text,
        _groupMembers.text,
      );
      if (problem == null && mounted) {
        _groupName.clear();
        _groupMembers.clear();
      }
      return problem;
    },
    onOpenGroup: (group) => unawaited(_controller.openGroup(group)),
    onRefreshGroups: _controller.refresh,
    onSignOut: () => unawaited(_controller.signOut()),
    logs: _controller.logs,
    onMediaSettings: _showMediaSettings,
    appearance: widget.appearance,
    onAppearance: widget.onAppearance,
    preferences: _controller.chatPreferences,
    onPreferences: (preferences) =>
        unawaited(_controller.setChatPreferences(preferences)),
    onChangePassword: (current, replacement) async {
      try {
        await _controller.changePassword(current, replacement);
        return null;
      } catch (error) {
        return readableError(error);
      }
    },
    onServerChanged: () => unawaited(_controller.changeServer(_serverUri)),
  );

  Widget _call() {
    final conversation = _controller.conversation!;
    return CallScreen(
      isGroup: conversation.isGroup,
      startedAt: _controller.callSession.startedAt,
      connectedAt: _controller.callSession.connectedAt,
      title: conversation.title,
      subtitle: _subtitle(conversation),
      callState: _controller.callState,
      connected: _controller.canCall,
      cameraEnabled: _controller.cameraEnabled,
      microphoneEnabled: _controller.microphoneEnabled,
      screenShareEnabled: _controller.screenShareEnabled,
      screenSharePaused: _controller.screenSharePaused,
      screenFrameRate: _controller.mediaSettings.screenFrameRate,
      screenBitrateKbps: _controller.mediaSettings.screenBitrateKbps,
      localVideoViewType: _controller.localVideoViewType,
      remoteVideoViews: _controller.remoteVideoViews,
      onAccept: _controller.acceptCall,
      onDecline: _controller.declineCall,
      onEnd: _controller.endCall,
      onToggleCamera: _controller.toggleCamera,
      onToggleMicrophone: _controller.toggleMicrophone,
      onToggleScreenShare: _controller.toggleScreenShare,
      onToggleScreenSharePause: _controller.toggleScreenSharePause,
      onChangeScreenSource: _controller.changeScreenSource,
      onScreenSettings: () => _showMediaSettings(screenOnly: true),
      onMediaSettings: _showMediaSettings,
    );
  }

  void _togglePinned(String chat) {
    final chosen = _controller.chatPreferences;
    unawaited(
      _controller.setChatPreferences(
        chosen.copyWith(pinned: toggled(chosen.pinned, chat)),
      ),
    );
  }

  void _toggleMuted(String chat) {
    final chosen = _controller.chatPreferences;
    unawaited(
      _controller.setChatPreferences(
        chosen.copyWith(muted: toggled(chosen.muted, chat)),
      ),
    );
  }

  Widget _chat(bool wide) {
    final conversation = _controller.conversation!;
    final trust = _controller.contactTrust;
    final keyChanged = trust?.changed ?? false;
    final chatKey = conversation.isGroup
        ? conversation.key
        : conversation.title;
    final (statusLabel, statusColor) = _status(conversation);
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_controller.closeConversation());
      },
      child: Column(
        key: _chatKey,
        children: [
          ConversationHeader(
            room: conversation.title,
            peer: conversation.isGroup ? _subtitle(conversation) : '',
            statusLabel: statusLabel,
            statusColor: statusColor,
            encryptionReady: _controller.encryptionReady,
            verified: trust?.verified ?? false,
            canReconnect: false,
            besideList: wide,
            group: conversation.isGroup,
            onSearch: _searchRequests.request,
            pinned: _controller.chatPreferences.pinned.contains(chatKey),
            muted: _controller.chatPreferences.muted.contains(chatKey),
            onTogglePin: () => _togglePinned(chatKey),
            onToggleMute: () => _toggleMuted(chatKey),
            canCall: _controller.canCall,
            onBack: () => unawaited(_controller.closeConversation()),
            onReconnect: () {},
            onStartCall: _controller.startCall,
            onMediaSettings: _showMediaSettings,
            onSecurity: conversation.isGroup ? null : _showSecurity,
          ),
          Expanded(
            child: ConversationPanel(
              key: ValueKey(conversation.key),
              messages: conversation.shown,
              username: _controller.session!.username,
              scheduledCount: conversation.scheduled.length,
              onSchedule: () => unawaited(_schedule()),
              onShowScheduled: _showScheduled,
              onReact: _controller.react,
              onEdit: _controller.editMessage,
              onDelete: _controller.deleteMessage,
              scrollController: _scroll,
              messageController: _message,
              canType: true,
              canSend: _controller.canSend,
              canAttach: true,
              onSend: _send,
              onAttach: () => unawaited(_attach()),
              attachmentBusy: _attachmentBusy,
              group: conversation.isGroup,
              searchRequests: _searchRequests,
              typingUser: _controller.typingUser,
              queueNotice: _queueNotice(conversation),
              banner: keyChanged
                  ? KeyChangeBanner(
                      contact: conversation.title,
                      onReview: _showSecurity,
                    )
                  : null,
            ),
          ),
        ],
      ),
    );
  }

  String _subtitle(OpenConversation conversation) =>
      switch (conversation.group) {
        final group? => '${group.members.length} members',
        null => 'Direct message',
      };

  String? _queueNotice(OpenConversation conversation) {
    if (conversation.isGroup || !_controller.online) return null;
    final trust = _controller.contactTrust;
    if (trust == null) {
      return '${conversation.title} needs to open the latest Peep once before '
          'messages can be encrypted. Yours will wait here.';
    }
    return trust.changed ? 'Review the new security key to continue' : null;
  }

  (String, Color) _status(OpenConversation conversation) {
    final colors = context.peep;
    if (!_controller.online && !_controller.contactPresent) {
      return ('Connecting…', colors.warning);
    }
    if (conversation.isGroup) return ('Connected', colors.success);
    return _controller.contactPresent
        ? ('Online', colors.success)
        : ('Offline · messages will be delivered', colors.muted);
  }
}

class _SearchRequests extends ChangeNotifier {
  void request() => notifyListeners();
}

String _defaultSignalingUrl() {
  const configured = String.fromEnvironment('PEEP_SIGNALING_URL');
  if (configured.isNotEmpty) return configured;
  // Android emulators reach the host machine through 10.0.2.2.
  return !kIsWeb && defaultTargetPlatform == TargetPlatform.android
      ? 'ws://10.0.2.2:8787/ws'
      : 'ws://127.0.0.1:8787/ws';
}
