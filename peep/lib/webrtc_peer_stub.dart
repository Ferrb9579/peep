import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import 'crypto/key_exchange.dart' show DerivedKey;
import 'crypto/secure_session.dart' show ReplyKeys;
import 'media/media_settings.dart';
import 'messaging/messenger.dart';
import 'models/peer_models.dart';

Future<void> initializePlatformServices() async {}

Future<void> startMessageNotifications({
  required Uri signalingUri,
  required AuthSession session,
}) async {}

Future<void> stopMessageNotifications() async {}

Future<void> showIncomingMessageNotification({
  required String contact,
  required String preview,
}) async {}

Stream<String> get messageNotificationTaps => const Stream.empty();
Future<String?> takeInitialMessageNotificationContact() async => null;

Widget buildPlatformMediaView(String viewType, {bool mirror = true}) {
  return const SizedBox.shrink();
}

String? get browserName => null;

Future<void> muteNotifications(Set<String> contacts) async {}

Future<void> cacheNotificationKey(
  String contact,
  DerivedKey key, {
  ReplyKeys? reply,
}) async {}

Future<AttachmentData?> pickAttachment({bool media = false}) async => null;

Future<bool> saveAttachment(AttachmentData attachment) async => false;

Future<String> recordingPath(String extension) async => '';

Future<(Uint8List, String?)> takeRecording(String path) async =>
    (Uint8List(0), null);

AttachmentData registerAttachment(AttachmentData attachment) => attachment;

Future<MediaCodecSupport> discoverMediaCodecs() async =>
    const MediaCodecSupport();

/// Controls shared by both clients on platforms without WebRTC.
abstract class _UnsupportedMedia {
  _UnsupportedMedia({
    required this.onStatus,
    required this.onLog,
    required this.onMediaChanged,
  });

  final void Function(PeerStatus status) onStatus;
  final void Function(String message) onLog;
  final void Function() onMediaChanged;

  bool get cameraEnabled => false;
  bool get microphoneEnabled => false;
  bool get screenShareEnabled => false;
  bool get screenSharePaused => false;
  CallState get callState => CallState.idle;
  bool get callActive => false;
  String? get localVideoViewType => null;
  String? get remoteVideoViewType => null;

  Future<void> setMediaSettings(MediaSettings settings) async {}
  Future<void> setCameraEnabled(bool enabled) async => _unsupported();
  Future<void> setMicrophoneEnabled(bool enabled) async => _unsupported();
  Future<void> setScreenSharePaused(bool paused) async => _unsupported();
  Future<void> setScreenShareEnabled(bool enabled) async => _unsupported();

  void _unsupported() => onLog('Calls are not available on this platform.');
}

class GroupClient extends _UnsupportedMedia {
  GroupClient({
    required super.onStatus,
    required super.onLog,
    required super.onMediaChanged,
  });

  GroupMessenger? _messenger;

  List<MediaView> get remoteVideoViews => const [];

  Future<void> connect(GroupMessenger messenger, {int memberCount = 2}) async {
    await disconnect();
    _messenger = messenger..open();
  }

  void onConferenceRefresh() {}
  Future<void> startConference() async => _unsupported();
  Future<void> endConference() async => _unsupported();

  Future<void> disconnect() async {
    final messenger = _messenger;
    _messenger = null;
    await messenger?.close();
  }
}

class PeerClient extends _UnsupportedMedia implements PeerTransport {
  PeerClient({
    required super.onStatus,
    required super.onLog,
    required super.onMediaChanged,
  });

  DirectMessenger? _messenger;

  Future<void> connect(DirectMessenger messenger) async {
    await disconnect();
    _messenger = messenger;
    await messenger.open();
  }

  void startCall() => _unsupported();
  Future<void> acceptCall() async => _unsupported();
  void declineCall() => _unsupported();
  Future<void> endCall() async => _unsupported();

  Future<void> disconnect() async {
    final messenger = _messenger;
    _messenger = null;
    await messenger?.close();
  }

  @override
  bool get channelOpen => false;
  @override
  Future<void> sendOnChannel(String data) async {}
  @override
  Future<void> onJoined({required bool contactPresent}) async {}
  @override
  Future<void> onContactLeft({bool replaced = false}) async {}
  @override
  Future<void> onSignal(Map<String, dynamic> signal) async {}
  @override
  void onCallControl(String kind) {}
}
