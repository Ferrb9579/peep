// ignore_for_file: avoid_web_libraries_in_flutter, deprecated_member_use

import 'dart:async';
import 'dart:convert';
import 'dart:html' as html;
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math' show max;
import 'dart:typed_data';
import 'dart:ui_web' as ui_web;

import 'package:flutter/widgets.dart';

import 'crypto/identity.dart' show secureRandomBytes;
import 'crypto/key_exchange.dart' show DerivedKey;
import 'crypto/secure_session.dart' show ReplyKeys;
import 'media/ice_servers.dart';
import 'messaging/messenger.dart';
import 'models/peer_models.dart';
import 'storage/encrypted_store.dart';
import 'models/attachment_payload.dart';
import 'media/media_settings.dart';
import 'media/webrtc_media_web.dart';

Future<void> initializePlatformServices() async {
  // The retired RSA and room keys were readable by any script on the page.
  final storage = html.window.localStorage;
  storage.keys.toList().where(isRetiredKeyRecord).forEach(storage.remove);
}

/// Which browser this is; null in an app.
String? get browserName {
  final agent = html.window.navigator.userAgent;
  // Most browsers also claim to be Chrome and Safari, so those come last.
  for (final (mark, name) in const [
    ('Edg', 'Edge'),
    ('OPR/', 'Opera'),
    ('SamsungBrowser', 'Samsung Internet'),
    ('Firefox', 'Firefox'),
    ('FxiOS', 'Firefox'),
    ('CriOS', 'Chrome'),
    ('Chrome', 'Chrome'),
    ('Safari', 'Safari'),
  ]) {
    if (agent.contains(mark)) return name;
  }
  return 'Browser';
}

Future<void> muteNotifications(Set<String> contacts) async {}

Future<void> cacheNotificationKey(
  String contact,
  DerivedKey key, {
  ReplyKeys? reply,
}) async {}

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
  return HtmlElementView(
    viewType: viewType,
    onPlatformViewCreated: (viewId) {
      final element = ui_web.platformViewRegistry.getViewById(viewId);
      if (element is html.VideoElement) {
        // Rebuilding the participant grid detaches and pauses existing videos.
        // Resume after Flutter has attached the platform view again.
        html.window.requestAnimationFrame((_) => _resumeVideo(element));
      }
    },
  );
}

void _resumeVideo(html.VideoElement video) {
  if (video.srcObject == null) return;
  // Adding a camera track to an existing audio stream does not restart
  // autoplay after the preview was removed from the widget tree.
  unawaited(video.play().catchError((Object _) {}));
}

void _setVideoStream(html.VideoElement video, html.MediaStream? stream) {
  video.srcObject = stream;
  if (stream != null) _resumeVideo(video);
}

bool _hasLiveVideo(html.MediaStream? stream) =>
    stream?.getVideoTracks().any(
      (track) =>
          track.enabled == true &&
          track.muted != true &&
          track.readyState != 'ended',
    ) ==
    true;

String _newConnectionId() => base64UrlEncode(secureRandomBytes(12));

Future<JSObject> _getDisplayMedia(MediaSettings settings) {
  final mediaDevices = html.window.navigator.mediaDevices;
  if (mediaDevices == null) {
    throw StateError('Screen sharing is unavailable in this browser.');
  }
  return JSObject.fromInteropObject(mediaDevices)
      .callMethod<JSPromise<JSObject>>(
        'getDisplayMedia'.toJS,
        {
          'audio': false,
          'video': {...settings.screenConstraints},
        }.jsify(),
      )
      .toDart;
}

List<JSObject> _videoTracksFromJsStream(JSObject stream) {
  return stream.callMethod<JSArray<JSObject>>('getVideoTracks'.toJS).toDart;
}

void _addJsTrackToMediaStream(html.MediaStream stream, JSObject track) {
  JSObject.fromInteropObject(stream).callMethod<JSAny?>('addTrack'.toJS, track);
}

void _onJsTrackEnded(JSObject track, void Function() callback) {
  track.callMethod<JSAny?>(
    'addEventListener'.toJS,
    'ended'.toJS,
    callback.toJS,
  );
}

/// Lets the user choose a file, or returns null if they change their mind.
Future<AttachmentData?> pickAttachment({bool media = false}) async {
  final file = await _pickWebAttachmentFile(
    media ? 'image/*,video/*,audio/*' : '',
  );
  if (file == null) return null;
  validateAttachmentSize(file.size);
  final bytes = await _readWebAttachmentBytes(file);
  final mimeType = resolveAttachmentMimeType(
    name: file.name,
    bytes: bytes,
    fallback: file.type,
  );
  return AttachmentData.fromBytes(
    name: file.name,
    mimeType: mimeType,
    bytes: bytes,
  );
}

/// Downloads the file. It is never opened as a page, which could run scripts.
Future<bool> saveAttachment(AttachmentData attachment) async {
  final url = html.Url.createObjectUrlFromBlob(
    html.Blob([attachment.bytes], 'application/octet-stream'),
  );
  html.AnchorElement(href: url)
    ..download = attachment.name
    ..click();
  Timer(const Duration(minutes: 1), () => html.Url.revokeObjectUrl(url));
  return true;
}

/// Browsers choose their own address for a recording.
Future<String> recordingPath(String extension) async => '';

