import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'interaction_feedback.dart';
import 'peep_theme.dart';

/// Shows a contact's safety number and lets the user record a comparison.
Future<void> showSecuritySheet(
  BuildContext context, {
  required String contact,
  required Future<String?> safetyNumber,
  required bool verified,
  required bool changed,
  required Future<void> Function(bool verified) onVerified,
  required Future<void> Function() onAccept,
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  constraints: const BoxConstraints(maxWidth: 560),
  builder: (context) => FutureBuilder<String?>(
    future: safetyNumber,
    builder: (context, snapshot) => SecuritySheet(
      contact: contact,
      safetyNumber: snapshot.data,
      loading: snapshot.connectionState != ConnectionState.done,
      verified: verified,
      changed: changed,
      onVerified: onVerified,
      onAccept: onAccept,
    ),
  ),
);

class SecuritySheet extends StatefulWidget {
  const SecuritySheet({
    super.key,
    required this.contact,
    required this.safetyNumber,
    required this.loading,
    required this.verified,
    required this.changed,
    required this.onVerified,
    required this.onAccept,
  });

  final String contact;
  final String? safetyNumber;
  final bool loading;
  final bool verified;

  /// Whether the contact's key differs from the one accepted earlier.
  final bool changed;
  final Future<void> Function(bool verified) onVerified;
  final Future<void> Function() onAccept;

  @override
  State<SecuritySheet> createState() => _SecuritySheetState();
}

class _SecuritySheetState extends State<SecuritySheet> {
  late bool _verified = widget.verified && !widget.changed;
  late bool _changed = widget.changed;
  bool _busy = false;

  Future<void> _run(Future<void> Function() action, VoidCallback done) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
      if (mounted) setState(done);
    } catch (_) {
      if (mounted) {
        showPeepFeedback(context, 'Could not save that. Please try again.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.peep;
    final number = widget.safetyNumber;
    final digits = number?.split(' ') ?? const [];
    final (icon, accent, title) = _changed
        ? (Icons.gpp_maybe_outlined, colors.warning, 'Security key changed')
        : _verified
        ? (Icons.verified_user_outlined, colors.success, 'Verified contact')
        : (Icons.shield_outlined, colors.ink, 'Encryption details');
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(icon, color: accent, size: 28),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    title,
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              _changed
                  ? '${widget.contact} has a different key than before. That '
                        'happens when someone reinstalls Peep or signs in on '
                        'another device, but it could also mean someone is '
                        'intercepting your messages. Messages are paused until '
                        'you accept the new key.'
                  : 'Messages with ${widget.contact} are protected by X25519 '
                        'and ML-KEM-768 together, so recordings made today '
                        'stay private even from future quantum computers.',
              style: TextStyle(color: colors.muted, height: 1.5),
            ),
            const SizedBox(height: 20),
            if (widget.loading)
              const Center(child: CircularProgressIndicator())
            else if (number == null)
              Text(
                '${widget.contact} has not opened this version of Peep yet, '
                'so there is no key to compare.',
              )
            else ...[
              Text(
                'Safety number',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.all(18),
                decoration: BoxDecoration(
                  color: colors.well,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Semantics(
                  label: 'Safety number $number',
                  excludeSemantics: true,
                  child: Column(
                    children: [
                      // Three rows of four are easy to read out and follow.
                      for (var row = 0; row < digits.length; row += 4)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 5),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                            children: [
                              for (final group in digits.skip(row).take(4))
                                Text(
                                  group,
                                  style: const TextStyle(
                                    fontSize: 18,
                                    fontWeight: FontWeight.w600,
                                    letterSpacing: 1,
                                    fontFeatures: [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Text(
                'Compare it with ${widget.contact} in person or on a call. If '
                'both screens show the same digits, nobody is in between.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: number));
                    if (context.mounted) {
                      showPeepFeedback(context, 'Safety number copied');
                    }
                  },
                  icon: const Icon(Icons.copy_rounded, size: 18),
                  label: const Text('Copy number'),
                ),
              ),
              const SizedBox(height: 8),
              if (_changed)
                FilledButton(
                  onPressed: _busy
                      ? null
                      : () => _run(widget.onAccept, () => _changed = false),
                  child: const Text('Accept new key'),
                )
              else if (_verified)
                OutlinedButton(
                  onPressed: _busy
                      ? null
                      : () => _run(
                          () => widget.onVerified(false),
                          () => _verified = false,
                        ),
                  child: const Text('Remove verification'),
                )
              else
                FilledButton(
                  onPressed: _busy
                      ? null
                      : () => _run(
                          () => widget.onVerified(true),
                          () => _verified = true,
                        ),
                  child: const Text('The numbers match'),
                ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Explains, inside the conversation, why messages are paused.
class KeyChangeBanner extends StatelessWidget {
  const KeyChangeBanner({
    super.key,
    required this.contact,
    required this.onReview,
  });

  final String contact;
  final VoidCallback onReview;

  @override
  Widget build(BuildContext context) => _Banner(
    icon: Icons.gpp_maybe_outlined,
    text: 'The security key for $contact changed. Messages are paused.',
    action: 'Review',
    onAction: onReview,
  );
}

class BlockedBanner extends StatelessWidget {
  const BlockedBanner({
    super.key,
    required this.contact,
    required this.onUnblock,
  });

  final String contact;
  final VoidCallback onUnblock;

  @override
  Widget build(BuildContext context) => _Banner(
    icon: Icons.block_rounded,
    text: 'You blocked $contact.',
    action: 'Unblock',
    onAction: onUnblock,
  );
}

class _Banner extends StatelessWidget {
  const _Banner({
    required this.icon,
    required this.text,
    required this.action,
    required this.onAction,
  });

  final IconData icon;
  final String text;
  final String action;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    final colors = context.peep;
    return Semantics(
      liveRegion: true,
      child: Container(
        margin: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
        decoration: BoxDecoration(
          color: colors.warning.withValues(alpha: .12),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          children: [
            Icon(icon, color: colors.warning, size: 22),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                text,
                style: const TextStyle(fontSize: 13, height: 1.4),
              ),
            ),
            TextButton(
              onPressed: onAction,
              style: TextButton.styleFrom(foregroundColor: colors.ink),
              child: Text(action),
            ),
          ],
        ),
      ),
    );
  }
}
