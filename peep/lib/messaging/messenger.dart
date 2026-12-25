import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show protected;

import '../crypto/identity.dart' show secureRandomBytes, safetyNumber;
import '../crypto/key_exchange.dart';
import '../crypto/key_vault.dart';
import '../crypto/secure_session.dart';
import '../models/attachment_payload.dart';
import '../models/peer_models.dart';
import '../services/peep_api.dart';
import '../storage/message_history.dart' show AttachmentRegistrar;
import 'reconnecting_socket.dart';

/// What a conversation reports to the screen that shows it.
class MessengerCallbacks {
  const MessengerCallbacks({
    required this.onMessage,
    required this.onMessageStatus,
    required this.persist,
    required this.onNotice,
    required this.onLog,
    required this.onChanged,
  });

  final void Function(ChatMessage message) onMessage;
  final void Function(Set<String> ids, MessageStatus status) onMessageStatus;

  /// Saves everything reported so far. The server only forgets a message
  /// after this completes.
  final Future<void> Function() persist;

  /// Something the user should know about.
  final void Function(String message) onNotice;
  final void Function(String message) onLog;

  /// Connection, trust, or typing state changed.
  final void Function() onChanged;
}

enum _Route { channel, mailbox }

class _Outgoing {
  _Outgoing(this.message);
  final ChatMessage message;
  _Route? route;
  bool skipChannel = false;
  Timer? timer;
}

class _TransportClosed implements Exception {
  const _TransportClosed();
}

/// Encrypted messaging for one open conversation, independent of platform and
/// of WebRTC: queuing, attachments, de-duplication and acknowledgements.
abstract class Messenger {
  Messenger({
    required this.api,
    required this.vault,
    required this.callbacks,
    required this.registerAttachment,
    required List<ChatMessage> history,
    this._connector,
  }) {
    for (final message in history) {
      final id = message.id;
      if (id == null) continue;
      if (!message.isLocal) {
        _seen.add(_seenKey(message.sender, id));
      } else if (message.status == MessageStatus.sending) {
        _outbox[id] = _Outgoing(message);
      }
    }
  }

  /// The data channel stays well below mobile SCTP limits; the mailbox takes
  /// larger pieces so that an attachment needs fewer stored rows.
  static const _mailboxChunkChars = maxAttachmentChunkChars;
  static const _channelReceiptTimeout = Duration(seconds: 10);

  final PeepApi api;
  final KeyVault vault;
  final MessengerCallbacks callbacks;
  final AttachmentRegistrar registerAttachment;
  final SocketConnector? _connector;

  ReconnectingSocket? _socket;
  final Map<String, _Outgoing> _outbox = {};
  final Set<String> _seen = {};
  final Map<String, (IncomingAttachmentPayload, DateTime, int?)> _incoming = {};
  Future<void> _sending = Future.value();
  Future<void> _receiving = Future.value();
  bool _closed = false;
  int _highestStored = 0;
  int? _firstHeld;
  Timer? _ackTimer;
  Timer? _typingTimer;
  DateTime? _typingSentAt;
  String? _typingUser;

  bool get socketOpen => _socket?.isOpen ?? false;
  bool get closed => _closed;

  /// Who is typing right now, if anyone.
  String? get typingUser => _typingUser;

  /// Whether messages can leave the device now instead of being queued.
  bool get canTransmit;

  @protected
  bool get channelOpen => false;

  @protected
  Map<String, String> get socketQuery;

  /// Encrypts and sends one payload, or throws [_TransportClosed].
  Future<void> _deliver(
    Map<String, dynamic> payload,
    _Route route, {
    required bool silent,
    String? reference,
  });

  @protected
  Future<void> handleFrame(Map<String, dynamic> frame);

  @protected
  Future<void> sendTyping();

  /// Called for each new or repeated message, so it can be confirmed.
  @protected
  void onReceived(String id) {}

  @protected
  void openSocket() {
    if (_closed) return;
    _socket = ReconnectingSocket(
      uri: api.signalingUri.replace(
        queryParameters: {'token': api.token, ...socketQuery},
      ),
      connector: _connector,
      onOpen: () {
        // Everything unacknowledged is delivered again on a new connection.
        _highestStored = 0;
        _firstHeld = null;
        _incoming.clear();
        callbacks.onLog('Connected to the server.');
        callbacks.onChanged();
        onSocketOpen();
      },
      onClosed: () {
        _requeue(_Route.mailbox);
        callbacks.onLog('Connection lost. Reconnecting.');
        onSocketClosed();
        callbacks.onChanged();
      },
      onFrame: (frame) => _receive(() => handleFrame(frame)),
    )..connect();
  }

