import 'dart:async';

import 'package:flutter/foundation.dart';

import '../account/account_devices.dart';
import '../account/archive.dart';
import '../crypto/key_vault.dart';
import '../media/media_settings.dart';
import '../messaging/group_keys.dart';
import '../messaging/inbox_watcher.dart';
import '../messaging/messenger.dart';
import '../models/call_session.dart';
import '../models/chat_preferences.dart';
import '../models/conversation_id.dart';
import '../peer.dart';
import '../services/peep_api.dart';
import '../storage/message_history.dart';
import '../ui/messenger_home.dart' show ChatListEntry;
import 'app_preferences.dart';

String readableError(Object error) {
  final message = switch (error) {
    StateError(:final message) => message,
    _ => error.toString(),
  }.replaceFirst(RegExp(r'^(Exception|Invalid argument(\(s\))?):\s*'), '');
  return message.isEmpty ? 'Something went wrong. Please try again.' : message;
}

/// The conversation on screen, with the messages it shows.
class OpenConversation {
  OpenConversation({
    required this.key,
    required this.title,
    required this.messages,
    this.group,
  });

  final String key;
  final String title;

  /// Follows changes to the group while it is open.
  GroupSummary? group;
  final List<ChatMessage> messages;
  bool get isGroup => group != null;

  /// Identifies the chat in [ChatPreferences].
  String get chat => isGroup ? key : title;
  String get name => group?.name ?? title;

  /// What the conversation shows now, without messages that wait to be sent
  /// at a later time.
  List<ChatMessage> get shown => [
    for (final message in messages)
      if (message.isVisible) message,
  ];

  /// Messages the server will deliver later, soonest first.
  List<ChatMessage> get scheduled => [
    for (final message in messages)
      if (message.isWaiting) message,
  ]..sort((a, b) => a.sentAt.compareTo(b.sentAt));
}

/// Owns the signed-in session, the open conversation and calls. Screens only
/// render this state and forward actions to it.
class PeepController extends ChangeNotifier {
  PeepController({AppPreferences? preferences, MessageHistory? history})
    : _preferences = preferences ?? AppPreferences(),
      _history =
          history ?? MessageHistory(registerAttachment: registerAttachment) {
    _peer = PeerClient(
      onStatus: _setStatus,
      onLog: log,
      onMediaChanged: () => _callChanged(group: false),
    );
    _group = GroupClient(
      onStatus: _setStatus,
      onLog: log,
      onMediaChanged: () => _callChanged(group: true),
    );
  }

  static const _outgoingCallLimit = Duration(seconds: 60);
  static const _saveDelay = Duration(milliseconds: 300);

  final AppPreferences _preferences;
  final MessageHistory _history;
  final _mediaSettingsStore = MediaSettingsStore();
  final _notices = StreamController<String>.broadcast();
  final _returnedDrafts = StreamController<String>.broadcast();
  late final PeerClient _peer;
  late final GroupClient _group;

  PeepApi? _api;
  KeyVault? _vault;
  InboxWatcher? _inbox;
  DirectMessenger? _directMessenger;
  GroupMessenger? _groupMessenger;
  final Set<String> _sharedGroups = {};
  bool _refreshing = false;
  bool _refreshAgain = false;
  bool _foreground = true;
  DateTime? _backgroundSince;
  bool _disposed = false;
  Timer? _saveTimer;
  Timer? _outgoingCallTimer;
  Timer? _scheduleTimer;
  Timer? _expiryTimer;
  Timer? _purgeTimer;

  AuthSession? session;

  /// This account's devices and backup; null while signed out.
  AccountDevices? devices;
  OpenConversation? conversation;
  PeerStatus status = PeerStatus.idle;
  MediaSettings mediaSettings = MediaSettings.defaults;
  ChatPreferences chatPreferences = const ChatPreferences();
  bool groupsBusy = false;
  bool opening = false;
  bool showCallSummary = false;
  List<GroupSummary> groups = const [];
  Set<String> blocked = const {};

  /// The message to bring into view, after the user looked it up.
  RevealRequest? revealed;
  final List<CallHistoryEntry> callHistory = [];
  final List<String> logs = [];
  final CallSessionTracker callSession = CallSessionTracker();
  final Map<String, StoredConversation> _recent = {};
  List<MailboxSummary> _mailbox = const [];

  /// Short messages worth interrupting the user for.
  Stream<String> get notices => _notices.stream;

  /// Texts the server refused, so that they are not lost.
  Stream<String> get returnedDrafts => _returnedDrafts.stream;

  Messenger? get _messenger =>
      conversation?.isGroup == true ? _groupMessenger : _directMessenger;

  // ---------------------------------------------------------------- session

  /// Restores the previous sign-in. It is checked in the background, so the
  /// inbox and history are available without a connection.
  Future<Uri?> restore() async {
    try {
      mediaSettings = await _mediaSettingsStore.load();
      await _peer.setMediaSettings(mediaSettings);
      await _group.setMediaSettings(mediaSettings);
    } catch (error) {
      log('Could not restore media preferences: $error');
    }
    try {
      final saved = await _preferences.loadSession();
      if (saved == null) return null;
      final (server, restored) = saved;
      await _begin(server, restored, setUpBefore: true);
      return server;
    } catch (error) {
      log('Could not restore the previous session: $error');
      return null;
    }
  }

