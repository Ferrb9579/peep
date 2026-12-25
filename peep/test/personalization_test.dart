import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peep/models/appearance.dart';
import 'package:peep/models/chat_preferences.dart';
import 'package:peep/peer.dart';
import 'package:peep/ui/appearance_sheet.dart';
import 'package:peep/ui/conversation_screen.dart';
import 'package:peep/ui/message_bubble.dart';
import 'package:peep/ui/messenger_home.dart';
import 'package:peep/ui/peep_theme.dart';
import 'package:peep/ui/schedule_sheet.dart';

double _contrast(Color a, Color b) {
  final (x, y) = (a.computeLuminance() + .05, b.computeLuminance() + .05);
  return x > y ? x / y : y / x;
}

void main() {
  late TextEditingController input;
  late ScrollController scroll;
  setUp(() {
    input = TextEditingController();
    scroll = ScrollController();
  });
  tearDown(() {
    input.dispose();
    scroll.dispose();
  });

  final mine = ChatMessage(
    id: 'mine',
    text: 'My message',
    isLocal: true,
    sentAt: DateTime.now(),
    status: MessageStatus.read,
    reactions: const {'bob': '👍', 'alice': '👍'},
  );
  final theirs = ChatMessage(
    id: 'theirs',
    text: 'Their message',
    isLocal: false,
    sentAt: DateTime.now(),
  );

  Widget app(Widget child, {Appearance appearance = const Appearance()}) =>
      MaterialApp(
        theme: buildPeepTheme(
          Brightness.light,
          appearance,
        ).copyWith(platform: TargetPlatform.android),
        home: Scaffold(body: child),
      );

  Widget panel(
    List<String> log, {
    List<ChatMessage>? messages,
    int scheduled = 0,
  }) => ConversationPanel(
    messages: messages ?? [mine, theirs],
    username: 'alice',
    scrollController: scroll,
    messageController: input,
    canType: true,
    canSend: true,
    canAttach: true,
    onSend: () => log.add('send'),
    onAttach: () {},
    scheduledCount: scheduled,
    onSchedule: () => log.add('schedule'),
    onShowScheduled: () => log.add('show scheduled'),
    actions: MessageActions(
      onReact: (message, emoji) => log.add('react ${message.id} $emoji'),
      onEdit: (message, text) => log.add('edit ${message.id} $text'),
      onDelete: (message, {required forEveryone}) =>
          log.add('delete ${message.id} $forEveryone'),
    ),
  );

  test('text stays readable with every color in both themes', () {
    for (final brightness in Brightness.values) {
      for (final accent in Accent.values) {
        final look = PeepPalette.of(brightness, Appearance(accent: accent));
        final reason = '$brightness $accent';
        for (final (text, background) in [
          (PeepColors.ink, look.accent),
          (look.onBubble, look.bubble),
          (look.read, look.bubble),
          (look.ink, look.selected),
          (look.muted, look.selected),
          (look.muted, look.well),
        ]) {
          expect(
            _contrast(text, background),
            greaterThanOrEqualTo(4.5),
            reason: reason,
          );
        }
      }
    }
  });

  test('unknown saved looks fall back to defaults', () {
    const chosen = Appearance(
      themeMode: ThemeMode.dark,
      accent: Accent.sky,
      messageSize: MessageSize.huge,
      backdrop: Backdrop.peeps,
    );
    expect(Appearance.fromJson(chosen.toJson()).toJson(), chosen.toJson());
    expect(
      Appearance.fromJson({'accent': 'plaid', 'backdrop': 3}).toJson(),
      const Appearance().toJson(),
    );
  });

  test('suggested times are always ahead', () {
    for (var hour = 0; hour < 24 * 7; hour++) {
      final now = DateTime(2026, 3, 27).add(Duration(hours: hour));
      final suggestions = scheduleSuggestions(now);
      expect(suggestions.length, greaterThanOrEqualTo(2));
      for (final (_, moment) in suggestions) {
        expect(moment.isAfter(now), isTrue);
      }
    }
  });

  testWidgets('messages can be reacted to, edited and deleted', (tester) async {
    final log = <String>[];
    await tester.pumpWidget(app(panel(log)));
    await tester.pumpAndSettle();
    expect(find.text('👍 2'), findsOneWidget);
    expect(find.bySemanticsLabel('👍 from bob, You'), findsOneWidget);
    await tester.tap(find.text('👍 2'));

    Future<void> choose(String text, String action) async {
      await tester.longPress(find.text(text));
      await tester.pumpAndSettle();
      await tester.tap(
        action.startsWith('Re') ? find.byTooltip(action) : find.text(action),
      );
      await tester.pumpAndSettle();
    }

    await choose('Their message', 'React with ❤️');
    await choose('My message', 'Remove 👍');
    await choose('My message', 'Edit');
    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ),
      'Better',
    );
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    await choose('My message', 'Delete');
    await tester.tap(find.text('Delete for everyone'));
    await tester.pumpAndSettle();
    await choose('Their message', 'Delete');
    expect(find.text('Delete for everyone'), findsNothing);
    await tester.tap(find.text('Delete for me'));
    await tester.pumpAndSettle();
    expect(log, [
      'react mine 👍',
      'react theirs ❤️',
      'react mine 👍',
      'edit mine Better',
      'delete mine true',
      'delete theirs false',
    ]);

    await tester.longPress(find.text('Their message'));
    await tester.pumpAndSettle();
    expect(find.text('Edit'), findsNothing);
  });

  testWidgets('edited and deleted messages say so', (tester) async {
    await tester.pumpWidget(
      app(panel([], messages: [mine.withText('Fixed'), theirs.asDeleted()])),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Edited'), findsOneWidget);
    expect(find.text('Message deleted'), findsOneWidget);
    expect(find.text('Their message'), findsNothing);
    await tester.longPress(find.text('Message deleted'));
    await tester.pumpAndSettle();
    expect(find.text('Copy message'), findsNothing);
    expect(find.text('Delete'), findsOneWidget);
  });

  testWidgets('scheduling needs text and shows what is waiting', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final log = <String>[];
    await tester.pumpWidget(app(panel(log, scheduled: 2)));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Schedule message'), findsNothing);
    await tester.enterText(find.byType(TextField), 'Happy birthday!');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Schedule message'));
    await tester.tap(find.text('2 scheduled messages'));
    expect(log, ['schedule', 'show scheduled']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('waiting messages can be sent now or deleted', (tester) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final changes = ValueNotifier(0);
    addTearDown(changes.dispose);
    final waiting = [
      for (final text in ['First', 'Second'])
        ChatMessage(
          id: text,
          text: text,
          isLocal: true,
          sentAt: DateTime.now().add(const Duration(days: 3)),
          status: MessageStatus.sent,
          scheduled: true,
        ),
    ];
    final log = <String>[];
    DateTime? picked;
    await tester.pumpWidget(
      app(
        Builder(
          builder: (context) => Column(
            children: [
              TextButton(
                onPressed: () => showScheduledMessages(
                  context,
                  changes: changes,
                  messages: () => waiting,
                  onCancel: (message, {send = false}) async {
                    log.add('${message.text} $send');
                    waiting.remove(message);
                    changes.value++;
                  },
                ),
                child: const Text('list'),
              ),
              TextButton(
                onPressed: () async => picked = await pickScheduleTime(context),
                child: const Text('pick'),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.tap(find.text('list'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Send now').first);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Delete scheduled message'));
    await tester.pumpAndSettle();
    expect(log, ['First true', 'Second false']);
    expect(find.text('Nothing is waiting to be sent.'), findsOneWidget);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    await tester.tap(find.text('pick'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Tomorrow morning'));
    await tester.pumpAndSettle();
    expect(picked!.hour, 9);
    expect(tester.takeException(), isNull);
  });

  testWidgets('appearance choices apply at once', (tester) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var chosen = const Appearance();
    await tester.pumpWidget(
      app(
        AppearanceSheet(
          appearance: chosen,
          onChanged: (appearance) => chosen = appearance,
        ),
      ),
    );
    for (final choice in [
      find.text('Dark'),
      find.byTooltip('Sky'),
      find.text('Large'),
      find.text('Peeps'),
    ]) {
      await tester.ensureVisible(choice);
      await tester.tap(choice);
      await tester.pumpAndSettle();
    }
    expect(chosen.toJson(), {
      'themeMode': 'dark',
      'accent': 'sky',
      'messageSize': 'large',
      'backdrop': 'peeps',
    });
    await tester.pumpWidget(app(panel([]), appearance: chosen));
    await tester.pumpAndSettle();
    expect(
      tester.widget<Text>(find.text('Their message')).style!.fontSize,
      MessageSize.large.points,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('chats can be pinned and muted from the list', (tester) async {
    final fields = List.generate(4, (_) => TextEditingController());
    addTearDown(() {
      for (final field in fields) {
        field.dispose();
      }
    });
    var preferences = const ChatPreferences();
    Widget home() => app(
      StatefulBuilder(
        builder: (context, setState) => MessengerHome(
          signalingController: fields[0],
          contactController: fields[1],
          groupNameController: fields[2],
          groupMembersController: fields[3],
          session: const AuthSession(token: 't', username: 'me', email: 'e'),
          chatEntries: [
            for (final name in ['maya', 'sam'])
              ChatListEntry(
                contactUsername: name,
                lastText: 'Hello',
                updatedAt: DateTime(2026),
                unreadCount: 1,
              ),
          ],
          groups: const [
            GroupSummary(id: 'g', name: 'Trip', members: ['maya', 'me']),
          ],
          callHistory: const [],
          connecting: false,
          groupsBusy: false,
          onConnect: () {},
          onOpenChatEntry: (_) {},
          onCreateGroup: () async => null,
          onOpenGroup: (_) {},
          onRefreshGroups: () async {},
          onSignOut: () {},
          logs: const [],
          onMediaSettings: () {},
          preferences: preferences,
          onPreferences: (next) => setState(() => preferences = next),
        ),
      ),
    );
    await tester.pumpWidget(home());
    await tester.pumpAndSettle();
    expect(find.text('Pinned'), findsNothing);
    for (final (chat, action) in [
      ('Trip', 'Pin'),
      ('sam', 'Pin'),
      ('sam', 'Mute'),
    ]) {
      await tester.longPress(find.text(chat));
      await tester.pumpAndSettle();
      await tester.tap(find.text(action));
      await tester.pumpAndSettle();
    }
    expect(preferences.pinned, {'group:g', 'sam'});
    expect(preferences.muted, {'sam'});
    expect(find.text('Pinned'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('sam')).dy,
      lessThan(tester.getTopLeft(find.text('maya')).dy),
    );
    expect(find.byIcon(Icons.notifications_off_outlined), findsOneWidget);

    await tester.tap(find.text('Settings').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Read receipts'));
    await tester.pumpAndSettle();
    expect(preferences.readReceipts, isFalse);
  });
}