  @protected
  void onSocketOpen() => pump();

  @protected
  void onSocketClosed() {}

  void reconnect() => _socket?.reconnect();

  /// Finishes work already received, then closes the connection.
  Future<void> close() async {
    if (_closed) return;
    await _receiving.timeout(const Duration(seconds: 2), onTimeout: () {});
    await _acknowledge();
    _closed = true;
    _ackTimer?.cancel();
    _typingTimer?.cancel();
    for (final entry in _outbox.values) {
      entry.timer?.cancel();
    }
    _socket?.dispose();
  }

  void sendText(String text) => _enqueue(
    ChatMessage(
      id: _newId(),
      text: text,
      isLocal: true,
      sentAt: DateTime.now(),
      status: MessageStatus.sending,
    ),
  );

  void sendAttachment(AttachmentData attachment) {
    validateAttachmentMetadata(
      name: attachment.name,
      mimeType: attachment.mimeType,
      size: attachment.size,
    );
    if (!isValidAttachmentDataUrl(
      dataUrl: attachment.dataUrl,
      mimeType: attachment.mimeType,
      size: attachment.size,
    )) {
      throw StateError('Could not prepare the selected attachment.');
    }
    _enqueue(
      ChatMessage(
        id: _newId(),
        text: attachment.name,
        isLocal: true,
        sentAt: DateTime.now(),
        attachment: registerAttachment(attachment),
        status: MessageStatus.sending,
      ),
    );
  }

  /// Tells the other side that the user is typing, at most every 3 seconds.
  void notifyTyping() {
    final now = DateTime.now();
    final last = _typingSentAt;
    if (last != null && now.difference(last) < const Duration(seconds: 3)) {
      return;
    }
    _typingSentAt = now;
    unawaited(sendTyping().onError((_, _) {}));
  }

  static String _newId() => base64UrlEncode(secureRandomBytes(12));

  static String _seenKey(String? sender, String id) => '${sender ?? ''}:$id';

  void _enqueue(ChatMessage message) {
    _outbox[message.id!] = _Outgoing(message);
    _typingSentAt = null;
    callbacks.onMessage(message);
    pump();
  }

  /// Sends whatever is queued, in order, over the best open route.
  @protected
  void pump() {
    _sending = _sending.then((_) async {
      for (final entry in _outbox.values.toList()) {
        if (_closed || !canTransmit) return;
        if (entry.route != null || !_outbox.containsValue(entry)) continue;
        final route = channelOpen && !entry.skipChannel
            ? _Route.channel
            : _Route.mailbox;
        entry.route = route;
        try {
          await _transmit(entry.message, route);
          if (route == _Route.channel) _awaitReceipt(entry);
        } on _TransportClosed {
          entry.route = null;
          if (canTransmit) scheduleMicrotask(pump);
          return;
        } catch (error) {
          entry.route = null;
          callbacks.onLog('Could not send a message: $error');
          return;
        }
      }
    });
  }

  /// An open channel can lead to a suspended device. Fall back to the mailbox
  /// if no receipt arrives; the recipient ignores the duplicate.
  void _awaitReceipt(_Outgoing entry) {
    entry.timer = Timer(_channelReceiptTimeout, () {
      if (_closed || entry.route != _Route.channel) return;
      entry
        ..skipChannel = true
        ..route = null;
      pump();
    });
  }

  void _requeue(_Route route) {
    for (final entry in _outbox.values) {
      if (entry.route == route) {
        entry.timer?.cancel();
        entry.route = null;
      }
    }
  }

  Future<void> _transmit(ChatMessage message, _Route route) async {
    final id = message.id!;
    final sentAt = message.sentAt.toUtc().toIso8601String();
    final attachment = message.attachment;
    if (attachment == null) {
      await _deliver(
        {'kind': 'chat', 'id': id, 'text': message.text, 'sentAt': sentAt},
        route,
        silent: false,
        reference: id,
      );
      return;
    }
    await _deliver(
      {
        'kind': 'attachment-start',
        'id': id,
        'name': attachment.name,
        'mimeType': attachment.mimeType,
        'size': attachment.size,
        'sentAt': sentAt,
      },
      route,
      silent: true,
    );
    final data = attachment.dataUrl;
    final step = route == _Route.channel
        ? attachmentChunkChars
        : _mailboxChunkChars;
    for (var offset = 0; offset < data.length; offset += step) {
      await _deliver(
        {
          'kind': 'attachment-chunk',
          'id': id,
          'data': data.substring(offset, min(offset + step, data.length)),
        },
        route,
        silent: true,
      );
    }
    await _deliver(
      {'kind': 'attachment-end', 'id': id, 'name': attachment.name},
      route,
      silent: false,
      reference: id,
    );
  }

