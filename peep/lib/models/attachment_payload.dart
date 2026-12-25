import 'dart:convert';
import 'dart:typed_data';

import 'package:mime/mime.dart';

const int maxAttachmentBytes = 8 * 1024 * 1024;

/// Piece size on a data channel, well below mobile SCTP message limits.
const int attachmentChunkChars = 4 * 1024;

/// Largest piece accepted, and the size used for the server mailbox. An 8 MiB
/// file becomes about 340 stored messages, a small part of the mailbox's
/// 5,000-message limit, and each fits a 64 KiB frame once encrypted.
const int maxAttachmentChunkChars = 32 * 1024;

String normalizeAttachmentMimeType(String mimeType) =>
    mimeType.split(';').first.trim().toLowerCase();

bool isSupportedAttachmentMimeType(String mimeType) {
  final normalized = normalizeAttachmentMimeType(mimeType);
  final separator = normalized.indexOf('/');
  if (separator <= 0 || normalized.length > 128) return false;
  final token = RegExp(r"^[a-z0-9!#$&^_.+-]+$");
  return token.hasMatch(normalized.substring(0, separator)) &&
      token.hasMatch(normalized.substring(separator + 1));
}

String resolveAttachmentMimeType({
  required String name,
  required Uint8List bytes,
  String? fallback,
}) {
  // WebM's container signature cannot distinguish audio from video. Preserve
  // a supported filename type before falling back to signature detection.
  final named = normalizeAttachmentMimeType(lookupMimeType(name) ?? '');
  if (isSupportedAttachmentMimeType(named)) return named;
  final detected = normalizeAttachmentMimeType(
    lookupMimeType(name, headerBytes: bytes) ?? '',
  );
  if (isSupportedAttachmentMimeType(detected)) return detected;
  final given = normalizeAttachmentMimeType(fallback ?? '');
  return isSupportedAttachmentMimeType(given)
      ? given
      : 'application/octet-stream';
}

void validateAttachmentSize(int size) {
  if (size <= 0) {
    throw StateError('The selected file is empty.');
  }
  if (size > maxAttachmentBytes) {
    throw StateError('Attachments must be 8 MiB or smaller.');
  }
}

void validateAttachmentMetadata({
  required String name,
  required String mimeType,
  required int size,
}) {
  if (name.trim().isEmpty || name.length > 255) {
    throw StateError('Choose a file with a shorter name.');
  }
  validateAttachmentSize(size);
  if (!isSupportedAttachmentMimeType(mimeType)) {
    throw StateError('This file has an invalid type.');
  }
}

int attachmentDataUrlLength({required String mimeType, required int size}) =>
    'data:$mimeType;base64,'.length + ((size + 2) ~/ 3) * 4;

bool isValidAttachmentDataUrl({
  required String dataUrl,
  required String mimeType,
  required int size,
}) {
  if (size <= 0 || size > maxAttachmentBytes) return false;
  if (!isSupportedAttachmentMimeType(mimeType)) return false;
  final prefix = 'data:$mimeType;base64,';
  if (dataUrl.length !=
      attachmentDataUrlLength(mimeType: mimeType, size: size)) {
    return false;
  }
  if (!dataUrl.toLowerCase().startsWith(prefix.toLowerCase())) return false;
  try {
    return base64.decode(dataUrl.substring(prefix.length)).length == size;
  } on FormatException {
    return false;
  }
}

class IncomingAttachmentPayload {
  IncomingAttachmentPayload({
    required this.name,
    required String mimeType,
    required this.size,
    DateTime? sentAt,
    this.details = const {},
  }) : sentAt = sentAt ?? DateTime.now(),
       mimeType = normalizeAttachmentMimeType(mimeType),
       _expectedLength = attachmentDataUrlLength(
         mimeType: normalizeAttachmentMimeType(mimeType),
         size: size,
       ) {
    validateAttachmentMetadata(name: name, mimeType: this.mimeType, size: size);
  }

  final String name;
  final String mimeType;
  final int size;
  final DateTime sentAt;

  /// Whatever else the sender said about the message.
  final Map<String, dynamic> details;
  final int _expectedLength;
  final StringBuffer _data = StringBuffer();
  int _receivedLength = 0;

  bool appendChunk(String chunk) {
    if (chunk.isEmpty || chunk.length > maxAttachmentChunkChars) return false;
    if (_receivedLength + chunk.length > _expectedLength) return false;
    _data.write(chunk);
    _receivedLength += chunk.length;
    return true;
  }

  String? takeValidatedDataUrl() {
    if (_receivedLength != _expectedLength) return null;
    final dataUrl = _data.toString();
    return isValidAttachmentDataUrl(
          dataUrl: dataUrl,
          mimeType: mimeType,
          size: size,
        )
        ? dataUrl
        : null;
  }
}
