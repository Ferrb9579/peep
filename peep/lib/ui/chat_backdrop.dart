import 'package:flutter/material.dart';

import '../models/appearance.dart';
import 'peep_theme.dart';

/// Draws the chosen chat background behind [child].
class ChatBackdrop extends StatelessWidget {
  const ChatBackdrop({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final backdrop = context.peep.backdrop;
    if (backdrop == Backdrop.plain) return child;
    return Stack(
      children: [
        Positioned.fill(
          child: RepaintBoundary(
            child: CustomPaint(
              painter: _BackdropPainter(
                backdrop,
                backdrop == Backdrop.dots
                    ? context.peep.border
                    : context.peep.border.withValues(alpha: .5),
                context.peep.surface,
              ),
            ),
          ),
        ),
        child,
      ],
    );
  }
}

class _BackdropPainter extends CustomPainter {
  const _BackdropPainter(this.backdrop, this.ink, this.paper);

  final Backdrop backdrop;
  final Color ink;
  final Color paper;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.clipRect(Offset.zero & size);
    final paint = Paint()..color = ink;
    final step = backdrop == Backdrop.dots ? 24.0 : 88.0;
    var row = 0;
    for (var y = step / 2; y < size.height + step; y += step, row++) {
      final shift = row.isOdd ? step / 2 : 0.0;
      for (var x = step / 2 - shift; x < size.width + step; x += step) {
        if (backdrop == Backdrop.dots) {
          canvas.drawCircle(Offset(x, y), 1.4, paint);
        } else {
          _drawPeep(canvas, Offset(x, y), paint);
        }
      }
    }
  }

  void _drawPeep(Canvas canvas, Offset base, Paint paint) {
    canvas.drawArc(
      Rect.fromCircle(center: base, radius: 13),
      3.14159,
      3.14159,
      true,
      paint,
    );
    final eye = Paint()..color = paper;
    for (final side in [-4.0, 4.0]) {
      canvas.drawOval(
        Rect.fromCenter(center: base + Offset(side, -5), width: 3, height: 5),
        eye,
      );
    }
  }

  @override
  bool shouldRepaint(_BackdropPainter old) =>
      old.backdrop != backdrop || old.ink != ink || old.paper != paper;
}