/// Reads a finished recording and releases it.
Future<(Uint8List, String?)> takeRecording(String path) async {
  try {
    final response = await html.HttpRequest.request(
      path,
      responseType: 'arraybuffer',
    );
    return (
      (response.response as ByteBuffer).asUint8List(),
      response.getResponseHeader('content-type'),
    );
  } finally {
    html.Url.revokeObjectUrl(path);
  }
}

int _nextAttachmentViewId = 0;

/// Creates the browser player for an audio or video attachment.
AttachmentData registerAttachment(AttachmentData attachment) {
  if (!attachment.isAudio && !attachment.isVideo) return attachment;
  final viewType = 'peep-attachment-${_nextAttachmentViewId++}';
  ui_web.platformViewRegistry.registerViewFactory(viewType, (int viewId) {
    final html.MediaElement player = attachment.isVideo
        ? (html.VideoElement()
            ..setAttribute('playsinline', 'true')
            ..style.objectFit = 'cover'
            ..style.backgroundColor = '#111827')
        : html.AudioElement();
    return player
      ..src = attachment.dataUrl
      ..controls = true
      ..preload = 'metadata'
      ..style.width = '100%'
      ..style.height = '100%';
  });
  return attachment.withViewType(viewType);
}

Future<html.File?> _pickWebAttachmentFile(String accept) {
  final input = html.FileUploadInputElement()
    ..accept = accept
    ..multiple = false;
  final completer = Completer<html.File?>();
  late StreamSubscription<html.Event> changeSubscription;
  late StreamSubscription<html.Event> blurSubscription;
  late StreamSubscription<html.Event> focusSubscription;
  Timer? focusFallback;
  var windowBlurred = false;
  late void Function(html.Event) onCancel;

  void finish(html.File? file) {
    if (completer.isCompleted) return;
    focusFallback?.cancel();
    input.removeEventListener('cancel', onCancel);
    unawaited(changeSubscription.cancel());
    unawaited(blurSubscription.cancel());
    unawaited(focusSubscription.cancel());
    completer.complete(file);
  }

  onCancel = (html.Event _) => finish(null);
  changeSubscription = input.onChange.listen((_) {
    final files = input.files;
    finish(files == null || files.isEmpty ? null : files.first);
  });
  blurSubscription = html.window.onBlur.listen((_) => windowBlurred = true);
  focusSubscription = html.window.onFocus.listen((_) {
    if (!windowBlurred) return;
    focusFallback?.cancel();
    focusFallback = Timer(const Duration(milliseconds: 750), () {
      final files = input.files;
      finish(files == null || files.isEmpty ? null : files.first);
    });
  });
  input.addEventListener('cancel', onCancel);
  input.click();
  return completer.future;
}

Future<Uint8List> _readWebAttachmentBytes(html.File file) {
  final completer = Completer<Uint8List>();
  final reader = html.FileReader();
  late StreamSubscription<html.ProgressEvent> loadSubscription;
  late StreamSubscription<html.ProgressEvent> errorSubscription;
  late StreamSubscription<html.ProgressEvent> abortSubscription;

  void cleanup() {
    unawaited(loadSubscription.cancel());
    unawaited(errorSubscription.cancel());
    unawaited(abortSubscription.cancel());
  }

  loadSubscription = reader.onLoad.listen((_) {
    if (completer.isCompleted) return;
    final result = reader.result;
    if (result is Uint8List) {
      completer.complete(result);
    } else if (result is ByteBuffer) {
      completer.complete(result.asUint8List());
    } else {
      completer.completeError(
        StateError('Could not read the selected attachment.'),
      );
    }
    cleanup();
  });
  errorSubscription = reader.onError.listen((_) {
    if (completer.isCompleted) return;
    completer.completeError(
      StateError('Could not read the selected attachment.'),
    );
    cleanup();
  });
  abortSubscription = reader.onAbort.listen((_) {
    if (completer.isCompleted) return;
    completer.completeError(
      StateError('Reading the selected attachment was canceled.'),
    );
    cleanup();
  });
  reader.readAsArrayBuffer(file);
  return completer.future;
}

class _RemoteMediaView {
  _RemoteMediaView({
    required this.title,
    required this.viewType,
    required this.stream,
    required this.video,
  });

  final String title;
  final String viewType;
  final html.MediaStream stream;
  final html.VideoElement video;
}

class GroupClient {
  MediaSettings _mediaSettings = MediaSettings.defaults;
  Future<void> setMediaSettings(MediaSettings settings) async {
    _mediaSettings = settings;
    final connection = _publisherConnection;
    if (_screenShareEnabled && _localStream != null) {
      await applyWebScreenConstraints(_localStream!, settings);
    }
    if (connection != null) {
      await applyWebSenderLimits(
        connection,
        settings,
        screenSharing: _screenShareEnabled,
        screenPaused: _screenSharePaused,
      );
    }
  }

