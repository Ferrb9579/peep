// Development gallery: sample conversations never enter the production app.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:peep/account/account_devices.dart';
import 'package:peep/account/archive.dart';
import 'package:peep/app/app_lock.dart';
import 'package:peep/app/app_preferences.dart';
import 'package:peep/crypto/key_vault.dart';
import 'package:peep/models/call_session.dart';
import 'package:peep/models/chat_preferences.dart';
import 'package:peep/models/device_models.dart';
import 'package:peep/peer.dart';
import 'package:peep/services/peep_api.dart';
import 'package:peep/storage/encrypted_store.dart';
import 'package:peep/storage/message_history.dart';
import 'package:peep/media/media_settings.dart';
import 'package:peep/ui/account_screen.dart';
import 'package:peep/ui/call_screen.dart';
import 'package:peep/ui/conversation_screen.dart';
import 'package:peep/ui/device_screens.dart';
import 'package:peep/ui/lock_screen.dart';
import 'package:peep/ui/media_settings_sheet.dart';
import 'package:peep/ui/message_bubble.dart';
import 'package:peep/ui/messenger_home.dart';
import 'package:peep/ui/peep_theme.dart';

void main() => runApp(const PreviewApp());

class PreviewApp extends StatelessWidget {
  const PreviewApp({super.key, this.screen});

  /// Shown first; otherwise the `screen` query parameter decides.
  final String? screen;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Peep · UI preview',
    theme: buildPeepTheme(),
    darkTheme: buildPeepTheme(Brightness.dark),
    debugShowCheckedModeBanner: false,
    home: _Gallery(screen: screen),
  );
}

/// Devices of a sample account, without a server.
class PreviewDevices extends AccountDevices {
  PreviewDevices()
    : super(
        api: PeepApi(Uri.parse('ws://localhost/ws')),
        archive: AccountArchive(
          vault: KeyVault('jordan', store: MemorySecretStore()),
          history: MessageHistory(
            registerAttachment: (file) => file,
            store: MemorySecretStore(),
          ),
          preferences: AppPreferences(secrets: MemorySecretStore()),
        ),
        onLog: (_) {},
        onNotice: (_) {},
        currentGroups: () async => {},
        saveOpenChat: () async {},
      ) {
    setup = DeviceSetup.needed;
    others = _devices.skip(1).toList();
    backup = BackupInfo(
      keyId: '',
      parts: 1,
      size: 4210000,
      createdAt: DateTime.now().subtract(const Duration(days: 1)),
    );
  }

  static final _devices = [
    const LinkedDevice(id: '1', name: 'Firefox on Linux'),
    LinkedDevice(id: '2', name: 'Android', addedAt: DateTime.now()),
    LinkedDevice(
      id: '3',
      name: 'Windows',
      lastUsedAt: DateTime.now().subtract(const Duration(days: 3)),
    ),
  ];

  @override
  Future<(List<LinkedDevice>, String)> list() async => (_devices, '1');

  @override
  Future<void> refreshBackup() async {}
}

class _Gallery extends StatefulWidget {
  const _Gallery({this.screen});
  final String? screen;
  @override
  State<_Gallery> createState() => _GalleryState();
}

class _GalleryState extends State<_Gallery> {
  final _controllers = List.generate(7, (_) => TextEditingController());
  final _scroll = ScrollController();
  final _devices = PreviewDevices();
  late String _screen;
  MediaSettings _settings = MediaSettings.defaults;
  @override
  void initState() {
    super.initState();
    _screen = widget.screen ?? Uri.base.queryParameters['screen'] ?? 'home';
    _controllers[0].text = 'ws://127.0.0.1:8787/ws';
  }

  @override
  void dispose() {
    for (final controller in _controllers) {
      controller.dispose();
    }
    _scroll.dispose();
    _devices.dispose();
    super.dispose();
  }

  void _media() => showMediaSettings(
    context,
    settings: _settings,
    loadCodecs: discoverMediaCodecs,
    inCall: _screen == 'call',
    onSave: (settings) async {
      setState(() => _settings = settings);
      return null;
    },
  );