  @protected
  void settle(Iterable<String> ids, MessageStatus status) {
    final settled = <String>{...ids};
    for (final id in settled) {
      _outbox.remove(id)?.timer?.cancel();
    }
    if (settled.isNotEmpty) callbacks.onMessageStatus(settled, status);
  }

  /// Runs [action] after everything received earlier has been handled, which
  /// keeps attachment pieces in order.
  void _receive(Future<void> Function() action) {
    _receiving = _receiving.then((_) async {
      if (_closed) return;
      try {
        await action();
      } catch (error) {
        callbacks.onLog('Could not process an update: $error');
      }
    });
  }

  @protected
  void noteStored(Object? id, {bool held = false}) {
    if (id is! int) return;
    if (held) _firstHeld = min(_firstHeld ?? id, id);
    _highestStored = max(_highestStored, id);
    _ackTimer?.cancel();
    _ackTimer = Timer(const Duration(milliseconds: 300), _acknowledge);
  }

  Future<void> _acknowledge() async {
    _ackTimer?.cancel();
    if (_highestStored == 0) return;
    var upTo = _highestStored;
    if (_firstHeld case final held?) upTo = min(upTo, held - 1);
    final abandoned = DateTime.now().subtract(const Duration(hours: 1));
    for (final (_, startedAt, storedId) in _incoming.values) {
      if (storedId != null && startedAt.isAfter(abandoned)) {
        upTo = min(upTo, storedId - 1);
      }
    }
    if (upTo <= 0) return;
    await callbacks.persist();
    _socket?.send({'type': 'stored-ack', 'upTo': upTo});
  }

  /// Handles payloads common to direct and group conversations.
  @protected
  void handleContent(
    Map<String, dynamic> payload, {
    String? sender,
    Map<String, dynamic>? stored,
  }) {
    final id = payload['id'];
    if (id is! String || id.isEmpty || id.length > 128) return;
    final key = _seenKey(sender, id);
    switch (payload['kind']) {
      case 'chat' when payload['text'] is String:
        if (_seen.add(key)) {
          _setTyping(null);
          callbacks.onMessage(
            ChatMessage(
              id: id,
              text: payload['text'] as String,
              isLocal: false,
              sentAt: _sentAt(payload['sentAt']),
              sender: sender,
            ),
          );
        }
        onReceived(id);
      case 'attachment-start' when !_seen.contains(key):
        final storedAt = stored?['storedAt'];
        try {
          _incoming[key] = (
            IncomingAttachmentPayload(
              name: payload['name'] as String,
              mimeType: payload['mimeType'] as String,
              size: payload['size'] as int,
              sentAt: _sentAt(payload['sentAt']),
            ),
            storedAt is int
                ? DateTime.fromMillisecondsSinceEpoch(storedAt * 1000)
                : DateTime.now(),
            stored?['id'] as int?,
          );
        } catch (_) {
          callbacks.onLog('Discarded an invalid or oversized attachment.');
        }
      case 'attachment-chunk':
        final chunk = payload['data'];
        final incoming = _incoming[key]?.$1;
        if (incoming != null &&
            (chunk is! String || !incoming.appendChunk(chunk))) {
          _incoming.remove(key);
          callbacks.onLog('Discarded an invalid attachment chunk.');
        }
      case 'attachment-end':
        if (!_seen.contains(key)) {
          final incoming = _incoming.remove(key)?.$1;
          final dataUrl = incoming?.takeValidatedDataUrl();
          if (incoming == null || dataUrl == null) {
            callbacks.onLog('Discarded an incomplete attachment.');
            return;
          }
          _seen.add(key);
          callbacks.onMessage(
            ChatMessage(
              id: id,
              text: incoming.name,
              isLocal: false,
              sentAt: incoming.sentAt,
              sender: sender,
              attachment: registerAttachment(
                AttachmentData(
                  name: incoming.name,
                  mimeType: incoming.mimeType,
                  size: incoming.size,
                  dataUrl: dataUrl,
                ),
              ),
            ),
          );
        }
        onReceived(id);
      case 'typing' when sender != null || this is DirectMessenger:
        _setTyping(sender ?? (this as DirectMessenger).contact);
    }
  }

