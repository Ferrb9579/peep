import 'package:record/record.dart';

import '../models/attachment_payload.dart';
import '../peer.dart';

/// Records one voice message at a time.
class VoiceRecorder {
  /// Stays well below the attachment limit at [_config]'s bit rate.
  static const longest = Duration(minutes: 5);

  static const _config = RecordConfig(
    bitRate: 48000,
    sampleRate: 48000,
    numChannels: 1,
    echoCancel: true,
    noiseSuppress: true,
  );

  final _recorder = AudioRecorder();
  AudioEncoder _encoder = AudioEncoder.aacLc;

  Future<void> start() async {
    if (!await _recorder.hasPermission()) {
      throw StateError(
        'Allow Peep to use the microphone to record voice messages.',
      );
    }
    // Every platform can play AAC, but not every browser can record it.
    _encoder = await _recorder.isEncoderSupported(AudioEncoder.aacLc)
        ? AudioEncoder.aacLc
        : AudioEncoder.opus;
    await _recorder.start(
      _config.copyWith(encoder: _encoder),
      path: await recordingPath(_encoder == AudioEncoder.aacLc ? 'm4a' : 'ogg'),
    );
  }

  /// Returns null if nothing was recorded.
  Future<AttachmentData?> stop() async {
    final path = await _recorder.stop();
    if (path == null) return null;
    final (bytes, type) = await takeRecording(path);
    if (bytes.isEmpty) return null;
    final fallback = _encoder == AudioEncoder.aacLc ? 'audio/mp4' : 'audio/ogg';
    final given = normalizeAttachmentMimeType(type ?? '');
    final mimeType = given.startsWith('audio/') ? given : fallback;
    final extension = switch (mimeType) {
      'audio/mp4' => 'm4a',
      'audio/webm' => 'weba',
      _ => 'ogg',
    };
    return AttachmentData.fromBytes(
      name: '${AttachmentData.voiceMessageName}.$extension',
      mimeType: mimeType,
      bytes: bytes,
    );
  }

  Future<void> cancel() => _recorder.cancel();

  Future<void> dispose() => _recorder.dispose();
}