  /// One of everything a message can carry.
  List<ChatMessage> _variety(DateTime now) => [
    ChatMessage(
      text: 'You set new messages to disappear after 1 week',
      isLocal: true,
      sentAt: now.subtract(const Duration(minutes: 30)),
      notice: true,
    ),
    ChatMessage(
      id: 'question',
      text: 'Did you *book* the table? https://example.com/harbour',
      isLocal: false,
      sentAt: now.subtract(const Duration(minutes: 20)),
      keepFor: const Duration(days: 7),
      starred: true,
    ),
    ChatMessage(
      id: 'answer',
      text: 'Yes, for ~six~ seven!',
      isLocal: true,
      status: MessageStatus.read,
      sentAt: now.subtract(const Duration(minutes: 12)),
      keepFor: const Duration(days: 7),
      replyTo: const Quote(
        id: 'question',
        author: 'Maya',
        text: 'Did you *book* the table? https://example.com/harbour',
      ),
      reactions: const {'Maya': '🎉'},
    ),
    ChatMessage(
      id: 'file',
      text: 'Menu.pdf',
      isLocal: false,
      sentAt: now.subtract(const Duration(minutes: 3)),
      forwarded: true,
      attachment: AttachmentData.fromBytes(
        name: 'Menu.pdf',
        mimeType: 'application/pdf',
        bytes: Uint8List(48000),
      ),
    ),
    ChatMessage(
      id: 'sent file',
      text: 'Directions.txt',
      isLocal: true,
      status: MessageStatus.delivered,
      sentAt: now.subtract(const Duration(minutes: 2)),
      attachment: AttachmentData.fromBytes(
        name: 'Directions.txt',
        mimeType: 'text/plain',
        bytes: Uint8List(900),
      ),
    ),
  ];

