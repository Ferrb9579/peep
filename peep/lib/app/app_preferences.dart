import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/appearance.dart';
import '../models/call_session.dart';
import '../models/chat_preferences.dart';
import '../models/peer_models.dart';
import '../storage/encrypted_store.dart';

/// Remembers the signed-in account and appearance between launches.
class AppPreferences {
  AppPreferences({SecretStore? secrets})
    : _secrets = secrets ?? EncryptedStore.instance;

  static const _sessionKey = 'peep:session';
  static const _appearanceKey = 'peep:appearance';

  /// Held only the theme mode, before other choices existed.
  static const _themeKey = 'peep:theme-mode';
  static const _callsKey = 'peep:calls:';
  static const _chatsKey = 'peep:chat-preferences:';

  final SecretStore _secrets;
  late final _preferences = SharedPreferencesAsync();

  Future<(Uri, AuthSession)?> loadSession() async {
    final stored = await _secrets.read(_sessionKey);
    if (stored == null || stored.isEmpty) return null;
    try {
      final json = jsonDecode(stored) as Map<String, dynamic>;
      return (
        Uri.parse(json['server'] as String),
        AuthSession.fromJson(json['session'] as Map<String, dynamic>),
      );
    } catch (_) {
      await clearSession();
      return null;
    }
  }

  Future<void> saveSession(Uri server, AuthSession session) => _secrets.write(
    _sessionKey,
    jsonEncode({'server': '$server', 'session': session.toJson()}),
  );

  Future<void> clearSession() => _secrets.delete(_sessionKey);

  Future<Appearance> loadAppearance() async {
    final stored = await _preferences.getString(_appearanceKey);
    if (stored != null) return Appearance.fromJson(_decode(stored));
    return Appearance.fromJson({
      'themeMode': await _preferences.getString(_themeKey),
    });
  }

  Future<void> saveAppearance(Appearance appearance) =>
      _preferences.setString(_appearanceKey, jsonEncode(appearance.toJson()));

  /// These name the user's contacts, so they are stored like messages.
  Future<ChatPreferences> loadChatPreferences(String username) async =>
      ChatPreferences.fromJson(
        _decode(await _secrets.read('$_chatsKey$username') ?? '{}'),
      );

  Future<void> saveChatPreferences(
    String username,
    ChatPreferences preferences,
  ) => _secrets.write('$_chatsKey$username', jsonEncode(preferences.toJson()));

  static const _callsKept = 100;

  Future<List<CallHistoryEntry>> loadCalls(String username) async =>
      switch (_decode(await _secrets.read('$_callsKey$username') ?? '{}')) {
        {'calls': final List<dynamic> calls} => [
          for (final call in calls) ?CallHistoryEntry.tryParse(call),
        ],
        _ => const [],
      };

  Future<void> saveCalls(String username, List<CallHistoryEntry> calls) =>
      _secrets.write(
        '$_callsKey$username',
        jsonEncode({
          'calls': [for (final call in calls.take(_callsKept)) call.toJson()],
        }),
      );

  static Map<String, dynamic> _decode(String stored) {
    try {
      return jsonDecode(stored) as Map<String, dynamic>;
    } catch (_) {
      return const {};
    }
  }
}
