import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show max;
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:file_picker/file_picker.dart' as fp;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';

import 'crypto/identity.dart' show secureRandomBytes;
import 'crypto/key_exchange.dart' show DerivedKey;
import 'crypto/secure_session.dart' show ReplyKeys;
import 'media/ice_servers.dart';
import 'messaging/messenger.dart';
import 'models/peer_models.dart';
import 'storage/encrypted_store.dart';
import 'storage/message_history.dart';
import 'models/attachment_payload.dart';
import 'media/media_settings.dart';
import 'media/webrtc_media_native.dart';

final Map<String, RTCVideoRenderer> _videoRenderers = {};
final Map<String, AttachmentData> _attachmentViews = {};
int _nextNativeViewId = 0;

Future<Uint8List> _readPickedAttachmentBytes(fp.PlatformFile file) async {
  final readStream = file.readStream;
  if (readStream != null) return _collectAttachmentBytes(readStream);
  final bytes = file.bytes;
  if (bytes != null) {
    validateAttachmentSize(bytes.length);
    return bytes;
  }
  final path = file.path;
  if (path == null) {
    throw StateError('Could not read the selected attachment.');
  }
  final source = File(path);
  validateAttachmentSize(await source.length());
  return _collectAttachmentBytes(source.openRead());
}

Future<Uint8List> _collectAttachmentBytes(Stream<List<int>> stream) async {
  final builder = BytesBuilder(copy: false);
  var totalBytes = 0;
  await for (final chunk in stream) {
    totalBytes += chunk.length;
    if (totalBytes > maxAttachmentBytes) {
      throw StateError('Attachments must be 8 MiB or smaller.');
    }
    builder.add(chunk);
  }
  final bytes = builder.takeBytes();
  validateAttachmentSize(bytes.length);
  return bytes;
}

/// Lets the user choose where to keep a file. Returns false if they do not.
Future<bool> saveAttachment(AttachmentData attachment) async {
  final bytes = attachment.bytes;
  final path = await fp.FilePicker.platform.saveFile(
    fileName: attachment.name.replaceAll(RegExp(r'[/\\:*?"<>|]'), '_'),
    bytes: bytes,
  );
  if (path == null) return false;
  // Phones write the file themselves; on desktops the path is a real one.
  if (!Platform.isAndroid && !Platform.isIOS) {
    await File(path).writeAsBytes(bytes, flush: true);
  }
  return true;
}

Future<String> recordingPath(String extension) async {
  final directory = await getTemporaryDirectory();
  final name = DateTime.now().microsecondsSinceEpoch;
  return '${directory.path}/peep-recording-$name.$extension';
}

/// Reads a finished recording and removes the file.
Future<(Uint8List, String?)> takeRecording(String path) async {
  final file = File(path);
  try {
    return (await file.readAsBytes(), null);
  } finally {
    await file.delete();
  }
}

/// Lets the user choose a file, or returns null if they change their mind.
Future<AttachmentData?> pickAttachment({bool media = false}) async {
  final result = await fp.FilePicker.platform.pickFiles(
    type: media ? fp.FileType.media : fp.FileType.any,
    allowMultiple: false,
    withData: false,
    withReadStream: true,
  );
  if (result == null || result.files.isEmpty) return null;
  final file = result.files.single;
  validateAttachmentSize(file.size);
  final bytes = await _readPickedAttachmentBytes(file);
  final mimeType = resolveAttachmentMimeType(name: file.name, bytes: bytes);
  return AttachmentData.fromBytes(
    name: file.name,
    mimeType: mimeType,
    bytes: bytes,
  );
}

Future<void> initializePlatformServices() async {
  await _migrateLegacyPreferences();
  _messageNotificationChannel.setMethodCallHandler((call) async {
    if (call.method == 'openChat') {
      final arguments = call.arguments;
      if (arguments is Map && arguments['contact'] is String) {
        _messageNotificationTapController.add(arguments['contact'] as String);
      }
    }
  });
}

/// Early versions kept history and keys in plain preferences. History moves
/// to encrypted storage; the retired RSA and room keys are removed.
Future<void> _migrateLegacyPreferences() async {
  final preferences = await SharedPreferencesWithCache.create(
    cacheOptions: const SharedPreferencesWithCacheOptions(),
  );
  for (final key in preferences.keys.toList()) {
    if (key.startsWith(MessageHistory.keyPrefix)) {
      final value = preferences.getString(key);
      final migrated = await EncryptedStore.instance.read(key);
      if (value != null && value.isNotEmpty && (migrated ?? '').isEmpty) {
        await EncryptedStore.instance.write(key, value);
      }
    } else if (!isRetiredKeyRecord(key)) {
      continue;
    }
    await preferences.remove(key);
  }
}

const _messageNotificationChannel = MethodChannel('peep/message_notifications');
final _messageNotificationTapController = StreamController<String>.broadcast();

Stream<String> get messageNotificationTaps =>
    _messageNotificationTapController.stream;

Future<String?> takeInitialMessageNotificationContact() async =>
    Platform.isAndroid
    ? await _messageNotificationChannel.invokeMethod<String>(
        'takeInitialContact',
      )
    : null;

Future<void> startMessageNotifications({
  required Uri signalingUri,
  required AuthSession session,
}) async {
  if (!Platform.isAndroid) return;
  final permission = await Permission.notification.request();
  if (!permission.isGranted) return;
  final watchUri = signalingUri.replace(
    queryParameters: {
      ...signalingUri.queryParameters,
      'token': session.token,
      'watch': '1',
    },
  );
  await _messageNotificationChannel.invokeMethod<void>('start', {
    'socketUrl': watchUri.toString(),
    'authToken': session.token,
    'username': session.username,
  });
}

Future<void> stopMessageNotifications() async {
  if (Platform.isAndroid) {
    await _messageNotificationChannel.invokeMethod<void>('stop');
  }
}

Future<void> showIncomingMessageNotification({
  required String contact,
  required String preview,
}) async {
  if (!Platform.isAndroid) return;
  await _messageNotificationChannel.invokeMethod<void>('showIncomingMessage', {
    'contact': contact,
    'preview': preview,
  });
}

/// Which browser this is; null in an app.
String? get browserName => null;

/// Keeps the Android service quiet about these contacts.
Future<void> muteNotifications(Set<String> contacts) async {
  if (!Platform.isAndroid) return;
  await _messageNotificationChannel.invokeMethod<void>('setMutedContacts', {
    'contacts': contacts.toList(),
  });
}

/// Lets the Android service preview this contact's messages while Peep is
/// closed. The key that comes with [reply] also encrypts inline replies.
Future<void> cacheNotificationKey(
  String contact,
  DerivedKey key, {
  ReplyKeys? reply,
}) async {
  if (!Platform.isAndroid) return;
  await _messageNotificationChannel.invokeMethod<void>('cacheConversationKey', {
    'contact': contact,
    'kid': key.id,
    'key': base64Encode(key.bytes),
    if (reply != null) ...{
      'handshake': jsonEncode(reply.handshake),
      'own': base64Encode(reply.own),
    },
  });
}

