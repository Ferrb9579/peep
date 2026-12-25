import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show protected;

import '../crypto/identity.dart' show secureRandomBytes, safetyNumber;
import '../crypto/key_exchange.dart';
import '../crypto/key_vault.dart';
import '../crypto/own_copies.dart';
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
    required this.onEvent,
    required this.onWithdrawn,
    required this.persist,
    required this.onNotice,
    required this.onLog,
    required this.onChanged,
  });

  final void Function(ChatMessage message) onMessage;
  final void Function(Set<String> ids, MessageStatus status) onMessageStatus;

  /// Someone reacted to, edited or deleted a message. The sender is null in
  /// direct conversations. Whether they may do so is up to the receiver.
  final void Function(ChatEvent event, String? sender) onEvent;

  /// A scheduled message will not be sent after all.
  final void Function(String id) onWithdrawn;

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
/// The longest time a disappearing message can be kept.
const longestTimer = Duration(days: 366);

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
      _seen.add(
        _seenKey(message.isLocal ? vault.username : message.sender, id),
      );
      if (message.isLocal) {
        if (message.isWaiting) _scheduled[id] = message;
        if (message.status == MessageStatus.sending && !message.deleted) {
          _outbox[id] = _Outgoing(message);
        }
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
  final Map<String, ChatMessage> _scheduled = {};
  final Map<String, Completer<bool>> _cancellations = {};
  final Set<String> _seen = {};
  final Map<String, (IncomingAttachmentPayload, DateTime, int?)> _incoming = {};
  Future<void> _sending = Future.value();
  Future<void> _receiving = Future.value();
  bool _closed = false;
  bool _visible = true;
  int _highestStored = 0;

  /// Received while the conversation was open, but not on screen.
  int _receivedUnread = 0;
  int? _firstHeld;
  Timer? _ackTimer;
  Timer? _typingTimer;
  DateTime? _typingSentAt;
  String? _typingUser;

  /// Whether the contact may learn that messages were read, and when the user
  /// is typing.
  bool readReceipts = true;
  bool typingIndicators = true;

  /// How long everyone keeps the messages sent from now on.
  Duration? keepFor;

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
    DateTime? deliverAt,
    int? part,
  });

  @protected
  Future<void> handleFrame(Map<String, dynamic> frame);

  @protected
  Future<void> sendTyping();

  /// Called for each new or repeated message, so it can be confirmed.
  @protected
  void onReceived(String id) {}

  /// Whether the conversation is on screen, so that what arrives counts as
  /// read on the user's other devices too.
  void setVisible(bool visible) {
    _visible = visible;
    if (visible && _receivedUnread > 0) {
      _socket?.send({'type': 'stored-ack', 'upTo': _receivedUnread});
      _receivedUnread = 0;
    }
  }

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
        _receivedUnread = 0;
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

  /// Sends a message now, or lets the server deliver it [at] a later time.
  void sendText(
    String text, {
    DateTime? at,
    Quote? replyTo,
    bool forwarded = false,
  }) => _compose(text, at: at, replyTo: replyTo, forwarded: forwarded);

  void _compose(
    String text, {
    AttachmentData? attachment,
    DateTime? at,
    Quote? replyTo,
    required bool forwarded,
  }) {
    final sentAt = at ?? DateTime.now();
    final message = ChatMessage(
      id: _newId(),
      text: text,
      isLocal: true,
      sentAt: sentAt,
      attachment: attachment,
      status: MessageStatus.sending,
      scheduled: at != null,
      replyTo: replyTo,
      forwarded: forwarded,
      keepFor: keepFor,
      expiresAt: keepFor == null ? null : sentAt.add(keepFor!),
    );
    if (message.isWaiting) _scheduled[message.id!] = message;
    _enqueue(message);
  }

  /// Tells the others about a reaction, an edit or a deletion.
  void sendEvent(ChatEvent event) => _enqueue(
    ChatMessage(
      id: _newId(),
      text: '',
      isLocal: true,
      sentAt: DateTime.now(),
      status: MessageStatus.sending,
      event: event,
    ),
  );

  /// Withdraws a scheduled message. Returns false if it was already sent.
  Future<bool> cancelScheduled(ChatMessage message) {
    final id = message.id!;
    // Wait for our turn, so that an upload in progress cannot follow this.
    final result = _sending.then((_) async {
      if (!socketOpen) {
        throw StateError('Connect to change a scheduled message.');
      }
      final queued = _outbox.remove(id);
      final cancellation = _cancellations[id] = Completer<bool>();
      _socket?.send({'type': 'unschedule', 'ref': id});
      try {
        final removed = await cancellation.future.timeout(
          const Duration(seconds: 8),
        );
        // It may also never have reached the server.
        if (!removed && !message.isWaiting) return false;
        _scheduled.remove(id);
        return true;
      } on TimeoutException {
        if (queued != null) _outbox[id] = queued..route = null;
        throw StateError('The server did not answer. Please try again.');
      } finally {
        _cancellations.remove(id);
      }
    });
    _sending = result.then((_) {}, onError: (_) {});
    return result;
  }

  /// Encrypts waiting messages again, for a contact with a new key.
  @protected
  void renewScheduled() {
    for (final MapEntry(key: id, value: message) in _scheduled.entries) {
      if (message.isWaiting) _outbox[id] = _Outgoing(message);
    }
  }

  void sendAttachment(
    AttachmentData attachment, {
    DateTime? at,
    Quote? replyTo,
    bool forwarded = false,
  }) {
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
    _compose(
      attachment.name,
      attachment: registerAttachment(attachment),
      at: at,
      replyTo: replyTo,
      forwarded: forwarded,
    );
  }

  /// Tells the other side that the user is typing, at most every 3 seconds.
  void notifyTyping() {
    if (!typingIndicators) return;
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
    _seen.add(_seenKey(vault.username, message.id!));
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
        final route =
            channelOpen && !entry.skipChannel && !entry.message.isWaiting
            ? _Route.channel
            : _Route.mailbox;
        if (route == _Route.mailbox && !socketOpen) continue;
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
    if (message.event case final event?) {
      await _deliver(
        {...event.toJson(), 'id': id},
        route,
        silent: true,
        reference: id,
      );
      return;
    }
    final details = {
      'replyTo': ?message.replyTo?.toJson(),
      if (message.forwarded) 'forwarded': true,
      'keepFor': ?message.keepFor?.inSeconds,
    };
    // The server collects the pieces of a scheduled attachment and delivers
    // them together.
    final deliverAt = message.isWaiting ? message.sentAt : null;
    var part = 0;
    final attachment = message.attachment;
    if (attachment == null) {
      await _deliver(
        {
          'kind': 'chat',
          'id': id,
          'text': message.text,
          'sentAt': sentAt,
          ...details,
        },
        route,
        silent: false,
        reference: id,
        deliverAt: deliverAt,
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
        ...details,
      },
      route,
      silent: true,
      reference: deliverAt == null ? null : id,
      part: deliverAt == null ? null : part++,
    );
    final data = attachment.dataUrl;
    final step = route == _Route.channel
        ? attachmentChunkChars
        : _mailboxChunkChars;
    for (var offset = 0; offset < data.length; offset += step) {
      // The server may refuse a scheduled attachment before all of it is sent.
      if (deliverAt != null && !_outbox.containsKey(id)) return;
      await _deliver(
        {
          'kind': 'attachment-chunk',
          'id': id,
          'data': data.substring(offset, min(offset + step, data.length)),
        },
        route,
        silent: true,
        reference: deliverAt == null ? null : id,
        part: deliverAt == null ? null : part++,
      );
    }
    await _deliver(
      {'kind': 'attachment-end', 'id': id, 'name': attachment.name},
      route,
      silent: false,
      reference: id,
      deliverAt: deliverAt,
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
    if (!_visible) _receivedUnread = upTo;
    _socket?.send({
      'type': 'stored-ack',
      'upTo': upTo,
      if (!_visible) 'read': false,
    });
  }

  /// Handles server messages common to direct and group conversations.
  void _handleControl(Map<String, dynamic> frame) {
    final reference = frame['ref'];
    if (reference is! String) return;
    switch (frame['type']) {
      case 'store-ack':
        settle([reference], MessageStatus.sent);
      case 'unscheduled':
        _cancellations.remove(reference)?.complete(frame['removed'] == true);
      case 'schedule-rejected':
        _outbox.remove(reference);
        _scheduled.remove(reference);
        callbacks.onWithdrawn(reference);
        callbacks.onNotice('Not scheduled: ${frame['error']}.');
    }
  }

  /// Handles payloads common to direct and group conversations. The user wrote
  /// [own] ones on another device.
  @protected
  void handleContent(
    Map<String, dynamic> payload, {
    String? sender,
    bool own = false,
    Map<String, dynamic>? stored,
  }) {
    final id = payload['id'];
    if (id is! String || id.isEmpty || id.length > 128) return;
    if (own) sender = vault.username;
    final key = _seenKey(sender, id);
    switch (payload['kind']) {
      case 'chat' when payload['text'] is String:
        if (_seen.add(key)) {
          if (!own) _setTyping(null);
          callbacks.onMessage(
            _received(
              id,
              payload['text'] as String,
              own: own,
              sender: sender,
              sentAt: _sentAt(payload['sentAt']),
              details: payload,
            ),
          );
        }
        if (!own) onReceived(id);
      case 'react' || 'edit' || 'delete' || 'timer':
        final event = ChatEvent.tryParse(payload);
        if (event == null || event.value.length > 100000) return;
        if (_seen.add(key)) callbacks.onEvent(event, sender);
        if (!own) onReceived(id);
      case 'attachment-start' when !_seen.contains(key):
        final storedAt = stored?['storedAt'];
        try {
          _incoming[key] = (
            IncomingAttachmentPayload(
              name: payload['name'] as String,
              mimeType: payload['mimeType'] as String,
              size: payload['size'] as int,
              sentAt: _sentAt(payload['sentAt']),
              details: payload,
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
            _received(
              id,
              incoming.name,
              own: own,
              sender: sender,
              sentAt: incoming.sentAt,
              details: incoming.details,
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
        if (!own) onReceived(id);
      case 'typing' when !own && (sender != null || this is DirectMessenger):
        _setTyping(sender ?? (this as DirectMessenger).contact);
    }
  }

  static ChatMessage _received(
    String id,
    String text, {
    required bool own,
    required String? sender,
    required DateTime sentAt,
    required Map<String, dynamic> details,
    AttachmentData? attachment,
  }) {
    final keepFor = switch (details['keepFor']) {
      final int seconds when seconds > 0 && seconds <= longestTimer.inSeconds =>
        Duration(seconds: seconds),
      _ => null,
    };
    return ChatMessage(
      id: id,
      text: text,
      isLocal: own,
      sentAt: sentAt,
      sender: own ? null : sender,
      status: own ? MessageStatus.sent : null,
      attachment: attachment,
      replyTo: Quote.tryParse(details['replyTo']),
      forwarded: details['forwarded'] == true,
      keepFor: keepFor,
      // Counts from now, so that nothing disappears before it was seen.
      expiresAt: keepFor == null
          ? null
          : (own ? sentAt : DateTime.now()).add(keepFor),
    );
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

  static int? _unixSeconds(DateTime? time) =>
      time == null ? null : (time.millisecondsSinceEpoch / 1000).ceil();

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

  /// Lets go of the contact's device. An open channel shows that they are
  /// still there, so it is kept unless this device was [replaced] by another.
  Future<void> onContactLeft({bool replaced = false});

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
  final KeyListener? onKey;

  SecureSession? _session;
  ContactTrust? _trust;
  bool _contactPresent = false;

  /// Whether this is the one of the user's devices that calls go through.
  bool _active = true;
  bool _inCall = false;

  /// Whether neither person uses a second device. Only then may messages take
  /// the direct channel, which the others would not see.
  bool _single = false;
  bool _noticed = false;
  final Set<String> _unconfirmed = {};
  final Set<String> _unread = {};
  Timer? _receiptTimer;

  ContactTrust? get trust => _trust;
  bool get contactPresent => _contactPresent;
  bool get encryptionReady => _session != null;

  @override
  bool get channelOpen => _single && transport.channelOpen;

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
    renewScheduled();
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

  /// Takes over calls and live signals from the user's other devices.
  void _activate() {
    if (!_active) _socket?.send(const {'type': 'activate'});
  }

  /// Keeps a call on this device while the chat is opened on another.
  void setInCall(bool inCall) {
    if (_inCall == inCall) return;
    _inCall = inCall;
    _socket?.send({'type': 'hold', 'held': inCall});
  }

  /// Read receipts are only sent while the conversation is on screen.
  @override
  void setVisible(bool visible) {
    super.setVisible(visible);
    if (visible) _activate();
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
    _activate();
    if (transport.channelOpen || _contactPresent) {
      await _sendLive({'kind': 'typing', 'id': 'typing'});
    }
  }

  Future<void> _sendLive(Map<String, dynamic> payload) async {
    final envelope = await _session?.encrypt(payload);
    if (envelope == null) return;
    if (transport.channelOpen) {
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
    DateTime? deliverAt,
    int? part,
  }) async {
    final envelope = await _session?.encrypt(
      payload,
      withCopy: route == _Route.mailbox,
    );
    if (envelope == null) throw const _TransportClosed();
    if (route == _Route.channel) {
      if (!channelOpen) throw const _TransportClosed();
      await transport.sendOnChannel(jsonEncode(envelope));
    } else {
      final sent =
          _socket?.send({
            'type': part != null
                ? 'schedule-part'
                : deliverAt != null
                ? 'schedule'
                : 'store',
            'part': ?part,
            'deliverAt': ?Messenger._unixSeconds(deliverAt),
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
    _active = true;
    if (_inCall) _socket?.send(const {'type': 'hold', 'held': true});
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
    unawaited(
      _sendReceipt(
        ids,
        readReceipts ? MessageStatus.read : MessageStatus.delivered,
      ),
    );
  }

  Future<void> _sendReceipt(List<String> ids, MessageStatus status) async {
    try {
      await _deliver(
        {'kind': 'receipt', 'status': status.name, 'ids': ids},
        channelOpen ? _Route.channel : _Route.mailbox,
        silent: true,
      );
    } catch (_) {
      if (_visible) _unconfirmed.addAll(ids);
    }
  }

  @override
  Future<void> handleFrame(Map<String, dynamic> frame) async {
    final payload = frame['payload'];
    switch (frame['type']) {
      case 'welcome':
        _contactPresent = (frame['existingPeers'] as int? ?? 0) > 0;
        _single = frame['single'] == true;
        callbacks.onChanged();
        await transport.onJoined(contactPresent: _contactPresent);
      case 'devices':
        _single = frame['single'] == true;
        pump();
      case 'active':
        _active = frame['active'] == true;
        if (!_active) {
          await transport.onContactLeft(replaced: true);
        } else {
          _contactPresent = (frame['existingPeers'] as int? ?? 0) > 0;
          await transport.onJoined(contactPresent: _contactPresent);
        }
        callbacks.onChanged();
      case 'presence' when frame['event'] == 'joined':
        _contactPresent = true;
        // They may have just installed Peep, or replaced their keys.
        await refreshTrust();
      case 'presence':
        _contactPresent = false;
        await transport.onContactLeft();
        callbacks.onChanged();
      case 'store-ack' || 'unscheduled' || 'schedule-rejected':
        _handleControl(frame);
      case 'stored'
          when payload is Map<String, dynamic> &&
              frame['from'] == vault.username:
        noteStored(frame['id']);
        final opened = await openOwnCopy(
          payload,
          vault: vault,
          contact: contact,
        );
        // The contact is told about receipts, which mean nothing here.
        if (opened['kind'] != 'receipt') {
          handleContent(opened, own: true, stored: frame);
        }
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
    required this.keys,
    required this.reloadKeys,
    required this.onConferenceRefresh,
  });

  final String groupId;
  GroupKeyRing keys;

  /// Fetches the group's current keys, after a message used an unknown one.
  final Future<GroupKeyRing> Function() reloadKeys;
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

  late final Future<OwnCopies> _copies = vault.identity().then(
    (identity) => OwnCopies(identity, 'group:$groupId'),
  );

  Future<Map<String, dynamic>> _encrypt(Map<String, dynamic> payload) async {
    final envelope = {
      'kind': 'group-e2ee',
      'v': 2,
      'kid': keys.currentId,
      ...await encryptJson(keys.current, {...payload, 'from': vault.username}),
    };
    return {...envelope, 'own': await (await _copies).seal(envelope)};
  }

  Iterable<Uint8List> _keysFor(Object? id) =>
      keys.keys.where((key) => id == null || GroupKeyRing.idOf(key) == id);

  @override
  Future<void> _deliver(
    Map<String, dynamic> payload,
    _Route route, {
    required bool silent,
    String? reference,
    DateTime? deliverAt,
    int? part,
  }) async {
    final sent =
        _socket?.send({
          'type': part != null
              ? 'schedule-part'
              : deliverAt != null
              ? 'schedule'
              : 'group-e2ee',
          'part': ?part,
          'deliverAt': ?Messenger._unixSeconds(deliverAt),
          'payload': await _encrypt(payload),
          if (silent) 'silent': true,
          'ref': ?reference,
        }) ??
        false;
    if (!sent) throw const _TransportClosed();
  }

  Future<Map<String, dynamic>> _decrypt(Map<String, dynamic> envelope) async {
    for (final key in _keysFor(envelope['kid'])) {
      try {
        return await decryptJson(key, envelope);
      } on CryptoFailure {
        continue; // Messages without a key id may use any of them.
      }
    }
    throw const CryptoFailure('A group message uses an unknown key.');
  }

  @override
  Future<void> handleFrame(Map<String, dynamic> frame) async {
    switch (frame['type']) {
      case 'store-ack' || 'unscheduled' || 'schedule-rejected':
        _handleControl(frame);
      case 'conference-refresh':
        onConferenceRefresh();
      case 'group-e2ee' || 'group-stored'
          when frame['payload'] is Map<String, dynamic>:
        final stored = frame['type'] == 'group-stored' ? frame : null;
        final envelope = frame['payload'] as Map<String, dynamic>;
        final id = envelope['kid'];
        if (_keysFor(id).isEmpty) keys = await reloadKeys();
        // Stays on the server until a member shares the key.
        noteStored(stored?['id'], held: _keysFor(id).isEmpty);
        final payload = await _decrypt(envelope);
        // The server vouches for the connection and the payload for the
        // author, so neither can attribute a message to someone else alone.
        final sender = payload['from'];
        if (sender is! String || sender != frame['from']) {
          throw const CryptoFailure('A group message had the wrong sender.');
        }
        final own = sender == vault.username;
        if (own) await (await _copies).verify(envelope);
        handleContent(payload, sender: sender, own: own, stored: stored);
    }
  }
}
