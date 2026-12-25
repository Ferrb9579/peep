import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../account/account_devices.dart';
import '../account/backup.dart';
import '../account/codes.dart';
import '../models/device_models.dart';
import 'attachment_view.dart' show formatBytes;
import 'chat_sheets.dart';
import 'interaction_feedback.dart';
import 'peep_theme.dart';
import 'schedule_sheet.dart' show describeMoment;

/// A code to read out, type or write down, in rows of up to four groups.
class CodeBlock extends StatelessWidget {
  const CodeBlock({super.key, required this.code, required this.label});

  final String code;
  final String label;

  @override
  Widget build(BuildContext context) {
    final groups = SecretCode.format(code).split(' ');
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
      decoration: BoxDecoration(
        color: context.peep.well,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Semantics(
        label: '$label ${code.split('').join(' ')}',
        excludeSemantics: true,
        child: Column(
          children: [
            for (var row = 0; row < groups.length; row += 4)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 5),
                child: Row(
                  children: [
                    for (final group in groups.skip(row).take(4))
                      Expanded(
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            group,
                            style: TextStyle(
                              fontSize: groups.length > 4 ? 18 : 24,
                              fontWeight: FontWeight.w600,
                              letterSpacing: 1.5,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                                FontFeature.slashedZero(),
                              ],
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Shown after signing in on a device that does not have the account's keys.
class DeviceSetupScreen extends StatelessWidget {
  const DeviceSetupScreen({
    super.key,
    required this.devices,
    required this.onSignOut,
  });

  final AccountDevices devices;
  final VoidCallback onSignOut;

  Future<void> _startFresh(BuildContext context) async {
    if (!await confirmAction(
      context,
      title: 'Start with new keys?',
      message:
          'Earlier messages will not be on this device. Your other devices '
          'are signed out, and your contacts are told that your security key '
          'changed.',
      action: 'Start fresh',
    )) {
      return;
    }
    final problem = await devices.startFresh();
    if (problem != null && context.mounted) showPeepFeedback(context, problem);
  }

  void _restore(BuildContext context) => unawaited(
    showTextDialog(
      context,
      title: 'Restore from backup',
      label: 'Recovery key',
      helper: 'The 32 letters and digits you saved when you turned on backups.',
      action: 'Restore',
      onSubmit: devices.restore,
    ),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: devices,
    builder: (context, _) => Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const PeepMark(width: 104),
              Container(
                padding: const EdgeInsets.fromLTRB(20, 24, 20, 12),
                decoration: BoxDecoration(
                  color: context.peep.surface,
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: context.peep.ink, width: 2),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: _content(context),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );

  List<Widget> _content(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final muted = TextStyle(color: context.peep.muted);
    final problem = devices.problem;
    final linking = devices.linking;
    final checking = devices.setup == DeviceSetup.checking;
    final progress = devices.progress;
    return [
      Text(
        linking != null
            ? 'Enter this code'
            : checking
            ? 'Almost there'
            : 'Set up this device',
        style: text.headlineSmall,
      ),
      const SizedBox(height: 6),
      Text(
        linking != null
            ? 'On a device you already use, open Settings, then Devices, and '
                  'choose “Link a device”.'
            : checking
            ? 'Looking for your encryption keys.'
            : 'Peep’s server does not have the keys to your messages. Choose '
                  'where to get them.',
        style: muted,
      ),
      const SizedBox(height: 18),
      if (problem != null) ...[
        Semantics(
          liveRegion: true,
          child: Text(
            problem,
            style: TextStyle(
              color: context.peep.danger,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
        const SizedBox(height: 14),
      ],
      if (progress != null) ...[
        LinearProgressIndicator(value: progress == 0 ? null : progress),
        const SizedBox(height: 10),
        Text('Copying your messages…', textAlign: TextAlign.center),
        const SizedBox(height: 12),
      ] else if (linking != null) ...[
        CodeBlock(code: linking.code, label: 'Code'),
        const SizedBox(height: 14),
        Text(
          'Valid for ten minutes. Never tell it to anyone: whoever enters it '
          'would decide which keys this device uses.',
          style: text.bodySmall,
        ),
        const SizedBox(height: 14),
        TextButton(onPressed: devices.cancelLink, child: const Text('Cancel')),
      ] else if (checking) ...[
        if (problem == null)
          const Padding(
            padding: EdgeInsets.only(bottom: 12),
            child: Center(child: CircularProgressIndicator()),
          )
        else
          FilledButton(
            onPressed: () => unawaited(devices.check(setUpBefore: false)),
            child: const Text('Try again'),
          ),
        const SizedBox(height: 6),
        TextButton(onPressed: onSignOut, child: const Text('Sign out')),
      ] else ...[
        if (devices.others.isNotEmpty)
          _Choice(
            icon: Icons.devices_rounded,
            title: 'Use another device',
            subtitle: 'Brings your messages along.',
            onTap: () => unawaited(devices.linkThisDevice()),
          ),
        if (devices.backup case final backup?)
          _Choice(
            icon: Icons.settings_backup_restore_rounded,
            title: 'Restore from backup',
            subtitle: describeBackup(context, backup),
            onTap: () => _restore(context),
          ),
        _Choice(
          icon: Icons.restart_alt_rounded,
          title: 'Start fresh',
          subtitle: 'Without your earlier messages.',
          onTap: () => unawaited(_startFresh(context)),
        ),
        TextButton(onPressed: onSignOut, child: const Text('Sign out')),
      ],
    ];
  }
}

class _Choice extends StatelessWidget {
  const _Choice({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: Material(
      color: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: context.peep.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        leading: Icon(icon),
        title: Text(title),
        subtitle: Text(subtitle),
        trailing: const Icon(Icons.chevron_right_rounded),
        onTap: onTap,
      ),
    ),
  );
}

String describeBackup(BuildContext context, BackupInfo backup) =>
    '${describeMoment(context, backup.createdAt)} · ${formatBytes(backup.size)}';

/// The devices of the account, and how to add or sign out one.
Future<void> showDevices(BuildContext context, AccountDevices devices) =>
    showPeepSheet(context, (_) => _DevicesSheet(devices: devices));

class _DevicesSheet extends StatefulWidget {
  const _DevicesSheet({required this.devices});
  final AccountDevices devices;

  @override
  State<_DevicesSheet> createState() => _DevicesSheetState();
}

class _DevicesSheetState extends State<_DevicesSheet> {
  List<LinkedDevice>? _listed;
  String _current = '';
  String? _problem;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final (listed, current) = await widget.devices.list();
      if (!mounted) return;
      setState(() {
        _listed = [
          ...listed.where((device) => device.id == current),
          ...listed.where((device) => device.id != current),
        ];
        _current = current;
        _problem = null;
      });
    } catch (error) {
      if (mounted) setState(() => _problem = '$error');
    }
  }

  Future<void> _remove(LinkedDevice device) async {
    if (!await confirmAction(
      context,
      title: 'Sign out ${device.label}?',
      message:
          'It gets no more messages, but keeps those it has. If someone else '
          'has it, also change your password.',
      action: 'Sign out',
    )) {
      return;
    }
    try {
      await widget.devices.remove(device);
    } catch (error) {
      if (mounted) showPeepFeedback(context, '$error');
    }
    await _load();
  }

  Future<void> _link() async {
    await showTextDialog(
      context,
      title: 'Link a device',
      label: 'Code on the new device',
      helper:
          'Sign in on the other device first; it then shows a code. Only '
          'enter one you see on a device of your own.',
      action: 'Link',
      onSubmit: widget.devices.linkOther,
    );
    if (mounted) await _load();
  }

  static IconData _icon(LinkedDevice device) => switch (device.name) {
    final name when name.contains(' on ') => Icons.language_rounded,
    'Android' || 'iPhone or iPad' => Icons.smartphone_rounded,
    '' => Icons.devices_other_rounded,
    _ => Icons.laptop_rounded,
  };

  String _detail(LinkedDevice device) {
    if (device.id == _current) return 'This device';
    final used = device.lastUsedAt;
    final days = used == null ? 0 : DateTime.now().difference(used).inDays;
    if (days > 1) return 'Last used $days days ago';
    // Tells apart several of the same kind.
    final added = device.addedAt;
    return added == null
        ? 'Used lately'
        : 'Added: ${describeMoment(context, added)}';
  }

  @override
  Widget build(BuildContext context) {
    final listed = _listed;
    return SheetBody(
      title: 'Devices',
      note:
          'Messages arrive on all of these. Calls ring on the one where you '
          'last used the chat.',
      children: [
        if (_problem case final problem?)
          ListTile(
            title: Text(problem),
            trailing: TextButton(
              onPressed: () => unawaited(_load()),
              child: const Text('Try again'),
            ),
          )
        else if (listed == null)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Center(child: CircularProgressIndicator()),
          )
        else
          for (final device in listed)
            ListTile(
              leading: Icon(_icon(device)),
              title: Text(device.label, overflow: TextOverflow.ellipsis),
              subtitle: Text(_detail(device)),
              contentPadding: const EdgeInsets.only(left: 16, right: 4),
              trailing: device.id == _current
                  ? null
                  : TextButton(
                      onPressed: () => unawaited(_remove(device)),
                      child: const Text('Sign out'),
                    ),
            ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: FilledButton.icon(
            onPressed: () => unawaited(_link()),
            icon: const Icon(Icons.add_rounded),
            label: const Text('Link a device'),
          ),
        ),
      ],
    );
  }
}

/// An action below a code, in line with its left edge.
class _KeyRow extends StatelessWidget {
  const _KeyRow({
    required this.leading,
    required this.label,
    required this.onTap,
  });

  final Widget leading;
  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => InkWell(
    onTap: onTap,
    borderRadius: BorderRadius.circular(10),
    child: SizedBox(
      height: 48,
      child: Row(
        children: [
          SizedBox.square(dimension: 24, child: Center(child: leading)),
          const SizedBox(width: 12),
          Expanded(child: Text(label)),
        ],
      ),
    ),
  );
}

/// Turns the encrypted backup on or off.
Future<void> showBackupSheet(BuildContext context, AccountDevices devices) {
  unawaited(devices.refreshBackup().onError((_, _) {}));
  return showPeepSheet(context, (_) => _BackupSheet(devices: devices));
}

class _BackupSheet extends StatefulWidget {
  const _BackupSheet({required this.devices});
  final AccountDevices devices;

  @override
  State<_BackupSheet> createState() => _BackupSheetState();
}

class _BackupSheetState extends State<_BackupSheet> {
  /// Shown before backups are turned on, so that it can be saved first.
  RecoveryKey? _proposed;
  bool _saved = false;
  bool _showKey = false;
  String? _problem;

  Future<void> _run(Future<String?> Function() action) async {
    setState(() => _problem = null);
    final problem = await action();
    if (mounted) setState(() => _problem = problem);
  }

  Future<void> _enable(RecoveryKey key) => _run(() async {
    final problem = await widget.devices.enableBackup(key);
    if (problem == null && mounted) {
      setState(() => _proposed = null);
      showPeepFeedback(context, 'Backups are on.');
    }
    return problem;
  });

  Future<void> _disable() async {
    if (await confirmAction(
      context,
      title: 'Turn off backups?',
      message:
          'The backup is deleted from the server, and its recovery key stops '
          'working.',
      action: 'Turn off',
    )) {
      _showKey = false;
      await _run(widget.devices.disableBackup);
    }
  }

  Future<void> _copy(RecoveryKey key) async {
    await Clipboard.setData(ClipboardData(text: SecretCode.format(key.code)));
    if (mounted) showPeepFeedback(context, 'Recovery key copied');
  }

  List<Widget> _key(RecoveryKey key) => [
    CodeBlock(code: key.code, label: 'Recovery key'),
    const SizedBox(height: 8),
    _KeyRow(
      leading: const Icon(Icons.copy_rounded, size: 20),
      label: 'Copy key',
      onTap: () => unawaited(_copy(key)),
    ),
  ];

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.devices,
    builder: (context, _) {
      final key = widget.devices.recoveryKey;
      final proposed = _proposed;
      return SheetBody(
        title: 'Backup',
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (key != null)
                  ..._on(key)
                else if (proposed != null)
                  ..._confirm(proposed)
                else
                  ..._off(),
                if (_problem case final problem?)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Semantics(
                      liveRegion: true,
                      child: Text(
                        problem,
                        style: TextStyle(color: context.peep.danger),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      );
    },
  );

  Text _explain(String text) =>
      Text(text, style: TextStyle(color: context.peep.muted, height: 1.5));

  Widget _progress() => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: LinearProgressIndicator(value: widget.devices.progress),
  );

  List<Widget> _off() => [
    _explain(
      'Peep can store an encrypted copy of your messages and keys on the '
      'server once a day, in case you lose your devices. Only a recovery key '
      'that you keep can open it.',
    ),
    if (widget.devices.backup case final backup?) ...[
      const SizedBox(height: 12),
      _explain(
        'There already is a backup: ${describeBackup(context, backup)}. '
        'Turning on backups here replaces it and its recovery key.',
      ),
    ],
    const SizedBox(height: 18),
    FilledButton(
      onPressed: () => setState(() {
        _saved = false;
        _proposed = RecoveryKey.generate();
      }),
      child: const Text('Turn on backups'),
    ),
  ];

  List<Widget> _confirm(RecoveryKey key) {
    final busy = widget.devices.backingUp;
    return [
      _explain(
        'Save this recovery key in a password manager, or write it down. '
        'Without it nobody can open the backup, not even you.',
      ),
      const SizedBox(height: 14),
      ..._key(key),
      MergeSemantics(
        child: _KeyRow(
          leading: Checkbox(
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            visualDensity: VisualDensity.compact,
            value: _saved,
            onChanged: busy ? null : (saved) => setState(() => _saved = saved!),
          ),
          label: 'I have saved the recovery key',
          onTap: busy ? null : () => setState(() => _saved = !_saved),
        ),
      ),
      const SizedBox(height: 10),
      if (busy) _progress(),
      FilledButton(
        onPressed: _saved && !busy ? () => unawaited(_enable(key)) : null,
        child: Text(busy ? 'Backing up…' : 'Back up now'),
      ),
    ];
  }

  List<Widget> _on(RecoveryKey key) {
    final busy = widget.devices.backingUp;
    final backup = widget.devices.backup;
    return [
      Row(
        children: [
          Icon(Icons.cloud_done_outlined, color: context.peep.success),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              backup == null
                  ? 'Backups are on'
                  : 'Last backup: ${describeBackup(context, backup)}',
            ),
          ),
        ],
      ),
      const SizedBox(height: 10),
      _explain('Peep makes a new one every day you use it.'),
      const SizedBox(height: 16),
      if (busy) _progress(),
      FilledButton(
        onPressed: busy
            ? null
            : () => unawaited(_run(widget.devices.backUpNow)),
        child: Text(busy ? 'Backing up…' : 'Back up now'),
      ),
      const SizedBox(height: 8),
      if (_showKey) ...[
        const SizedBox(height: 6),
        ..._key(key),
      ] else
        TextButton(
          onPressed: () => setState(() => _showKey = true),
          child: const Text('Show recovery key'),
        ),
      TextButton(
        onPressed: busy ? null : () => unawaited(_disable()),
        style: TextButton.styleFrom(foregroundColor: context.peep.danger),
        child: const Text('Turn off backups'),
      ),
    ];
  }
}
