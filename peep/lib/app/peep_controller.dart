import 'dart:async';

import 'package:flutter/foundation.dart';

import '../crypto/key_vault.dart';
import '../media/media_settings.dart';
import '../messaging/group_keys.dart';
import '../messaging/inbox_watcher.dart';
import '../messaging/messenger.dart';
import '../models/call_session.dart';
import '../models/conversation_id.dart';
import '../peer.dart';
import '../services/peep_api.dart';
import '../storage/message_history.dart';
import '../ui/messenger_home.dart' show CallHistoryEntry, ChatListEntry;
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
  final GroupSummary? group;
  final List<ChatMessage> messages;
  bool get isGroup => group != null;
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
  late final PeerClient _peer;
  late final GroupClient _group;

  PeepApi? _api;
  KeyVault? _vault;
  InboxWatcher? _inbox;
  DirectMessenger? _directMessenger;
  GroupMessenger? _groupMessenger;
  bool _identityPublished = false;
  Future<void>? _publishing;
  final Set<String> _sharedGroups = {};
  bool _refreshing = false;
  bool _refreshAgain = false;
  bool _foreground = true;
  DateTime? _backgroundSince;
  bool _disposed = false;
  Timer? _saveTimer;
  Timer? _outgoingCallTimer;

  AuthSession? session;
  OpenConversation? conversation;
  PeerStatus status = PeerStatus.idle;
  MediaSettings mediaSettings = MediaSettings.defaults;
  bool groupsBusy = false;
  bool opening = false;
  bool showCallSummary = false;
  List<GroupSummary> groups = const [];
  final List<CallHistoryEntry> callHistory = [];
  final List<String> logs = [];
  final CallSessionTracker callSession = CallSessionTracker();
  final Map<String, StoredConversation> _recent = {};
  List<MailboxSummary> _mailbox = const [];

  /// Short messages worth interrupting the user for.
  Stream<String> get notices => _notices.stream;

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
      await _begin(server, restored);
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
    final created = await PeepApi(
      server,
    ).register(email: email, username: username, password: password);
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
    ).signIn(username: username, password: password);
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

  Future<void> _begin(Uri server, AuthSession opened) async {
    final vault = _vault = KeyVault(opened.username);
    session = opened;
    _useServer(server, opened);
    log('Signed in.');
    try {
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
    _changed();
  }

  void _useServer(Uri server, AuthSession session) {
    final api = _api = PeepApi(server, token: session.token);
    _inbox?.dispose();
    _inbox = InboxWatcher(
      api: api,
      onActivity: () => unawaited(refresh()),
      onSessionEnded: () {
        if (!identical(_api, api)) return;
        _notice('Your session has ended. Please sign in again.');
        unawaited(signOut());
      },
    );
    unawaited(
      startMessageNotifications(
        signalingUri: server,
        session: session,
      ).onError((error, _) => log('Notifications are unavailable: $error')),
    );
  }

  /// Uses a different address for the same account.
  Future<void> changeServer(Uri server) async {
    final current = session;
    if (current == null || server == _api?.signalingUri) return;
    await closeConversation();
    _identityPublished = false;
    _useServer(server, current);
    await _saveSession(server, current);
  }

  Future<void> changePassword(String current, String replacement) =>
      _api!.changePassword(current: current, replacement: replacement);

  Future<void> signOut() async {
    final api = _api;
    await closeConversation();
    _inbox?.dispose();
    _inbox = null;
    _api = null;
    _vault = null;
    _identityPublished = false;
    _sharedGroups.clear();
    session = null;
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
        await _publishIdentity();
        final (loadedGroups, mailbox) = await (
          api.listGroups(),
          api.listMailbox(),
        ).wait;
        if (!identical(api, _api)) return;
        final open = conversation?.key;
        groups = [
          for (final group in loadedGroups)
            open == 'group:${group.id}' ? group.withUnreadCount(0) : group,
        ];
        _mailbox = mailbox.where((item) => item.room != open).toList();
        _changed();
        unawaited(_shareGroupKeys(loadedGroups));
      } while (_refreshAgain);
    } on ParallelWaitError catch (error) {
      log('Could not refresh: ${error.errors}');
    } catch (error) {
      log('Could not refresh: $error');
    } finally {
      _refreshing = false;
    }
  }

  Future<void> _publishIdentity() async {
    if (_identityPublished) return;
    try {
      await (_publishing ??= _publishIdentityOnce());
      _identityPublished = true;
    } finally {
      _publishing = null;
    }
  }

  Future<void> _publishIdentityOnce() async {
    final api = _api!;
    final identity = (await _vault!.identity()).public;
    final published = await api.fetchIdentity(session!.username);
    if (published?.fingerprint == identity.fingerprint) return;
    await api.publishIdentity(identity);
    log('Post-quantum identity published.');
    if (published != null) {
      _notice(
        'This device now receives your messages. Your contacts will be told '
        'that your security key changed.',
      );
    }
  }

  /// Re-seals known group keys for members who joined or replaced a device.
  Future<void> _shareGroupKeys(List<GroupSummary> groups) async {
    final keys = _groupKeys;
    if (keys == null) return;
    for (final group in groups) {
      if (!_sharedGroups.add(group.id)) continue;
      try {
        await keys.share(group);
      } catch (error) {
        _sharedGroups.remove(group.id);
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
        lastText: item.unreadCount == 1
            ? 'New encrypted message'
            : '${item.unreadCount} new encrypted messages',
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
        await _publishIdentity();
        await _groupKeys!.create(group);
        _sharedGroups.add(group.id);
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
    await _publishIdentity().onError((_, _) {});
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
      onKey: (key, {required confirmed}) => unawaited(
        cacheNotificationKey(contact, key, confirmed: confirmed).onError(
          (error, _) => log('Notification previews are unavailable: $error'),
        ),
      ),
    )..setVisible(_foreground);
    _show(opened, direct: messenger);
    _mailbox = _mailbox.where((item) => item.room != key).toList();
    await _peer.connect(messenger);
  });

  Future<void> openGroup(GroupSummary group) => _open(() async {
    final key = 'group:${group.id}';
    final messages = await _history.load(key);
    await _publishIdentity();
    final groupKey = await _groupKeys!.load(group);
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
      groupKey: groupKey,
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
          _remember(target, message);
          _scheduleSave(target);
          if (!message.isLocal && !_foreground && !target.isGroup) {
            unawaited(
              showIncomingMessageNotification(
                contact: target.title,
                preview: message.text,
              ).onError((error, _) => log('Could not notify: $error')),
            );
          }
          _changed();
        },
        onMessageStatus: (ids, status) {
          for (var i = 0; i < target.messages.length; i++) {
            final message = target.messages[i];
            if (message.isLocal &&
                ids.contains(message.id) &&
                (message.status?.index ?? -1) < status.index) {
              target.messages[i] = message.withStatus(status);
            }
          }
          _scheduleSave(target);
          _changed();
        },
        persist: () => _save(target),
        onNotice: _notice,
        onLog: log,
        onChanged: _changed,
      );

  void _remember(OpenConversation target, ChatMessage message) {
    if (target.isGroup) return;
    _recent[target.title] = StoredConversation(
      conversationKey: target.key,
      contactUsername: target.title,
      lastText: message.attachment?.name ?? message.text,
      updatedAt: message.sentAt,
    );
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

  void sendText(String text) => _messenger?.sendText(text);
  void notifyTyping() => _messenger?.notifyTyping();

  Future<void> sendAttachment() async {
    final messenger = _messenger;
    final attachment = await pickAttachment();
    if (attachment == null || messenger == null || messenger.closed) return;
    messenger.sendAttachment(attachment);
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
    _directMessenger?.setVisible(foreground);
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
      callSession.update(state, title: open.title, group: group);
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
    _inbox?.dispose();
    unawaited(_peer.disconnect());
    unawaited(_group.disconnect());
    unawaited(_notices.close());
    super.dispose();
  }
}
