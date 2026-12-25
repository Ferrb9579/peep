import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../peer.dart';
import 'interaction_feedback.dart';
import 'peep_theme.dart';

String formatBytes(int bytes) => switch (bytes) {
  < 1024 => '$bytes B',
  < 1024 * 1024 => '${(bytes / 1024).toStringAsFixed(1)} KB',
  _ => '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB',
};

Future<void> saveToDevice(
  BuildContext context,
  AttachmentData attachment,
) async {
  try {
    final saved = await saveAttachment(attachment);
    if (saved && context.mounted) showPeepFeedback(context, 'Saved');
  } catch (_) {
    if (context.mounted) {
      showPeepFeedback(context, 'Could not save the file.');
    }
  }
}

/// A photo, player or file card inside a message.
class AttachmentView extends StatelessWidget {
  const AttachmentView({
    super.key,
    required this.attachment,
    required this.color,
  });

  final AttachmentData attachment;
  final Color color;

  @override
  Widget build(BuildContext context) {
    if (attachment.isImage && attachment.isStored) {
      return _Photo(attachment: attachment);
    }
    final playable = attachment.viewType != null && attachment.isStored;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              attachment.isVoiceMessage
                  ? Icons.mic_rounded
                  : attachment.isImage
                  ? Icons.image_outlined
                  : attachment.isVideo
                  ? Icons.movie_outlined
                  : attachment.isAudio
                  ? Icons.audio_file_outlined
                  : Icons.description_outlined,
              size: 24,
              color: color,
            ),
            const SizedBox(width: 10),
            Flexible(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    attachment.isVoiceMessage
                        ? AttachmentData.voiceMessageName
                        : attachment.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: color,
                      fontWeight: FontWeight.w600,
                      height: 1.3,
                    ),
                  ),
                  // The player already tells how long a voice message is.
                  if (!playable || !attachment.isVoiceMessage)
                    Text(
                      attachment.isStored
                          ? formatBytes(attachment.size)
                          : 'No longer on this device',
                      style: TextStyle(
                        color: color.withValues(alpha: .8),
                        fontSize: 12.5,
                      ),
                    ),
                ],
              ),
            ),
            if (!playable && attachment.isStored) ...[
              const SizedBox(width: 8),
              // Lines the icon, not its tap area, up with the time below.
              Transform.translate(
                offset: const Offset(12, 0),
                child: IconButton(
                  tooltip: 'Save file',
                  color: color,
                  onPressed: () => saveToDevice(context, attachment),
                  icon: const Icon(Icons.download_rounded),
                ),
              ),
            ],
          ],
        ),
        if (playable) ...[
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: SizedBox(
              width: attachment.isVideo ? 460 : 300,
              height: attachment.isVideo ? 220 : 48,
              child: buildPlatformMediaView(attachment.viewType!),
            ),
          ),
        ],
      ],
    );
  }
}

class _Photo extends StatefulWidget {
  const _Photo({required this.attachment});

  final AttachmentData attachment;

  @override
  State<_Photo> createState() => _PhotoState();
}

class _PhotoState extends State<_Photo> {
  // Decoded once, because a new list would reload the picture on each build.
  late final Uint8List _bytes = widget.attachment.bytes;

  Widget _broken(BuildContext context, Object _, StackTrace? _) => SizedBox(
    width: 200,
    height: 120,
    child: Center(
      child: Text(
        'This photo cannot be shown.',
        style: TextStyle(color: context.peep.muted),
      ),
    ),
  );

  void _enlarge() => showDialog<void>(
    context: context,
    barrierColor: Colors.black,
    builder: (context) => Dialog.fullscreen(
      backgroundColor: Colors.black,
      child: Stack(
        fit: StackFit.expand,
        children: [
          InteractiveViewer(
            maxScale: 6,
            child: Image.memory(_bytes, errorBuilder: _broken),
          ),
          SafeArea(
            child: Align(
              alignment: Alignment.topRight,
              child: Padding(
                padding: const EdgeInsets.all(8),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final (tooltip, icon, action) in [
                      (
                        'Save photo',
                        Icons.download_rounded,
                        () => saveToDevice(context, widget.attachment),
                      ),
                      (
                        'Close photo',
                        Icons.close_rounded,
                        () => Navigator.of(context).pop(),
                      ),
                    ])
                      Padding(
                        padding: const EdgeInsets.all(4),
                        child: IconButton(
                          tooltip: tooltip,
                          style: IconButton.styleFrom(
                            backgroundColor: Colors.black54,
                            foregroundColor: Colors.white,
                          ),
                          onPressed: action,
                          icon: Icon(icon),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    image: true,
    label: 'Photo ${widget.attachment.name}',
    onTap: _enlarge,
    excludeSemantics: true,
    child: MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: _enlarge,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              maxWidth: 320,
              maxHeight: 320,
              minHeight: 48,
              minWidth: 48,
            ),
            child: Image.memory(
              _bytes,
              cacheWidth: (320 * MediaQuery.devicePixelRatioOf(context))
                  .round(),
              fit: BoxFit.contain,
              gaplessPlayback: true,
              errorBuilder: _broken,
            ),
          ),
        ),
      ),
    ),
  );
}

/// What to do with a chosen file: null to drop it, or whether to send it now
/// instead of later.
Future<bool?> previewAttachment(
  BuildContext context,
  AttachmentData attachment,
) => showDialog<bool>(
  context: context,
  builder: (context) => AlertDialog(
    title: Text(
      attachment.isImage
          ? 'Send this photo?'
          : attachment.isVideo
          ? 'Send this video?'
          : 'Send this file?',
    ),
    scrollable: true,
    content: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (attachment.isImage) ...[
          Center(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 260),
                child: Image.memory(
                  attachment.bytes,
                  cacheHeight: 520,
                  errorBuilder: (_, _, _) => const SizedBox.shrink(),
                ),
              ),
            ),
          ),
          const SizedBox(height: 14),
        ],
        Text(
          attachment.name,
          style: Theme.of(context).textTheme.titleMedium,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        const SizedBox(height: 2),
        Text(
          formatBytes(attachment.size),
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('Cancel'),
      ),
      TextButton(
        onPressed: () => Navigator.of(context).pop(false),
        child: const Text('Send later'),
      ),
      FilledButton(
        onPressed: () => Navigator.of(context).pop(true),
        child: const Text('Send'),
      ),
    ],
  ),
);
