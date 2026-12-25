// Several devices of one account, linking and backups against the real engine.
@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:peep/account/account_devices.dart';
import 'package:peep/account/archive.dart';
import 'package:peep/account/backup.dart';
import 'package:peep/account/codes.dart';
import 'package:peep/account/device_link.dart';
import 'package:peep/app/app_preferences.dart';
import 'package:peep/crypto/identity.dart';
import 'package:peep/crypto/key_exchange.dart';
import 'package:peep/crypto/key_vault.dart';
import 'package:peep/crypto/own_copies.dart';
import 'package:peep/crypto/secure_session.dart';
import 'package:peep/messaging/group_keys.dart';
import 'package:peep/messaging/inbox_watcher.dart';
import 'package:peep/models/chat_preferences.dart';
import 'package:peep/models/peer_models.dart';
import 'package:peep/services/peep_api.dart';
import 'package:peep/storage/message_history.dart';

import 'support/engine.dart';

extension on Device {
  MessageHistory get history => MessageHistory(
    registerAttachment: (attachment) => attachment,
    store: store,
  );

  AccountArchive get archive => AccountArchive(
    vault: vault,
    history: history,
    preferences: AppPreferences(secrets: store),
  );

  AccountDevices devices([List<String>? notices]) {
    final devices = AccountDevices(
      api: api,
      archive: archive,
      onLog: (_) {},
      onNotice: (notice) => notices?.add(notice),
      currentGroups: () async => {
        for (final group in await api.listGroups()) group.id,
      },
      saveOpenChat: () async {},
    );
    addTearDown(devices.dispose);
    return devices;
  }
}

ChatMessage _message(
  String id, {
  bool isLocal = true,
  MessageStatus? status = MessageStatus.read,
  DateTime? sentAt,
  AttachmentData? attachment,
}) => ChatMessage(
  id: id,
  text: id,
  isLocal: isLocal,
  status: status,
  sentAt: sentAt ?? DateTime(2026, 1, 1, 12),
  attachment: attachment,
);