  Future<void> _applySenderLimits(html.RtcPeerConnection connection) async {
    try {
      await applyWebSenderLimits(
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
    _registerVideoViews();
  }

  final void Function(PeerStatus status) onStatus;
  final void Function(String message) onLog;
  final void Function() onMediaChanged;

  html.RtcPeerConnection? _publisherConnection;
  html.RtcPeerConnection? _subscriberConnection;
  GroupMessenger? _messenger;
  html.MediaStream? _localStream;
  late final html.VideoElement _localVideo;
  late final String _localVideoViewType;
  final Map<String, _RemoteMediaView> _remoteViews = {};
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
  static int _nextViewId = 0;
  static int _nextRemoteViewId = 0;

  bool get cameraEnabled => _cameraEnabled;
  bool get microphoneEnabled => _microphoneEnabled;
  bool get screenShareEnabled => _screenShareEnabled;
  bool get screenSharePaused => _screenShareEnabled && _screenSharePaused;
  CallState get callState => _callState;
  bool get callActive => _callState != CallState.idle;
  String get localVideoViewType => _localVideoViewType;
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

  void _registerVideoViews() {
    final id = _nextViewId++;
    _localVideoViewType = 'peep-group-local-video-$id';
    _localVideo = _createVideoElement(muted: true);

    ui_web.platformViewRegistry.registerViewFactory(
      _localVideoViewType,
      (int viewId) => _localVideo,
    );
  }

  html.VideoElement _createVideoElement({required bool muted}) {
    final video = html.VideoElement()
      ..autoplay = true
      ..muted = muted
      ..controls = false
      ..setAttribute('playsinline', 'true')
      ..style.width = '100%'
      ..style.height = '100%'
      ..style.objectFit = 'contain'
      ..style.pointerEvents = 'none'
      ..style.backgroundColor = '#111827';
    video.onCanPlay.listen((_) => _resumeVideo(video));
    return video;
  }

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
    if (_callState == CallState.idle) {
      return;
    }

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
          _stopLocalVideoTracks();
        }
        _screenShareEnabled = false;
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
      final stopped = _stopLocalVideoTracks();
      _cameraEnabled = false;
      _screenShareEnabled = false;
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
        in _localStream?.getVideoTracks() ?? <html.MediaStreamTrack>[]) {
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
        in _localStream?.getAudioTracks() ?? <html.MediaStreamTrack>[]) {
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
      await applyWebSenderLimits(
        connection,
        _mediaSettings,
        screenSharing: true,
        screenPaused: paused,
      );
      _screenSharePaused = paused;
      for (final track
          in _localStream?.getVideoTracks() ?? <html.MediaStreamTrack>[]) {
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
      final stopped = _stopLocalVideoTracks();
      _screenShareEnabled = false;
      _cameraEnabled = false;
      if (stopped) {
        await _joinPublisher();
        _publishConferenceRefresh();
      }
      onLog('Screen sharing stopped.');
      onMediaChanged();
      return;
    }
    try {
      final screen = await _getDisplayMedia(_mediaSettings);
      final tracks = _videoTracksFromJsStream(screen);
      if (generation != _screenCaptureGeneration ||
          _closed ||
          _callState != CallState.active) {
        for (final track in tracks) {
          track.callMethod<JSAny?>('stop'.toJS);
        }
        return;
      }
      if (tracks.isEmpty) {
        throw StateError('No screen video track was selected.');
      }
      final paused = screenSharePaused;
      _stopLocalVideoTracks();
      _localStream ??= html.MediaStream();
      for (final track in tracks) {
        _addJsTrackToMediaStream(_localStream!, track);
        track['enabled'] = (!paused).toJS;
        _onJsTrackEnded(track, () {
          if (_screenShareEnabled &&
              _localStream?.getVideoTracks().any(
                    (current) =>
                        identical(JSObject.fromInteropObject(current), track),
                  ) ==
                  true) {
            unawaited(setScreenShareEnabled(false));
          }
        });
      }
      _setVideoStream(_localVideo, _localStream);
      _screenShareEnabled = true;
      _screenSharePaused = paused;
      _cameraEnabled = false;
      await _joinPublisher();
      _publishConferenceRefresh();
      onLog('Screen sharing started.');
      onMediaChanged();
    } catch (error) {
      if (generation != _screenCaptureGeneration) return;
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
    if (!needsAudio && !needsVideo) {
      _updateLocalMediaState();
      return;
    }

    onLog(
      'Requesting ${needsVideo ? 'camera' : ''}${needsVideo && needsAudio ? ' and ' : ''}${needsAudio ? 'microphone' : ''}.',
    );
    final stream = await html.window.navigator.mediaDevices!.getUserMedia({
      'audio': needsAudio ? _mediaSettings.audioConstraints : false,
      'video': needsVideo ? _mediaSettings.videoConstraints : false,
    });
    if (generation != _conferenceGeneration || _closed) {
      stream.getTracks().forEach((track) => track.stop());
      return;
    }

    _localStream ??= html.MediaStream();
    for (final track in stream.getTracks()) {
      _localStream!.addTrack(track);
    }
    _setVideoStream(_localVideo, _localStream);
    _updateLocalMediaState();
    onLog(
      '${needsVideo ? 'Camera' : ''}${needsVideo && needsAudio ? ' and ' : ''}${needsAudio ? 'microphone' : ''} ready.',
    );
    onMediaChanged();
  }

  void _updateLocalMediaState() {
    _cameraEnabled =
        _localStream?.getVideoTracks().any((track) => track.enabled == true) ??
        false;
    _microphoneEnabled =
        _localStream?.getAudioTracks().any((track) => track.enabled == true) ??
        false;
  }

  bool _stopLocalVideoTracks() {
    _screenSharePaused = false;
    final stream = _localStream;
    if (stream == null) {
      _setVideoStream(_localVideo, null);
      return false;
    }

    final videoTracks = List<html.MediaStreamTrack>.from(
      stream.getVideoTracks(),
    );
    if (videoTracks.isEmpty) {
      return false;
    }

    for (final track in videoTracks) {
      track.stop();
      stream.removeTrack(track);
    }
    _setVideoStream(_localVideo, stream.getTracks().isEmpty ? null : stream);
    return true;
  }

  Future<void> _joinPublisher() async {
    _publisherConnection?.close();
    _publisherConnection = _createSfuPeerConnection();
    _wireMediaConnection(_publisherConnection!, label: 'publisher');

    for (final track
        in _localStream?.getTracks() ?? <html.MediaStreamTrack>[]) {
      _publisherConnection!.addTrack(track, _localStream!);
    }

    await _negotiateSfu(
      role: 'publisher',
      peerConnection: _publisherConnection!,
    );
    onStatus(PeerStatus.connected);
  }

  Future<void> _joinSubscriber() async {
    _subscriberConnection?.close();
    _clearRemoteViews();
    _subscriberConnection = _createSfuPeerConnection();
    _wireMediaConnection(_subscriberConnection!, label: 'subscriber');
    for (var i = 0; i < _remoteParticipantCount; i++) {
      _addReceiveOnlyTransceiver(_subscriberConnection!, 'audio');
      _addReceiveOnlyTransceiver(_subscriberConnection!, 'video');
    }

    await _negotiateSfu(
      role: 'subscriber',
      peerConnection: _subscriberConnection!,
    );
    onStatus(PeerStatus.connected);
  }

  html.RtcPeerConnection _createSfuPeerConnection() {
    return html.RtcPeerConnection({'iceServers': iceServers});
  }

  Future<void> _negotiateSfu({
    required String role,
    required html.RtcPeerConnection peerConnection,
  }) async {
    final messenger = _messenger;
    final groupId = _conferenceGroupId;
    if (messenger == null || groupId == null) {
      throw StateError('Group conference is not initialized.');
    }
    await applyWebCodecPreferences(peerConnection, _mediaSettings, onLog);
    final offer = await _createMediaDescription(peerConnection, 'createOffer');
    await _setMediaLocalDescription(peerConnection, offer);
    await _applySenderLimits(peerConnection);
    await _waitForIceGatheringComplete(peerConnection);
    final gatheredOffer = _mediaLocalDescription(peerConnection);
    final decoded = await messenger.api.post('/api/groups/sfu/join', {
      'groupId': groupId,
      'role': role,
      'offer': gatheredOffer,
    });
    final answer = decoded['answer'];
    if (answer is! Map<String, dynamic>) {
      throw StateError('SFU answer was invalid.');
    }
    await _setMediaRemoteDescription(peerConnection, {
      'type': answer['type'],
      'sdp': answer['sdp'],
    });
    await _applySenderLimits(peerConnection);
  }

  void _wireMediaConnection(
    html.RtcPeerConnection mediaConnection, {
    required String label,
  }) {
    mediaConnection.onConnectionStateChange.listen((_) {
      if (_closed ||
          !identical(mediaConnection, _publisherConnection) &&
              !identical(mediaConnection, _subscriberConnection)) {
        return;
      }
      switch (mediaConnection.connectionState) {
        case 'connected':
          onStatus(PeerStatus.connected);
          break;
        case 'connecting':
          onStatus(PeerStatus.connecting);
          break;
        case 'failed':
          onStatus(PeerStatus.failed);
          break;
      }
    });

    mediaConnection.onIceConnectionStateChange.listen((_) {
      onLog(
        'Group call $label ICE state: ${mediaConnection.iceConnectionState ?? 'unknown'}',
      );
    });

    mediaConnection.onTrack.listen((event) {
      if (label != 'subscriber' ||
          !identical(mediaConnection, _subscriberConnection)) {
        return;
      }
      final track = event.track;
      if (track == null) {
        return;
      }
      // Empty SFU answers can expose streamless placeholder tracks. They do
      // not represent a participant and must not produce a blank tile.
      if (event.streams?.isNotEmpty != true) return;
      final stream = event.streams!.first;
      if (track.kind == 'video') {
        void refresh(_) {
          if (identical(mediaConnection, _subscriberConnection)) {
            onMediaChanged();
          }
        }

        track.onMute.listen(refresh);
        track.onUnmute.listen(refresh);
        track.onEnded.listen(refresh);
      }
      if (stream.id?.startsWith('sfu-$_conferenceGroupId-') != true) return;
      final remoteView = _remoteViewForStream(stream);
      _setVideoStream(remoteView.video, remoteView.stream);
      onLog('Group remote ${track.kind ?? 'media'} track received.');
      onMediaChanged();
    });
  }

  _RemoteMediaView _remoteViewForStream(html.MediaStream stream) {
    final rawStreamId = stream.id;
    final streamId = rawStreamId == null || rawStreamId.isEmpty
        ? 'remote-${_nextRemoteViewId++}'
        : rawStreamId;
    final existing = _remoteViews[streamId];
    if (existing != null) {
      return existing;
    }

    final viewType = 'peep-group-remote-video-${_nextRemoteViewId++}';
    final video = _createVideoElement(muted: false);
    ui_web.platformViewRegistry.registerViewFactory(
      viewType,
      (int viewId) => video,
    );
    final remoteView = _RemoteMediaView(
      title: _remoteTitleForStream(streamId),
      viewType: viewType,
      stream: stream,
      video: video,
    );
    _remoteViews[streamId] = remoteView;
    return remoteView;
  }

  String _remoteTitleForStream(String streamId) {
    final prefix = 'sfu-$_conferenceGroupId-';
    if (streamId.startsWith(prefix)) return streamId.substring(prefix.length);
    if (streamId.startsWith('sfu-')) {
      final separator = streamId.lastIndexOf('-');
      if (separator > 0 && separator < streamId.length - 1) {
        return streamId.substring(separator + 1);
      }
    }
    return 'Remote';
  }

  void _clearRemoteViews() {
    for (final remoteView in _remoteViews.values) {
      remoteView.stream.getTracks().forEach((track) => track.stop());
      _setVideoStream(remoteView.video, null);
    }
    _remoteViews.clear();
  }

  void _addReceiveOnlyTransceiver(
    html.RtcPeerConnection peerConnection,
    String kind,
  ) {
    final mediaConnection = JSObject.fromInteropObject(peerConnection);
    mediaConnection.callMethod<JSAny?>(
      'addTransceiver'.toJS,
      kind.toJS,
      {'direction': 'recvonly'}.jsify(),
    );
  }

  Future<Map<String, dynamic>> _createMediaDescription(
    html.RtcPeerConnection peerConnection,
    String method,
  ) async {
    final mediaConnection = JSObject.fromInteropObject(peerConnection);
    final description = await mediaConnection
        .callMethod<JSPromise<JSObject>>(method.toJS)
        .toDart;

    return _descriptionFromJs(description);
  }

  Future<void> _setMediaLocalDescription(
    html.RtcPeerConnection peerConnection,
    Map<String, dynamic> description,
  ) {
    final mediaConnection = JSObject.fromInteropObject(peerConnection);
    return mediaConnection
        .callMethod<JSPromise<JSAny?>>(
          'setLocalDescription'.toJS,
          description.jsify(),
        )
        .toDart;
  }

  Future<void> _setMediaRemoteDescription(
    html.RtcPeerConnection peerConnection,
    Map<String, dynamic> description,
  ) {
    final mediaConnection = JSObject.fromInteropObject(peerConnection);
    return mediaConnection
        .callMethod<JSPromise<JSAny?>>(
          'setRemoteDescription'.toJS,
          description.jsify(),
        )
        .toDart;
  }

  Map<String, dynamic> _mediaLocalDescription(
    html.RtcPeerConnection peerConnection,
  ) {
    final mediaConnection = JSObject.fromInteropObject(peerConnection);
    final description = mediaConnection['localDescription'] as JSObject?;
    if (description == null) {
      throw StateError('Local SFU offer was not generated.');
    }
    return _descriptionFromJs(description);
  }

  Map<String, dynamic> _descriptionFromJs(JSObject description) {
    return {
      'type': (description['type'] as JSString?)?.toDart,
      'sdp': (description['sdp'] as JSString?)?.toDart,
    };
  }

  Future<void> _waitForIceGatheringComplete(
    html.RtcPeerConnection mediaConnection,
  ) async {
    if (mediaConnection.iceGatheringState == 'complete') {
      return;
    }

    // The server learns this device's address from its traffic, so a call need
    // not wait for a STUN server that a firewall blocks.
    final deadline = DateTime.now().add(const Duration(milliseconds: 1500));
    while (mediaConnection.iceGatheringState != 'complete' &&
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
    if (_conferenceRefreshQueued) {
      return;
    }

    _conferenceRefreshQueued = true;
    _conferenceRefreshTimer?.cancel();
    _conferenceRefreshTimer = Timer(const Duration(milliseconds: 900), () {
      _conferenceRefreshQueued = false;
      if (_callState != CallState.active) {
        return;
      }
      unawaited(_refreshConference());
    });
  }

  Future<void> _refreshConference() async {
    if (_conferenceRefreshInProgress) {
      _scheduleConferenceRefresh();
      return;
    }
    _conferenceRefreshInProgress = true;
    try {
      onLog('Refreshing group call participants.');
      await _joinSubscriber();
      onMediaChanged();
    } catch (error) {
      onLog('Could not refresh group call: $error');
    } finally {
      _conferenceRefreshInProgress = false;
    }
  }

  Future<void> _stopConferenceMedia({required bool notifyServer}) async {
    _conferenceGeneration++;
    _screenCaptureGeneration++;
    _screenSharePaused = false;
    _conferenceRefreshTimer?.cancel();
    _conferenceRefreshTimer = null;
    _conferenceRefreshQueued = false;
    _publisherConnection?.close();
    _subscriberConnection?.close();
    _publisherConnection = null;
    _subscriberConnection = null;
    _localStream?.getTracks().forEach((track) => track.stop());
    _clearRemoteViews();
    _localStream = null;
    _setVideoStream(_localVideo, null);
    _cameraEnabled = false;
    _microphoneEnabled = false;
    _screenShareEnabled = false;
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
    if (_screenShareEnabled && _localStream != null) {
      await applyWebScreenConstraints(_localStream!, settings);
    }
    if (connection != null) {
      await applyWebSenderLimits(
        connection,
        settings,
        screenSharing: _screenShareEnabled,
        screenPaused: _screenSharePaused,
      );
    }
  }

  Future<void> _applySenderLimits(html.RtcPeerConnection connection) async {
    try {
      await applyWebSenderLimits(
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
    _registerVideoViews();
  }

  final void Function(PeerStatus status) onStatus;
  final void Function(String message) onLog;
  final void Function() onMediaChanged;

  html.RtcPeerConnection? _peerConnection;
  html.RtcDataChannel? _dataChannel;
  DirectMessenger? _messenger;
  Timer? _recoveryTimer;

  /// Identify the peer connection instances at both ends, so signals meant
  /// for a replaced connection are recognized.
  String _connectionId = '';
  String? _remoteConnectionId;
  html.MediaStream? _localStream;
  html.MediaStream? _remoteStream;
  late final html.VideoElement _localVideo;
  late final html.VideoElement _remoteVideo;
  late final String _localVideoViewType;
  late final String _remoteVideoViewType;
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
  static int _nextViewId = 0;

  @override
  bool get channelOpen => _dataChannel?.readyState == 'open';
  bool get cameraEnabled => _cameraEnabled;
  bool get microphoneEnabled => _microphoneEnabled;
  bool get screenShareEnabled => _screenShareEnabled;
  bool get screenSharePaused => _screenShareEnabled && _screenSharePaused;
  CallState get callState => _callState;
  bool get callActive => _callState != CallState.idle;
  String get localVideoViewType => _localVideoViewType;
  String? get remoteVideoViewType =>
      _hasLiveVideo(_remoteStream) ? _remoteVideoViewType : null;

  void _registerVideoViews() {
    final id = _nextViewId++;
    _localVideoViewType = 'peep-local-video-$id';
    _remoteVideoViewType = 'peep-remote-video-$id';
    _localVideo = _createVideoElement(muted: true);
    _remoteVideo = _createVideoElement(muted: false);

    ui_web.platformViewRegistry.registerViewFactory(
      _localVideoViewType,
      (int viewId) => _localVideo,
    );
    ui_web.platformViewRegistry.registerViewFactory(
      _remoteVideoViewType,
      (int viewId) => _remoteVideo,
    );
  }

  html.VideoElement _createVideoElement({required bool muted}) {
    final video = html.VideoElement()
      ..autoplay = true
      ..muted = muted
      ..controls = false
      ..setAttribute('playsinline', 'true')
      ..style.width = '100%'
      ..style.height = '100%'
      ..style.objectFit = 'contain'
      ..style.pointerEvents = 'none'
      ..style.backgroundColor = '#111827';
    video.onCanPlay.listen((_) => _resumeVideo(video));
    return video;
  }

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
          await _stopLocalVideoTracks();
        }
        _screenShareEnabled = false;
        final needsAudio = _localStream?.getAudioTracks().isEmpty != false;
        await _startLocalMedia(audio: needsAudio, video: true);
        await _createAndSendOffer();
      } catch (error) {
        _cameraEnabled = false;
        onLog('Could not start camera: $error');
        onMediaChanged();
      }
      return;
    }

    if (!enabled) {
      final stopped = await _stopLocalVideoTracks();
      _cameraEnabled = false;
      _screenShareEnabled = false;
      if (stopped) {
        await _createAndSendOffer();
      }
      onLog('Camera turned off.');
      onMediaChanged();
      return;
    }

    _cameraEnabled = enabled;
    for (final track
        in _localStream?.getVideoTracks() ?? <html.MediaStreamTrack>[]) {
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
        final needsVideo =
            _cameraEnabled && _localStream?.getVideoTracks().isEmpty != false;
        await _startLocalMedia(audio: true, video: needsVideo);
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
        in _localStream?.getAudioTracks() ?? <html.MediaStreamTrack>[]) {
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
      await applyWebSenderLimits(
        connection,
        _mediaSettings,
        screenSharing: true,
        screenPaused: paused,
      );
      _screenSharePaused = paused;
      for (final track
          in _localStream?.getVideoTracks() ?? <html.MediaStreamTrack>[]) {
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
      if (stopped) {
        await _createAndSendOffer();
      }
      onLog('Screen sharing stopped.');
      onMediaChanged();
      return;
    }
    try {
      final screen = await _getDisplayMedia(_mediaSettings);
      final tracks = _videoTracksFromJsStream(screen);
      if (generation != _screenCaptureGeneration ||
          _closed ||
          _callState != CallState.active) {
        for (final track in tracks) {
          track.callMethod<JSAny?>('stop'.toJS);
        }
        return;
      }
      if (tracks.isEmpty) {
        throw StateError('No screen video track was selected.');
      }
      final paused = screenSharePaused;
      await _stopLocalVideoTracks();
      _localStream ??= html.MediaStream();
      for (final track in tracks) {
        _addJsTrackToMediaStream(_localStream!, track);
        await attachWebMediaTrack(_peerConnection!, _localStream!, track);
        track['enabled'] = (!paused).toJS;
        _onJsTrackEnded(track, () {
          if (_screenShareEnabled &&
              _localStream?.getVideoTracks().any(
                    (current) =>
                        identical(JSObject.fromInteropObject(current), track),
                  ) ==
                  true) {
            unawaited(setScreenShareEnabled(false));
          }
        });
      }
      _setVideoStream(_localVideo, _localStream);
      _screenShareEnabled = true;
      _screenSharePaused = paused;
      _cameraEnabled = false;
      await _createAndSendOffer();
      onLog('Screen sharing started.');
      onMediaChanged();
    } catch (error) {
      if (generation != _screenCaptureGeneration) return;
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
    dataChannel?.close();
    peerConnection?.close();
    _pendingCandidates.clear();
    await _stopCallMedia();
    onStatus(PeerStatus.disconnected);
  }

  Future<void> _createPeerConnection(int generation) async {
    if (_closed || generation != _peerConnectionResetGeneration) return;
    final peerConnection = html.RtcPeerConnection({'iceServers': iceServers});
    _peerConnection = peerConnection;
    _connectionId = _newConnectionId();
    _wirePeerConnection(peerConnection);
    peerConnection.onDataChannel.listen((event) {
      final channel = event.channel;
      if (channel != null && identical(_peerConnection, peerConnection)) {
        _attachDataChannel(channel);
      }
    });
  }

  void _wirePeerConnection(html.RtcPeerConnection peerConnection) {
    peerConnection.onIceCandidate.listen((event) {
      if (!identical(_peerConnection, peerConnection)) return;
      final candidate = event.candidate;
      if (candidate == null) {
        return;
      }

      _sendSignal({
        'type': 'candidate',
        'candidate': {
          'candidate': candidate.candidate,
          'sdpMid': candidate.sdpMid,
          'sdpMLineIndex': candidate.sdpMLineIndex,
        },
      });
    });

    peerConnection.onConnectionStateChange.listen((_) {
      if (!identical(_peerConnection, peerConnection)) return;
      switch (peerConnection.connectionState) {
        case 'connected':
          if (channelOpen) onStatus(PeerStatus.connected);
          break;
        case 'connecting':
          onStatus(PeerStatus.connecting);
          break;
        case 'failed':
          _messenger?.onChannelClosed();
          _recoverConnection();
          break;
        case 'closed':
          if (!_closed) {
            onStatus(PeerStatus.disconnected);
          }
          break;
      }
    });

    peerConnection.onIceConnectionStateChange.listen((_) {
      if (!identical(_peerConnection, peerConnection)) return;
      onLog('ICE state: ${peerConnection.iceConnectionState ?? 'unknown'}');
    });

    peerConnection.onTrack.listen((event) {
      if (!identical(_peerConnection, peerConnection)) return;
      final stream = event.streams?.isNotEmpty == true
          ? event.streams!.first
          : _remoteStream ?? html.MediaStream();
      final track = event.track;
      if (track?.kind == 'video') {
        void refresh(_) {
          if (identical(_peerConnection, peerConnection)) onMediaChanged();
        }

        track!.onMute.listen(refresh);
        track.onUnmute.listen(refresh);
        track.onEnded.listen(refresh);
      }
      if (event.streams?.isNotEmpty != true && track != null) {
        stream.addTrack(track);
      }

      _remoteStream = stream;
      _setVideoStream(_remoteVideo, stream);
      onLog('Remote ${track?.kind ?? 'media'} track received.');
      onMediaChanged();
    });
  }

  Future<void> _startLocalMedia({
    required bool audio,
    required bool video,
  }) async {
    if (!audio && !video) {
      return;
    }

    onLog(
      'Requesting ${video ? 'camera' : ''}${video && audio ? ' and ' : ''}${audio ? 'microphone' : ''}.',
    );
    final stream = await html.window.navigator.mediaDevices!.getUserMedia({
      'audio': audio ? _mediaSettings.audioConstraints : false,
      'video': video ? _mediaSettings.videoConstraints : false,
    });

    _localStream ??= html.MediaStream();
    for (final track in stream.getTracks()) {
      _localStream!.addTrack(track);
      await attachWebMediaTrack(
        _peerConnection!,
        _localStream!,
        JSObject.fromInteropObject(track),
      );
    }
    _setVideoStream(_localVideo, _localStream);
    _cameraEnabled = _localStream!.getVideoTracks().any(
      (track) => track.enabled == true,
    );
    _microphoneEnabled = _localStream!.getAudioTracks().any(
      (track) => track.enabled == true,
    );

    onLog(
      '${video ? 'Camera' : ''}${video && audio ? ' and ' : ''}${audio ? 'microphone' : ''} ready.',
    );
    onMediaChanged();
  }

  Future<bool> _stopLocalVideoTracks() async {
    final connection = _peerConnection;
    if (connection != null) await detachWebVideoSenders(connection);
    _screenSharePaused = false;
    final stream = _localStream;
    if (stream == null) {
      _setVideoStream(_localVideo, null);
      return false;
    }

    final videoTracks = List<html.MediaStreamTrack>.from(
      stream.getVideoTracks(),
    );
    if (videoTracks.isEmpty) {
      return false;
    }

    for (final track in videoTracks) {
      track.stop();
      stream.removeTrack(track);
    }
    _setVideoStream(_localVideo, stream.getTracks().isEmpty ? null : stream);
    return true;
  }

  void _attachDataChannel(html.RtcDataChannel channel) {
    _dataChannel = channel;
    channel.onOpen.listen((_) {
      if (_closed || !identical(_dataChannel, channel)) return;
      onStatus(PeerStatus.connected);
      onLog('Direct connection opened.');
      _messenger?.onChannelOpen();
      onMediaChanged();
    });
    channel.onClose.listen((_) {
      if (_closed || !identical(_dataChannel, channel)) return;
      _messenger?.onChannelClosed();
      _recoverConnection();
    });
    channel.onMessage.listen((event) {
      final data = event.data;
      if (identical(_dataChannel, channel) && data is String) {
        _messenger?.handleChannelData(data);
      }
    });
  }

  @override
  Future<void> sendOnChannel(String data) async {
    _dataChannel!.sendString(data);
    await _waitForBufferedAmount();
  }

  Future<void> _handleCallAccepted() async {
    if (_callState != CallState.outgoing) {
      return;
    }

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
    _localStream?.getTracks().forEach((track) => track.stop());
    _remoteStream?.getTracks().forEach((track) => track.stop());
    _localStream = null;
    _remoteStream = null;
    _setVideoStream(_localVideo, null);
    _setVideoStream(_remoteVideo, null);
    _cameraEnabled = false;
    _microphoneEnabled = false;
    _screenShareEnabled = false;
    _callState = CallState.idle;
    onMediaChanged();
  }

  Future<void> _createAndSendOffer({bool ensureDataChannel = false}) async {
    await _peerConnectionReady;
    if (ensureDataChannel && _offerStarted) {
      return;
    }

    if (ensureDataChannel) {
      _offerStarted = true;
    }
    final peerConnection = _peerConnection;
    if (peerConnection == null || _closed) return;
    onStatus(PeerStatus.connecting);
    if (ensureDataChannel && _dataChannel == null) {
      _attachDataChannel(peerConnection.createDataChannel('chat'));
    }
    final offer = await _createDescription('createOffer', peerConnection);
    if (!identical(_peerConnection, peerConnection)) return;
    await _setLocalDescription(offer, peerConnection);
    if (!identical(_peerConnection, peerConnection)) return;
    await _applySenderLimits(peerConnection);
    _sendSignal({'type': 'offer', 'description': offer});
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
    if (description is! Map<String, dynamic>) {
      return;
    }

    onStatus(PeerStatus.connecting);
    await _setRemoteDescription({
      'type': description['type'],
      'sdp': description['sdp'],
    }, peerConnection);
    if (!identical(_peerConnection, peerConnection)) return;
    _remoteDescriptionSet = true;
    await _flushPendingCandidates();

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

    final answer = await _createDescription('createAnswer', peerConnection);
    if (!identical(_peerConnection, peerConnection)) return;
    await _setLocalDescription(answer, peerConnection);
    if (!identical(_peerConnection, peerConnection)) return;
    await _applySenderLimits(peerConnection);
    _sendSignal({
      'type': 'answer',
      'answers': _remoteConnectionId,
      'description': answer,
    });
  }

  Future<void> _handleAnswer(Map<String, dynamic> signal) async {
    await _peerConnectionReady;
    final peerConnection = _peerConnection;
    if (peerConnection == null || _closed) return;
    final description = signal['description'];
    if (description is! Map<String, dynamic>) {
      return;
    }
    _remoteConnectionId = signal['connection'] as String?;

    await _setRemoteDescription({
      'type': description['type'],
      'sdp': description['sdp'],
    }, peerConnection);
    if (!identical(_peerConnection, peerConnection)) return;
    _remoteDescriptionSet = true;
    await _flushPendingCandidates();
    await _applySenderLimits(peerConnection);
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

  Future<Map<String, dynamic>> _createDescription(
    String method, [
    html.RtcPeerConnection? connection,
  ]) async {
    final rtcPeerConnection = connection ?? _peerConnection!;
    await applyWebCodecPreferences(rtcPeerConnection, _mediaSettings, onLog);
    final peerConnection = JSObject.fromInteropObject(rtcPeerConnection);
    final description = await peerConnection
        .callMethod<JSPromise<JSObject>>(method.toJS)
        .toDart;

    return {
      'type': (description['type'] as JSString?)?.toDart,
      'sdp': (description['sdp'] as JSString?)?.toDart,
    };
  }

  Future<void> _setLocalDescription(
    Map<String, dynamic> description, [
    html.RtcPeerConnection? connection,
  ]) {
    final peerConnection = JSObject.fromInteropObject(
      connection ?? _peerConnection!,
    );
    return peerConnection
        .callMethod<JSPromise<JSAny?>>(
          'setLocalDescription'.toJS,
          description.jsify(),
        )
        .toDart;
  }

  Future<void> _setRemoteDescription(
    Map<String, dynamic> description, [
    html.RtcPeerConnection? connection,
  ]) {
    final peerConnection = JSObject.fromInteropObject(
      connection ?? _peerConnection!,
    );
    return peerConnection
        .callMethod<JSPromise<JSAny?>>(
          'setRemoteDescription'.toJS,
          description.jsify(),
        )
        .toDart;
  }

  Future<void> _addCandidate(Map<String, dynamic> candidate) {
    final peerConnection = JSObject.fromInteropObject(_peerConnection!);
    return peerConnection
        .callMethod<JSPromise<JSAny?>>(
          'addIceCandidate'.toJS,
          {
            'candidate': candidate['candidate'],
            'sdpMid': candidate['sdpMid'],
            'sdpMLineIndex': candidate['sdpMLineIndex'],
          }.jsify(),
        )
        .toDart;
  }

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
    html.RtcDataChannel? dataChannel,
    html.RtcPeerConnection? peerConnection,
  ) async {
    dataChannel?.close();
    peerConnection?.close();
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

Future<MediaCodecSupport> discoverMediaCodecs() => discoverWebMediaCodecs();