  Future<void> register(
    Uri server, {
    required String email,
    required String username,
    required String password,
  }) async {
    final created = await PeepApi(server).register(
      email: email,
      username: username,
      password: password,
      device: thisDeviceName,
    );
    await _saveSession(server, created);
    await _begin(server, created);
  }

  Future<void> signIn(
    Uri server, {
    required String username,
    required String password,
  }) async {
    final opened = await PeepApi(
      server,
    ).signIn(username: username, password: password, device: thisDeviceName);
    await _saveSession(server, opened);
    await _begin(server, opened);
  }

  Future<void> _saveSession(Uri server, AuthSession session) async {
    try {
      await _preferences.saveSession(server, session);
    } catch (error) {
      log('This sign-in will not be remembered: $error');
    }
  }

  Future<void> _begin(
    Uri server,
    AuthSession opened, {
    bool setUpBefore = false,
  }) async {
    _vault = KeyVault(opened.username);
    session = opened;
    chatPreferences = const ChatPreferences();
    log('Signed in.');
    await _useServer(server, opened, setUpBefore: setUpBefore);
  }

  /// Loads what this device knows about the account.
  Future<void> _loadStored(AuthSession opened) async {
    final vault = _vault;
    try {
      final chosen = await _preferences.loadChatPreferences(opened.username);
      if (!identical(_vault, vault)) return;
      chatPreferences = chosen;
      _applyMutes();
      callHistory
        ..clear()
        ..addAll(await _preferences.loadCalls(opened.username));
      await _history.purgeExpired(opened.username);
      final stored = await _history.listDirect(opened.username);
      if (!identical(_vault, vault)) return;
      _recent
        ..clear()
        ..addEntries(
          stored.map((item) => MapEntry(item.contactUsername, item)),
        );
    } catch (error) {
      log('Could not load recent conversations: $error');
    }
    _purgeTimer?.cancel();
    _purgeTimer = Timer.periodic(
      const Duration(minutes: 15),
      (_) => unawaited(_purge()),
    );
    _changed();
  }

  /// Erases disappearing messages in conversations that are closed.
  Future<void> _purge() async {
    final username = session?.username;
    if (username == null) return;
    try {
      await _history.purgeExpired(username, open: conversation?.key);
      final listed = await _history.listDirect(username);
      if (session?.username != username) return;
      final open = conversation?.title;
      _recent.removeWhere((contact, _) => contact != open);
      for (final item in listed) {
        if (item.contactUsername != open) _recent[item.contactUsername] = item;
      }
      _changed();
    } catch (error) {
      log('Could not remove old messages: $error');
    }
  }

  Future<void> _useServer(
    Uri server,
    AuthSession session, {
    required bool setUpBefore,
  }) async {
    final api = _api = PeepApi(server, token: session.token);
    _stopListening();
    devices?.dispose();
    late final AccountDevices own;
    own = devices = AccountDevices(
      api: api,
      archive: AccountArchive(
        vault: _vault!,
        history: _history,
        preferences: _preferences,
      ),
      onLog: log,
      onNotice: _notice,
      currentGroups: () async => {
        for (final group in await api.listGroups()) group.id,
      },
      saveOpenChat: () async {
        if (conversation case final open?) await _save(open);
      },
    )..addListener(() => _followSetup(own, server));
    await own.check(setUpBefore: setUpBefore);
  }

  /// Receives messages while, and only while, this device is set up.
  void _followSetup(AccountDevices own, Uri server) {
    if (!identical(own, devices)) return;
    final ready = own.setup == DeviceSetup.ready;
    if (ready && _inbox == null) {
      _listen(server);
      unawaited(_loadStored(session!));
    } else if (!ready && _inbox != null) {
      _stopListening();
      unawaited(closeConversation());
    }
    _changed();
  }

  void _stopListening() {
    _inbox?.dispose();
    _inbox = null;
  }

  void _listen(Uri server) {
    final api = _api!;
    _inbox = InboxWatcher(
      api: api,
      onActivity: () => unawaited(refresh()),
      onLinkRequested: () => _notice(
        'A new device is waiting to be linked. To allow it, enter its code '
        'under Settings › Devices.',
      ),
      onSessionEnded: () {
        if (!identical(_api, api)) return;
        _notice('Your session has ended. Please sign in again.');
        unawaited(signOut());
      },
    );
    unawaited(
      startMessageNotifications(
        signalingUri: server,
        session: session!,
      ).onError((error, _) => log('Notifications are unavailable: $error')),
    );
  }

  /// Uses a different address for the same account.
  Future<void> changeServer(Uri server) async {
    final current = session;
    if (current == null || server == _api?.signalingUri) return;
    await closeConversation();
    await _useServer(server, current, setUpBefore: true);
    await _saveSession(server, current);
  }

  Future<void> setChatPreferences(ChatPreferences preferences) async {
    chatPreferences = preferences;
    _applyMutes();
    _applyPrivacy();
    _changed();
    try {
      await _preferences.saveChatPreferences(session!.username, preferences);
    } catch (error) {
      log('Could not save your choice: $error');
      _notice('Your choice will be forgotten when Peep closes.');
    }
  }