void main() {
  final engine = TestEngine();

  group('against the engine', () {
    test('both devices of an account follow the conversation', () async {
      final phone = await engine.join('alice');
      final laptop = await engine.linked(phone);
      final bob = await engine.join('bob');
      final (p, l, b) = await (
        phone.chatWith(bob),
        laptop.chatWith(bob),
        bob.chatWith(phone),
      ).wait;
      await until(
        () => l.messenger.socketOpen && p.messenger.socketOpen,
        'connections',
      );
      p.messenger.sendText('from the phone');
      await until(() => l.texts.contains('from the phone'), 'own copy');
      expect(l.messages.single.isLocal, isTrue);
      await until(
        () =>
            l.messages.single.status == MessageStatus.read &&
            p.messages.single.status == MessageStatus.read,
        'receipts on both',
      );
      l.messenger.sendText('from the laptop');
      await until(() => b.texts.length == 2, 'both messages');
      b.messenger.sendText('hello you two');
      await until(
        () =>
            p.texts.contains('hello you two') &&
            l.texts.contains('hello you two'),
        'answer on both',
      );
      expect(p.texts, hasLength(3), reason: 'nothing twice');
      p.messenger.sendEvent(
        ChatEvent(
          ChatEventKind.react,
          target: p.messages.last.id!,
          value: '👍',
        ),
      );
      await until(() => l.events.isNotEmpty, 'own reaction');
      expect(l.events.single.$2, phone.name);
      expect(p.transport.replacements + l.transport.replacements, 1);
    });

    test('a closed device catches up, and nothing is unread twice', () async {
      final phone = await engine.join('alice');
      final laptop = await engine.linked(phone);
      final bob = await engine.join('bob');
      final (p, b) = await (phone.chatWith(bob), bob.chatWith(phone)).wait;
      b.messenger.sendText('news');
      await until(() => p.texts.contains('news'), 'delivery');
      p.messenger.sendText('thanks');
      Future<int> unread() async =>
          (await laptop.api.listMailbox()).single.unreadCount;
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (await unread() != 0 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(await unread(), 0, reason: 'read on the phone');
      await until(
        () => p.messages.last.status == MessageStatus.read,
        'answer arrived',
      );
      final l = await laptop.chatWith(bob);
      await until(() => l.messages.length == 2, 'both messages');
      expect(l.texts, ['news', 'thanks']);
      expect(l.messages.last.isLocal, isTrue);
    });

    test('a contact cannot write in the name of the user', () async {
      final alice = await engine.join('alice');
      final bob = await engine.join('bob');
      final session = SecureSession(
        vault: alice.vault,
        contact: bob.name,
        identity: await alice.vault.identity(),
        peer: (await bob.vault.identity()).public,
      );
      final genuine = await session.encrypt({
        'kind': 'chat',
        'text': 'real',
      }, withCopy: true);
      Future<Map<String, dynamic>> open(Map<String, dynamic> envelope) =>
          openOwnCopy(envelope, vault: alice.vault, contact: bob.name);
      expect((await open(genuine))['text'], 'real');

      // Bob knows the message key and sees the copy meant for Alice.
      final key = await KeyExchange.accept(
        self: await bob.vault.identity(),
        peer: (await alice.vault.identity()).public,
        context: 'dm:${alice.name}>${bob.name}',
        handshake: genuine['handshake'] as Map<String, dynamic>,
      );
      final forged = {
        ...genuine,
        ...await encryptJson(key.bytes, {
          'kind': 'chat',
          'text': 'forged',
          'from': alice.name,
        }),
      };
      await expectLater(open(forged), throwsA(isA<CryptoFailure>()));
      forged['own'] = await OwnCopies(
        await bob.vault.identity(),
        'dm:${bob.name}',
      ).seal(forged, messageKey: key.bytes);
      await expectLater(open(forged), throwsA(isA<CryptoFailure>()));
      await expectLater(
        open({...genuine}..remove('own')),
        throwsA(isA<CryptoFailure>()),
      );
    });

    test(
      'groups work on both devices, also when both replace the key',
      () async {
        final phone = await engine.join('alice');
        final laptop = await engine.linked(phone);
        final bob = await engine.join('bob');
        final carol = await engine.join('carol');
        final group = await phone.api.createGroup(
          name: 'Trip',
          members: [bob.name, carol.name],
        );
        GroupKeys keys(Device device) =>
            GroupKeys(api: device.api, vault: device.vault);
        await keys(phone).create(group);
        await keys(laptop).load(group);
        await keys(laptop).maintain(group);
        final p = await phone.openGroup(group);
        final l = await laptop.openGroup(group);
        await until(() => l.messenger.socketOpen, 'socket');
        p.messenger.sendText('hi all');
        await until(() => l.texts.contains('hi all'), 'own copy');
        expect(l.messages.single.isLocal, isTrue);
        l.messenger.sendText('from here too');
        await until(() => p.texts.contains('from here too'), 'other way');

        await phone.api.removeGroupMember(group.id, carol.name);
        final smaller = (await phone.api.listGroups()).single;
        await (
          keys(phone).maintain(smaller),
          keys(laptop).maintain(smaller),
        ).wait;
        await (keys(phone).load(smaller), keys(laptop).load(smaller)).wait;
        final rings = [
          for (final device in [phone, laptop])
            (await device.vault.groupKeys(group.id))!,
          await keys(bob).load(smaller),
        ];
        expect({for (final ring in rings) ring.currentId}, hasLength(1));
        expect(rings.first.epoch, 1);
      },
    );

    test('a device is linked with the code it shows', () async {
      final phone = await engine.join('alice');
      final bob = await engine.join('bob');
      final chat = 'dm:${phone.name}:${bob.name}';
      final photo = AttachmentData.fromBytes(
        name: 'notes.txt',
        mimeType: 'text/plain',
        bytes: Uint8List(700000),
      );
      await phone.history.save(chat, [
        _message('old', attachment: photo),
        _message('unsent', status: MessageStatus.sending),
      ]);
      await phone.vault.observe(bob.name, (await bob.vault.identity()).public);
      await phone.vault.setVerified(bob.name, true);
      await phone.archive.preferences.saveChatPreferences(
        phone.name,
        ChatPreferences(pinned: {bob.name}),
      );
      final b = await bob.chatWith(phone);
      b.messenger.sendText('still waiting');
      await until(
        () => b.messages.single.status == MessageStatus.sent,
        'stored',
      );

      final laptop = await engine.signIn(phone, 'Laptop');
      final setup = laptop.devices();
      await setup.check(setUpBefore: false);
      expect(setup.setup, DeviceSetup.needed);
      expect(setup.others.single.name, 'First');
      expect(setup.backup, isNull);
      await expectLater(
        laptop.api.listMailbox(),
        throwsA(isA<ApiException>()),
        reason: 'not without the keys',
      );

      final requested = Completer<void>();
      final watcher = InboxWatcher(
        api: phone.api,
        onActivity: () {},
        onSessionEnded: () {},
        onLinkRequested: requested.complete,
      );
      addTearDown(watcher.dispose);
      await phone.api.listDevices();
      final linking = setup.linkThisDevice();
      await until(() => setup.linking != null, 'code');
      await requested.future.timeout(const Duration(seconds: 5));
      final notices = <String>[];
      final owner = phone.devices(notices);
      expect(await owner.linkOther('nonsense'), contains('12 letters'));
      expect(
        await owner.linkOther('0000 0000 0000'),
        contains('No device is showing this code'),
      );
      final code = SecretCode.format(setup.linking!.code).toLowerCase();
      expect(await owner.linkOther(code), isNull);
      expect(notices.single, 'Laptop is linked.');
      await linking;
      expect((setup.setup, setup.problem), (DeviceSetup.ready, null));

      expect(
        (await laptop.vault.identity()).public.fingerprint,
        (await phone.vault.identity()).public.fingerprint,
      );
      expect((await laptop.vault.trust(bob.name))!.verified, isTrue);
      expect(
        (await laptop.archive.preferences.loadChatPreferences(
          phone.name,
        )).pinned,
        {bob.name},
      );
      final moved = await laptop.history.load(chat);
      expect(moved.single.id, 'old');
      expect(moved.single.attachment!.dataUrl, photo.dataUrl);
      final l = await laptop.chatWith(bob);
      await until(() => l.texts.contains('still waiting'), 'pending message');
      expect((await phone.api.listDevices()).$1, hasLength(2));
    });

    test('only a device that knows the code can answer', () async {
      final phone = await engine.join('alice');
      final laptop = await engine.signIn(phone, 'Laptop');
      final request = await LinkRequest.start(laptop.api, phone.name);
      final (device, published) = (await phone.api.pendingLinks()).single;
      // A server that made up the answer would have to seal it like this.
      final key = PublicIdentity.tryDecode(
        (jsonDecode(published) as Map<String, dynamic>)['key'],
      )!;
      final attacker = await IdentityKeys.generate();
      final (sealing, handshake) = await KeyExchange.initiate(
        self: attacker,
        peer: key,
        context: 'link:${phone.name}',
      );
      await phone.api.answerLink(
        device.id,
        jsonEncode({
          'identity': attacker.public.encode(),
          'handshake': handshake,
          ...await encryptJson(sealing.bytes, {
            'key': '',
            'id': 'x',
            'parts': 1,
          }),
        }),
      );
      await expectLater(
        request.receive(phone.name, interval: Duration.zero),
        throwsA(isA<CryptoFailure>()),
      );
    });

    test('a backup brings an account back', () async {
      final phone = await engine.join('alice');
      final chat = 'dm:${phone.name}:bob';
      await phone.history.save(chat, [_message('old'), _message('newer')]);
      final settings = phone.devices();
      await settings.check(setUpBefore: true);
      final key = RecoveryKey.generate();
      expect(await settings.enableBackup(key), isNull);
      expect(settings.backup!.keyId, key.id);

      await phone.api.signOut();
      final next = await engine.signIn(phone, 'New phone');
      final setup = next.devices();
      await setup.check(setUpBefore: false);
      expect(setup.setup, DeviceSetup.needed);
      expect(setup.others, isEmpty);
      expect(setup.backup!.parts, 1);
      expect(await setup.restore('ABCD'), contains('32 letters'));
      expect(
        await setup.restore(RecoveryKey.generate().code),
        contains('does not open'),
      );
      expect(await setup.restore(SecretCode.format(key.code)), isNull);
      expect(setup.setup, DeviceSetup.ready);
      expect(setup.recoveryKey!.code, key.code, reason: 'backups go on');
      expect(
        [for (final message in await next.history.load(chat)) message.id],
        ['old', 'newer'],
      );

      expect(await setup.disableBackup(), isNull);
      expect(await next.api.backupStatus(), isNull);
    });

    test('starting fresh signs out the other devices', () async {
      final phone = await engine.join('alice');
      final before = (await phone.vault.identity()).public.fingerprint;
      final laptop = await engine.signIn(phone, 'Laptop');
      final setup = laptop.devices();
      await setup.check(setUpBefore: false);
      expect(await setup.startFresh(), isNull);
      expect(setup.setup, DeviceSetup.ready);
      expect(
        (await laptop.api.fetchIdentity(phone.name))!.fingerprint,
        isNot(before),
      );
      await expectLater(
        phone.api.checkSession(),
        throwsA(
          isA<ApiException>().having((e) => e.isUnauthorized, '401', isTrue),
        ),
      );
    });

    test('a device that was signed out hears nothing more', () async {
      final phone = await engine.join('alice');
      final laptop = await engine.linked(phone);
      final bob = await engine.join('bob');
      final l = await laptop.chatWith(bob);
      await until(() => l.messenger.socketOpen, 'socket');
      final (devices, current) = await phone.api.listDevices();
      await phone.api.removeDevice(
        devices.firstWhere((device) => device.id != current).id,
      );
      await until(() => !l.messenger.socketOpen, 'disconnected');
      await expectLater(
        laptop.api.checkSession(),
        throwsA(isA<ApiException>()),
      );
    });
  }, skip: engineBinary.existsSync() ? false : needsEngine);

  test('an old copy never overrides what the device knows', () async {
    final device = Device(PeepApi(Uri.parse('ws://localhost/ws')), 'alice');
    const chat = 'dm:alice:bob';
    final day = DateTime(2026, 1, 1);
    await device.history.save(chat, [
      _message('b', sentAt: day.add(const Duration(hours: 2))),
      _message('c', sentAt: day.add(const Duration(hours: 3))),
    ]);
    final groups = GroupKeyRing(epoch: 2, keys: [Uint8List(32)]);
    await device.vault.saveGroupKeys('G', groups);
    final backup = await device.archive.export(groups: {'G'});
    expect(
      utf8.decode(await device.archive.export(groups: const {})),
      isNot(contains('peep:group-keys')),
      reason: 'groups that were left',
    );

    await device.history.save(chat, [
      _message('c', sentAt: day.add(const Duration(hours: 3))).withStar(true),
      _message('d', sentAt: day.add(const Duration(hours: 4))),
    ]);
    await device.vault.saveGroupKeys(
      'G',
      groups.replacedBy(Uint8List.fromList(List.filled(32, 1)), epoch: 3),
    );
    await device.archive.import(backup, current: false);
    final merged = await device.history.load(chat);
    expect([for (final message in merged) message.id], ['b', 'c', 'd']);
    expect(merged[1].starred, isTrue);
    expect((await device.vault.groupKeys('G'))!.epoch, 3);

    final other = Device(device.api, 'bob');
    await expectLater(
      other.archive.import(backup, current: false),
      throwsA(isA<StateError>()),
    );
  });

  test('a copy cannot be cut short or reordered', () async {
    final key = secureRandomBytes(32);
    final contents = Uint8List.fromList([
      for (var i = 0; i < ArchiveCipher.partBytes + 10; i++) i % 251,
    ]);
    final parts = await ArchiveCipher.seal(
      contents,
      key: key,
      id: 'a',
    ).toList();
    expect(parts, hasLength(2));
    Future<Uint8List> open(List<String> parts, {String id = 'a'}) =>
        ArchiveCipher.open(
          (part) async => parts[part],
          key: key,
          id: id,
          parts: parts.length,
        );
    expect(await open(parts), contents);
    for (final attempt in [
      open([parts.first]),
      open(parts.reversed.toList()),
      open(parts, id: 'b'),
    ]) {
      await expectLater(attempt, throwsA(isA<CryptoFailure>()));
    }
  });

  test('codes forgive common typing mistakes', () {
    expect(
      SecretCode.parse(' o1il-ABCD efgh', SecretCode.linkLength),
      '0111ABCDEFGH',
    );
    expect(SecretCode.parse('0111ABCDEFGU', SecretCode.linkLength), isNull);
    final key = RecoveryKey.generate();
    expect(RecoveryKey.tryParse(SecretCode.format(key.code))!.id, key.id);
    expect(key.id, isNot(RecoveryKey.generate().id));
  });
}
