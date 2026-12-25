import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peep/app/app_lock.dart';
import 'package:peep/app/app_preferences.dart';
import 'package:peep/crypto/key_vault.dart';
import 'package:peep/models/call_session.dart';
import 'package:peep/models/chat_preferences.dart';
import 'package:peep/peer.dart';
import 'package:peep/storage/encrypted_store.dart';
import 'package:peep/storage/message_history.dart';
import 'package:peep/ui/conversation_screen.dart';
import 'package:peep/ui/lock_screen.dart';
import 'package:peep/ui/message_bubble.dart';
import 'package:peep/ui/message_text.dart';
import 'package:peep/ui/messenger_home.dart';
import 'package:peep/ui/peep_theme.dart';

ChatMessage _message(
  String text, {
  String? id,
  bool local = false,
  DateTime? sentAt,
  DateTime? expiresAt,
  bool starred = false,
  Quote? replyTo,
  AttachmentData? attachment,
  MessageStatus status = MessageStatus.sent,
}) => ChatMessage(
  id: id ?? text,
  text: text,
  isLocal: local,
  sentAt: sentAt ?? DateTime.now(),
  expiresAt: expiresAt,
  keepFor: expiresAt == null ? null : const Duration(hours: 1),
  starred: starred,
  replyTo: replyTo,
  attachment: attachment,
  status: status,
);

Widget _app(Widget child) => MaterialApp(
  theme: buildPeepTheme().copyWith(platform: TargetPlatform.android),
  home: Scaffold(body: child),
);

