import '../services/peep_api.dart';
import 'reconnecting_socket.dart';

/// Learns about new messages for closed conversations without polling.
class InboxWatcher {
  InboxWatcher({
    required this.api,
    required this.onActivity,
    required this.onSessionEnded,
    this.onLinkRequested,
    SocketConnector? connector,
  }) {
    _socket = ReconnectingSocket(
      uri: api.signalingUri.replace(
        queryParameters: {'token': api.token, 'watch': '1'},
      ),
      connector: connector,
      // Anything may have arrived while disconnected, so refresh on welcome.
      onFrame: (frame) {
        if (frame['type'] == 'link-requested') onLinkRequested?.call();
        if (const {
          'welcome',
          'mailbox-ready',
          'group-mailbox-ready',
          'mailbox-synced',
          'mailbox-read',
          'group-changed',
        }.contains(frame['type'])) {
          onActivity();
        }
      },
      beforeRetry: _sessionIsValid,
    )..connect();
  }

  final PeepApi api;
  final void Function() onActivity;
  final void Function() onSessionEnded;

  /// Another device wants this account's keys.
  final void Function()? onLinkRequested;
  late final ReconnectingSocket _socket;

  void reconnect() => _socket.reconnect();
  void dispose() => _socket.dispose();

  Future<bool> _sessionIsValid() async {
    try {
      await api.checkSession();
    } on ApiException catch (error) {
      if (error.isUnauthorized) {
        onSessionEnded();
        return false;
      }
    }
    return true;
  }
}
