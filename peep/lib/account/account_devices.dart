import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/device_models.dart';
import '../peer.dart' show browserName;
import '../services/peep_api.dart';
import 'archive.dart';
import 'backup.dart';
import 'codes.dart';
import 'device_link.dart';

enum DeviceSetup {
  /// Asking the server whether this device has the account's keys.
  checking,

  /// The user has to choose where the keys come from.
  needed,
  ready,
}

/// What the list of devices calls this one.
String get thisDeviceName {
  final system = switch (defaultTargetPlatform) {
    TargetPlatform.android => 'Android',
    TargetPlatform.iOS => 'iPhone or iPad',
    TargetPlatform.macOS => 'Mac',
    TargetPlatform.windows => 'Windows',
    TargetPlatform.linux => 'Linux',
    TargetPlatform.fuchsia => 'Fuchsia',
  };
  final browser = browserName;
  return browser == null ? system : '$browser on $system';
}

/// The signed-in account's devices and backup, seen from this device.
///
/// All devices share the account's identity key. After signing in on a new
/// one, the key has to come from another device or a backup; the server only
/// delivers messages to devices that have it.
class AccountDevices extends ChangeNotifier {
  AccountDevices({
    required this.api,
    required this.archive,
    required this.onLog,
    required this.onNotice,
    required this.currentGroups,
    required this.saveOpenChat,
  });

  final PeepApi api;
  final AccountArchive archive;
  final void Function(String message) onLog;
  final void Function(String message) onNotice;

  /// The ids of the groups the account is in.
  final Future<Set<String>> Function() currentGroups;
  final Future<void> Function() saveOpenChat;

  DeviceSetup setup = DeviceSetup.checking;

  /// Why [setup] is stuck, if it is.
  String? problem;

  /// Where the keys can come from while [setup] is needed.
  List<LinkedDevice> others = const [];
  BackupInfo? backup;

  /// Shown to the user while another device is asked for the keys.
  LinkRequest? linking;

  /// Of a transfer in either direction.
  double? progress;
  bool backingUp = false;

  /// Set while backups are on.
  RecoveryKey? recoveryKey;

  bool _published = false;
  bool _disposed = false;
  Future<void>? _publishing;
  Timer? _linkExpiry;
  DateTime? _backupChecked;

  String get _username => archive.vault.username;

  /// Finds out whether this device can be used. One that was [setUpBefore] is
  /// assumed to be, so that it also works without a connection.
  Future<void> check({required bool setUpBefore}) async {
    problem = null;
    final known = await archive.vault.storedIdentity() != null;
    if (setUpBefore && known) return _ready();
    setup = DeviceSetup.checking;
    _changed();
    try {
      await publish();
      if (known && setup == DeviceSetup.ready && await _hasOthers()) {
        onNotice(
          'What you received on other devices while signed out here is only '
          'on those.',
        );
      }
    } catch (error) {
      problem = '$error';
      _changed();
    }
  }

  Future<bool> _hasOthers() async => (await api.listDevices()).$1.length > 1;

  /// Makes sure that the server delivers to this device.
  Future<void> publish() async {
    if (_published || setup == DeviceSetup.needed) return;
    try {
      await (_publishing ??= _publish());
    } finally {
      _publishing = null;
    }
  }

  Future<void> _publish() async {
    final vault = archive.vault;
    final published = await api.fetchIdentity(_username);
    if (published != null && await vault.storedIdentity() == null) {
      return _needSetup();
    }
    final identity = (await vault.identity()).public;
    try {
      // A key from before the post-quantum protocol is of no use to anyone.
      await api.publishIdentity(identity, replace: published == null);
    } on ApiException catch (error) {
      if (!error.isConflict) rethrow;
      return _needSetup();
    }
    _published = true;
    await _ready();
  }

  Future<void> _needSetup() async {
    final (devices, current) = await api.listDevices();
    others = devices.where((device) => device.id != current).toList();
    backup = await api.backupStatus();
    setup = DeviceSetup.needed;
    _changed();
  }

  Future<void> _ready() async {
    final code = await archive.preferences.loadRecoveryKey(_username);
    recoveryKey = code == null || code.isEmpty ? null : RecoveryKey(code);
    setup = DeviceSetup.ready;
    problem = null;
    _changed();
  }

  // ------------------------------------------------------- setting this up

  /// Shows a code and waits for another device to answer it.
  Future<void> linkThisDevice() async {
    problem = null;
    _changed();
    LinkRequest? request;
    try {
      request = await LinkRequest.start(api, _username);
      if (_disposed) return;
      linking = request;
      _linkExpiry = Timer(DeviceLink.validFor, () {
        if (progress != null) return;
        cancelLink();
        problem = 'The code has expired.';
        _changed();
      });
      _changed();
      final contents = await request.receive(
        _username,
        onProgress: _showProgress,
      );
      if (contents == null || _disposed) return;
      await archive.import(contents, current: true);
      await api.publishIdentity((await archive.vault.identity()).public);
      _published = true;
      await api.finishLink().onError((_, _) {});
      await _ready();
    } catch (error) {
      if (request == null || identical(request, linking)) {
        problem = _describe(error);
      }
    } finally {
      if (identical(request, linking)) _endLink();
      _changed();
    }
  }