void main() {
  test('expired messages are gone, except those still being sent', () async {
    final store = MemorySecretStore();
    final history = MessageHistory(registerAttachment: (a) => a, store: store);
    final past = DateTime.now().subtract(const Duration(seconds: 1));
    await history.save('dm:alice:bob', [
      _message('old', expiresAt: past),
      _message(
        'stuck',
        local: true,
        expiresAt: past,
        status: MessageStatus.sending,
      ),
      _message('kept'),
    ]);
    expect((await history.load('dm:alice:bob')).map((m) => m.text), [
      'stuck',
      'kept',
    ]);
    expect(jsonEncode(await store.readAll()), contains('old'));
    await history.purgeExpired('alice');
    expect(jsonEncode(await store.readAll()), isNot(contains('old')));
  });

  test('searching covers every chat of this account only', () async {
    final history = MessageHistory(
      registerAttachment: (a) => a,
      store: MemorySecretStore(),
    );
    final day = DateTime(2026);
    await history.save('dm:alice:bob', [
      _message('Blue door', sentAt: day),
      _message('red', starred: true),
    ]);
    await history.save('group:g', [
      _message('blue sky', sentAt: day.add(const Duration(days: 1))),
    ]);
    await history.save('dm:carol:dave', [_message('blue secret')]);
    final found = await history.find(
      'alice',
      (m) => m.text.toLowerCase().contains('blue'),
    );
    expect(found.map((f) => f.message.text), ['blue sky', 'Blue door']);
    final starred = await history.find('alice', (m) => m.starred);
    expect(starred.single.message.text, 'red');
  });

  test('everything about a message survives a restart', () async {
    final history = MessageHistory(
      registerAttachment: (a) => a,
      store: MemorySecretStore(),
    );
    final until = DateTime.now().add(const Duration(hours: 1));
    await history.save('group:g', [
      ChatMessage(
        id: '1',
        text: 'hi',
        isLocal: true,
        sentAt: DateTime.now(),
        replyTo: const Quote(id: '0', author: 'bob', text: 'yo'),
        forwarded: true,
        starred: true,
        keepFor: const Duration(hours: 1),
        expiresAt: until,
      ),
      ChatMessage(
        text: 'You turned it off',
        isLocal: true,
        sentAt: DateTime.now(),
        notice: true,
      ),
    ]);
    final [message, notice] = await history.load('group:g');
    expect(message.replyTo!.text, 'yo');
    expect(message.forwarded && message.starred, isTrue);
    expect(message.keepFor, const Duration(hours: 1));
    expect(message.expiresAt, until);
    expect(notice.notice, isTrue);
    expect(message.withStar(false).replyTo, isNotNull);
  });

  test('chat choices and calls are remembered', () async {
    final preferences = AppPreferences(secrets: MemorySecretStore());
    const chosen = ChatPreferences(
      archived: {'bob'},
      timers: {'group:g': Duration(days: 7)},
    );
    await preferences.saveChatPreferences('alice', chosen);
    final loaded = await preferences.loadChatPreferences('alice');
    expect(loaded.archived, {'bob'});
    expect(loaded.timers, chosen.timers);
    await preferences.saveCalls('alice', [
      CallHistoryEntry(
        title: 'bob',
        subtitle: 'Ended',
        startedAt: DateTime(2026),
        outgoing: true,
      ),
    ]);
    expect((await preferences.loadCalls('alice')).single.title, 'bob');
    expect(await preferences.loadCalls('bob'), isEmpty);
  });

  test('a group key from an earlier version still works', () async {
    final store = MemorySecretStore();
    final key = Uint8List.fromList(List.filled(32, 7));
    await store.write('peep:group-key-v2:alice:g', base64Encode(key));
    final vault = KeyVault('alice', store: store);
    final ring = (await vault.groupKeys('g'))!;
    expect(ring.current, key);
    final next = Uint8List.fromList(List.filled(32, 8));
    await vault.saveGroupKeys('g', ring.replacedBy(next, epoch: 1));
    final reloaded = (await vault.groupKeys('g'))!;
    expect(reloaded.epoch, 1);
    expect(reloaded.keys, [next, key]);
  });

  test('app lock checks the PIN and slows down guessing', () async {
    final store = MemorySecretStore();
    final lock = AppLock(store: store, iterations: 10);
    await expectLater(lock.enable('12'), throwsStateError);
    await lock.enable('2468');
    expect(jsonEncode(await store.readAll()), isNot(contains('2468')));

    final restarted = AppLock(store: store, iterations: 10);
    await restarted.load();
    expect(restarted.locked, isTrue);
    for (var i = 0; i < 5; i++) {
      expect(await restarted.unlock('1111'), contains('not right'));
    }
    expect(await restarted.unlock('2468'), contains('Too many'));
    expect(restarted.locked, isTrue);

    final again = AppLock(store: store, iterations: 10);
    await again.load();
    expect(await again.unlock('2468'), isNull);
    expect(await again.disable('2468'), isNull);
    expect(again.enabled, isFalse);
  });

  group('message text', () {
    String shown(String text) => formatMessage(
      text,
      linkTo: (_) => TapGestureRecognizer(),
    ).map((span) => (span as TextSpan).text).join('|');

    test('formats marks around words only', () {
      expect(
        shown('a *big* _deal_ ~no~ `x*y*z`'),
        'a |big| |deal| |no| |x*y*z',
      );
      expect(shown('2*3*4 snake_case_name * no *'), hasLength(28));
      expect(shown('2*3*4 snake_case_name * no *'), isNot(contains('|')));
    });

    test('finds web links without the punctuation after them', () {
      expect(linksIn('See https://a.example/b_(c), and http://x.example.'), [
        Uri.parse('https://a.example/b_(c)'),
        Uri.parse('http://x.example'),
      ]);
      expect(linksIn('javascript:alert(1) file:///etc https://'), isEmpty);
    });
  });

  group('on screen', () {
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

    ConversationPanel panel(
      List<ChatMessage> messages, {
      MessageActions actions = const MessageActions(),
      RevealRequest? reveal,
      ChatMessage? replyTo,
      VoidCallback? onCancelReply,
      Duration? keepFor,
    }) => ConversationPanel(
      messages: messages,
      scrollController: scroll,
      messageController: input,
      canType: true,
      canSend: true,
      canAttach: true,
      onSend: () {},
      onAttach: () {},
      onVoice: (_) {},
      actions: actions,
      reveal: reveal,
      replyTo: replyTo,
      replyAuthor: 'bob',
      onCancelReply: onCancelReply,
      keepFor: keepFor,
    );

    testWidgets('the menu replies, forwards and stars', (tester) async {
      final log = <String>[];
      await tester.pumpWidget(
        _app(
          panel(
            [_message('Lunch?')],
            actions: MessageActions(
              onReply: (m) => log.add('reply ${m.id}'),
              onForward: (m) => log.add('forward ${m.id}'),
              onStar: (m) => log.add('star ${m.id}'),
            ),
          ),
        ),
      );
      for (final item in ['Reply', 'Forward', 'Star']) {
        await tester.longPress(find.text('Lunch?', findRichText: true));
        await tester.pumpAndSettle();
        await tester.tap(find.text(item));
        await tester.pumpAndSettle();
      }
      expect(log, ['reply Lunch?', 'forward Lunch?', 'star Lunch?']);
    });

    testWidgets('a reply shows what it answers and can be cancelled', (
      tester,
    ) async {
      var cancelled = false;
      await tester.pumpWidget(
        _app(
          panel(
            [_message('Lunch?')],
            replyTo: _message('Lunch?'),
            onCancelReply: () => cancelled = true,
            keepFor: const Duration(days: 1),
          ),
        ),
      );
      expect(find.byType(QuoteCard), findsOneWidget);
      expect(find.text('Disappears after 1 day'), findsOneWidget);
      await tester.tap(find.byTooltip('Cancel reply'));
      expect(cancelled, isTrue);
    });

    testWidgets('looking up a message scrolls to it from either end', (
      tester,
    ) async {
      final messages = [
        for (var i = 0; i < 200; i++)
          // Uneven heights make every estimate wrong.
          _message(
            'Message $i ${'words ' * (i % 17 * 6)}',
            id: '$i',
            sentAt: DateTime(2026, 1, 1).add(Duration(minutes: i)),
          ),
      ];
      await tester.pumpWidget(_app(panel(messages)));
      await tester.pumpAndSettle();
      for (final wanted in ['3', '190', '96', '0']) {
        await tester.pumpWidget(
          _app(panel(messages, reveal: RevealRequest(wanted))),
        );
        for (var i = 0; i < 40; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        final shown = find.byKey(ValueKey<String?>(wanted));
        expect(shown, findsOneWidget, reason: wanted);
        final rect = tester.getRect(shown);
        expect(rect.top, greaterThan(-1), reason: wanted);
        expect(rect.top, lessThan(500), reason: wanted);
        await tester.pump(const Duration(seconds: 3));
      }
    });

    testWidgets('a photo opens full screen and a file offers saving', (
      tester,
    ) async {
      final photo = AttachmentData.fromBytes(
        name: 'sea.png',
        mimeType: 'image/png',
        bytes: base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk'
          '+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
        ),
      );
      final file = AttachmentData.fromBytes(
        name: 'plans.svg',
        mimeType: 'image/svg+xml',
        bytes: Uint8List(2048),
      );
      await tester.pumpWidget(
        _app(
          panel([
            _message('sea.png', attachment: photo),
            _message('plans.svg', attachment: file),
          ]),
        ),
      );
      expect(find.text('2.0 KB'), findsOneWidget);
      expect(find.byTooltip('Save file'), findsOneWidget);
      await tester.tap(find.byType(Image));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Save photo'), findsOneWidget);
      await tester.tap(find.byTooltip('Close photo'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Save photo'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('archived chats return when something new arrives', (
      tester,
    ) async {
      Widget home(int unread, {Set<String> muted = const {}}) => _app(
        MessengerHome(
          signalingController: input,
          contactController: input,
          groupNameController: input,
          groupMembersController: input,
          session: const AuthSession(
            token: 't',
            username: 'alice',
            email: 'a@example.com',
          ),
          chatEntries: [
            ChatListEntry(
              contactUsername: 'bob',
              lastText: 'hey',
              updatedAt: DateTime.now(),
              unreadCount: unread,
            ),
          ],
          groups: const [],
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
          preferences: ChatPreferences(archived: const {'bob'}, muted: muted),
          onPreferences: (_) {},
        ),
      );
      await tester.pumpWidget(home(0));
      expect(find.text('bob'), findsNothing);
      await tester.tap(find.text('Archived'));
      await tester.pumpAndSettle();
      expect(find.text('bob'), findsOneWidget);
      await tester.tap(find.byTooltip('Back to chats'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(home(1));
      expect(find.text('bob'), findsOneWidget);
      await tester.pumpWidget(home(1, muted: const {'bob'}));
      expect(find.text('bob'), findsNothing);
    });

    testWidgets('the lock screen opens with the right PIN', (tester) async {
      final lock = AppLock(store: MemorySecretStore(), iterations: 10);
      await tester.runAsync(() => lock.enable('2468'));
      await tester.pumpWidget(
        _app(LockScreen(lock: lock, onSignOut: () async {})),
      );
      await tester.enterText(find.byType(TextField), '1111');
      await tester.runAsync(() async {
        await tester.tap(find.text('Unlock'));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();
      expect(find.text('That PIN is not right.'), findsOneWidget);
    });
  });
}
