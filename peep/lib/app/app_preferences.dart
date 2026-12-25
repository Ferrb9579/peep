import 'dart:convert';

import 'package:flutter/material.dart' show ThemeMode;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/peer_models.dart';
import '../storage/encrypted_store.dart';

/// Remembers the signed-in account and appearance between launches.
class AppPreferences {
  AppPreferences({SecretStore? secrets})
    : _secrets = secrets ?? EncryptedStore.instance;

  static const _sessionKey = 'peep:session';
  static const _themeKey = 'peep:theme-mode';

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

  Future<ThemeMode> loadThemeMode() async =>
      ThemeMode.values.asNameMap()[await _preferences.getString(_themeKey)] ??
      ThemeMode.system;

  Future<void> saveThemeMode(ThemeMode mode) =>
      _preferences.setString(_themeKey, mode.name);
}
