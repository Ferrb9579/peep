import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peep/peer.dart';
import 'package:peep/ui/conversation_screen.dart';
import 'package:peep/ui/messenger_home.dart';
import 'package:peep/ui/peep_theme.dart';
import 'package:peep/ui/security_sheet.dart';

Widget _app(Widget child, {Brightness brightness = Brightness.light}) =>
    MaterialApp(
      theme: buildPeepTheme(brightness),
      home: Scaffold(body: child),
    );

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('delivery, typing and queue states show in $brightness', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      final input = TextEditingController();
      final scroll = ScrollController();
      addTearDown(input.dispose);
      addTearDown(scroll.dispose);
      await tester.pumpWidget(
        _app(
          ConversationPanel(
            messages: [
              for (final status in MessageStatus.values)
                ChatMessage(
                  id: status.name,
                  text: status.name,
                  isLocal: true,
                  sentAt: DateTime.now(),
                  status: status,
                ),
            ],
            scrollController: scroll,
            messageController: input,
            canType: true,
            canSend: false,
            canAttach: true,
            onSend: () {},
            onAttach: () {},
            typingUser: 'maya',
            queueNotice: 'Maya has no key yet',
            banner: KeyChangeBanner(contact: 'maya', onReview: () {}),
          ),
          brightness: brightness,
        ),
      );
      await tester.pump(const Duration(seconds: 1));
      for (final label in ['Waiting to send', 'Sent', 'Delivered', 'Read']) {
        expect(find.byTooltip(label), findsOneWidget);
      }
      expect(find.bySemanticsLabel('delivered'), findsOneWidget);
      expect(find.text('maya is typing…'), findsOneWidget);
      expect(find.text('Maya has no key yet'), findsOneWidget);
      expect(find.textContaining('security key for maya'), findsOneWidget);
      await expectLater(tester, meetsGuideline(textContrastGuideline));
      expect(tester.takeException(), isNull);
      semantics.dispose();
    });
  }

  testWidgets('a changed key is accepted before it can be verified', (
    tester,
  ) async {
    var accepted = 0;
    bool? verified;
    await tester.pumpWidget(
      _app(
        SecuritySheet(
          contact: 'maya',
          safetyNumber: List.filled(12, '01234').join(' '),
          loading: false,
          verified: true,
          changed: true,
          onVerified: (value) async => verified = value,
          onAccept: () async => accepted++,
        ),
      ),
    );
    expect(find.text('01234'), findsNWidgets(12));
    expect(find.text('The numbers match'), findsNothing);
    await tester.ensureVisible(find.text('Accept new key'));
    await tester.tap(find.text('Accept new key'));
    await tester.pumpAndSettle();
    expect(accepted, 1);
    await tester.ensureVisible(find.text('The numbers match'));
    await tester.tap(find.text('The numbers match'));
    await tester.pumpAndSettle();
    expect(verified, isTrue);
    expect(find.text('Verified contact'), findsOneWidget);
  });

  testWidgets('changing the password keeps errors visible', (tester) async {
    final attempts = <(String, String)>[];
    await tester.pumpWidget(
      _app(
        ChangePasswordDialog(
          onSubmit: (current, replacement) async {
            attempts.add((current, replacement));
            return 'Wrong password';
          },
        ),
      ),
    );
    await tester.enterText(find.byType(TextFormField).first, 'old password');
    await tester.enterText(find.byType(TextFormField).last, 'short');
    await tester.tap(find.text('Change'));
    await tester.pump();
    expect(attempts, isEmpty);
    await tester.enterText(find.byType(TextFormField).last, 'long enough');
    await tester.tap(find.text('Change'));
    await tester.pumpAndSettle();
    expect(attempts, [('old password', 'long enough')]);
    expect(find.text('Wrong password'), findsOneWidget);
  });
}
