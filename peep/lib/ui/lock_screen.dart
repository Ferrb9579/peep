import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/app_lock.dart';
import 'interaction_feedback.dart';
import 'peep_theme.dart';

class _PinField extends StatelessWidget {
  const _PinField({
    required this.controller,
    required this.label,
    required this.onDone,
    this.problem,
    this.autofocus = false,
  });

  final TextEditingController controller;
  final String label;
  final String? problem;
  final bool autofocus;
  final VoidCallback onDone;

  @override
  Widget build(BuildContext context) => TextField(
    controller: controller,
    autofocus: autofocus,
    obscureText: true,
    keyboardType: TextInputType.number,
    inputFormatters: [
      FilteringTextInputFormatter.digitsOnly,
      LengthLimitingTextInputFormatter(12),
    ],
    onSubmitted: (_) => onDone(),
    decoration: InputDecoration(
      labelText: label,
      errorText: problem,
      errorMaxLines: 3,
    ),
  );
}

/// Covers the whole app until the PIN was entered.
class LockScreen extends StatefulWidget {
  const LockScreen({super.key, required this.lock, required this.onSignOut});

  final AppLock lock;

  /// For someone who forgot the PIN.
  final Future<void> Function() onSignOut;

  @override
  State<LockScreen> createState() => _LockScreenState();
}

class _LockScreenState extends State<LockScreen> {
  final _pin = TextEditingController();
  bool _busy = false;
  bool _forgotten = false;
  String? _problem;

  @override
  void dispose() {
    _pin.dispose();
    super.dispose();
  }

  Future<void> _unlock() async {
    if (_busy || _pin.text.isEmpty) return;
    setState(() => _busy = true);
    final problem = await widget.lock.unlock(_pin.text);
    if (!mounted) return;
    _pin.clear();
    setState(() {
      _busy = false;
      _problem = problem;
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 320),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Center(child: PeepMark(eyesClosed: true)),
                const SizedBox(height: 20),
                Text(
                  'Peep is locked',
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.headlineSmall,
                ),
                const SizedBox(height: 20),
                _PinField(
                  controller: _pin,
                  label: 'PIN',
                  problem: _problem,
                  autofocus: true,
                  onDone: _unlock,
                ),
                const SizedBox(height: 14),
                FilledButton(
                  onPressed: _busy ? null : _unlock,
                  child: const Text('Unlock'),
                ),
                const SizedBox(height: 6),
                if (!_forgotten)
                  TextButton(
                    onPressed: () => setState(() => _forgotten = true),
                    child: const Text('Forgot your PIN?'),
                  )
                else ...[
                  const SizedBox(height: 8),
                  const Text(
                    'Sign out and back in with your password to remove the '
                    'PIN.',
                    textAlign: TextAlign.center,
                  ),
                  TextButton(
                    onPressed: widget.onSignOut,
                    style: TextButton.styleFrom(
                      foregroundColor: context.peep.danger,
                    ),
                    child: const Text('Sign out'),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

/// Turns the lock on with a new PIN, or off with the current one.
Future<void> showAppLockDialog(BuildContext context, AppLock lock) =>
    showDialog<void>(
      context: context,
      builder: (_) => _AppLockDialog(lock: lock),
    );

class _AppLockDialog extends StatefulWidget {
  const _AppLockDialog({required this.lock});

  final AppLock lock;

  @override
  State<_AppLockDialog> createState() => _AppLockDialogState();
}

class _AppLockDialogState extends State<_AppLockDialog> {
  final _pin = TextEditingController();
  final _repeat = TextEditingController();
  late final bool _enabling = !widget.lock.enabled;
  bool _busy = false;
  String? _problem;

  @override
  void dispose() {
    _pin.dispose();
    _repeat.dispose();
    super.dispose();
  }

  Future<String?> _apply() async {
    if (!_enabling) return widget.lock.disable(_pin.text);
    if (!AppLock.validPin.hasMatch(_pin.text)) return 'Use 4 to 12 digits.';
    if (_pin.text != _repeat.text) return 'The two PINs are different.';
    try {
      await widget.lock.enable(_pin.text);
      return null;
    } catch (_) {
      return 'Could not save the PIN.';
    }
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() => _busy = true);
    final problem = await _apply();
    if (!mounted) return;
    if (problem == null) {
      showPeepFeedback(
        context,
        _enabling ? 'App lock is on' : 'App lock is off',
      );
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _busy = false;
      _problem = problem;
    });
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(_enabling ? 'Lock Peep with a PIN' : 'Turn off app lock'),
    scrollable: true,
    content: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_enabling) ...[
          const Text(
            'Peep asks for it when it starts and after a minute out of '
            'sight. This keeps others from looking at your chats, but does '
            'not replace your device’s own lock.',
          ),
          const SizedBox(height: 16),
        ],
        _PinField(
          controller: _pin,
          label: _enabling ? 'New PIN' : 'Current PIN',
          problem: _problem,
          autofocus: true,
          onDone: _enabling
              ? () => FocusScope.of(context).nextFocus()
              : _submit,
        ),
        if (_enabling) ...[
          const SizedBox(height: 12),
          _PinField(controller: _repeat, label: 'Repeat PIN', onDone: _submit),
        ],
      ],
    ),
    actions: [
      TextButton(
        onPressed: _busy ? null : () => Navigator.of(context).pop(),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: _busy ? null : _submit,
        child: Text(_enabling ? 'Turn on' : 'Turn off'),
      ),
    ],
  );
}