Widget buildPlatformMediaView(String viewType, {bool mirror = true}) {
  final renderer = _videoRenderers[viewType];
  if (renderer != null) {
    return RTCVideoView(
      renderer,
      objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitContain,
      mirror: mirror && viewType.contains('local'),
    );
  }
  final attachment = _attachmentViews[viewType];
  if (attachment != null) {
    return _NativeAttachmentPlayer(attachment: attachment);
  }
  return const Center(
    child: Text('Media unavailable', style: TextStyle(color: Colors.white70)),
  );
}

bool _hasLiveVideo(MediaStream? stream) =>
    stream?.getVideoTracks().any(
      (track) => track.enabled && track.muted != true,
    ) ==
    true;

String _newConnectionId() => base64UrlEncode(secureRandomBytes(12));

AttachmentData registerAttachment(AttachmentData attachment) {
  if (!attachment.isAudio && !attachment.isVideo) return attachment;
  final id = 'peep-native-attachment-${_nextNativeViewId++}';
  final registered = AttachmentData(
    name: attachment.name,
    mimeType: attachment.mimeType,
    size: attachment.size,
    dataUrl: attachment.dataUrl,
    viewType: id,
  );
  _attachmentViews[id] = registered;
  return registered;
}

class _RemoteNativeView {
  const _RemoteNativeView({
    required this.title,
    required this.viewType,
    required this.renderer,
    required this.stream,
  });

  final String title;
  final String viewType;
  final RTCVideoRenderer renderer;
  final MediaStream stream;
}

class GroupClient {
  MediaSettings _mediaSettings = MediaSettings.defaults;
  Future<void> setMediaSettings(MediaSettings settings) async {
    _mediaSettings = settings;
    final connection = _publisherConnection;
    if (connection != null) {
      await applyNativeSenderLimits(
        connection,
        settings,
        screenSharing: _screenShareEnabled,
        screenPaused: _screenSharePaused,
      );
    }
  }

  Future<void> _applySenderLimits(RTCPeerConnection connection) async {
    try {
      await applyNativeSenderLimits(
        connection,
        _mediaSettings,
        screenSharing: _screenShareEnabled,
        screenPaused: _screenSharePaused,
      );
    } catch (error) {
      onLog('Could not apply media limits: $error');
    }
  }

  GroupClient({
    required this.onStatus,
    required this.onLog,
    required this.onMediaChanged,
  }) {
    _localViewType = 'peep-group-local-native-${_nextNativeViewId++}';
    _videoRenderers[_localViewType] = _localRenderer;
    unawaited(_localRenderer.initialize());
  }

  final void Function(PeerStatus status) onStatus;
  final void Function(String message) onLog;
  final void Function() onMediaChanged;

  final RTCVideoRenderer _localRenderer = RTCVideoRenderer();
  late final String _localViewType;
  final Map<String, _RemoteNativeView> _remoteViews = {};
  RTCPeerConnection? _publisherConnection;
  RTCPeerConnection? _subscriberConnection;
  GroupMessenger? _messenger;
  MediaStream? _localStream;
  String? _conferenceGroupId;
  Timer? _conferenceRefreshTimer;
  bool _closed = false;
  bool _cameraEnabled = false;
  bool _microphoneEnabled = false;
  bool _screenShareEnabled = false;
  bool _screenSharePaused = false;
  int _screenCaptureGeneration = 0;
  bool _conferenceRefreshQueued = false;
  bool _conferenceRefreshInProgress = false;
  int _remoteParticipantCount = 1;
  int _conferenceGeneration = 0;
  CallState _callState = CallState.idle;

  bool get cameraEnabled => _cameraEnabled;
  bool get microphoneEnabled => _microphoneEnabled;
  bool get screenShareEnabled => _screenShareEnabled;
  bool get screenSharePaused => _screenShareEnabled && _screenSharePaused;
  CallState get callState => _callState;
  bool get callActive => _callState != CallState.idle;
  String get localVideoViewType => _localViewType;
  String? get remoteVideoViewType =>
      _remoteViews.isEmpty ? null : _remoteViews.values.first.viewType;
  List<MediaView> get remoteVideoViews => _remoteViews.values
      .map(
        (view) => MediaView(
          title: view.title,
          viewType: _hasLiveVideo(view.stream) ? view.viewType : null,
        ),
      )
      .toList(growable: false);

  /// Opens [messenger]'s group. Calls stay available while it is open.
  Future<void> connect(GroupMessenger messenger, {int memberCount = 2}) async {
    await disconnect();
    _remoteParticipantCount = max(1, memberCount - 1);
    _closed = false;
    _messenger = messenger..open();
  }

  Future<void> startConference() async {
    final messenger = _messenger;
    if (messenger == null || !messenger.socketOpen) {
      onLog('Open the group chat before starting a group call.');
      return;
    }
    if (_callState != CallState.idle) return;
    _conferenceGroupId = messenger.groupId;
    final generation = ++_conferenceGeneration;
    _callState = CallState.outgoing;
    onMediaChanged();
    try {
      final conference = await messenger.api.post(
        '/api/groups/conference/start',
        {'groupId': messenger.groupId},
      );
      if (generation != _conferenceGeneration || _closed) return;
      onLog('Group conference mode: ${conference['mode']}.');
      await _ensureLocalMedia(audio: true, video: false);
      if (generation != _conferenceGeneration || _closed) return;
      await _joinPublisher();
      if (generation != _conferenceGeneration || _closed) return;
      await _joinSubscriber();
      if (generation != _conferenceGeneration || _closed) return;
      _publishConferenceRefresh();
      _callState = CallState.active;
      onLog('Group call started.');
      onMediaChanged();
    } catch (error) {
      if (generation != _conferenceGeneration || _closed) return;
      await _stopConferenceMedia(notifyServer: true);
      onLog('Could not start group call: $error');
    }
  }

  Future<void> endConference() async {
    if (_callState == CallState.idle) return;
    await _stopConferenceMedia(notifyServer: true);
    onLog('Group call ended.');
  }

  Future<void> setCameraEnabled(bool enabled) async {
    _screenCaptureGeneration++;
    if (_callState != CallState.active) {
      onLog('Start a group call before turning on video.');
      return;
    }
    if (enabled &&
        (_screenShareEnabled ||
            _localStream?.getVideoTracks().isEmpty != false)) {
      try {
        if (_screenShareEnabled) {
          _screenShareEnabled = false;
          await _stopLocalVideoTracks();
          await _stopScreenShareService();
        }
        await _ensureLocalMedia(audio: false, video: true);
        await _joinPublisher();
        _publishConferenceRefresh();
      } catch (error) {
        _cameraEnabled = false;
        onLog('Could not start camera: $error');
        onMediaChanged();
      }
      return;
    }
    if (!enabled) {
      final wasScreenSharing = _screenShareEnabled;
      final stopped = await _stopLocalVideoTracks();
      _cameraEnabled = false;
      _screenShareEnabled = false;
      if (wasScreenSharing) await _stopScreenShareService();
      if (stopped) {
        await _joinPublisher();
        _publishConferenceRefresh();
      }
      onLog('Camera turned off.');
      onMediaChanged();
      return;
    }
    _cameraEnabled = enabled;
    for (final track
        in _localStream?.getVideoTracks() ?? <MediaStreamTrack>[]) {
      track.enabled = enabled;
    }
    onLog(enabled ? 'Camera enabled.' : 'Camera disabled.');
    onMediaChanged();
  }