  void _setTyping(String? username) {
    _typingTimer?.cancel();
    if (username != null) {
      _typingTimer = Timer(const Duration(seconds: 5), () => _setTyping(null));
    }
    if (_typingUser == username) return;
    _typingUser = username;
    callbacks.onChanged();
  }

  static DateTime _sentAt(Object? value) {
    final now = DateTime.now();
    final sentAt = DateTime.tryParse(value is String ? value : '')?.toLocal();
    return sentAt == null || sentAt.isAfter(now) ? now : sentAt;
  }
}

/// The WebRTC half of a direct conversation, implemented per platform.
abstract interface class PeerTransport {
  bool get channelOpen;

  /// Sends one text message and waits while the channel's buffer is full.
  Future<void> sendOnChannel(String data);

  /// The signaling connection opened.
  Future<void> onJoined({required bool contactPresent});
  Future<void> onContactLeft();

  /// A decrypted offer, answer or candidate that the contact really sent.
  Future<void> onSignal(Map<String, dynamic> signal);
  void onCallControl(String kind);
}

class DirectMessenger extends Messenger {
  DirectMessenger({
    required super.api,
    required super.vault,
    required super.callbacks,
    required super.registerAttachment,
    required super.history,
    super.connector,
    required this.contact,
    required this.transport,
    this.onKey,
  });

  final String contact;
  final PeerTransport transport;
  final void Function(DerivedKey key, {required bool confirmed})? onKey;

  SecureSession? _session;
  ContactTrust? _trust;
  bool _contactPresent = false;
  bool _visible = true;
  bool _noticed = false;
  final Set<String> _unconfirmed = {};
  final Set<String> _unread = {};
  Timer? _receiptTimer;

  ContactTrust? get trust => _trust;
  bool get contactPresent => _contactPresent;
  bool get encryptionReady => _session != null;

  @override
  bool get channelOpen => transport.channelOpen;

  @override
  bool get canTransmit => _session != null && (channelOpen || socketOpen);

  @override
  Map<String, String> get socketQuery => {'contact': contact};

  Future<void> open() async {
    await refreshTrust();
    openSocket();
  }

  @override
  Future<void> close() {
    _receiptTimer?.cancel();
    _flushReceipts();
    return super.close();
  }

  /// Digits to compare in person, or null until the contact has a key.
  Future<String?> safetyNumberWithContact() async {
    final trust = _trust;
    if (trust == null) return null;
    return safetyNumber(
      firstUsername: vault.username,
      first: (await vault.identity()).public,
      secondUsername: contact,
      second: trust.replacement ?? trust.identity,
    );
  }

  Future<void> setVerified(bool verified) async {
    _trust = await vault.setVerified(contact, verified);
    callbacks.onChanged();
  }

  /// Trusts the contact's new key and fetches what was held back meanwhile.
  Future<void> acceptNewKey() async {
    _trust = await vault.acceptReplacement(contact);
    await _startSession();
    reconnect();
  }

  /// Looks up the contact's current key and (re)starts the session if allowed.
  Future<void> refreshTrust() async {
    try {
      final offered = await api.fetchIdentity(contact);
      _trust = offered == null
          ? await vault.trust(contact)
          : await vault.observe(contact, offered);
    } on ApiException catch (error) {
      _trust = await vault.trust(contact);
      callbacks.onLog('Could not check the security key: $error');
    }
    await _startSession();
  }

  Future<void> _startSession() async {
    final trust = _trust;
    if (trust == null || trust.changed) {
      _session = null;
    } else if (_session?.peer.fingerprint != trust.identity.fingerprint) {
      _session = SecureSession(
        vault: vault,
        contact: contact,
        identity: await vault.identity(),
        peer: trust.identity,
        onKey: onKey,
      );
      pump();
    }
    callbacks.onChanged();
  }

  /// Read receipts are only sent while the conversation is on screen.
  void setVisible(bool visible) {
    _visible = visible;
    if (visible && _unread.isNotEmpty) {
      _unconfirmed.addAll(_unread);
      _unread.clear();
      _flushReceipts();
    }
  }