  void _applyMutes() => unawaited(
    muteNotifications(
      chatPreferences.muted,
    ).onError((error, _) => log('Could not mute notifications: $error')),
  );

  void _applyPrivacy() {
    _messenger
      ?..readReceipts = chatPreferences.readReceipts
      ..typingIndicators = chatPreferences.typingIndicators
      ..keepFor = chatPreferences.timers[conversation?.chat];
  }

  Future<void> changePassword(String current, String replacement) =>
      _api!.changePassword(current: current, replacement: replacement);

  Future<void> signOut() async {
    final api = _api;
    await closeConversation();
    _stopListening();
    devices?.dispose();
    devices = null;
    _api = null;
    _vault = null;
    _sharedGroups.clear();
    _purgeTimer?.cancel();
    session = null;
    blocked = const {};
    chatPreferences = const ChatPreferences();
    groups = const [];
    _recent.clear();
    _mailbox = const [];
    callHistory.clear();
    logs.clear();
    _changed();
    await _preferences.clearSession();
    try {
      await stopMessageNotifications();
      await api?.signOut();
    } catch (_) {
      // Already signed out here; the server drops idle sessions by itself.
    }
  }

  // ------------------------------------------------------------------ inbox

  /// Fetches groups and unread counts; overlapping calls are combined.
  Future<void> refresh() async {
    final api = _api;
    if (api == null) return;
    if (_refreshing) {
      _refreshAgain = true;
      return;
    }
    _refreshing = true;
    try {
      do {
        _refreshAgain = false;
        await devices!.publish();
        if (devices?.setup != DeviceSetup.ready) return;
        final (loadedGroups, mailbox, blockedNames) = await (
          api.listGroups(),
          api.listMailbox(),
          api.listBlocked(),
        ).wait;
        if (!identical(api, _api)) return;
        final open = conversation?.key;
        groups = [
          for (final group in loadedGroups)
            open == 'group:${group.id}' ? group.withUnreadCount(0) : group,
        ];
        _mailbox = mailbox.where((item) => item.room != open).toList();
        blocked = blockedNames;
        _followOpenGroup(loadedGroups);
        _changed();
        unawaited(_shareGroupKeys(loadedGroups));
        unawaited(devices?.backUpIfDue());
      } while (_refreshAgain);
    } on ParallelWaitError catch (error) {
      log('Could not refresh: ${error.errors}');
    } catch (error) {
      log('Could not refresh: $error');
    } finally {
      _refreshing = false;
    }
  }

  /// Applies a new name or member list to the open group, or closes it if this
  /// account is no longer in it.
  void _followOpenGroup(List<GroupSummary> loaded) {
    final open = conversation;
    if (open == null || !open.isGroup) return;
    final current = loaded
        .where((group) => 'group:${group.id}' == open.key)
        .firstOrNull;
    if (current != null) {
      open.group = current;
    } else {
      _notice('You are no longer in ${open.name}.');
      unawaited(closeConversation());
    }
  }

  /// Keeps group keys current for members who joined, left or replaced a
  /// device.
  Future<void> _shareGroupKeys(List<GroupSummary> groups) async {
    final keys = _groupKeys;
    if (keys == null) return;
    for (final group in groups) {
      final state = '${group.id} ${group.owner} ${group.members.join(' ')}';
      if (!_sharedGroups.add(state)) continue;
      try {
        await keys.maintain(group);
        final open = conversation;
        final messenger = _groupMessenger;
        if (open?.group?.id == group.id && messenger != null) {
          messenger.keys = await keys.load(group);
        }
      } catch (error) {
        _sharedGroups.remove(state);
        log('Could not share the key for ${group.name}: $error');
      }
    }
  }

  GroupKeys? get _groupKeys {
    final api = _api;
    final vault = _vault;
    return api == null || vault == null
        ? null
        : GroupKeys(api: api, vault: vault);
  }

  List<ChatListEntry> get chatEntries {
    final entries = {
      for (final item in _recent.values)
        item.contactUsername: ChatListEntry(
          contactUsername: item.contactUsername,
          lastText: item.lastText,
          updatedAt: item.updatedAt,
          unreadCount: 0,
        ),
    };
    for (final item in _mailbox) {
      final known = entries[item.contactUsername]?.updatedAt;
      entries[item.contactUsername] = ChatListEntry(
        contactUsername: item.contactUsername,
        lastText: switch (item.unreadCount) {
          0 => 'Continued on another device',
          1 => 'New encrypted message',
          final count => '$count new encrypted messages',
        },
        updatedAt: known != null && known.isAfter(item.updatedAt)
            ? known
            : item.updatedAt,
        unreadCount: item.unreadCount,
      );
    }
    return entries.values.toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  }