  Future<void> setMicrophoneEnabled(bool enabled) async {
    if (_callState != CallState.active) {
      onLog('Start a group call before changing microphone state.');
      return;
    }
    if (enabled && _localStream?.getAudioTracks().isEmpty != false) {
      try {
        await _ensureLocalMedia(audio: true, video: false);
        await _joinPublisher();
        _publishConferenceRefresh();
      } catch (error) {
        _microphoneEnabled = false;
        onLog('Could not start microphone: $error');
        onMediaChanged();
      }
      return;
    }
    _microphoneEnabled = enabled;
    for (final track
        in _localStream?.getAudioTracks() ?? <MediaStreamTrack>[]) {
      track.enabled = enabled;
    }
    onLog(enabled ? 'Microphone enabled.' : 'Microphone muted.');
    onMediaChanged();
  }

  Future<void> setScreenSharePaused(bool paused) async {
    if (!_screenShareEnabled || _callState != CallState.active) return;
    final connection = _publisherConnection;
    if (connection == null) return;
    try {
      await applyNativeSenderLimits(
        connection,
        _mediaSettings,
        screenSharing: true,
        screenPaused: paused,
      );
      _screenSharePaused = paused;
      for (final track
          in _localStream?.getVideoTracks() ?? <MediaStreamTrack>[]) {
        track.enabled = !paused;
      }
      onLog(paused ? 'Screen sharing paused.' : 'Screen sharing resumed.');
      onMediaChanged();
    } catch (error) {
      onLog('Could not update screen sharing: $error');
    }
  }

  Future<void> setScreenShareEnabled(bool enabled) async {
    if (_callState != CallState.active) {
      onLog('Start a group call before sharing your screen.');
      return;
    }
    final generation = ++_screenCaptureGeneration;
    if (!enabled) {
      final stopped = await _stopLocalVideoTracks();
      _screenShareEnabled = false;
      _cameraEnabled = false;
      await _stopScreenShareService();
      if (stopped) {
        await _joinPublisher();
        _publishConferenceRefresh();
      }
      onLog('Screen sharing stopped.');
      onMediaChanged();
      return;
    }
    try {
      await _prepareAndroidScreenShare();
      final screen = await navigator.mediaDevices.getDisplayMedia({
        'audio': false,
        'video': nativeScreenConstraints(_mediaSettings),
      });
      final tracks = screen.getVideoTracks();
      if (generation != _screenCaptureGeneration ||
          _closed ||
          _callState != CallState.active) {
        for (final track in tracks) {
          await track.stop();
        }
        return;
      }
      if (tracks.isEmpty) {
        throw StateError('No screen video track was selected.');
      }
      final paused = screenSharePaused;
      await _stopLocalVideoTracks();
      _localStream ??= await createLocalMediaStream('peep-screen-local');
      for (final track in tracks) {
        await _localStream!.addTrack(track);
        track.enabled = !paused;
        track.onEnded = () {
          if (_screenShareEnabled &&
              _localStream?.getVideoTracks().any(
                    (current) => current.id == track.id,
                  ) ==
                  true) {
            unawaited(setScreenShareEnabled(false));
          }
        };
      }
      _localRenderer.srcObject = _localStream;
      _screenShareEnabled = true;
      _screenSharePaused = paused;
      _cameraEnabled = false;
      await _joinPublisher();
      _publishConferenceRefresh();
      onLog('Screen sharing started.');
      onMediaChanged();
    } catch (error) {
      if (generation != _screenCaptureGeneration) return;
      if (!_screenShareEnabled) await _stopScreenShareService();
      onLog('Could not share screen: $error');
      onMediaChanged();
    }
  }

  Future<void> disconnect() async {
    // Leave the call while the messenger can still tell the others.
    await _stopConferenceMedia(notifyServer: true);
    _closed = true;
    final messenger = _messenger;
    _messenger = null;
    await messenger?.close();
  }

  Future<void> _ensureLocalMedia({
    required bool audio,
    required bool video,
  }) async {
    final generation = _conferenceGeneration;
    final needsAudio = audio && _localStream?.getAudioTracks().isEmpty != false;
    final needsVideo = video && _localStream?.getVideoTracks().isEmpty != false;
    if (!needsAudio && !needsVideo) return;
    await _requestMediaPermissions(audio: needsAudio, video: needsVideo);
    final stream = await navigator.mediaDevices.getUserMedia({
      'audio': needsAudio ? nativeAudioConstraints(_mediaSettings) : false,
      'video': needsVideo ? nativeVideoConstraints(_mediaSettings) : false,
    });
    if (generation != _conferenceGeneration || _closed) {
      for (final track in stream.getTracks()) {
        await track.stop();
      }
      await stream.dispose();
      return;
    }
    _localStream ??= await createLocalMediaStream('peep-group-local');
    for (final track in stream.getTracks()) {
      await _localStream!.addTrack(track);
    }
    _localRenderer.srcObject = _localStream;
    _cameraEnabled = _localStream!.getVideoTracks().any((t) => t.enabled);
    _microphoneEnabled = _localStream!.getAudioTracks().any((t) => t.enabled);
    onMediaChanged();
  }

  Future<bool> _stopLocalVideoTracks() async {
    _screenSharePaused = false;
    final stream = _localStream;
    final tracks = List<MediaStreamTrack>.from(
      stream?.getVideoTracks() ?? const [],
    );
    for (final track in tracks) {
      if (stream != null) {
        try {
          await stream.removeTrack(track);
        } catch (error) {
          onLog('Could not detach local video track: $error');
        }
      }
      track.stop();
    }
    _localRenderer.srcObject = _localStream;
    return tracks.isNotEmpty;
  }

  Future<void> _joinPublisher() async {
    final pc = await _newSfuConnection('publisher');
    await _publisherConnection?.close();
    _publisherConnection = pc;
    for (final track in _localStream?.getTracks() ?? <MediaStreamTrack>[]) {
      await pc.addTrack(track, _localStream!);
    }
    await _negotiateSfu(role: 'publisher', connection: pc);
  }

  Future<void> _joinSubscriber() async {
    final pc = await _newSfuConnection('subscriber');
    await _subscriberConnection?.close();
    await _clearRemoteViews();
    _subscriberConnection = pc;
    for (var i = 0; i < _remoteParticipantCount; i++) {
      await pc.addTransceiver(
        kind: RTCRtpMediaType.RTCRtpMediaTypeAudio,
        init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
      );
      await pc.addTransceiver(
        kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
        init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
      );
    }
    await _negotiateSfu(role: 'subscriber', connection: pc);
  }