  void onChannelOpen() {
    pump();
    _flushReceipts();
  }

  void onChannelClosed() {
    _requeue(_Route.channel);
    pump();
  }

  void handleChannelData(String raw) => _receive(() async {
    final envelope = jsonDecode(raw);
    if (envelope is! Map<String, dynamic> || envelope['kind'] != 'e2ee') return;
    final payload = await _decrypt(envelope);
    if (payload != null) _handlePayload(payload);
  });

  /// Call controls only make sense live, so they never enter the mailbox.
  Future<void> sendCallControl(String kind) =>
      _sendLive({'kind': kind, 'id': Messenger._newId()});

  Future<void> sendSignal(Map<String, dynamic> signal) async {
    // Encrypting signals authenticates the DTLS fingerprints inside, which
    // stops the server from placing itself in the middle of a call.
    final envelope = await _session?.encrypt({
      'kind': 'signal',
      'signal': signal,
    });
    if (envelope == null) return;
    _socket?.send({'type': 'live-e2ee', 'payload': envelope});
  }

  @override
  Future<void> sendTyping() async {
    if (channelOpen || _contactPresent) {
      await _sendLive({'kind': 'typing', 'id': 'typing'});
    }
  }

  Future<void> _sendLive(Map<String, dynamic> payload) async {
    final envelope = await _session?.encrypt(payload);
    if (envelope == null) return;
    if (channelOpen) {
      await transport.sendOnChannel(jsonEncode(envelope));
    } else {
      _socket?.send({'type': 'live-e2ee', 'payload': envelope});
    }
  }

  @override
  Future<void> _deliver(
    Map<String, dynamic> payload,
    _Route route, {
    required bool silent,
    String? reference,
  }) async {
    final envelope = await _session?.encrypt(payload);
    if (envelope == null) throw const _TransportClosed();
    if (route == _Route.channel) {
      if (!channelOpen) throw const _TransportClosed();
      await transport.sendOnChannel(jsonEncode(envelope));
    } else {
      final sent =
          _socket?.send({
            'type': 'store',
            'payload': envelope,
            if (silent) 'silent': true,
            'ref': ?reference,
          }) ??
          false;
      if (!sent) throw const _TransportClosed();
    }
  }

  @override
  void onSocketOpen() {
    super.onSocketOpen();
    _flushReceipts();
  }

  @override
  void onSocketClosed() => _contactPresent = false;

  @override
  void onReceived(String id) {
    (_visible ? _unconfirmed : _unread).add(id);
    if (!_visible) unawaited(_sendReceipt([id], MessageStatus.delivered));
    _receiptTimer?.cancel();
    _receiptTimer = Timer(const Duration(milliseconds: 150), _flushReceipts);
  }

  void _flushReceipts() {
    if (closed || !canTransmit || _unconfirmed.isEmpty) return;
    final ids = _unconfirmed.toList();
    _unconfirmed.clear();
    unawaited(_sendReceipt(ids, MessageStatus.read));
  }

  Future<void> _sendReceipt(List<String> ids, MessageStatus status) async {
    try {
      await _deliver(
        {'kind': 'receipt', 'status': status.name, 'ids': ids},
        channelOpen ? _Route.channel : _Route.mailbox,
        silent: true,
      );
    } catch (_) {
      if (status == MessageStatus.read) _unconfirmed.addAll(ids);
    }
  }

  @override
  Future<void> handleFrame(Map<String, dynamic> frame) async {
    final payload = frame['payload'];
    switch (frame['type']) {
      case 'welcome':
        _contactPresent = (frame['existingPeers'] as int? ?? 0) > 0;
        callbacks.onChanged();
        await transport.onJoined(contactPresent: _contactPresent);
      case 'presence' when frame['event'] == 'joined':
        _contactPresent = true;
        // They may have just installed Peep, or replaced their keys.
        await refreshTrust();
      case 'presence':
        _contactPresent = false;
        await transport.onContactLeft();
        callbacks.onChanged();
      case 'store-ack' when frame['ref'] is String:
        settle([frame['ref'] as String], MessageStatus.sent);
      case 'stored' when payload is Map<String, dynamic>:
        final opened = await _decrypt(payload, stored: frame);
        if (opened != null) _handlePayload(opened, stored: frame);
      case 'live-e2ee' when payload is Map<String, dynamic>:
        final opened = await _decrypt(payload);
        if (opened == null) return;
        final signal = opened['signal'];
        if (opened['kind'] == 'signal' && signal is Map<String, dynamic>) {
          await transport.onSignal(signal);
        } else {
          _handlePayload(opened);
        }
    }
  }