  /// Returns a problem to show in the form, or null once created.
  Future<String?> createGroup(String name, String memberText) async {
    final api = _api;
    final username = session?.username;
    if (api == null || username == null) {
      return 'Sign in before creating a group.';
    }
    final members = memberText
        .split(RegExp(r'[\s,]+'))
        .map((member) => member.trim().toLowerCase())
        .where((member) => member.isNotEmpty)
        .toSet();
    if (name.trim().isEmpty) return 'Enter a group name.';
    if (members.isEmpty) return 'Add at least one member username.';
    if (members.length == 1 && members.single == username) {
      return 'Add another account to create a group.';
    }
    groupsBusy = true;
    _changed();
    try {
      final group = await api.createGroup(
        name: name.trim(),
        members: members.toList(),
      );
      groups = [group, ...groups.where((known) => known.id != group.id)];
      try {
        await devices!.publish();
        await _groupKeys!.create(group);
        unawaited(refresh());
      } catch (error) {
        log('Group encryption setup will retry: $error');
        _notice('Group created. Encryption setup will retry on refresh.');
      }
      return null;
    } catch (error) {
      return readableError(error);
    } finally {
      groupsBusy = false;
      _changed();
    }
  }

  // ----------------------------------------------------------- conversation

  Future<void> openDirect(String username) => _open(() async {
    final contact = username.trim().toLowerCase();
    final me = session!.username;
    if (contact.isEmpty || contact == me) {
      throw StateError('Choose another username to contact.');
    }
    final key = directConversationId(me, contact);
    final messages = await _history.load(key);
    // A typo should not open an empty conversation with nobody.
    if (messages.isEmpty) await _api!.fetchIdentity(contact);
    await devices!.publish().onError((_, _) {});
    final opened = OpenConversation(
      key: key,
      title: contact,
      messages: List.of(messages),
    );
    final messenger = DirectMessenger(
      api: _api!,
      vault: _vault!,
      contact: contact,
      transport: _peer,
      history: messages,
      registerAttachment: registerAttachment,
      callbacks: _callbacksFor(opened),
      onKey: (key, {reply}) => unawaited(
        cacheNotificationKey(contact, key, reply: reply).onError(
          (error, _) => log('Notification previews are unavailable: $error'),
        ),
      ),
    );
    _show(opened, direct: messenger);
    _mailbox = _mailbox.where((item) => item.room != key).toList();
    await _peer.connect(messenger);
  });

  Future<void> openGroup(GroupSummary group) => _open(() async {
    final key = 'group:${group.id}';
    final messages = await _history.load(key);
    await devices!.publish();
    final groupKeys = _groupKeys!;
    final ring = await groupKeys.load(group);
    unawaited(_shareGroupKeys([group]));
    final opened = OpenConversation(
      key: key,
      title: group.name,
      messages: List.of(messages),
      group: group,
    );
    final messenger = GroupMessenger(
      api: _api!,
      vault: _vault!,
      groupId: group.id,
      keys: ring,
      reloadKeys: () => groupKeys.load(opened.group ?? group),
      history: messages,
      registerAttachment: registerAttachment,
      callbacks: _callbacksFor(opened),
      onConferenceRefresh: _group.onConferenceRefresh,
    );
    _show(opened, group: messenger);
    groups = [
      for (final known in groups)
        known.id == group.id ? known.withUnreadCount(0) : known,
    ];
    await _group.connect(messenger, memberCount: group.members.length);
  });

  Future<void> _open(Future<void> Function() action) async {
    if (opening || _api == null) return;
    opening = true;
    _changed();
    try {
      await _disconnect();
      await action();
    } catch (error) {
      log('Could not open the conversation: $error');
      _notice(readableError(error));
    } finally {
      opening = false;
      _changed();
    }
  }

  void _show(
    OpenConversation opened, {
    DirectMessenger? direct,
    GroupMessenger? group,
  }) {
    conversation = opened;
    _directMessenger = direct;
    _groupMessenger = group;
    _messenger?.setVisible(_foreground);
    _applyPrivacy();
    _releaseScheduled();
    _removeExpired();
    _changed();
  }

  Future<void> closeConversation() async {
    if (conversation == null) return;
    await _disconnect();
    unawaited(refresh());
  }

  Future<void> _disconnect() async {
    final closing = conversation;
    _outgoingCallTimer?.cancel();
    _outgoingCallTimer = null;
    _scheduleTimer?.cancel();
    _expiryTimer?.cancel();
    revealed = null;
    // Close the clients while callbacks can still save what arrives.
    await _peer.disconnect();
    await _group.disconnect();
    if (closing != null) await _save(closing);
    conversation = null;
    _directMessenger = null;
    _groupMessenger = null;
    status = PeerStatus.idle;
    callSession.reset();
    showCallSummary = false;
    _changed();
  }

  MessengerCallbacks _callbacksFor(OpenConversation target) =>
      MessengerCallbacks(
        onMessage: (message) {
          target.messages.add(message);
          if (message.isWaiting) _releaseScheduled();
          if (message.expiresAt != null) _removeExpired();
          _remember(target);
          _scheduleSave(target);
          if (!message.isLocal &&
              !_foreground &&
              !target.isGroup &&
              !chatPreferences.muted.contains(target.chat)) {
            unawaited(
              showIncomingMessageNotification(
                contact: target.title,
                preview: message.keepFor == null
                    ? message.summary
                    : 'New message',
              ).onError((error, _) => log('Could not notify: $error')),
            );
          }
          _changed();
        },
        onEvent: (event, sender) {
          event.kind == ChatEventKind.timer
              ? _applyTimer(target, event, sender ?? target.title)
              : _applyEvent(target, event, sender ?? target.title);
          _scheduleSave(target);
          _changed();
        },
        onWithdrawn: (id) {
          final message = target.messages
              .where((message) => message.id == id)
              .firstOrNull;
          if (message == null) return;
          _withdraw(target, message);
          if (message.attachment == null) _returnedDrafts.add(message.text);
        },
        onMessageStatus: (ids, status) {
          target.messages.removeWhere(
            (message) => message.event != null && ids.contains(message.id),
          );
          for (var i = 0; i < target.messages.length; i++) {
            final message = target.messages[i];
            if (message.isLocal &&
                ids.contains(message.id) &&
                (message.status?.index ?? -1) < status.index) {
              target.messages[i] = message.withStatus(status);
            }
          }
          _removeExpired();
          _scheduleSave(target);
          _changed();
        },
        persist: () => _save(target),
        onNotice: _notice,
        onLog: log,
        onChanged: _changed,
      );

