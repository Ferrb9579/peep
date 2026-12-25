// Runs the messaging layer against the real engine, so that both halves of
// the protocol are tested together. Build it first: cargo build
@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:peep/crypto/key_vault.dart';
import 'package:peep/messaging/group_keys.dart';
import 'package:peep/messaging/inbox_watcher.dart';
import 'package:peep/messaging/messenger.dart';
import 'package:peep/models/peer_models.dart';
import 'package:peep/services/peep_api.dart';
import 'package:peep/storage/encrypted_store.dart';

final _binary = File('../peep-engine/target/debug/peep-engine');

/// Appears to come from its own address, like a separate household.
class _FromAddress extends http.BaseClient {
  _FromAddress(this.address);
  final String address;
  final _client = http.Client();
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _client.send(request..headers['X-Forwarded-For'] = address);
  @override
  void close() => _client.close();
}

class _NoTransport implements PeerTransport {
  final calls = <String>[];
  final signals = <Map<String, dynamic>>[];
  @override
  bool get channelOpen => false;
  @override
  void onCallControl(String kind) => calls.add(kind);
  @override
  Future<void> onContactLeft() async {}
  @override
  Future<void> onJoined({required bool contactPresent}) async {}
  @override
  Future<void> onSignal(Map<String, dynamic> signal) async =>
      signals.add(signal);
  @override
  Future<void> sendOnChannel(String data) async {}
}

/// One conversation open on one device.
class _Screen {
  final messages = <ChatMessage>[];
  final transport = _NoTransport();
  final notices = <String>[];
  final events = <(ChatEvent, String?)>[];
  var saves = 0;
  late final Messenger messenger;
  DirectMessenger get direct => messenger as DirectMessenger;

  late final callbacks = MessengerCallbacks(
    onMessage: messages.add,
    onMessageStatus: (ids, status) {
      for (var i = 0; i < messages.length; i++) {
        if (ids.contains(messages[i].id)) {
          messages[i] = messages[i].withStatus(status);
        }
      }
    },
    onEvent: (event, sender) => events.add((event, sender)),
    onWithdrawn: (id) => messages.removeWhere((m) => m.id == id),
    persist: () async => saves++,
    onNotice: notices.add,
    onLog: (_) {},
    onChanged: () {},
  );

  List<String> get texts => [for (final message in messages) message.text];
}

class _Device {
  _Device(this.api, this.name)
    : vault = KeyVault(name, store: MemorySecretStore());

  final PeepApi api;
  final String name;
  final KeyVault vault;

  Future<void> publish() async =>
      api.publishIdentity((await vault.identity()).public);

  /// The same account after its local data was lost.
  Future<_Device> reinstalled() async {
    final device = _Device(api, name);
    await device.publish();
    return device;
  }

  Future<_Screen> chatWith(
    _Device other, {
    List<ChatMessage> history = const [],
  }) async {
    final screen = _Screen()..messages.addAll(history);
    final messenger = DirectMessenger(
      api: api,
      vault: vault,
      callbacks: screen.callbacks,
      registerAttachment: (attachment) => attachment,
      history: history,
      contact: other.name,
      transport: screen.transport,
    );
    screen.messenger = messenger;
    await messenger.open();
    addTearDown(messenger.close);
    return screen;
  }

  Future<_Screen> openGroup(GroupSummary group) async {
    final screen = _Screen();
    final messenger = GroupMessenger(
      api: api,
      vault: vault,
      callbacks: screen.callbacks,
      registerAttachment: (attachment) => attachment,
      history: const [],
      groupId: group.id,
      keys: await GroupKeys(api: api, vault: vault).load(group),
      reloadKeys: () => GroupKeys(api: api, vault: vault).load(group),
      onConferenceRefresh: () {},
    )..open();
    screen.messenger = messenger;
    addTearDown(messenger.close);
    return screen;
  }
}

Future<void> _until(bool Function() condition, String what) async {
  final deadline = DateTime.now().add(const Duration(seconds: 8));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('Timed out: $what');
    await Future<void>.delayed(const Duration(milliseconds: 15));
  }
}