  /// Returns null if the payload cannot be shown. Messages that become
  /// readable once the user reviews a changed key stay on the server.
  Future<Map<String, dynamic>?> _decrypt(
    Map<String, dynamic> envelope, {
    Map<String, dynamic>? stored,
  }) async {
    var held = false;
    try {
      if (_session == null) await refreshTrust();
      final session = _session;
      if (session == null) {
        held = true;
        return null;
      }
      try {
        return await session.decrypt(envelope);
      } on IdentityMismatch catch (mismatch) {
        if (mismatch.ownKeyIsStale) rethrow;
        await refreshTrust();
        final refreshed = _session;
        if (refreshed == null || identical(refreshed, session)) {
          held = true;
          return null;
        }
        return await refreshed.decrypt(envelope);
      }
    } on CryptoFailure catch (error) {
      callbacks.onLog(error.message);
      if (stored != null && !_noticed) {
        _noticed = true;
        callbacks.onNotice(
          'Some messages from $contact could not be decrypted on this device.',
        );
      }
      return null;
    } finally {
      noteStored(stored?['id'], held: held);
    }
  }

  void _handlePayload(
    Map<String, dynamic> payload, {
    Map<String, dynamic>? stored,
  }) {
    final kind = payload['kind'];
    switch (kind) {
      case 'receipt':
        final ids = payload['ids'];
        final status = MessageStatus.values.asNameMap()[payload['status']];
        if (ids is List && status != null) {
          settle(ids.whereType<String>(), status);
        }
      case 'call-request' || 'call-accept' || 'call-decline' || 'call-end'
          when stored == null:
        final id = payload['id'];
        if (id is String && _seen.add('call:$id')) {
          transport.onCallControl(kind as String);
        }
      default:
        handleContent(payload, stored: stored);
    }
  }
}

class GroupMessenger extends Messenger {
  GroupMessenger({
    required super.api,
    required super.vault,
    required super.callbacks,
    required super.registerAttachment,
    required super.history,
    super.connector,
    required this.groupId,
    required this.groupKey,
    required this.onConferenceRefresh,
  });

  final String groupId;
  final Uint8List groupKey;
  final void Function() onConferenceRefresh;

  @override
  bool get canTransmit => socketOpen;

  @override
  Map<String, String> get socketQuery => {'group': groupId};

  void open() => openSocket();

  void announceConference() =>
      _socket?.send(const {'type': 'conference-refresh'});

  @override
  Future<void> sendTyping() async {
    _socket?.send({
      'type': 'group-e2ee',
      'transient': true,
      'payload': await _encrypt({'kind': 'typing', 'id': 'typing'}),
    });
  }

  Future<Map<String, dynamic>> _encrypt(Map<String, dynamic> payload) async => {
    'kind': 'group-e2ee',
    'v': 2,
    ...await encryptJson(groupKey, {...payload, 'from': vault.username}),
  };

  @override
  Future<void> _deliver(
    Map<String, dynamic> payload,
    _Route route, {
    required bool silent,
    String? reference,
  }) async {
    final sent =
        _socket?.send({
          'type': 'group-e2ee',
          'payload': await _encrypt(payload),
          if (silent) 'silent': true,
          'ref': ?reference,
        }) ??
        false;
    if (!sent) throw const _TransportClosed();
  }

  @override
  Future<void> handleFrame(Map<String, dynamic> frame) async {
    switch (frame['type']) {
      case 'store-ack' when frame['ref'] is String:
        settle([frame['ref'] as String], MessageStatus.sent);
      case 'conference-refresh':
        onConferenceRefresh();
      case 'group-e2ee' || 'group-stored'
          when frame['payload'] is Map<String, dynamic>:
        final stored = frame['type'] == 'group-stored' ? frame : null;
        noteStored(stored?['id']);
        final payload = await decryptJson(
          groupKey,
          frame['payload'] as Map<String, dynamic>,
        );
        // The server vouches for the connection and the payload for the
        // author, so neither can attribute a message to someone else alone.
        final sender = payload['from'];
        if (sender is! String ||
            sender != frame['from'] ||
            sender == vault.username) {
          throw const CryptoFailure('A group message had the wrong sender.');
        }
        handleContent(payload, sender: sender, stored: stored);
    }
  }
}