  void _remember(OpenConversation target) {
    if (target.isGroup) return;
    final last = target.messages.where((m) => m.isVisible).lastOrNull;
    final waiting = last == null && target.scheduled.isNotEmpty;
    if (last == null && !waiting) {
      _recent.remove(target.title);
      return;
    }
    _recent[target.title] = StoredConversation(
      conversationKey: target.key,
      contactUsername: target.title,
      lastText: last?.summary ?? 'Scheduled message',
      updatedAt: last?.sentAt ?? DateTime.now(),
    );
  }

  /// Applies a choice of how long new messages are kept to this device.
  void _applyTimer(OpenConversation target, ChatEvent event, String author) {
    final seconds = int.tryParse(event.value) ?? -1;
    if (seconds < 0 || seconds > longestTimer.inSeconds) return;
    final keepFor = seconds == 0 ? null : Duration(seconds: seconds);
    if (chatPreferences.timers[target.chat] == keepFor) return;
    unawaited(
      setChatPreferences(
        chatPreferences.copyWith(
          timers: {
            for (final entry in chatPreferences.timers.entries)
              if (entry.key != target.chat) entry.key: entry.value,
            target.chat: ?keepFor,
          },
        ),
      ),
    );
    final who = author == session?.username ? 'You' : author;
    target.messages.add(
      ChatMessage(
        text: keepFor == null
            ? '$who turned off disappearing messages'
            : '$who set new messages to disappear after '
                  '${describeDuration(keepFor)}',
        isLocal: author == session?.username,
        sentAt: DateTime.now(),
        notice: true,
      ),
    );
    _remember(target);
  }

  Duration? get keepFor => chatPreferences.timers[conversation?.chat];

  /// Chooses for everyone in the open conversation.
  void setKeepFor(Duration? keepFor) {
    final target = conversation;
    if (target == null || keepFor == this.keepFor) return;
    final event = ChatEvent(
      ChatEventKind.timer,
      value: '${keepFor?.inSeconds ?? 0}',
    );
    _applyTimer(target, event, session!.username);
    _scheduleSave(target);
    _messenger?.sendEvent(event);
    _changed();
  }

  /// Erases disappearing messages whose time is up, and wakes up again for
  /// the next one.
  void _removeExpired() {
    _expiryTimer?.cancel();
    final target = conversation;
    if (target == null) return;
    final now = DateTime.now();
    final before = target.messages.length;
    target.messages.removeWhere((message) => message.isExpired(now));
    if (target.messages.length < before) {
      _remember(target);
      _scheduleSave(target);
      _changed();
    }
    DateTime? next;
    for (final message in target.messages) {
      final at = message.expiresAt;
      if (at != null &&
          at.isAfter(now) &&
          (next == null || at.isBefore(next))) {
        next = at;
      }
    }
    if (next == null) return;
    const longest = Duration(hours: 1);
    final wait = next.difference(now);
    _expiryTimer = Timer(
      wait > longest ? longest : wait + const Duration(milliseconds: 20),
      _removeExpired,
    );
  }

  void star(ChatMessage message) {
    final target = conversation;
    if (target == null) return;
    final index = target.messages.indexWhere((m) => m.id == message.id);
    if (index < 0) return;
    target.messages[index] = message.withStar(!message.starred);
    _scheduleSave(target);
    _changed();
  }

  void _applyEvent(OpenConversation target, ChatEvent event, String author) {
    final index = target.messages.indexWhere((m) => m.id == event.target);
    if (index < 0) return;
    final message = target.messages[index];
    target.messages[index] = message.after(
      event,
      author: author,
      sender: message.isLocal
          ? session!.username
          : message.sender ?? target.title,
    );
    _remember(target);
  }

  void _changeMessage(ChatEvent event) {
    final target = conversation;
    if (target == null) return;
    _applyEvent(target, event, session!.username);
    _messenger?.sendEvent(event);
  }

  /// Adds or replaces the user's reaction, or takes back the same one.
  void react(ChatMessage message, String emoji) => _changeMessage(
    ChatEvent(
      ChatEventKind.react,
      target: message.id!,
      value: message.reactions[session!.username] == emoji ? '' : emoji,
    ),
  );

  void editMessage(ChatMessage message, String text) => _changeMessage(
    ChatEvent(ChatEventKind.edit, target: message.id!, value: text),
  );

  void deleteMessage(ChatMessage message, {required bool forEveryone}) {
    if (forEveryone) {
      _changeMessage(ChatEvent(ChatEventKind.delete, target: message.id!));
    } else if (conversation case final target?) {
      _withdraw(target, message);
    }
  }

