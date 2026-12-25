import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Private key-value storage. Tests substitute an in-memory implementation.
abstract interface class SecretStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
  Future<Map<String, String>> readAll();
}

/// Small keystore-backed record store for private on-device data.
///
/// Android encrypts values with a key held by the Android keystore. The same
/// API uses the browser's protected storage implementation on web builds.
class EncryptedStore implements SecretStore {
  EncryptedStore._();

  static final instance = EncryptedStore._();

  static const _storage = FlutterSecureStorage();

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);

  @override
  Future<void> delete(String key) => _storage.delete(key: key);

  @override
  Future<Map<String, String>> readAll() => _storage.readAll();
}

class MemorySecretStore implements SecretStore {
  final Map<String, String> values = {};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;

  @override
  Future<void> delete(String key) async => values.remove(key);

  @override
  Future<Map<String, String>> readAll() async => Map.of(values);
}

/// Whether a plain-storage record holds a key from before Peep's
/// post-quantum protocol. Nothing can use these any more.
bool isRetiredKeyRecord(String key) =>
    key.startsWith('peep:e2ee-room:') ||
    key.startsWith('peep:group-key:') ||
    key.startsWith('peep:identity-public:') ||
    key.startsWith('peep:identity-private:');
