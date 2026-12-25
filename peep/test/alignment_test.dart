// Measures the finished layout with the real font: an icon and the text beside
// it have to share one centre line, on phones as well as on desktops, where
// Flutter shrinks some controls but not others.
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../tool/ui_preview.dart';

typedef _Ink = ({String label, bool icon, Rect rect, Element element});

Future<void> _loadFont(String family, String path) async {
  final bytes = await File(path).readAsBytes();
  await (FontLoader(
    family,
  )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
}

/// Everything visible that has a vertical centre worth comparing.
List<_Ink> _ink(WidgetTester tester) {
  final found = <_Ink>[];
  void visit(Element element) {
    final widget = element.widget;
    if (widget is Opacity && widget.opacity == 0) return;
    if (widget is Offstage && widget.offstage) return;
    final box = element.renderObject;
    if (widget is Icon && box is RenderBox && box.hasSize) {
      found.add((
        label: 'icon ${widget.semanticLabel ?? widget.icon?.codePoint}',
        icon: true,
        rect: box.localToGlobal(Offset.zero) & box.size,
        element: element,
      ));
      return;
    }
    if (box is RenderParagraph && widget is RichText) {
      final text = widget.text.toPlainText();
      final style = widget.text.style;
      final line = (style?.fontSize ?? 14) * (style?.height ?? 1.3);
      if (text.trim().isNotEmpty && box.size.height < line * 1.6) {
        found.add((
          label: '"$text"',
          icon: false,
          rect: box.localToGlobal(Offset.zero) & box.size,
          element: element,
        ));
      }
      return;
    }
    if (box is RenderEditable && widget is! EditableText) {
      final rect = box.localToGlobal(Offset.zero) & box.size;
      if (rect.height < 40) {
        found.add((
          label: 'field "${box.text?.toPlainText()}"',
          icon: false,
          rect: rect,
          element: element,
        ));
      }
      return;
    }
    element.visitChildren(visit);
  }

  tester.binding.rootElement!.visitChildren(visit);
  return found;
}

/// Whether the nearest shared parent lays both out on one line. Anything that
/// stacks or wraps on the way there has a centre of its own.
bool _sideBySide(_Ink a, _Ink b) {
  bool stacks(Widget widget) =>
      widget is Flex &&
          widget.direction == Axis.vertical &&
          widget.children.length > 1 ||
      widget is Viewport ||
      widget is Wrap ||
      widget is Stack && widget.children.length > 1;
  List<Element> path(Element element) {
    final path = <Element>[];
    element.visitAncestorElements((ancestor) {
      path.add(ancestor);
      return true;
    });
    return path;
  }

  final above = path(a.element);
  final other = path(b.element);
  final shared = above.firstWhere(other.contains);
  final widget = shared.widget;
  final line =
      widget is Flex && widget.direction == Axis.horizontal ||
      '${widget.runtimeType}' == '_Decorator' ||
      '${widget.runtimeType}' == '_ListTile' &&
          (widget as dynamic).subtitle == null;
  return line &&
      !above.takeWhile((e) => e != shared).any((e) => stacks(e.widget)) &&
      !other.takeWhile((e) => e != shared).any((e) => stacks(e.widget));
}

List<String> _misaligned(WidgetTester tester) {
  final ink = _ink(tester);
  return [
    for (final icon in ink.where((item) => item.icon))
      for (final other in ink)
        if (!identical(icon, other) && _sideBySide(icon, other))
          if ((icon.rect.center.dy - other.rect.center.dy).abs() case final off
              when off > .6)
            '${off.toStringAsFixed(1)}px ${icon.label} ${icon.rect.center} '
                'vs ${other.label} ${other.rect.center}',
  ];
}

void main() {
  setUpAll(() async {
    await _loadFont('Figtree', 'assets/fonts/Figtree.ttf');
  });

  for (final platform in [TargetPlatform.linux, TargetPlatform.android]) {
    for (final size in const [Size(1280, 800), Size(390, 844)]) {
      for (final screen in [
        'home',
        'settings',
        'calls',
        'account',
        'chat',
        'call',
      ]) {
        testWidgets('$screen lines up on ${platform.name} at $size', (
          tester,
        ) async {
          debugDefaultTargetPlatformOverride = platform;
          tester.view
            ..physicalSize = size
            ..devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          final tab = switch (screen) {
            'settings' => 'Settings',
            'calls' => 'Calls',
            _ => null,
          };
          await tester.pumpWidget(
            PreviewApp(screen: tab == null ? screen : 'home'),
          );
          await tester.pump(const Duration(seconds: 1));
          if (tab != null) {
            await tester.tap(find.text(tab).last);
            await tester.pump(const Duration(seconds: 1));
          }
          final misaligned = _misaligned(tester);
          debugDefaultTargetPlatformOverride = null;
          expect(misaligned, isEmpty);
        });
      }
    }
  }
}
