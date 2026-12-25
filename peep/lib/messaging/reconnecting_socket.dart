import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:web_socket_channel/web_socket_channel.dart';

typedef SocketConnector = WebSocketChannel Function(Uri uri);

/// A JSON WebSocket that comes back by itself after network trouble.
class ReconnectingSocket {
  ReconnectingSocket({
    required this.uri,
    required this.onFrame,
    this.onOpen,
    this.onClosed,
    this.beforeRetry,
    SocketConnector? connector,
  }) : _connector = connector ?? WebSocketChannel.connect;

  static const _heartbeat = Duration(seconds: 25);

  final Uri uri;
  final void Function(Map<String, dynamic> frame) onFrame;
  final void Function()? onOpen;
  final void Function()? onClosed;

  /// Runs before each reconnection; returning false gives up for good.
  final Future<bool> Function()? beforeRetry;
  final SocketConnector _connector;

  WebSocketChannel? _channel;
  Timer? _retry;
  Timer? _heartbeatTimer;
  bool _open = false;
  bool _disposed = false;
  bool _heardBack = false;
  int _failures = 0;

  bool get isOpen => _open;

  void connect() {
    if (_disposed || _channel != null) return;
    _retry?.cancel();
    final WebSocketChannel channel;
    try {
      channel = _connector(uri);
    } catch (_) {
      _scheduleRetry();
      return;
    }
    _channel = channel;
    channel.stream.listen(
      (data) => _received(channel, data),
      onError: (_) => _lost(channel),
      onDone: () => _lost(channel),
    );
    channel.ready
        .timeout(const Duration(seconds: 12))
        .then((_) => _opened(channel), onError: (_) => _lost(channel));
  }

  /// Returns false when the socket is down; the caller keeps the message.
  bool send(Map<String, dynamic> message) {
    final channel = _channel;
    if (!_open || channel == null) return false;
    channel.sink.add(jsonEncode(message));
    return true;
  }

  /// Drops the current connection, if any, and connects again right away.
  void reconnect() {
    final channel = _channel;
    if (channel != null) _lost(channel);
    _failures = 0;
    connect();
  }

  void dispose() {
    _disposed = true;
    _retry?.cancel();
    final channel = _channel;
    if (channel != null) _lost(channel);
  }

  void _opened(WebSocketChannel channel) {
    if (!identical(channel, _channel)) return;
    _open = true;
    _heardBack = true;
    _heartbeatTimer = Timer.periodic(_heartbeat, (_) {
      if (!_heardBack) {
        _lost(channel);
        return;
      }
      _heardBack = false;
      send(const {'type': 'ping'});
    });
    onOpen?.call();
  }

  void _received(WebSocketChannel channel, Object? data) {
    if (!identical(channel, _channel) || data is! String) return;
    _heardBack = true;
    _failures = 0;
    final Object? frame;
    try {
      frame = jsonDecode(data);
    } on FormatException {
      return;
    }
    if (frame is Map<String, dynamic> && frame['type'] != 'pong') {
      onFrame(frame);
    }
  }

  void _lost(WebSocketChannel channel) {
    if (!identical(channel, _channel)) return;
    _channel = null;
    _heartbeatTimer?.cancel();
    unawaited(channel.sink.close().then((_) {}, onError: (_) {}));
    final wasOpen = _open;
    _open = false;
    if (wasOpen) onClosed?.call();
    _scheduleRetry();
  }

  void _scheduleRetry() {
    if (_disposed) return;
    final ceiling = 1000 * (1 << min(_failures++, 5));
    // Spread clients out so a restarted server is not hit all at once.
    final delay = ceiling ~/ 2 + Random().nextInt(ceiling ~/ 2);
    _retry?.cancel();
    _retry = Timer(Duration(milliseconds: delay), () async {
      if (await beforeRetry?.call() ?? true) connect();
    });
  }
}
