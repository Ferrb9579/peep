// Runs the messaging layer against the real engine, so that both halves of
// the protocol are tested together. Build it first: cargo build
@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:peep/crypto/key_vault.dart';
import 'package:peep/messaging/group_keys.dart';
import 'package:peep/messaging/inbox_watcher.dart';
import 'package:peep/models/peer_models.dart';

import 'support/engine.dart';

void main() {
  final join = TestEngine().join;

  group(
    'against the engine',
    () {
      test('a first message waits for an offline contact', () async {
        final alice = await join('alice');
        final bob = await join('bob');
        final a = await alice.chatWith(bob);
        a.messenger.sendText('hello');
        await until(
          () => a.messages.single.status == MessageStatus.sent,
          'stored',
        );
        expect((await bob.api.listMailbox()).single.unreadCount, 1);

        final b = await bob.chatWith(alice);
        await until(() => b.texts.contains('hello'), 'delivery');
        await until(
          () => a.messages.single.status == MessageStatus.read,
          'receipt',
        );
        await until(() => b.saves > 0, 'saved before acknowledging');
        await b.messenger.close();
        expect(await bob.api.listMailbox(), isEmpty);
        final reopened = await bob.chatWith(alice);
        await until(() => reopened.messenger.socketOpen, 'reopen');
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(reopened.messages, isEmpty, reason: 'already acknowledged');
      });

      test('simultaneous first messages, typing and calls work', () async {
        final alice = await join('alice');
        final bob = await join('bob');
        final (a, b) = await (alice.chatWith(bob), bob.chatWith(alice)).wait;
        a.messenger.sendText('from a');
        b.messenger.sendText('from b');
        await until(
          () => a.texts.contains('from b') && b.texts.contains('from a'),
          'both messages',
        );
        for (var i = 0; i < 3; i++) {
          a.messenger.sendText('a$i');
          b.messenger.sendText('b$i');
        }
        await until(
          () => a.texts.length == 8 && b.texts.length == 8,
          'the rest',
        );
        expect(b.texts.where((t) => RegExp(r'^a\d').hasMatch(t)), [
          'a0',
          'a1',
          'a2',
        ]);
        a.messenger.notifyTyping();
        await until(() => b.messenger.typingUser == alice.name, 'typing');
        await a.direct.sendCallControl('call-request');
        await a.direct.sendSignal({'type': 'offer', 'sdp': 'x'});
        await until(() => b.transport.signals.isNotEmpty, 'signal');
        expect(b.transport.calls, ['call-request']);
      });

      test('messages pause for a changed key until it is accepted', () async {
        final alice = await join('alice');
        var bob = await join('bob');
        final before = await alice.chatWith(bob);
        before.messenger.sendText('old');
        await until(
          () => before.messages.single.status == MessageStatus.sent,
          'stored',
        );
        await before.messenger.close();

        bob = await bob.reinstalled();
        final a = await alice.chatWith(bob);
        expect(a.direct.trust!.changed, isTrue);
        a.messenger.sendText('new');
        await until(() => a.messenger.socketOpen, 'socket');
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(a.messages.single.status, MessageStatus.sending);

        final b = await bob.chatWith(alice);
        await until(() => b.notices.isNotEmpty, 'undecryptable notice');
        b.messenger.sendText('its me');
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(a.texts, isNot(contains('its me')), reason: 'not trusted yet');

        expect(
          await a.direct.safetyNumberWithContact(),
          await b.direct.safetyNumberWithContact(),
        );
        await a.direct.acceptNewKey();
        await until(() => b.texts.contains('new'), 'delivery after accepting');
        await until(() => a.texts.contains('its me'), 'held message');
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
        await until(
          () => a.messages.single.status == MessageStatus.sent,
          'upload',
        );
        expect((await bob.api.listMailbox()).single.unreadCount, 1);
        final b = await bob.chatWith(alice);
        await until(() => b.messages.isNotEmpty, 'download');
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
        await until(() => b.texts.contains('written offline'), 'delivery');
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
        await until(
          () => a.messages.every((m) => m.status == MessageStatus.sent),
          'scheduled',
        );
        expect(await bob.api.listMailbox(), isEmpty);
        expect(await a.messenger.cancelScheduled(a.messages[1]), isTrue);
        await a.messenger.close();

        final b = await bob.chatWith(alice);
        await until(() => b.texts.isNotEmpty, 'delivery');
        expect(DateTime.now().isBefore(soon), isFalse);
        expect(b.texts, ['soon']);

        // The rest is encrypted again when the contact changes devices.
        final replacement = await bob.reinstalled();
        final again = await alice.chatWith(bob, history: [a.messages[2]]);
        expect(again.direct.trust!.changed, isTrue);
        await again.direct.acceptNewKey();
        await until(() => again.direct.encryptionReady, 'new session');
        await until(() => again.messenger.socketOpen, 'socket');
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
        await until(() => a.messenger.socketOpen, 'socket');
        a.messenger.sendText(
          'wake up',
          at: DateTime.now().add(const Duration(seconds: 1)),
        );
        final b = await bob.openGroup(group);
        await until(() => b.texts.contains('wake up'), 'delivery');
        b.messenger.sendEvent(
          ChatEvent(
            ChatEventKind.react,
            target: b.messages.single.id!,
            value: '👍',
          ),
        );
        await until(() => a.events.isNotEmpty, 'reaction');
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
          await until(
            () => a.messages.every((m) => m.status == MessageStatus.sent),
            'stored',
          );
          expect((await bob.api.listMailbox()).single.unreadCount, 1);
          final b = await bob.chatWith(alice);
          await until(() => b.events.length == 2, 'changes');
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
        await until(
          () => a.messages.single.status == MessageStatus.delivered,
          'delivery receipt',
        );
        b.messenger
          ..notifyTyping()
          ..sendText('no');
        await until(() => a.texts.contains('no'), 'reply');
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
        await until(
          () => a.messenger.socketOpen && b.messenger.socketOpen,
          'sockets',
        );
        a.messenger.sendText('all aboard');
        await until(() => b.texts.contains('all aboard'), 'live member');
        expect(b.messages.single.sender, alice.name);
        expect((await carol.api.listGroups()).single.unreadCount, 1);
        final c = await carol.openGroup(group);
        await until(() => c.texts.contains('all aboard'), 'offline member');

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
        await until(() => b.texts.length == 1, 'message');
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
        await until(() => a.messenger.socketOpen, 'socket');
        final file = AttachmentData.fromBytes(
          name: 'plans.pdf',
          mimeType: 'application/pdf',
          bytes: Uint8List.fromList(List.generate(300000, (i) => i % 251)),
        );
        final at = DateTime.now().add(const Duration(seconds: 3));
        a.messenger.sendAttachment(file, at: at);
        await until(
          () => a.messages.single.status == MessageStatus.sent,
          'stored',
        );
        expect(b.messages, isEmpty);
        await until(() => b.messages.isNotEmpty, 'delivery');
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
        await until(() => b.texts.contains('just us now'), 'new key');
        b.messenger.sendText('good');
        await until(() => a.texts.contains('good'), 'answer');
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
        await until(
          () => a.messages.single.status == MessageStatus.sent,
          'looks sent',
        );
        expect(await bob.api.listMailbox(), isEmpty);
        await bob.api.setBlocked(alice.name, false);
        a.messenger.sendText('now?');
        await until(
          () => a.messages.last.status == MessageStatus.sent,
          'stored',
        );
        final b = await bob.chatWith(alice);
        await until(() => b.texts.isNotEmpty, 'message');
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
        await until(() => activity == 1, 'welcome');
        final a = await alice.chatWith(bob);
        a.messenger.sendText('ping');
        await until(() => activity == 2, 'activity');
        await bob.api.signOut();
        inbox.reconnect();
        await until(() => ended == 1, 'session end');
      });
    },
    skip: engineBinary.existsSync() ? false : 'Build peep-engine first.',
  );
}