  Future<RTCPeerConnection> _newSfuConnection(String label) async {
    final pc = await createPeerConnection({
      'iceServers': iceServers,
      'sdpSemantics': 'unified-plan',
    });
    pc.onConnectionState = (state) {
      if (_closed ||
          !identical(pc, _publisherConnection) &&
              !identical(pc, _subscriberConnection)) {
        return;
      }
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        onStatus(PeerStatus.connected);
      } else if (state ==
          RTCPeerConnectionState.RTCPeerConnectionStateConnecting) {
        onStatus(PeerStatus.connecting);
      } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        onStatus(PeerStatus.failed);
      }
    };
    pc.onIceConnectionState = (state) =>
        onLog('Group call $label ICE state: $state');
    pc.onTrack = (event) {
      if (label != 'subscriber' ||
          !identical(pc, _subscriberConnection) ||
          event.streams.isEmpty) {
        return;
      }
      if (event.track.kind == 'audio') return;
      if (!event.streams.first.id.startsWith('sfu-$_conferenceGroupId-')) {
        return;
      }
      unawaited(_attachRemoteGroupTrack(event));
    };
    return pc;
  }

  Future<void> _attachRemoteGroupTrack(RTCTrackEvent event) async {
    event.track.onMute = onMediaChanged;
    event.track.onUnMute = onMediaChanged;
    final stream = event.streams.isNotEmpty
        ? event.streams.first
        : await createLocalMediaStream('peep-group-remote');
    if (event.streams.isEmpty) await stream.addTrack(event.track);
    final streamId = stream.id.isEmpty
        ? 'remote-${_nextNativeViewId++}'
        : stream.id;
    var view = _remoteViews[streamId];
    if (view == null) {
      final renderer = RTCVideoRenderer();
      await renderer.initialize();
      final viewType = 'peep-group-remote-native-${_nextNativeViewId++}';
      renderer.srcObject = stream;
      _videoRenderers[viewType] = renderer;
      view = _RemoteNativeView(
        title: _remoteTitleForStream(streamId),
        viewType: viewType,
        renderer: renderer,
        stream: stream,
      );
      _remoteViews[streamId] = view;
    } else {
      view.renderer.srcObject = stream;
    }
    onLog('Group remote ${event.track.kind} track received.');
    onMediaChanged();
  }

  String _remoteTitleForStream(String id) {
    final prefix = 'sfu-$_conferenceGroupId-';
    if (id.startsWith(prefix)) return id.substring(prefix.length);
    if (id.startsWith('sfu-')) {
      final separator = id.lastIndexOf('-');
      if (separator > 0 && separator < id.length - 1) {
        return id.substring(separator + 1);
      }
    }
    return 'Remote';
  }

  Future<void> _negotiateSfu({
    required String role,
    required RTCPeerConnection connection,
  }) async {
    final messenger = _messenger;
    final groupId = _conferenceGroupId;
    if (messenger == null || groupId == null) {
      throw StateError('Group conference is not initialized.');
    }
    await applyNativeCodecPreferences(connection, _mediaSettings, onLog);
    final offer = await connection.createOffer();
    await connection.setLocalDescription(offer);
    await _applySenderLimits(connection);
    await _waitForIceGatheringComplete(connection);
    final local = await connection.getLocalDescription();
    final decoded = await messenger.api.post('/api/groups/sfu/join', {
      'groupId': groupId,
      'role': role,
      'offer': {'type': local?.type, 'sdp': local?.sdp},
    });
    final answer = decoded['answer'];
    if (answer is! Map<String, dynamic>) {
      throw StateError('SFU answer was invalid.');
    }
    await connection.setRemoteDescription(
      RTCSessionDescription(
        answer['sdp'] as String?,
        answer['type'] as String?,
      ),
    );
    await _applySenderLimits(connection);
  }

  Future<void> _waitForIceGatheringComplete(RTCPeerConnection pc) async {
    // The server learns this device's address from its traffic, so a call need
    // not wait for a STUN server that a firewall blocks.
    final deadline = DateTime.now().add(const Duration(milliseconds: 1500));
    while (pc.iceGatheringState !=
            RTCIceGatheringState.RTCIceGatheringStateComplete &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  void _publishConferenceRefresh() => _messenger?.announceConference();

  /// Another participant joined, left or changed their media.
  void onConferenceRefresh() {
    if (_callState == CallState.active) _scheduleConferenceRefresh();
  }

  void _scheduleConferenceRefresh() {
    if (_conferenceRefreshQueued) return;
    _conferenceRefreshQueued = true;
    _conferenceRefreshTimer?.cancel();
    _conferenceRefreshTimer = Timer(const Duration(milliseconds: 900), () {
      _conferenceRefreshQueued = false;
      if (_callState == CallState.active) unawaited(_refreshConference());
    });
  }

  Future<void> _refreshConference() async {
    if (_conferenceRefreshInProgress) {
      _scheduleConferenceRefresh();
      return;
    }
    _conferenceRefreshInProgress = true;
    try {
      await _joinSubscriber();
      onMediaChanged();
    } catch (error) {
      onLog('Could not refresh group call: $error');
    } finally {
      _conferenceRefreshInProgress = false;
    }
  }

  Future<void> _clearRemoteViews() async {
    for (final view in _remoteViews.values) {
      for (final track in view.stream.getTracks()) {
        track.stop();
      }
      _videoRenderers.remove(view.viewType);
      view.renderer.srcObject = null;
      await view.renderer.dispose();
    }
    _remoteViews.clear();
  }

  Future<void> _stopConferenceMedia({required bool notifyServer}) async {
    _conferenceGeneration++;
    _screenCaptureGeneration++;
    _screenSharePaused = false;
    final wasScreenSharing = _screenShareEnabled;
    _conferenceRefreshTimer?.cancel();
    _conferenceRefreshTimer = null;
    _conferenceRefreshQueued = false;
    await _publisherConnection?.close();
    await _subscriberConnection?.close();
    _publisherConnection = null;
    _subscriberConnection = null;
    for (final track in _localStream?.getTracks() ?? <MediaStreamTrack>[]) {
      track.stop();
    }
    await _clearRemoteViews();
    _localStream = null;
    _localRenderer.srcObject = null;
    _cameraEnabled = false;
    _microphoneEnabled = false;
    _screenShareEnabled = false;
    if (wasScreenSharing) await _stopScreenShareService();
    _callState = CallState.idle;
    final messenger = _messenger;
    final groupId = _conferenceGroupId;
    _conferenceGroupId = null;
    if (notifyServer && messenger != null && groupId != null) {
      try {
        for (final role in const ['publisher', 'subscriber']) {
          await messenger.api.post('/api/groups/sfu/leave', {
            'groupId': groupId,
            'role': role,
          });
        }
        await messenger.api.post('/api/groups/conference/end', {
          'groupId': groupId,
        });
      } catch (error) {
        onLog('Could not close group call session: $error');
      }
      _publishConferenceRefresh();
    }
    onMediaChanged();
  }
}

class PeerClient implements PeerTransport {
  MediaSettings _mediaSettings = MediaSettings.defaults;
  Future<void> setMediaSettings(MediaSettings settings) async {
    _mediaSettings = settings;
    final connection = _peerConnection;
    if (connection != null) {
      await applyNativeSenderLimits(
        connection,
        settings,
        screenSharing: _screenShareEnabled,
        screenPaused: _screenSharePaused,
      );
    }
  }

  Future<void> _applySenderLimits(RTCPeerConnection connection) async {
    try {
      await applyNativeSenderLimits(
        connection,
        _mediaSettings,
        screenSharing: _screenShareEnabled,
        screenPaused: _screenSharePaused,
      );
    } catch (error) {
      onLog('Could not apply media limits: $error');
    }
  }

  PeerClient({
    required this.onStatus,
    required this.onLog,
    required this.onMediaChanged,
  }) {
    final id = _nextNativeViewId++;
    _localViewType = 'peep-local-native-$id';
    _remoteViewType = 'peep-remote-native-$id';
    _videoRenderers[_localViewType] = _localRenderer;
    _videoRenderers[_remoteViewType] = _remoteRenderer;
    unawaited(_localRenderer.initialize());
    unawaited(_remoteRenderer.initialize());
  }

  final void Function(PeerStatus status) onStatus;
  final void Function(String message) onLog;
  final void Function() onMediaChanged;

  final RTCVideoRenderer _localRenderer = RTCVideoRenderer();
  final RTCVideoRenderer _remoteRenderer = RTCVideoRenderer();
  late final String _localViewType;
  late final String _remoteViewType;
  RTCPeerConnection? _peerConnection;
  RTCDataChannel? _dataChannel;
  DirectMessenger? _messenger;
  Timer? _recoveryTimer;

  /// Identify the peer connection instances at both ends, so signals meant
  /// for a replaced connection are recognized.
  String _connectionId = '';
  String? _remoteConnectionId;
  MediaStream? _localStream;
  MediaStream? _remoteStream;
  final List<Map<String, dynamic>> _pendingCandidates = [];
  bool _remoteDescriptionSet = false;
  bool _offerStarted = false;
  bool _closed = false;
  Future<void> _peerConnectionReady = Future<void>.value();
  int _peerConnectionResetGeneration = 0;
  bool _cameraEnabled = false;
  bool _microphoneEnabled = false;
  bool _screenShareEnabled = false;
  bool _screenSharePaused = false;
  int _screenCaptureGeneration = 0;
  CallState _callState = CallState.idle;

  @override
  bool get channelOpen =>
      _dataChannel?.state == RTCDataChannelState.RTCDataChannelOpen;
  bool get cameraEnabled => _cameraEnabled;
  bool get microphoneEnabled => _microphoneEnabled;
  bool get screenShareEnabled => _screenShareEnabled;
  bool get screenSharePaused => _screenShareEnabled && _screenSharePaused;
  CallState get callState => _callState;
  bool get callActive => _callState != CallState.idle;
  String get localVideoViewType => _localViewType;
  String? get remoteVideoViewType =>
      _hasLiveVideo(_remoteStream) ? _remoteViewType : null;

  /// Opens [messenger]'s conversation and offers a direct connection for it.
  Future<void> connect(DirectMessenger messenger) async {
    await disconnect();
    _closed = false;
    _messenger = messenger;
    _pendingCandidates.clear();
    onStatus(PeerStatus.signaling);
    await _resetPeerConnection();
    await messenger.open();
  }

  void startCall() {
    if (!channelOpen) {
      onLog('Wait for the chat connection before starting a call.');
      return;
    }
    if (_callState != CallState.idle) return;
    _callState = CallState.outgoing;
    unawaited(_sendControl('call-request'));
    onLog('Call request sent.');
    onMediaChanged();
  }

  Future<void> acceptCall() async {
    if (_callState != CallState.incoming) return;
    _callState = CallState.active;
    onMediaChanged();
    // Accept before adding media: adding tracks renegotiates, and doing that
    // first could strand the caller in the outgoing state.
    await _sendControl('call-accept');
    onLog('Call accepted. Waiting for caller media offer.');
  }

  void declineCall() {
    if (_callState != CallState.incoming) return;
    _callState = CallState.idle;
    unawaited(_sendControl('call-decline'));
    onLog('Call declined.');
    onMediaChanged();
  }

  Future<void> endCall() async {
    if (_callState == CallState.idle) return;
    await _sendControl('call-end');
    await _stopCallMedia();
    onLog('Call ended.');
  }

  Future<void> _sendControl(String kind) async {
    try {
      await _messenger?.sendCallControl(kind);
    } catch (error) {
      onLog('Could not send a call update: $error');
    }
  }

  @override
  void onCallControl(String kind) {
    switch (kind) {
      case 'call-request' when _callState == CallState.idle:
        _callState = CallState.incoming;
        onLog('Incoming call request.');
        onMediaChanged();
      case 'call-request':
        unawaited(_sendControl('call-decline'));
      case 'call-accept':
        unawaited(_handleCallAccepted());
      case 'call-decline' when _callState == CallState.outgoing:
        _callState = CallState.idle;
        onLog('Call declined.');
        onMediaChanged();
      case 'call-end':
        unawaited(_stopCallMedia());
        onLog('Peer ended the call.');
    }
  }

  Future<void> setCameraEnabled(bool enabled) async {
    _screenCaptureGeneration++;
    if (_callState != CallState.active) {
      onLog('Start a call before turning on video.');
      return;
    }
    if (enabled &&
        (_screenShareEnabled ||
            _localStream?.getVideoTracks().isEmpty != false)) {
      try {
        if (_screenShareEnabled) {
          _screenShareEnabled = false;
          await _stopLocalVideoTracks();
          await _stopScreenShareService();
        }
        await _startLocalMedia(
          audio: _localStream?.getAudioTracks().isEmpty != false,
          video: true,
        );
        await _createAndSendOffer();
      } catch (error) {
        _cameraEnabled = false;
        onLog('Could not start camera: $error');
        onMediaChanged();
      }
      return;
    }
    if (!enabled) {
      final wasScreenSharing = _screenShareEnabled;
      final stopped = await _stopLocalVideoTracks();
      _cameraEnabled = false;
      _screenShareEnabled = false;
      if (wasScreenSharing) await _stopScreenShareService();
      if (stopped) await _createAndSendOffer();
      onLog('Camera turned off.');
      onMediaChanged();
      return;
    }
    _cameraEnabled = enabled;
    for (final track
        in _localStream?.getVideoTracks() ?? <MediaStreamTrack>[]) {
      track.enabled = enabled;
    }
    onLog(enabled ? 'Camera enabled.' : 'Camera disabled.');
    onMediaChanged();
  }

  Future<void> setMicrophoneEnabled(bool enabled) async {
    if (_callState != CallState.active) {
      onLog('Start a call before changing microphone state.');
      return;
    }
    if (enabled && _localStream?.getAudioTracks().isEmpty != false) {
      try {
        await _startLocalMedia(audio: true, video: false);
        await _createAndSendOffer();
      } catch (error) {
        _microphoneEnabled = false;
        onLog('Could not start microphone: $error');
        onMediaChanged();
      }
      return;
    }
    _microphoneEnabled = enabled;
    for (final track
        in _localStream?.getAudioTracks() ?? <MediaStreamTrack>[]) {
      track.enabled = enabled;
    }
    onLog(enabled ? 'Microphone enabled.' : 'Microphone muted.');
    onMediaChanged();
  }

  Future<void> setScreenSharePaused(bool paused) async {
    if (!_screenShareEnabled || _callState != CallState.active) return;
    final connection = _peerConnection;
    if (connection == null) return;
    try {
      await applyNativeSenderLimits(
        connection,
        _mediaSettings,
        screenSharing: true,
        screenPaused: paused,
      );
      _screenSharePaused = paused;
      for (final track
          in _localStream?.getVideoTracks() ?? <MediaStreamTrack>[]) {
        track.enabled = !paused;
      }
      onLog(paused ? 'Screen sharing paused.' : 'Screen sharing resumed.');
      onMediaChanged();
    } catch (error) {
      onLog('Could not update screen sharing: $error');
    }
  }

  Future<void> setScreenShareEnabled(bool enabled) async {
    if (_callState != CallState.active) {
      onLog('Start a call before sharing your screen.');
      return;
    }
    final generation = ++_screenCaptureGeneration;
    if (!enabled) {
      final stopped = await _stopLocalVideoTracks();
      _screenShareEnabled = false;
      _cameraEnabled = false;
      await _stopScreenShareService();
      if (stopped) {
        await _createAndSendOffer();
      }
      onLog('Screen sharing stopped.');
      onMediaChanged();
      return;
    }
    try {
      await _prepareAndroidScreenShare();
      final screen = await navigator.mediaDevices.getDisplayMedia({
        'audio': false,
        'video': nativeScreenConstraints(_mediaSettings),
      });
      final tracks = screen.getVideoTracks();
      if (generation != _screenCaptureGeneration ||
          _closed ||
          _callState != CallState.active) {
        for (final track in tracks) {
          await track.stop();
        }
        return;
      }
      if (tracks.isEmpty) {
        throw StateError('No screen video track was selected.');
      }
      final paused = screenSharePaused;
      await _stopLocalVideoTracks();
      _localStream ??= await createLocalMediaStream('peep-screen-local');
      for (final track in tracks) {
        await _localStream!.addTrack(track);
        await attachNativeMediaTrack(_peerConnection!, _localStream!, track);
        track.enabled = !paused;
        track.onEnded = () {
          if (_screenShareEnabled &&
              _localStream?.getVideoTracks().any(
                    (current) => current.id == track.id,
                  ) ==
                  true) {
            unawaited(setScreenShareEnabled(false));
          }
        };
      }
      _localRenderer.srcObject = _localStream;
      _screenShareEnabled = true;
      _screenSharePaused = paused;
      _cameraEnabled = false;
      await _createAndSendOffer();
      onLog('Screen sharing started.');
      onMediaChanged();
    } catch (error) {
      if (generation != _screenCaptureGeneration) return;
      if (!_screenShareEnabled) await _stopScreenShareService();
      onLog('Could not share screen: $error');
      onMediaChanged();
    }
  }

  Future<void> disconnect() async {
    final messenger = _messenger;
    _messenger = null;
    await messenger?.close();
    _closed = true;
    _recoveryTimer?.cancel();
    _peerConnectionResetGeneration++;
    try {
      await _peerConnectionReady;
    } catch (_) {
      // Release media even if setting up the connection was already failing.
    }
    final dataChannel = _dataChannel;
    final peerConnection = _peerConnection;
    _dataChannel = null;
    _peerConnection = null;
    await dataChannel?.close();
    await peerConnection?.close();
    _pendingCandidates.clear();
    await _stopCallMedia();
    onStatus(PeerStatus.disconnected);
  }

  Future<void> _createPeerConnection(int generation) async {
    final pc = await createPeerConnection({
      'iceServers': iceServers,
      'sdpSemantics': 'unified-plan',
    });
    if (_closed || generation != _peerConnectionResetGeneration) {
      await pc.close();
      return;
    }
    _peerConnection = pc;
    _connectionId = _newConnectionId();
    _wirePeerConnection(pc);
    pc.onDataChannel = (channel) {
      if (identical(_peerConnection, pc)) _attachDataChannel(channel);
    };
  }

  void _wirePeerConnection(RTCPeerConnection pc) {
    pc.onIceCandidate = (candidate) {
      if (!identical(_peerConnection, pc) || candidate.candidate == null) {
        return;
      }
      _sendSignal({'type': 'candidate', 'candidate': candidate.toMap()});
    };
    pc.onConnectionState = (state) {
      if (!identical(_peerConnection, pc)) return;
      switch (state) {
        case RTCPeerConnectionState.RTCPeerConnectionStateConnected:
          if (channelOpen) onStatus(PeerStatus.connected);
        case RTCPeerConnectionState.RTCPeerConnectionStateConnecting:
          onStatus(PeerStatus.connecting);
        case RTCPeerConnectionState.RTCPeerConnectionStateFailed:
          _messenger?.onChannelClosed();
          _recoverConnection();
        case RTCPeerConnectionState.RTCPeerConnectionStateClosed:
          if (!_closed) onStatus(PeerStatus.disconnected);
        default:
          break;
      }
    };
    pc.onIceConnectionState = (state) {
      if (identical(_peerConnection, pc)) onLog('ICE state: $state');
    };
    pc.onTrack = (event) {
      if (identical(_peerConnection, pc)) {
        unawaited(_attachRemoteTrack(event, pc));
      }
    };
  }

  Future<void> _attachRemoteTrack(
    RTCTrackEvent event,
    RTCPeerConnection peerConnection,
  ) async {
    final stream = event.streams.isNotEmpty
        ? event.streams.first
        : _remoteStream ?? await createLocalMediaStream('peep-remote');
    if (!identical(_peerConnection, peerConnection)) return;
    if (event.track.kind == 'video') {
      void refresh() {
        if (identical(_peerConnection, peerConnection)) onMediaChanged();
      }

      event.track.onMute = refresh;
      event.track.onUnMute = refresh;
    }
    if (event.streams.isEmpty) await stream.addTrack(event.track);
    _remoteStream = stream;
    _remoteRenderer.srcObject = stream;
    onLog('Remote ${event.track.kind} track received.');
    onMediaChanged();
  }

  Future<void> _startLocalMedia({
    required bool audio,
    required bool video,
  }) async {
    if (!audio && !video) return;
    await _requestMediaPermissions(audio: audio, video: video);
    final stream = await navigator.mediaDevices.getUserMedia({
      'audio': audio ? nativeAudioConstraints(_mediaSettings) : false,
      'video': video ? nativeVideoConstraints(_mediaSettings) : false,
    });
    _localStream ??= await createLocalMediaStream('peep-local');
    for (final track in stream.getTracks()) {
      final alreadyPresent = _localStream!.getTracks().any(
        (current) => current.id == track.id,
      );
      if (!alreadyPresent) {
        await _localStream!.addTrack(track);
        await attachNativeMediaTrack(_peerConnection!, _localStream!, track);
      }
    }
    _localRenderer.srcObject = _localStream;
    _cameraEnabled = _localStream!.getVideoTracks().any((t) => t.enabled);
    _microphoneEnabled = _localStream!.getAudioTracks().any((t) => t.enabled);
    onMediaChanged();
  }

  Future<bool> _stopLocalVideoTracks() async {
    final connection = _peerConnection;
    if (connection != null) await detachNativeVideoSenders(connection);
    _screenSharePaused = false;
    final stream = _localStream;
    final tracks = List<MediaStreamTrack>.from(
      stream?.getVideoTracks() ?? const [],
    );
    for (final track in tracks) {
      if (stream != null) {
        try {
          await stream.removeTrack(track);
        } catch (error) {
          onLog('Could not detach local video track: $error');
        }
      }
      track.stop();
    }
    _localRenderer.srcObject = _localStream;
    return tracks.isNotEmpty;
  }

  void _attachDataChannel(RTCDataChannel channel) {
    _dataChannel = channel;
    channel.onDataChannelState = (state) {
      if (_closed || !identical(_dataChannel, channel)) return;
      if (state == RTCDataChannelState.RTCDataChannelOpen) {
        _handleDataChannelOpen();
      } else if (state == RTCDataChannelState.RTCDataChannelClosed) {
        _messenger?.onChannelClosed();
        _recoverConnection();
      }
    };
    channel.onMessage = (message) {
      if (identical(_dataChannel, channel) && !message.isBinary) {
        _messenger?.handleChannelData(message.text);
      }
    };
    if (channel.state == RTCDataChannelState.RTCDataChannelOpen) {
      _handleDataChannelOpen();
    }
  }

  void _handleDataChannelOpen() {
    onStatus(PeerStatus.connected);
    onLog('Direct connection opened.');
    _messenger?.onChannelOpen();
    onMediaChanged();
  }

  @override
  Future<void> sendOnChannel(String data) async {
    await _dataChannel!.send(RTCDataChannelMessage(data));
    await _waitForBufferedAmount();
  }

  Future<void> _handleCallAccepted() async {
    if (_callState != CallState.outgoing) return;
    try {
      await _startLocalMedia(audio: true, video: false);
      _callState = CallState.active;
      onLog('Call accepted. Starting audio.');
      onMediaChanged();
      await _createAndSendOffer();
    } catch (error) {
      _callState = CallState.idle;
      await _sendControl('call-end');
      onLog('Could not start microphone: $error');
      onMediaChanged();
    }
  }

  Future<void> _stopCallMedia() async {
    _screenCaptureGeneration++;
    _screenSharePaused = false;
    final wasScreenSharing = _screenShareEnabled;
    for (final track in _localStream?.getTracks() ?? <MediaStreamTrack>[]) {
      track.stop();
    }
    for (final track in _remoteStream?.getTracks() ?? <MediaStreamTrack>[]) {
      track.stop();
    }
    _localStream = null;
    _remoteStream = null;
    _localRenderer.srcObject = null;
    _remoteRenderer.srcObject = null;
    _cameraEnabled = false;
    _microphoneEnabled = false;
    _screenShareEnabled = false;
    if (wasScreenSharing) await _stopScreenShareService();
    _callState = CallState.idle;
    onMediaChanged();
  }

  Future<void> _createAndSendOffer({bool ensureDataChannel = false}) async {
    await _peerConnectionReady;
    if (ensureDataChannel && _offerStarted) return;
    if (ensureDataChannel) _offerStarted = true;
    final peerConnection = _peerConnection;
    if (peerConnection == null || _closed) return;
    onStatus(PeerStatus.connecting);
    if (ensureDataChannel && _dataChannel == null) {
      _attachDataChannel(
        await peerConnection.createDataChannel('chat', RTCDataChannelInit()),
      );
    }
    if (!identical(_peerConnection, peerConnection)) return;
    await applyNativeCodecPreferences(peerConnection, _mediaSettings, onLog);
    final offer = await peerConnection.createOffer();
    if (!identical(_peerConnection, peerConnection)) return;
    await peerConnection.setLocalDescription(offer);
    await _applySenderLimits(peerConnection);
    _sendSignal({'type': 'offer', 'description': offer.toMap()});
  }

  Future<void> _handleOffer(Map<String, dynamic> signal) async {
    await _peerConnectionReady;
    final remoteId = signal['connection'];
    if (remoteId is! String) return;
    if (_remoteConnectionId != remoteId) {
      // Both sides offered at once: keep the leader's offer.
      if (_offerStarted && _remoteConnectionId == null && _leadsConnection) {
        return;
      }
      if (_offerStarted || _remoteConnectionId != null) {
        await _resetPeerConnection();
      }
      _remoteConnectionId = remoteId;
    }
    final peerConnection = _peerConnection;
    if (peerConnection == null || _closed) return;
    final description = signal['description'];
    if (description is! Map<String, dynamic>) return;
    onStatus(PeerStatus.connecting);
    await peerConnection.setRemoteDescription(
      RTCSessionDescription(
        description['sdp'] as String?,
        description['type'] as String?,
      ),
    );
    if (!identical(_peerConnection, peerConnection)) return;
    _remoteDescriptionSet = true;
    await _flushPendingCandidates();
    // For an accepted incoming call, add our microphone before creating the
    // answer so the caller's offer receives a bidirectional audio answer.
    if (_callState == CallState.active &&
        _localStream?.getAudioTracks().isEmpty != false) {
      try {
        await _startLocalMedia(audio: true, video: false);
      } catch (error) {
        _callState = CallState.idle;
        await _sendControl('call-end');
        onLog('Could not start microphone: $error');
        onMediaChanged();
        return;
      }
    }
    await applyNativeCodecPreferences(peerConnection, _mediaSettings, onLog);
    final answer = await peerConnection.createAnswer();
    if (!identical(_peerConnection, peerConnection)) return;
    await peerConnection.setLocalDescription(answer);
    await _applySenderLimits(peerConnection);
    _sendSignal({
      'type': 'answer',
      'answers': _remoteConnectionId,
      'description': answer.toMap(),
    });
  }

  Future<void> _handleAnswer(Map<String, dynamic> signal) async {
    await _peerConnectionReady;
    final peerConnection = _peerConnection;
    if (peerConnection == null || _closed) return;
    final description = signal['description'];
    if (description is! Map<String, dynamic>) return;
    _remoteConnectionId = signal['connection'] as String?;
    await peerConnection.setRemoteDescription(
      RTCSessionDescription(
        description['sdp'] as String?,
        description['type'] as String?,
      ),
    );
    if (!identical(_peerConnection, peerConnection)) return;
    _remoteDescriptionSet = true;
    await _flushPendingCandidates();
    await _applySenderLimits(_peerConnection!);
  }

  Future<void> _handleCandidate(Map<String, dynamic> signal) async {
    await _peerConnectionReady;
    if (_closed || signal['candidate'] is! Map<String, dynamic>) return;
    // Candidates can overtake the description they belong to.
    _pendingCandidates.add(signal);
    if (_remoteDescriptionSet && signal['connection'] == _remoteConnectionId) {
      await _flushPendingCandidates();
    }
  }

  Future<void> _flushPendingCandidates() async {
    final signals = List<Map<String, dynamic>>.from(_pendingCandidates);
    _pendingCandidates.clear();
    for (final signal in signals) {
      if (_peerConnection == null) return;
      if (signal['connection'] == _remoteConnectionId) {
        await _addCandidate(signal['candidate'] as Map<String, dynamic>);
      }
    }
  }

  Future<void> _addCandidate(Map<String, dynamic> candidate) =>
      _peerConnection!.addCandidate(
        RTCIceCandidate(
          candidate['candidate'] as String?,
          candidate['sdpMid'] as String?,
          candidate['sdpMLineIndex'] as int?,
        ),
      );

  @override
  Future<void> onJoined({required bool contactPresent}) async {
    // Reconnecting to the server does not disturb a live peer connection.
    if (channelOpen) return;
    if (contactPresent) {
      await _resetPeerConnection();
      await _createAndSendOffer(ensureDataChannel: true);
    } else {
      onStatus(PeerStatus.waitingForPeer);
    }
  }

  @override
  Future<void> onContactLeft({bool replaced = false}) async {
    // Their server connection dropped. An open channel means they are still
    // reachable; if they really left, it closes on its own.
    if (replaced || !channelOpen) await _resetPeerConnection();
  }

  @override
  Future<void> onSignal(Map<String, dynamic> signal) async {
    try {
      switch (signal['type']) {
        case 'offer':
          await _handleOffer(signal);
        case 'answer' when signal['answers'] == _connectionId:
          await _handleAnswer(signal);
        case 'candidate':
          await _handleCandidate(signal);
      }
    } catch (error) {
      if (_closed) return;
      onStatus(PeerStatus.failed);
      onLog('Signal handling failed: $error');
    }
  }

  /// One side starts over after a failed connection; the username decides
  /// which, so that both do not offer at the same time.
  void _recoverConnection() {
    _recoveryTimer?.cancel();
    unawaited(_resetPeerConnection());
    _recoveryTimer = Timer(const Duration(seconds: 1), () {
      final messenger = _messenger;
      if (_closed ||
          messenger == null ||
          !_leadsConnection ||
          channelOpen ||
          _offerStarted ||
          !messenger.contactPresent) {
        return;
      }
      unawaited(_createAndSendOffer(ensureDataChannel: true));
    });
  }

  bool get _leadsConnection {
    final messenger = _messenger;
    return messenger != null &&
        messenger.vault.username.compareTo(messenger.contact) < 0;
  }

  Future<void> _resetPeerConnection() {
    final generation = ++_peerConnectionResetGeneration;
    final dataChannel = _dataChannel;
    final peerConnection = _peerConnection;
    _dataChannel = null;
    _peerConnection = null;
    _remoteConnectionId = null;
    _remoteDescriptionSet = false;
    _offerStarted = false;
    return _peerConnectionReady = _finishPeerConnectionReset(
      generation,
      dataChannel,
      peerConnection,
    );
  }

  Future<void> _finishPeerConnectionReset(
    int generation,
    RTCDataChannel? dataChannel,
    RTCPeerConnection? peerConnection,
  ) async {
    await dataChannel?.close();
    await peerConnection?.close();
    await _stopCallMedia();
    if (_closed || generation != _peerConnectionResetGeneration) return;
    await _createPeerConnection(generation);
    if (!_closed && generation == _peerConnectionResetGeneration) {
      onStatus(PeerStatus.waitingForPeer);
      onMediaChanged();
    }
  }

  void _sendSignal(Map<String, dynamic> signal) {
    unawaited(
      _messenger
          ?.sendSignal({...signal, 'connection': _connectionId})
          .onError((error, _) => onLog('Could not send a signal: $error')),
    );
  }

  Future<void> _waitForBufferedAmount() async {
    while ((_dataChannel?.bufferedAmount ?? 0) > 512 * 1024) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }
}

Future<void> _requestMediaPermissions({
  required bool audio,
  required bool video,
}) async {
  final permissions = <Permission>[
    if (audio) Permission.microphone,
    if (video) Permission.camera,
  ];
  if (permissions.isEmpty) return;
  final statuses = await permissions.request();
  final denied = statuses.entries
      .where((entry) => !entry.value.isGranted)
      .map((entry) => entry.key.toString())
      .toList(growable: false);
  if (denied.isNotEmpty) {
    throw StateError(
      'Required media permission was denied: ${denied.join(', ')}',
    );
  }
}

const MethodChannel _screenShareServiceChannel = MethodChannel(
  'peep/screen_share_service',
);

Future<void> _prepareAndroidScreenShare() async {
  if (!Platform.isAndroid) return;
  await Permission.notification.request();
  final allowed = await Helper.requestCapturePermission(fullScreenOnly: true);
  if (!allowed) {
    throw StateError('Screen capture permission was denied.');
  }
  await _startScreenShareService();
}

Future<void> _startScreenShareService() async {
  if (!Platform.isAndroid) return;
  await _screenShareServiceChannel.invokeMethod<void>('start');
}

Future<void> _stopScreenShareService() async {
  if (!Platform.isAndroid) return;
  await _screenShareServiceChannel.invokeMethod<void>('stop');
}

Uint8List _dataUrlBytes(String dataUrl) {
  final separator = dataUrl.indexOf(',');
  if (separator < 0) throw const FormatException('Invalid media data URL.');
  return Uint8List.fromList(base64Decode(dataUrl.substring(separator + 1)));
}

class _NativeAttachmentPlayer extends StatefulWidget {
  const _NativeAttachmentPlayer({required this.attachment});

  final AttachmentData attachment;

  @override
  State<_NativeAttachmentPlayer> createState() =>
      _NativeAttachmentPlayerState();
}

class _NativeAttachmentPlayerState extends State<_NativeAttachmentPlayer> {
  VideoPlayerController? _videoController;
  AudioPlayer? _audioPlayer;
  bool _audioPlaying = false;
  File? _videoFile;
  bool _loading = true;
  Object? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_initialize());
  }

  Future<void> _initialize() async {
    try {
      final bytes = _dataUrlBytes(widget.attachment.dataUrl);
      if (widget.attachment.isVideo) {
        final directory = await getTemporaryDirectory();
        final safeName = widget.attachment.name.replaceAll(
          RegExp(r'[^a-zA-Z0-9._-]'),
          '_',
        );
        final file = File(
          '${directory.path}/peep-${DateTime.now().microsecondsSinceEpoch}-$safeName',
        );
        _videoFile = file;
        await file.writeAsBytes(bytes, flush: true);
        final controller = VideoPlayerController.file(file);
        await controller.initialize();
        _videoController = controller;
      } else {
        _audioPlayer = AudioPlayer();
      }
    } catch (error) {
      _error = error;
    }
    if (mounted) setState(() => _loading = false);
  }

  @override
  void dispose() {
    // Leave no readable copy of an encrypted message behind.
    final file = _videoFile;
    unawaited(
      (_videoController?.dispose() ?? Future<void>.value())
          .then((_) async => file?.delete())
          .then((_) {}, onError: (_) {}),
    );
    _audioPlayer?.dispose();
    super.dispose();
  }

  Future<void> _toggleVideo() async {
    final controller = _videoController;
    if (controller == null) return;
    controller.value.isPlaying
        ? await controller.pause()
        : await controller.play();
    if (mounted) setState(() {});
  }

  Future<void> _toggleAudio() async {
    final player = _audioPlayer;
    if (player == null) return;
    if (_audioPlaying) {
      await player.pause();
    } else {
      await player.play(BytesSource(_dataUrlBytes(widget.attachment.dataUrl)));
    }
    if (mounted) setState(() => _audioPlaying = !_audioPlaying);
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_error != null) {
      return const Center(
        child: Icon(Icons.broken_image_outlined, color: Colors.white70),
      );
    }
    if (widget.attachment.isVideo) {
      final controller = _videoController!;
      return GestureDetector(
        onTap: _toggleVideo,
        child: Stack(
          fit: StackFit.expand,
          children: [
            Center(
              child: AspectRatio(
                aspectRatio: controller.value.aspectRatio,
                child: VideoPlayer(controller),
              ),
            ),
            Center(
              child: Icon(
                controller.value.isPlaying
                    ? Icons.pause_circle_filled
                    : Icons.play_circle_fill,
                size: 54,
                color: Colors.white.withValues(alpha: 0.88),
              ),
            ),
          ],
        ),
      );
    }
    return Center(
      child: IconButton.filledTonal(
        onPressed: _toggleAudio,
        icon: Icon(_audioPlaying ? Icons.pause : Icons.play_arrow),
      ),
    );
  }
}

Future<MediaCodecSupport> discoverMediaCodecs() => discoverNativeMediaCodecs();