  void _withdraw(OpenConversation target, ChatMessage message) {
    target.messages.removeWhere(
      (known) =>
          identical(known, message) ||
          known.id != null && known.id == message.id,
    );
    _remember(target);
    _scheduleSave(target);
    _changed();
  }

  /// Moves messages whose time has come to their place in the conversation,
  /// and wakes up again for the next one.
  void _releaseScheduled() {
    _scheduleTimer?.cancel();
    final target = conversation;
    if (target == null) return;
    final due = [
      for (final message in target.messages)
        if (message.scheduled && !message.isWaiting) message,
    ];
    for (final message in due) {
      target.messages.remove(message);
      final before = target.messages.lastIndexWhere(
        (m) => m.isVisible && !m.sentAt.isAfter(message.sentAt),
      );
      target.messages.insert(before + 1, message.released());
    }
    if (due.isNotEmpty) {
      _remember(target);
      _scheduleSave(target);
      _changed();
    }
    final next = target.scheduled.firstOrNull;
    if (next == null) return;
    // Browsers cannot wait longer than 24 days at once.
    const longest = Duration(hours: 1);
    final wait = next.sentAt.difference(DateTime.now());
    _scheduleTimer = Timer(
      wait > longest ? longest : wait + const Duration(milliseconds: 20),
      _releaseScheduled,
    );
  }

  /// Sends a copy to another conversation, which is opened to show it.
  Future<void> forward(
    ChatMessage message, {
    String? contact,
    GroupSummary? group,
  }) async {
    if (group != null) {
      if (conversation?.key != 'group:${group.id}') await openGroup(group);
      if (conversation?.key != 'group:${group.id}') return;
    } else {
      if (conversation?.title != contact) await openDirect(contact!);
      if (conversation?.title != contact) return;
    }
    if (message.attachment case final attachment?) {
      _messenger?.sendAttachment(attachment, forwarded: true);
    } else {
      _messenger?.sendText(message.text, forwarded: true);
    }
  }

  /// Withdraws a scheduled message, and sends it right away if asked to.
  Future<void> cancelScheduled(ChatMessage message, {bool send = false}) async {
    final target = conversation;
    final messenger = _messenger;
    if (target == null || messenger == null) return;
    try {
      if (await messenger.cancelScheduled(message)) {
        _withdraw(target, message);
        if (send) {
          if (message.attachment case final attachment?) {
            messenger.sendAttachment(attachment, replyTo: message.replyTo);
          } else {
            messenger.sendText(message.text, replyTo: message.replyTo);
          }
        }
      } else {
        _notice('That message was already sent.');
      }
    } catch (error) {
      _notice(readableError(error));
    }
  }

  void _scheduleSave(OpenConversation target) {
    _saveTimer?.cancel();
    _saveTimer = Timer(_saveDelay, () => unawaited(_save(target)));
  }

  Future<void> _save(OpenConversation target) {
    _saveTimer?.cancel();
    return _history.save(target.key, target.messages);
  }

  bool get canSend => _messenger?.canTransmit ?? false;
  String? get typingUser => _messenger?.typingUser;
  ContactTrust? get contactTrust =>
      conversation?.isGroup == false ? _directMessenger?.trust : null;
  bool get encryptionReady =>
      conversation?.isGroup == true ||
      (_directMessenger?.encryptionReady ?? false);
  bool get online => _messenger?.socketOpen ?? false;

  /// Whether the contact has this conversation open right now.
  bool get contactPresent =>
      _directMessenger?.contactPresent == true || _peer.channelOpen;

  void sendText(String text, {DateTime? at, ChatMessage? replyTo}) =>
      _messenger?.sendText(text, at: at, replyTo: _quote(replyTo));

  void sendAttachment(
    AttachmentData attachment, {
    DateTime? at,
    ChatMessage? replyTo,
  }) =>
      _messenger?.sendAttachment(attachment, at: at, replyTo: _quote(replyTo));

  Quote? _quote(ChatMessage? message) =>
      message == null ? null : Quote.of(message, author: authorOf(message));

  String authorOf(ChatMessage message) => message.isLocal
      ? session!.username
      : message.sender ?? conversation!.title;

  void notifyTyping() => _messenger?.notifyTyping();

  // ----------------------------------------------------------------- groups

  /// Each returns a problem to show, or null once done.
  Future<String?> renameGroup(String name) =>
      _changeGroup((api, group) => api.renameGroup(group.id, name.trim()));

  Future<String?> addGroupMembers(Iterable<String> members) => _changeGroup(
    (api, group) => api.addGroupMembers(group.id, members.toList()),
  );

  Future<String?> removeGroupMember(String member) =>
      _changeGroup((api, group) => api.removeGroupMember(group.id, member));

  Future<String?> _changeGroup(
    Future<void> Function(PeepApi api, GroupSummary group) change,
  ) async {
    final group = conversation?.group;
    if (group == null) return 'Open the group first.';
    try {
      await change(_api!, group);
      await refresh();
      return null;
    } catch (error) {
      return readableError(error);
    }
  }