void main() {
  late Process engine;
  late Directory data;
  late Uri uri;
  var accounts = 0;

  setUpAll(() async {
    if (!_binary.existsSync()) return;
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    await socket.close();
    data = await Directory.systemTemp.createTemp('peep-engine-test');
    engine = await Process.start(
      _binary.path,
      const [],
      environment: {
        'PEEP_ENGINE_ADDR': '127.0.0.1:$port',
        'PEEP_MAILBOX_PATH': '${data.path}/peep.sqlite3',
        // Lets each account use its own rate limit.
        'PEEP_TRUST_PROXY': '1',
      },
    );
    unawaited(engine.stdout.drain<void>());
    unawaited(engine.stderr.drain<void>());
    uri = Uri.parse('ws://127.0.0.1:$port/ws');
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (true) {
      try {
        (await Socket.connect('127.0.0.1', port)).destroy();
        break;
      } on SocketException {
        if (DateTime.now().isAfter(deadline)) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

  tearDownAll(() async {
    if (!_binary.existsSync()) return;
    engine.kill();
    await engine.exitCode;
    await data.delete(recursive: true);
  });

  Future<_Device> join(String prefix) async {
    final name = '$prefix${accounts++}';
    final household = _FromAddress('10.0.0.$accounts');
    final session = await PeepApi(uri, client: household).register(
      email: '$name@example.com',
      username: name,
      password: 'correct horse',
    );
    household.close();
    final device = _Device(PeepApi(uri, token: session.token), name);
    await device.publish();
    return device;
  }

  group(
    'against the engine',
    () {
      test('a first message waits for an offline contact', () async {
        final alice = await join('alice');
        final bob = await join('bob');
        final a = await alice.chatWith(bob);
        a.messenger.sendText('hello');
        await _until(
          () => a.messages.single.status == MessageStatus.sent,
          'stored',
        );
        expect((await bob.api.listMailbox()).single.unreadCount, 1);

        final b = await bob.chatWith(alice);
        await _until(() => b.texts.contains('hello'), 'delivery');
        await _until(
          () => a.messages.single.status == MessageStatus.read,
          'receipt',
        );
        await _until(() => b.saves > 0, 'saved before acknowledging');
        await b.messenger.close();
        expect(await bob.api.listMailbox(), isEmpty);
        final reopened = await bob.chatWith(alice);
        await _until(() => reopened.messenger.socketOpen, 'reopen');
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(reopened.messages, isEmpty, reason: 'already acknowledged');
      });

      test('simultaneous first messages, typing and calls work', () async {
        final alice = await join('alice');
        final bob = await join('bob');
        final (a, b) = await (alice.chatWith(bob), bob.chatWith(alice)).wait;
        a.messenger.sendText('from a');
        b.messenger.sendText('from b');
        await _until(
          () => a.texts.contains('from b') && b.texts.contains('from a'),
          'both messages',
        );
        for (var i = 0; i < 3; i++) {
          a.messenger.sendText('a$i');
          b.messenger.sendText('b$i');
        }
        await _until(
          () => a.texts.length == 8 && b.texts.length == 8,
          'the rest',
        );
        expect(b.texts.where((t) => RegExp(r'^a\d').hasMatch(t)), [
          'a0',
          'a1',
          'a2',
        ]);
        a.messenger.notifyTyping();
        await _until(() => b.messenger.typingUser == alice.name, 'typing');
        await a.direct.sendCallControl('call-request');
        await a.direct.sendSignal({'type': 'offer', 'sdp': 'x'});
        await _until(() => b.transport.signals.isNotEmpty, 'signal');
        expect(b.transport.calls, ['call-request']);
      });

      test('messages pause for a changed key until it is accepted', () async {
        final alice = await join('alice');
        var bob = await join('bob');
        final before = await alice.chatWith(bob);
        before.messenger.sendText('old');
        await _until(
          () => before.messages.single.status == MessageStatus.sent,
          'stored',
        );
        await before.messenger.close();

        bob = await bob.reinstalled();
        final a = await alice.chatWith(bob);
        expect(a.direct.trust!.changed, isTrue);
        a.messenger.sendText('new');
        await _until(() => a.messenger.socketOpen, 'socket');
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(a.messages.single.status, MessageStatus.sending);

        final b = await bob.chatWith(alice);
        await _until(() => b.notices.isNotEmpty, 'undecryptable notice');
        b.messenger.sendText('its me');
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(a.texts, isNot(contains('its me')), reason: 'not trusted yet');

        expect(
          await a.direct.safetyNumberWithContact(),
          await b.direct.safetyNumberWithContact(),
        );
        await a.direct.acceptNewKey();
        await _until(() => b.texts.contains('new'), 'delivery after accepting');
        await _until(() => a.texts.contains('its me'), 'held message');
      });

      test('attachments arrive intact', () async {
        final alice = await join('alice');
        final bob = await join('bob');
        final a = await alice.chatWith(bob);
        final bytes = Uint8List.fromList([
          ...ascii.encode('OggS'),
          ...List.generate(200000, (i) => i * 7 % 251),
        ]);
        final attachment = AttachmentData(
          name: 'song.ogg',
          mimeType: 'audio/ogg',
          size: bytes.length,
          dataUrl: 'data:audio/ogg;base64,${base64Encode(bytes)}',
        );
        a.messenger.sendAttachment(attachment);
        await _until(
          () => a.messages.single.status == MessageStatus.sent,
          'upload',
        );
        expect((await bob.api.listMailbox()).single.unreadCount, 1);
        final b = await bob.chatWith(alice);
        await _until(() => b.messages.isNotEmpty, 'download');
        expect(b.messages.single.attachment!.dataUrl, attachment.dataUrl);
      });

      test('an unsent message goes out after a restart', () async {
        final alice = await join('alice');
        final bob = await join('bob');
        await alice.chatWith(
          bob,
          history: [
            ChatMessage(
              id: 'queued',
              text: 'written offline',
              isLocal: true,
              sentAt: DateTime.now(),
              status: MessageStatus.sending,
            ),
          ],
        );
        final b = await bob.chatWith(alice);
        await _until(() => b.texts.contains('written offline'), 'delivery');
      });

      test('scheduled messages arrive on time without their sender', () async {
        final alice = await join('alice');
        final bob = await join('bob');
        final a = await alice.chatWith(bob);
        final soon = DateTime.now().add(const Duration(seconds: 2));
        final later = DateTime.now().add(const Duration(hours: 2));
        a.messenger
          ..sendText('soon', at: soon)
          ..sendText('changed my mind', at: later)
          ..sendText('for later', at: later);
        await _until(
          () => a.messages.every((m) => m.status == MessageStatus.sent),
          'scheduled',
        );
        expect(await bob.api.listMailbox(), isEmpty);
        expect(await a.messenger.cancelScheduled(a.messages[1]), isTrue);
        await a.messenger.close();

        final b = await bob.chatWith(alice);
        await _until(() => b.texts.isNotEmpty, 'delivery');
        expect(DateTime.now().isBefore(soon), isFalse);
        expect(b.texts, ['soon']);

        // The rest is encrypted again when the contact changes devices.
        final replacement = await bob.reinstalled();
        final again = await alice.chatWith(bob, history: [a.messages[2]]);
        expect(again.direct.trust!.changed, isTrue);
        await again.direct.acceptNewKey();
        await _until(() => again.direct.encryptionReady, 'new session');
        await _until(() => again.messenger.socketOpen, 'socket');
        expect(await again.messenger.cancelScheduled(a.messages[2]), isTrue);
        expect(replacement.name, bob.name);
        expect(
          await again.messenger.cancelScheduled(a.messages.first),
          isFalse,
          reason: 'already delivered',
        );
      });

      test('a group receives scheduled messages and changes', () async {
        final alice = await join('alice');
        final bob = await join('bob');
        final group = await alice.api.createGroup(
          name: 'Trip',
          members: [bob.name],
        );
        await GroupKeys(api: alice.api, vault: alice.vault).create(group);
        final a = await alice.openGroup(group);
        await _until(() => a.messenger.socketOpen, 'socket');
        a.messenger.sendText(
          'wake up',
          at: DateTime.now().add(const Duration(seconds: 1)),
        );
        final b = await bob.openGroup(group);
        await _until(() => b.texts.contains('wake up'), 'delivery');
        b.messenger.sendEvent(
          ChatEvent(
            ChatEventKind.react,
            target: b.messages.single.id!,
            value: '👍',
          ),
        );
        await _until(() => a.events.isNotEmpty, 'reaction');
        final (event, sender) = a.events.single;
        expect((event.target, event.value), (a.messages.single.id, '👍'));
        expect(sender, bob.name);
      });

      test(
        'changes wait for offline contacts without counting as unread',
        () async {
          final alice = await join('alice');
          final bob = await join('bob');
          final a = await alice.chatWith(bob);
          a.messenger.sendText('tpyo');
          final id = a.messages.single.id!;
          a.messenger
            ..sendEvent(
              ChatEvent(ChatEventKind.edit, target: id, value: 'typo'),
            )
            ..sendEvent(ChatEvent(ChatEventKind.delete, target: id));
          await _until(
            () => a.messages.every((m) => m.status == MessageStatus.sent),
            'stored',
          );
          expect((await bob.api.listMailbox()).single.unreadCount, 1);
          final b = await bob.chatWith(alice);
          await _until(() => b.events.length == 2, 'changes');
          expect(b.texts, ['tpyo']);
          expect(b.events.map((e) => e.$1.kind), [
            ChatEventKind.edit,
            ChatEventKind.delete,
          ]);
          expect(b.events.first.$1.value, 'typo');
        },
      );

      test('read receipts and typing can be kept private', () async {
        final alice = await join('alice');
        final bob = await join('bob');
        final a = await alice.chatWith(bob);
        final b = await bob.chatWith(alice);
        b.messenger
          ..readReceipts = false
          ..typingIndicators = false;
        a.messenger.sendText('secret?');
        await _until(
          () => a.messages.single.status == MessageStatus.delivered,
          'delivery receipt',
        );
        b.messenger
          ..notifyTyping()
          ..sendText('no');
        await _until(() => a.texts.contains('no'), 'reply');
        expect(a.messenger.typingUser, isNull);
        expect(a.messages.first.status, MessageStatus.delivered);
      });

      test('groups share a key and deliver to offline members', () async {
        final alice = await join('alice');
        final bob = await join('bob');
        final carol = await join('carol');
        final group = await alice.api.createGroup(
          name: 'Trip',
          members: [bob.name, carol.name],
        );
        await expectLater(bob.openGroup(group), throwsStateError);
        await GroupKeys(api: alice.api, vault: alice.vault).create(group);
        final a = await alice.openGroup(group);
        final b = await bob.openGroup(group);
        await _until(
          () => a.messenger.socketOpen && b.messenger.socketOpen,
          'sockets',
        );
        a.messenger.sendText('all aboard');
        await _until(() => b.texts.contains('all aboard'), 'live member');
        expect(b.messages.single.sender, alice.name);
        expect((await carol.api.listGroups()).single.unreadCount, 1);
        final c = await carol.openGroup(group);
        await _until(() => c.texts.contains('all aboard'), 'offline member');

        // A fresh install must not replace the key everyone else uses.
        final fresh = await alice.reinstalled();
        await expectLater(fresh.openGroup(group), throwsStateError);
      });

      test('disappearing messages and replies say so to the other', () async {
        final alice = await join('alice');
        final bob = await join('bob');
        final a = await alice.chatWith(bob);
        final b = await bob.chatWith(alice);
        a.messenger
          ..sendEvent(const ChatEvent(ChatEventKind.timer, value: '3600'))
          ..keepFor = const Duration(hours: 1)
          ..sendText(
            'burn after reading',
            replyTo: const Quote(id: 'q', author: 'bob', text: 'Send it'),
            forwarded: true,
          );
        await _until(() => b.texts.length == 1, 'message');
        expect(b.events.single.$1.kind, ChatEventKind.timer);
        expect(b.events.single.$1.value, '3600');
        final got = b.messages.single;
        expect(got.keepFor, const Duration(hours: 1));
        final left = got.expiresAt!.difference(DateTime.now());
        expect(left.inMinutes, inInclusiveRange(58, 60));
        expect(got.replyTo!.text, 'Send it');
        expect(got.forwarded, isTrue);
      });

      test('a scheduled attachment arrives whole and on time', () async {
        final alice = await join('alice');
        final bob = await join('bob');
        final a = await alice.chatWith(bob);
        final b = await bob.chatWith(alice);
        await _until(() => a.messenger.socketOpen, 'socket');
        final file = AttachmentData.fromBytes(
          name: 'plans.pdf',
          mimeType: 'application/pdf',
          bytes: Uint8List.fromList(List.generate(300000, (i) => i % 251)),
        );
        final at = DateTime.now().add(const Duration(seconds: 3));
        a.messenger.sendAttachment(file, at: at);
        await _until(
          () => a.messages.single.status == MessageStatus.sent,
          'stored',
        );
        expect(b.messages, isEmpty);
        await _until(() => b.messages.isNotEmpty, 'delivery');
        expect(DateTime.now().isBefore(at), isFalse);
        expect(b.messages.single.attachment!.bytes, file.bytes);
        expect(b.messages.single.attachment!.mimeType, 'application/pdf');
        expect((await bob.api.listMailbox()).length, lessThanOrEqualTo(1));
      });

      test('a member who left cannot read what is written next', () async {
        final alice = await join('alice');
        final bob = await join('bob');
        final carol = await join('carol');
        var group = await alice.api.createGroup(
          name: 'Trip',
          members: [bob.name, carol.name],
        );
        final aliceKeys = GroupKeys(api: alice.api, vault: alice.vault);
        final before = await aliceKeys.create(group);
        final carolRing = await GroupKeys(
          api: carol.api,
          vault: carol.vault,
        ).load(group);
        final b = await bob.openGroup(group);
        await alice.api.removeGroupMember(group.id, carol.name);
        group = (await alice.api.listGroups()).single;
        expect(group.members, isNot(contains(carol.name)));
        await aliceKeys.maintain(group);
        final after = (await alice.vault.groupKeys(group.id))!;
        expect(after.epoch, before.epoch + 1);
        expect(after.keys, hasLength(2));
        expect(
          carolRing.keys.map(GroupKeyRing.idOf),
          isNot(contains(GroupKeyRing.idOf(after.current))),
        );

        // Bob's open chat fetches the new key when it first needs it.
        final a = await alice.openGroup(group);
        a.messenger.sendText('just us now');
        await _until(() => b.texts.contains('just us now'), 'new key');
        b.messenger.sendText('good');
        await _until(() => a.texts.contains('good'), 'answer');
        await expectLater(carol.openGroup(group), completes);
        expect(await carol.api.listGroups(), isEmpty);
      });

      test('blocked people cannot get through', () async {
        final alice = await join('alice');
        final bob = await join('bob');
        await bob.api.setBlocked(alice.name, true);
        expect(await bob.api.listBlocked(), {alice.name});
        final a = await alice.chatWith(bob);
        a.messenger.sendText('hello?');
        await _until(
          () => a.messages.single.status == MessageStatus.sent,
          'looks sent',
        );
        expect(await bob.api.listMailbox(), isEmpty);
        await bob.api.setBlocked(alice.name, false);
        a.messenger.sendText('now?');
        await _until(
          () => a.messages.last.status == MessageStatus.sent,
          'stored',
        );
        final b = await bob.chatWith(alice);
        await _until(() => b.texts.isNotEmpty, 'message');
        expect(b.texts, ['now?']);
      });

      test('the inbox notices new messages and an ended session', () async {
        final alice = await join('alice');
        final bob = await join('bob');
        var activity = 0;
        var ended = 0;
        final inbox = InboxWatcher(
          api: bob.api,
          onActivity: () => activity++,
          onSessionEnded: () => ended++,
        );
        addTearDown(inbox.dispose);
        await _until(() => activity == 1, 'welcome');
        final a = await alice.chatWith(bob);
        a.messenger.sendText('ping');
        await _until(() => activity == 2, 'activity');
        await bob.api.signOut();
        inbox.reconnect();
        await _until(() => ended == 1, 'session end');
      });
    },
    skip: _binary.existsSync() ? false : 'Build peep-engine first.',
  );
}
