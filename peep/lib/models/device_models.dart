/// One of the devices an account is signed in on.
class LinkedDevice {
  const LinkedDevice({
    required this.id,
    required this.name,
    this.addedAt,
    this.lastUsedAt,
  });

  factory LinkedDevice.fromJson(Map<String, dynamic> json) => LinkedDevice(
    id: json['id'] as String,
    name: json['name'] as String,
    addedAt: _time(json['createdAt']),
    lastUsedAt: _time(json['lastUsedAt']),
  );

  final String id;
  final String name;
  final DateTime? addedAt;

  /// Accurate to about a day.
  final DateTime? lastUsedAt;

  /// Devices from before they had names.
  String get label => name.isEmpty ? 'Unnamed device' : name;
}

/// The backup the server holds for an account.
class BackupInfo {
  const BackupInfo({
    required this.keyId,
    required this.parts,
    required this.size,
    required this.createdAt,
  });

  factory BackupInfo.fromJson(Map<String, dynamic> json) => BackupInfo(
    keyId: json['keyId'] as String,
    parts: json['parts'] as int,
    size: json['size'] as int,
    createdAt: _time(json['createdAt'])!,
  );

  /// Names the recovery key that opens it.
  final String keyId;
  final int parts;
  final int size;
  final DateTime createdAt;
}

DateTime? _time(Object? seconds) =>
    seconds is int ? DateTime.fromMillisecondsSinceEpoch(seconds * 1000) : null;