  Widget _chat(DateTime now, bool wide) => Column(
    children: [
      ConversationHeader(
        room: 'Maya',
        peer: '',
        statusLabel: 'Online',
        statusColor: context.peep.success,
        encryptionReady: true,
        canReconnect: false,
        besideList: wide,
        onBack: () => setState(() => _screen = 'home'),
        onReconnect: () {},
        onStartCall: () => setState(() => _screen = 'call'),
        onMediaSettings: _media,
      ),
      Expanded(
        child: ConversationPanel(
          username: 'jordan',
          scheduledCount: _screen == 'details' ? 2 : 0,
          onSchedule: () {},
          onShowScheduled: () {},
          onVoice: (_) {},
          onAttachMedia: () {},
          actions: MessageActions(
            onReply: (_) {},
            onReact: (_, _) {},
            onForward: (_) {},
            onStar: (_) {},
            onEdit: (_, _) {},
            onDelete: (_, {required forEveryone}) {},
            onShowQuoted: (_) {},
          ),
          keepFor: _screen == 'details' ? const Duration(days: 7) : null,
          replyTo: _screen == 'details' ? _variety(now)[1] : null,
          replyAuthor: 'Maya',
          onCancelReply: () {},
          messages: _screen == 'details'
              ? _variety(now)
              : [
                  ChatMessage(
                    text:
                        'Hey! Did you get a chance to look at the weekend plans?',
                    isLocal: false,
                    sentAt: now.subtract(const Duration(minutes: 12)),
                  ),
                  ChatMessage(
                    text:
                        'I did! That little place by the water looks perfect.',
                    isLocal: true,
                    sentAt: now.subtract(const Duration(minutes: 10)),
                  ),
                  ChatMessage(
                    text: 'A long walk, good coffee, absolutely no agenda.',
                    isLocal: false,
                    sentAt: now.subtract(const Duration(minutes: 8)),
                  ),
                  ChatMessage(
                    text: 'Count me in. Saturday at 10?',
                    isLocal: true,
                    sentAt: now.subtract(const Duration(minutes: 5)),
                  ),
                  ChatMessage(
                    text: 'It’s a plan. I’ll bring the camera.',
                    isLocal: false,
                    sentAt: now.subtract(const Duration(minutes: 4)),
                  ),
                ],
          scrollController: _scroll,
          messageController: _controllers[6],
          canType: true,
          canSend: true,
          canAttach: true,
          onSend: () => _controllers[6].clear(),
          onAttach: () {},
        ),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).width >= 860;
    final now = DateTime.now();
    final chatting = _screen == 'chat' || _screen == 'details';
    final screen = switch (_screen) {
      'setup' => DeviceSetupScreen(devices: _devices, onSignOut: () {}),
      'lock' => LockScreen(lock: AppLock(), onSignOut: () async {}),
      'account' => Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: AccountScreen(
              signalingController: _controllers[0],
              emailController: _controllers[1],
              usernameController: _controllers[2],
              passwordController: _controllers[3],
              busy: false,
              onCreateAccount: () {},
              onSignIn: () {},
            ),
          ),
        ),
      ),
      'call' => CallScreen(
        title: 'The weekend crew',
        subtitle: 'Group call',
        callState: CallState.active,
        connected: true,
        cameraEnabled: false,
        microphoneEnabled: true,
        screenShareEnabled: false,
        localVideoViewType: null,
        remoteVideoViews: const [
          MediaView(title: 'Maya', viewType: null),
          MediaView(title: 'Alex', viewType: null),
          MediaView(title: 'Sam', viewType: null),
        ],
        onAccept: () {},
        onDecline: () {},
        onEnd: () => setState(() => _screen = 'chat'),
        onToggleCamera: () {},
        onToggleMicrophone: () {},
        onToggleScreenShare: () {},
        onMediaSettings: _media,
      ),
      _ => MessengerHome(
        detail: chatting ? _chat(now, wide) : null,
        selectedKey: chatting ? 'Maya' : null,
        signalingController: _controllers[0],
        contactController: _controllers[1],
        groupNameController: _controllers[4],
        groupMembersController: _controllers[5],
        session: const AuthSession(
          token: 'preview',
          username: 'jordan',
          email: 'jordan@example.test',
        ),
        chatEntries: [
          ChatListEntry(
            contactUsername: 'Maya',
            lastText: 'It’s a plan. I’ll bring the camera.',
            updatedAt: now,
            unreadCount: 2,
          ),
          ChatListEntry(
            contactUsername: 'Alex',
            lastText: 'That playlist is exactly what I needed.',
            updatedAt: now.subtract(const Duration(hours: 2)),
            unreadCount: 1,
          ),
          ChatListEntry(
            contactUsername: 'Sam',
            lastText: 'You: Coffee next week?',
            updatedAt: now.subtract(const Duration(days: 1)),
            unreadCount: 0,
          ),
          ChatListEntry(
            contactUsername: 'Ellie',
            lastText: 'Sent you the recording. Let me know what you think.',
            updatedAt: now.subtract(const Duration(days: 2)),
            unreadCount: 0,
          ),
        ],
        groups: const [
          GroupSummary(
            id: 'weekend',
            name: 'The weekend crew',
            members: ['Maya', 'Alex', 'Sam', 'jordan'],
          ),
          GroupSummary(
            id: 'studio',
            name: 'Studio notes',
            members: ['Ellie', 'jordan'],
          ),
        ],
        callHistory: [
          CallHistoryEntry(
            title: 'Maya',
            subtitle: 'Outgoing call',
            startedAt: now,
            outgoing: true,
          ),
        ],
        connecting: false,
        groupsBusy: false,
        onConnect: () => setState(() => _screen = 'chat'),
        onOpenChatEntry: (_) => setState(() => _screen = 'chat'),
        onCreateGroup: () async => null,
        onOpenGroup: (_) => setState(() => _screen = 'chat'),
        onRefreshGroups: () async {},
        onSignOut: () => setState(() => _screen = 'account'),
        preferences: const ChatPreferences(
          pinned: {'Maya'},
          muted: {'Alex'},
          archived: {'Ellie'},
        ),
        onPreferences: (_) {},
        onAppearance: (_) {},
        onShowStarred: () {},
        onShowBlocked: () {},
        onShowDevices: () => showDevices(context, _devices),
        onShowBackup: () => showBackupSheet(context, _devices),
        onAppLock: () {},
        onChangePassword: (_, _) async => null,
        logs: const ['Preview connection ready'],
        onMediaSettings: _media,
      ),
    };
    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            Container(
              height: 38,
              color: context.peep.well,
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: [
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 16),
                    child: Center(
                      child: Text(
                        'UI PREVIEW',
                        style: TextStyle(
                          fontSize: 10,
                          letterSpacing: 1.2,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                  for (final screen in [
                    'home',
                    'account',
                    'chat',
                    'details',
                    'call',
                    'lock',
                    'setup',
                  ])
                    TextButton(
                      onPressed: () => setState(() => _screen = screen),
                      child: Text(screen),
                    ),
                  TextButton(onPressed: _media, child: const Text('media')),
                ],
              ),
            ),
            Expanded(child: screen),
          ],
        ),
      ),
    );
  }
}