  /// Leaves the group and erases it from this device.
  Future<void> leaveGroup(GroupSummary group) async {
    try {
      await _api!.removeGroupMember(group.id, session!.username);
      groups = groups.where((known) => known.id != group.id).toList();
      await _vault!.forgetGroupKeys(group.id);
      await deleteChat('group:${group.id}');
      await refresh();
    } catch (error) {
      _notice(readableError(error));
    }
  }

  // ------------------------------------------------------------------ chats

  /// Erases a conversation from this device. [chat] is a username or
  /// `group:<id>`.
  Future<void> deleteChat(String chat) async {
    final key = chat.startsWith('group:')
        ? chat
        : directConversationId(session!.username, chat);
    if (conversation?.key == key) await closeConversation();
    await _history.delete(key);
    _recent.remove(chat);
    await setChatPreferences(
      chatPreferences.copyWith(
        pinned: {...chatPreferences.pinned}..remove(chat),
        archived: {...chatPreferences.archived}..remove(chat),
      ),
    );
  }

  Future<void> setBlocked(String contact, bool block) async {
    try {
      await _api!.setBlocked(contact, block);
      blocked = {...blocked}..remove(contact);
      if (block) {
        blocked = {...blocked, contact};
        // Also ends the direct connection between the two devices.
        if (conversation?.title == contact) await closeConversation();
      }
      _notice(block ? 'You blocked $contact.' : 'You unblocked $contact.');
    } catch (error) {
      _notice(readableError(error));
    }
    _changed();
  }

  /// Messages in any conversation that contain [query], newest first.
  Future<List<FoundMessage>> search(String query) {
    final wanted = query.trim().toLowerCase();
    return _find(
      (message) =>
          message.text.toLowerCase().contains(wanted) ||
          (message.attachment?.name.toLowerCase().contains(wanted) ?? false),
    );
  }

  Future<List<FoundMessage>> starred() => _find((message) => message.starred);

  Future<List<FoundMessage>> _find(bool Function(ChatMessage) test) async {
    if (conversation case final open?) await _save(open);
    final found = await _history.find(session!.username, test);
    return [
      for (final item in found)
        if (nameOf(item.conversation) != null) item,
    ];
  }

  /// The name of a stored conversation, or null for a group left earlier.
  String? nameOf(String conversation) {
    if (conversation.startsWith('group:')) {
      return _groupOf(conversation)?.name;
    }
    final [_, first, second] = conversation.split(':');
    return first == session?.username ? second : first;
  }

  GroupSummary? _groupOf(String conversation) => groups
      .where((group) => _sameKey('group:${group.id}', conversation))
      .firstOrNull;

  /// Stored conversations have lower-case keys, unlike the ids of groups.
  static bool _sameKey(String? a, String b) =>
      a?.toLowerCase() == b.toLowerCase();

  void reveal(String message) {
    revealed = RevealRequest(message);
    _changed();
  }

  Future<void> openFound(FoundMessage found) async {
    if (!_sameKey(conversation?.key, found.conversation)) {
      final group = _groupOf(found.conversation);
      group != null
          ? await openGroup(group)
          : await openDirect(nameOf(found.conversation)!);
    }
    final id = found.message.id;
    if (id != null) reveal(id);
  }

  Future<String?> safetyNumber() async =>
      _directMessenger?.safetyNumberWithContact();

  Future<void> acceptNewKey() async {
    await _directMessenger?.acceptNewKey();
    // Group keys were withheld from the unreviewed key.
    _sharedGroups.clear();
    unawaited(_shareGroupKeys(groups));
  }

  Future<void> setVerified(bool verified) async =>
      _directMessenger?.setVerified(verified);

  void setForeground(bool foreground) {
    if (foreground == _foreground) return;
    _foreground = foreground;
    _messenger?.setVisible(foreground);
    if (!foreground) {
      _backgroundSince = DateTime.now();
      return;
    }
    // A suspended device usually wakes up to a dead connection.
    final since = _backgroundSince;
    if (since != null &&
        DateTime.now().difference(since) > const Duration(seconds: 30)) {
      _inbox?.reconnect();
      _messenger?.reconnect();
    }
  }

  // ------------------------------------------------------------------ calls

  bool get _inGroup => conversation?.isGroup ?? false;
  CallState get callState => _inGroup ? _group.callState : _peer.callState;
  bool get inCall => _peer.callActive || _group.callActive;
  bool get canCall =>
      _inGroup ? _groupMessenger?.socketOpen ?? false : _peer.channelOpen;
  bool get cameraEnabled =>
      _inGroup ? _group.cameraEnabled : _peer.cameraEnabled;
  bool get microphoneEnabled =>
      _inGroup ? _group.microphoneEnabled : _peer.microphoneEnabled;
  bool get screenShareEnabled =>
      _inGroup ? _group.screenShareEnabled : _peer.screenShareEnabled;
  bool get screenSharePaused =>
      _inGroup ? _group.screenSharePaused : _peer.screenSharePaused;
  String? get localVideoViewType =>
      _inGroup ? _group.localVideoViewType : _peer.localVideoViewType;
  List<MediaView> get remoteVideoViews => _inGroup
      ? _group.remoteVideoViews
      : [
          MediaView(
            title: conversation?.title ?? '',
            viewType: _peer.remoteVideoViewType,
          ),
        ];