  void cancelLink() {
    linking?.cancel();
    _endLink();
    _changed();
  }

  void _endLink() {
    linking = null;
    progress = null;
    _linkExpiry?.cancel();
  }

  /// Returns a problem to show, or null once restored.
  Future<String?> restore(String input) async {
    final key = RecoveryKey.tryParse(input);
    final from = backup;
    if (key == null || from == null) {
      return 'A recovery key has ${SecretCode.recoveryLength} letters and '
          'digits.';
    }
    problem = null;
    progress = 0;
    _changed();
    try {
      final contents = await Backups.download(
        key,
        api: api,
        backup: from,
        onProgress: _showProgress,
      );
      await archive.import(contents, current: false);
      await archive.preferences.saveRecoveryKey(_username, key.code);
      // The backup may be older than a fresh start on another device.
      await api.publishIdentity(
        (await archive.vault.identity()).public,
        replace: true,
      );
      _published = true;
      await _ready();
      return null;
    } catch (error) {
      return _describe(error);
    } finally {
      progress = null;
      _changed();
    }
  }

  /// Replaces the account's keys, which signs out all other devices.
  Future<String?> startFresh() async {
    try {
      await archive.vault.replaceIdentity();
      await api.publishIdentity(
        (await archive.vault.identity()).public,
        replace: true,
      );
      _published = true;
      await _ready();
      return null;
    } catch (error) {
      return _describe(error);
    }
  }

  // --------------------------------------------------------- other devices

  /// All devices, and the id of this one.
  Future<(List<LinkedDevice>, String)> list() => api.listDevices();

  Future<void> remove(LinkedDevice device) => api.removeDevice(device.id);

  /// Hands the account to the device that shows [input]. Returns a problem to
  /// show, or null once done.
  Future<String?> linkOther(String input) async {
    final code = SecretCode.parse(input, SecretCode.linkLength);
    if (code == null) {
      return 'A code has ${SecretCode.linkLength} letters and digits.';
    }
    try {
      await saveOpenChat();
      final linked = await DeviceLink.answer(
        code,
        api: api,
        archive: archive,
        groups: await currentGroups(),
        onProgress: _showProgress,
      );
      if (linked == null) {
        return 'No device is showing this code. Check it for typing mistakes, '
            'or get a new one.';
      }
      onNotice('${linked.label} is linked.');
      return null;
    } catch (error) {
      return _describe(error);
    } finally {
      progress = null;
      _changed();
    }
  }

  // --------------------------------------------------------------- backups

  /// Uploads a first backup and keeps it up to date from then on. Returns a
  /// problem to show, or null once done.
  Future<String?> enableBackup(RecoveryKey key) async {
    final problem = await _backUp(key);
    if (problem != null) return problem;
    try {
      await archive.preferences.saveRecoveryKey(_username, key.code);
    } catch (error) {
      return _describe(error);
    }
    recoveryKey = key;
    _changed();
    return null;
  }

  Future<String?> backUpNow() async {
    final key = recoveryKey;
    return key == null ? 'Backups are off.' : _backUp(key);
  }

  Future<String?> _backUp(RecoveryKey key) async {
    if (backingUp) return 'A backup is already being made.';
    backingUp = true;
    _changed();
    try {
      await saveOpenChat();
      await Backups.upload(
        key,
        api: api,
        archive: archive,
        groups: await currentGroups(),
        onProgress: _showProgress,
      );
      backup = await api.backupStatus();
      return null;
    } catch (error) {
      return _describe(error);
    } finally {
      backingUp = false;
      progress = null;
      _changed();
    }
  }

  Future<String?> disableBackup() async {
    try {
      await api.deleteBackup();
      await _forgetKey();
      backup = null;
      _changed();
      return null;
    } catch (error) {
      return _describe(error);
    }
  }

  Future<void> _forgetKey() async {
    await archive.preferences.saveRecoveryKey(_username, null);
    recoveryKey = null;
  }

  /// Looks up the backup on the server, which another device may have
  /// replaced or deleted. This one then stops, as its key is of no use.
  Future<void> refreshBackup() async {
    backup = await api.backupStatus();
    if (recoveryKey != null && backup?.keyId != recoveryKey?.id) {
      await _forgetKey();
      onNotice('Backups were changed on another of your devices.');
    }
    _changed();
  }

  /// Replaces the backup if none of the devices did so lately.
  Future<void> backUpIfDue() async {
    final now = DateTime.now();
    final checked = _backupChecked;
    if (recoveryKey == null ||
        backingUp ||
        checked != null && now.difference(checked).inMinutes < 60) {
      return;
    }
    _backupChecked = now;
    try {
      await refreshBackup();
      final made = backup?.createdAt;
      final key = recoveryKey;
      if (key == null || made == null) return;
      if (now.difference(made) < Backups.interval) return;
      final problem = await _backUp(key);
      if (problem != null) onLog('Could not back up: $problem');
    } catch (error) {
      onLog('Could not check the backup: $error');
    }
  }

  // --------------------------------------------------------------------- ui

  void _showProgress(double value) {
    progress = value;
    _changed();
  }

  static String _describe(Object error) => switch (error) {
    StateError(:final message) => message,
    _ => '$error',
  };

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    linking?.cancel();
    _linkExpiry?.cancel();
    super.dispose();
  }
}
