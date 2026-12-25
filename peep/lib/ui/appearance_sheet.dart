import 'package:flutter/material.dart';

import '../models/appearance.dart';
import 'chat_backdrop.dart';
import 'peep_theme.dart';

Future<void> showAppearanceSheet(
  BuildContext context, {
  required Appearance appearance,
  required ValueChanged<Appearance> onChanged,
}) => showModalBottomSheet<void>(
  context: context,
  useSafeArea: true,
  isScrollControlled: true,
  constraints: const BoxConstraints(maxWidth: 520),
  builder: (_) => AppearanceSheet(appearance: appearance, onChanged: onChanged),
);

/// Every choice applies at once, so the whole app is its own preview.
class AppearanceSheet extends StatefulWidget {
  const AppearanceSheet({
    super.key,
    required this.appearance,
    required this.onChanged,
  });

  final Appearance appearance;
  final ValueChanged<Appearance> onChanged;

  @override
  State<AppearanceSheet> createState() => _AppearanceSheetState();
}

class _AppearanceSheetState extends State<AppearanceSheet> {
  late Appearance _chosen = widget.appearance;

  void _choose(Appearance appearance) {
    setState(() => _chosen = appearance);
    widget.onChanged(appearance);
  }

  Widget _heading(String label) => Padding(
    padding: const EdgeInsets.only(top: 20, bottom: 10),
    child: Text(label, style: Theme.of(context).textTheme.titleMedium),
  );

  Widget _choices<T>(
    Iterable<T> values,
    T selected,
    String Function(T) label,
    ValueChanged<T> onSelected,
  ) => Wrap(
    spacing: 8,
    runSpacing: 8,
    children: [
      for (final value in values)
        ChoiceChip(
          label: Text(label(value)),
          selected: value == selected,
          onSelected: (_) => onSelected(value),
        ),
    ],
  );

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    padding: const EdgeInsets.fromLTRB(24, 0, 24, 28),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('Appearance', style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 14),
        const _Preview(),
        _heading('Theme'),
        _choices(
          ThemeMode.values,
          _chosen.themeMode,
          (mode) => switch (mode) {
            ThemeMode.system => 'Auto',
            ThemeMode.light => 'Light',
            ThemeMode.dark => 'Dark',
          },
          (mode) => _choose(_chosen.copyWith(themeMode: mode)),
        ),
        _heading('Color'),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final accent in Accent.values)
              Tooltip(
                message: accent.label,
                child: Semantics(
                  button: true,
                  selected: accent == _chosen.accent,
                  label: accent.label,
                  excludeSemantics: true,
                  onTap: () => _choose(_chosen.copyWith(accent: accent)),
                  child: InkWell(
                    customBorder: const CircleBorder(),
                    onTap: () => _choose(_chosen.copyWith(accent: accent)),
                    child: Container(
                      width: 44,
                      height: 44,
                      padding: const EdgeInsets.all(4),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(
                          width: 2,
                          color: accent == _chosen.accent
                              ? context.peep.ink
                              : Colors.transparent,
                        ),
                      ),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: accent.color,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
        _heading('Message text'),
        _choices(
          MessageSize.values,
          _chosen.messageSize,
          (size) => size.label,
          (size) => _choose(_chosen.copyWith(messageSize: size)),
        ),
        _heading('Chat background'),
        _choices(
          Backdrop.values,
          _chosen.backdrop,
          (backdrop) => backdrop.label,
          (backdrop) => _choose(_chosen.copyWith(backdrop: backdrop)),
        ),
      ],
    ),
  );
}

class _Preview extends StatelessWidget {
  const _Preview();

  Widget _bubble(BuildContext context, String text, {required bool local}) =>
      Align(
        alignment: local ? Alignment.centerRight : Alignment.centerLeft,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          decoration: BoxDecoration(
            color: local ? context.peep.bubble : context.peep.well,
            borderRadius: BorderRadius.circular(18),
          ),
          child: Text(
            text,
            style: TextStyle(
              fontSize: context.peep.messageSize,
              height: 1.4,
              color: local ? context.peep.onBubble : context.peep.ink,
            ),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: context.peep.surface,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: context.peep.border),
        ),
        child: ChatBackdrop(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                _bubble(context, 'How does this look?', local: false),
                const SizedBox(height: 8),
                _bubble(context, 'Just right.', local: true),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