  void startCall() {
    showCallSummary = false;
    if (_inGroup) {
      unawaited(_group.startConference());
    } else {
      _peer.startCall();
    }
    _changed();
  }

  void acceptCall() => unawaited(_peer.acceptCall());

  void declineCall() {
    callSession.endOutcome = 'Call declined';
    _peer.declineCall();
  }

  void endCall({String? outcome}) {
    callSession.endOutcome =
        outcome ??
        (callState != CallState.active
            ? 'Call canceled'
            : _inGroup
            ? 'You left the call'
            : 'Call ended');
    unawaited(_inGroup ? _group.endConference() : _peer.endCall());
  }

  void dismissCallSummary() {
    showCallSummary = false;
    _changed();
  }

  void toggleCamera() => unawaited(
    _inGroup
        ? _group.setCameraEnabled(!_group.cameraEnabled)
        : _peer.setCameraEnabled(!_peer.cameraEnabled),
  );

  void toggleMicrophone() => unawaited(
    _inGroup
        ? _group.setMicrophoneEnabled(!_group.microphoneEnabled)
        : _peer.setMicrophoneEnabled(!_peer.microphoneEnabled),
  );

  void toggleScreenShare() => _shareScreen(!screenShareEnabled);
  void changeScreenSource() => _shareScreen(true);

  void _shareScreen(bool enabled) => unawaited(
    _inGroup
        ? _group.setScreenShareEnabled(enabled)
        : _peer.setScreenShareEnabled(enabled),
  );

  void toggleScreenSharePause() => unawaited(
    _inGroup
        ? _group.setScreenSharePaused(!_group.screenSharePaused)
        : _peer.setScreenSharePaused(!_peer.screenSharePaused),
  );

  /// Returns a problem to show in the settings sheet, if any.
  Future<String?> saveMediaSettings(MediaSettings settings) async {
    try {
      await _mediaSettingsStore.save(settings);
    } catch (error) {
      return readableError(error);
    }
    mediaSettings = settings;
    _changed();
    final failures = <String>[];
    for (final apply in [_peer.setMediaSettings, _group.setMediaSettings]) {
      try {
        await apply(settings);
      } catch (error) {
        failures.add(readableError(error));
      }
    }
    return failures.isEmpty
        ? null
        : 'Preferences saved for the next call. Live limits could not be '
              'applied: ${failures.join('; ')}';
  }

  void _callChanged({required bool group}) {
    final open = conversation;
    if (open != null && group == open.isGroup) {
      final state = callState;
      if (!group) _directMessenger?.setInCall(state != CallState.idle);
      if (!group && state == CallState.outgoing) {
        _outgoingCallTimer ??= Timer(_outgoingCallLimit, () {
          if (_peer.callState == CallState.outgoing) {
            endCall(outcome: 'No answer');
          }
        });
      } else {
        _outgoingCallTimer?.cancel();
        _outgoingCallTimer = null;
      }
      final previous = callSession.summary;
      callSession.update(state, title: open.name, group: group);
      final summary = callSession.summary;
      if (summary != null && !identical(summary, previous)) {
        showCallSummary = true;
        callHistory.insert(
          0,
          CallHistoryEntry(
            title: summary.title,
            subtitle: summary.connected
                ? '${summary.outcome} · ${formatCallDuration(summary.duration)}'
                : summary.outcome,
            startedAt: summary.startedAt,
            outgoing: summary.outgoing,
          ),
        );
        unawaited(
          _preferences
              .saveCalls(session!.username, callHistory)
              .onError((error, _) => log('Could not save the call: $error')),
        );
      }
    }
    _changed();
  }

  // --------------------------------------------------------------- feedback

  void _setStatus(PeerStatus next) {
    status = next;
    _changed();
  }

  void _notice(String message) {
    if (!_disposed) _notices.add(message);
  }

  void log(String message) {
    if (message == 'Call declined.') {
      callSession.endOutcome = 'Call declined';
    } else if (message.startsWith('Could not start microphone:') ||
        message.startsWith('Could not start group call:')) {
      callSession.endOutcome = 'Call could not start';
    }
    logs.add(message);
    if (logs.length > 80) logs.removeRange(0, logs.length - 80);
    final failure = _mediaFailures.entries
        .where((entry) => message.startsWith(entry.key))
        .firstOrNull;
    if (failure != null) _notice(failure.value);
    _changed();
  }

  static const _mediaFailures = {
    'Could not start microphone:':
        'Microphone unavailable. Check permissions or try another input device.',
    'Could not start camera:':
        'Camera unavailable. Check permissions or try another camera.',
    'Could not share screen:':
        'Screen sharing did not start. Try again and choose a screen.',
    'Could not update screen sharing:':
        'Could not change screen sharing. Please try again.',
    'Could not start group call:':
        'The group call could not start. Check your connection and media '
        'permissions, then try again.',
  };

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _outgoingCallTimer?.cancel();
    _purgeTimer?.cancel();
    _expiryTimer?.cancel();
    devices?.dispose();
    _inbox?.dispose();
    unawaited(_peer.disconnect());
    unawaited(_group.disconnect());
    _scheduleTimer?.cancel();
    unawaited(_notices.close());
    unawaited(_returnedDrafts.close());
    super.dispose();
  }
}
