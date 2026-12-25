import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peep/peer.dart';
import 'package:peep/ui/messenger_home.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late TextEditingController signalingController;
  late TextEditingController contactController;
  late TextEditingController groupNameController;
  late TextEditingController groupMembersController;

  setUp(() {
    signalingController = TextEditingController(text: 'ws://10.0.2.2:8787/ws');
    contactController = TextEditingController();
    groupNameController = TextEditingController();
    groupMembersController = TextEditingController();
  });

  tearDown(() {
    signalingController.dispose();
    contactController.dispose();
    groupNameController.dispose();
    groupMembersController.dispose();
  });

  Widget buildHome({
    List<ChatListEntry> entries = const [],
    List<GroupSummary> groups = const [],
    Future<String?> Function()? onCreateGroup,
    VoidCallback? onConnect,
    Widget? detail,
    String? selectedKey,
  }) => MaterialApp(
    theme: ThemeData(
      useMaterial3: true,
      colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xff4f46e5)),
    ),
    home: Scaffold(
      body: MessengerHome(
        signalingController: signalingController,
        contactController: contactController,
        groupNameController: groupNameController,
        groupMembersController: groupMembersController,
        session: const AuthSession(
          token: 'test-token',
          username: 'audit_direct',
          email: 'audit-direct@example.com',
        ),
        chatEntries: entries,
        groups: groups,
        callHistory: const [],
        connecting: false,
        groupsBusy: false,
        onConnect: onConnect ?? () {},
        detail: detail,
        selectedKey: selectedKey,
        onOpenChatEntry: (_) {},
        onCreateGroup: onCreateGroup ?? () async => null,
        onOpenGroup: (_) {},
        onRefreshGroups: () async {},
        onSignOut: () {},
        logs: const [],
        onMediaSettings: () {},
      ),
    ),
  );

  testWidgets('search, unread filter, and navigation remain functional', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      buildHome(
        entries: [
          ChatListEntry(
            contactUsername: 'Maya',
            lastText: 'Can you send over the report?',
            updatedAt: DateTime(2026, 7, 30, 12, 6),
            unreadCount: 2,
          ),
          ChatListEntry(
            contactUsername: 'Sam',
            lastText: 'Sounds good, let’s do it.',
            updatedAt: DateTime(2026, 7, 30, 9, 18),
            unreadCount: 0,
          ),
        ],
        groups: const [
          GroupSummary(
            id: 'project-atlas',
            name: 'Project Atlas',
            members: ['Maya', 'Sam'],
          ),
        ],
      ),
    );

    expect(find.text('Search or enter a username'), findsOneWidget);
    expect(find.text('Maya'), findsOneWidget);
    expect(find.text('Sam'), findsOneWidget);
    expect(find.text('Project Atlas'), findsOneWidget);

    await tester.tap(find.text('Unread'));
    await tester.pumpAndSettle();
    expect(find.text('Maya'), findsOneWidget);
    expect(find.text('Sam'), findsNothing);
    expect(find.text('Project Atlas'), findsNothing);

    await tester.tap(find.text('All'));
    await tester.enterText(find.byType(TextField).first, 'sounds good');
    await tester.pumpAndSettle();
    expect(find.text('Maya'), findsNothing);
    expect(find.text('Sam'), findsOneWidget);

    await tester.tap(find.byTooltip('Clear search'));
    await tester.pumpAndSettle();
    expect(find.text('Maya'), findsOneWidget);
    expect(find.text('Project Atlas'), findsOneWidget);

    await tester.tap(find.text('Calls').last);
    await tester.pumpAndSettle();
    expect(find.text('No calls yet'), findsOneWidget);

    await tester.tap(find.text('Settings').last);
    await tester.pumpAndSettle();
    expect(find.text('@audit_direct'), findsOneWidget);
    expect(find.text('audit-direct@example.com'), findsOneWidget);
    await tester.tap(find.text('How Peep protects you'));
    await tester.pumpAndSettle();
    expect(find.textContaining('end-to-end encrypted'), findsOneWidget);
  });

  testWidgets('empty inbox CTA opens the real new-message flow', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(buildHome());

    expect(find.text('No messages yet'), findsOneWidget);
    await tester.tap(find.text('Start a conversation'));
    await tester.pumpAndSettle();

    expect(find.text('New message'), findsOneWidget);
    expect(find.text('Username'), findsOneWidget);
    expect(find.text('Next'), findsOneWidget);

    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();
    expect(
      find.text('Enter a valid username (3–32 characters).'),
      findsOneWidget,
    );
    await tester.enterText(find.byType(TextFormField), 'audit_direct');
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();
    expect(find.text('Choose someone other than yourself.'), findsOneWidget);
    await tester.enterText(find.byType(TextFormField), 'maya');
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();
    expect(find.text('New message'), findsNothing);
    expect(contactController.text, 'maya');
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'group creation keeps backend errors visible and awaits success',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      var attempts = 0;
      await tester.pumpWidget(
        buildHome(
          onCreateGroup: () async {
            attempts++;
            return attempts == 1
                ? 'Member username does not exist: nobody'
                : null;
          },
        ),
      );

      await tester.tap(find.byTooltip('New conversation'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('New group'));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.widgetWithText(TextField, 'Group name'),
        'Backend Team',
      );
      await tester.enterText(
        find.widgetWithText(TextField, 'Member usernames'),
        'nobody',
      );
      await tester.tap(find.text('Create'));
      await tester.pumpAndSettle();

      expect(
        find.text('Member username does not exist: nobody'),
        findsOneWidget,
      );
      expect(find.text('New group'), findsOneWidget);

      await tester.tap(find.text('Create'));
      await tester.pumpAndSettle();
      expect(attempts, 2);
      expect(find.text('New group'), findsNothing);
    },
  );
  testWidgets(
    'keyboard search works before clicking a field and Escape clears it',
    (tester) async {
      await tester.pumpWidget(buildHome());
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      final search = tester.widget<TextField>(
        find.widgetWithText(TextField, 'Search or enter a username'),
      );
      expect(search.focusNode!.hasFocus, true);
      await tester.enterText(find.byType(TextField), 'nothing');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(search.controller!.text, isEmpty);
    },
  );

  testWidgets(
    'empty filtered results can reset both search and unread filters',
    (tester) async {
      await tester.pumpWidget(
        buildHome(
          entries: [
            ChatListEntry(
              contactUsername: 'Maya',
              lastText: 'Hello',
              updatedAt: DateTime(2026),
              unreadCount: 0,
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Unread'));
      await tester.enterText(find.byType(TextField), 'no such chat');
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Reset filters'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Reset filters'));
      await tester.pumpAndSettle();
      expect(find.text('Maya'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty,
      );
      expect(tester.takeException(), null);
    },
  );

  testWidgets('a chat sits beside the list when wide and covers it when not', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Widget home({Widget? detail}) => buildHome(
      detail: detail,
      selectedKey: detail == null ? null : 'Maya',
      entries: [
        for (final name in ['Maya', 'Sam'])
          ChatListEntry(
            contactUsername: name,
            lastText: 'Hello',
            updatedAt: DateTime(2026),
            unreadCount: 0,
          ),
      ],
    );

    tester.view.physicalSize = const Size(1200, 800);
    await tester.pumpWidget(home());
    await tester.pumpAndSettle();
    expect(find.text('No chat open'), findsOneWidget);

    await tester.pumpWidget(home(detail: const Text('Open chat')));
    await tester.pumpAndSettle();
    expect(find.text('No chat open'), findsNothing);
    expect(find.text('Sam'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Open chat')).dx,
      greaterThan(tester.getTopRight(find.text('Sam')).dx),
    );
    // Other tabs stay reachable without closing the chat.
    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();
    expect(find.text('@audit_direct'), findsOneWidget);
    expect(find.text('Open chat'), findsOneWidget);

    tester.view.physicalSize = const Size(390, 844);
    await tester.pumpAndSettle();
    expect(find.text('Open chat'), findsOneWidget);
    expect(find.text('Sam'), findsNothing);
    expect(find.byType(NavigationBar), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the search starts chats with new usernames and filters groups', (
    tester,
  ) async {
    var connects = 0;
    await tester.pumpWidget(
      buildHome(
        onConnect: () => connects++,
        entries: [
          ChatListEntry(
            contactUsername: 'maya',
            lastText: 'Hello',
            updatedAt: DateTime(2026),
            unreadCount: 0,
          ),
        ],
        groups: const [
          GroupSummary(id: 'atlas', name: 'Project Atlas', members: ['maya']),
        ],
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, 'Groups'));
    await tester.pumpAndSettle();
    expect(find.text('maya'), findsNothing);
    expect(find.text('Project Atlas'), findsOneWidget);

    for (final known in ['maya', 'audit_direct', 'no spaces']) {
      await tester.enterText(find.byType(TextField), known);
      await tester.pumpAndSettle();
      expect(find.textContaining('Message @'), findsNothing);
    }
    await tester.enterText(find.byType(TextField), '@Ellie');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Message @ellie'));
    await tester.pumpAndSettle();
    expect(connects, 1);
    expect(contactController.text, 'ellie');
  });
}
