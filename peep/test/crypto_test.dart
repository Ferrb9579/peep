import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:peep/crypto/identity.dart';
import 'package:peep/crypto/key_exchange.dart';
import 'package:peep/crypto/key_vault.dart';
import 'package:peep/crypto/secure_session.dart';
import 'package:peep/storage/encrypted_store.dart';
import 'package:pqcrypto/pqcrypto.dart';

Uint8List _hex(String value) => Uint8List.fromList([
  for (var i = 0; i < value.length; i += 2)
    int.parse(value.substring(i, i + 2), radix: 16),
]);

class _Side {
  _Side(this.name) : vault = KeyVault(name, store: MemorySecretStore());

  final String name;
  final KeyVault vault;

  Future<SecureSession> talkTo(_Side other) async => SecureSession(
    vault: vault,
    contact: other.name,
    identity: await vault.identity(),
    peer: (await other.vault.identity()).public,
  );
}

void main() {
  test('ML-KEM-768 matches vectors from an independent implementation', () {
    final lines = File('test/fixtures/ml_kem_768.txt').readAsLinesSync();
    expect(lines, isNotEmpty);
    for (final line in lines) {
      final [seed, message, pk, sk, ct, secret, badCt, rejected] = line
          .trim()
          .split(' ')
          .map(_hex)
          .toList();
      final (publicKey, secretKey) = PqcKem.kyber768.generateKeyPair(seed);
      expect(publicKey, pk);
      expect(secretKey, sk);
      final (ciphertext, shared) = PqcKem.kyber768.encapsulate(pk, message);
      expect(ciphertext, ct);
      expect(shared, secret);
      expect(PqcKem.kyber768.decapsulate(sk, ct), secret);
      expect(PqcKem.kyber768.decapsulate(sk, badCt), rejected);
    }
  });

  group('key exchange', () {
    late IdentityKeys alice, bob, mallory;
    setUp(() async {
      alice = await IdentityKeys.generate();
      bob = await IdentityKeys.generate();
      mallory = await IdentityKeys.generate();
    });

    test('both sides derive the same key', () async {
      final (sent, handshake) = await KeyExchange.initiate(
        self: alice,
        peer: bob.public,
        context: 'c',
      );
      final received = await KeyExchange.accept(
        self: bob,
        peer: alice.public,
        context: 'c',
        handshake: handshake,
      );
      expect(received.bytes, sent.bytes);
      expect(received.id, sent.id);
    });

    test('context, sender and every handshake field are bound', () async {
      final (sent, handshake) = await KeyExchange.initiate(
        self: alice,
        peer: bob.public,
        context: 'c',
      );
      final elsewhere = await KeyExchange.accept(
        self: bob,
        peer: alice.public,
        context: 'other',
        handshake: handshake,
      );
      expect(elsewhere.bytes, isNot(sent.bytes));

      // Mallory cannot pass her handshake off as Alice's.
      final (forged, theirs) = await KeyExchange.initiate(
        self: mallory,
        peer: bob.public,
        context: 'c',
      );
      final accepted = await KeyExchange.accept(
        self: bob,
        peer: alice.public,
        context: 'c',
        handshake: {...theirs, 'from': alice.public.fingerprint},
      );
      expect(accepted.bytes, isNot(forged.bytes));

      final other = await KeyExchange.initiate(
        self: alice,
        peer: bob.public,
        context: 'c',
      );
      for (final field in ['ephemeral', 'ciphertext']) {
        final mixed = await KeyExchange.accept(
          self: bob,
          peer: alice.public,
          context: 'c',
          handshake: {...handshake, field: other.$2[field]},
        );
        expect(mixed.bytes, isNot(sent.bytes), reason: field);
      }
      await expectLater(
        KeyExchange.accept(
          self: bob,
          peer: alice.public,
          context: 'c',
          handshake: {...handshake, 'ciphertext': 'AAAA'},
        ),
        throwsA(isA<CryptoFailure>()),
      );
    });
  });

  test('identities survive storage and reject other formats', () async {
    final keys = await IdentityKeys.generate();
    final restored = await IdentityKeys.decode(keys.encode());
    expect(restored.public.fingerprint, keys.public.fingerprint);
    expect(
      PublicIdentity.tryDecode(keys.public.encode())?.fingerprint,
      keys.public.fingerprint,
    );
    for (final bad in [
      null,
      '',
      '{}',
      '-----BEGIN PUBLIC KEY-----',
      '{"v":2}',
    ]) {
      expect(PublicIdentity.tryDecode(bad), isNull);
    }
  });

  test('safety numbers agree for both people and change with a key', () async {
    final a = (await IdentityKeys.generate()).public;
    final b = (await IdentityKeys.generate()).public;
    final c = (await IdentityKeys.generate()).public;
    String number(String n1, PublicIdentity k1, String n2, PublicIdentity k2) =>
        safetyNumber(
          firstUsername: n1,
          first: k1,
          secondUsername: n2,
          second: k2,
        );
    final forAlice = number('alice', a, 'bob', b);
    expect(forAlice, matches(RegExp(r'^\d{5}( \d{5}){11}$')));
    expect(number('bob', b, 'alice', a), forAlice);
    expect(number('alice', a, 'bob', c), isNot(forAlice));
  });

  group('secure session', () {
    late _Side alice, bob;
    setUp(() {
      alice = _Side('alice');
      bob = _Side('bob');
    });

    test('any device of the contact can read any message', () async {
      final a = await alice.talkTo(bob);
      final b = await bob.talkTo(alice);
      expect(
        (await b.decrypt(await a.encrypt({'text': 'one'})))['text'],
        'one',
      );
      expect(
        (await a.decrypt(await b.encrypt({'text': 'two'})))['text'],
        'two',
      );
      final later = await a.encrypt({'text': 'three'});
      final other = SecureSession(
        vault: KeyVault('bob', store: MemorySecretStore()),
        contact: 'alice',
        identity: await bob.vault.identity(),
        peer: (await alice.vault.identity()).public,
      );
      expect((await other.decrypt(later))['text'], 'three');
    });

    test('each device keeps writing with its own key', () async {
      final a = await alice.talkTo(bob);
      final b = await bob.talkTo(alice);
      final fromA = await a.encrypt({'text': 'a'});
      final fromB = await b.encrypt({'text': 'b'});
      expect((await a.decrypt(fromB))['text'], 'b');
      expect((await b.decrypt(fromA))['text'], 'a');
      expect((await a.encrypt({}))['kid'], fromA['kid']);
      expect((await b.encrypt({}))['kid'], fromB['kid']);
      expect(fromA['kid'], isNot(fromB['kid']));
    });

    test('continues after a restart', () async {
      final first = await (await bob.talkTo(alice)).encrypt({});
      final a = await alice.talkTo(bob);
      await a.decrypt(first);
      final later = await (await bob.talkTo(alice)).encrypt({'text': 'back'});
      expect(later['kid'], first['kid']);
      expect((await a.decrypt(later))['text'], 'back');
    });

    test('rejects reflected, altered and unknown messages', () async {
      final a = await alice.talkTo(bob);
      final b = await bob.talkTo(alice);
      final sent = await a.encrypt({'text': 'hi'});
      final failure = throwsA(isA<CryptoFailure>());
      await expectLater(a.decrypt(sent), failure);
      final other = await a.encrypt({'text': 'other'});
      await expectLater(
        b.decrypt({...sent, 'ciphertext': other['ciphertext']}),
        failure,
      );
      await expectLater(b.decrypt({...sent, 'kid': 'unknown'}), failure);
      await expectLater(b.decrypt({'kind': 'e2ee', 'iv': ''}), failure);
      expect((await b.decrypt(sent))['text'], 'hi');
    });

    test('refuses a handshake from a key that is not trusted', () async {
      final impostor = _Side('alice');
      final b = await bob.talkTo(alice);
      final message = await (await impostor.talkTo(bob)).encrypt({});
      await expectLater(
        b.decrypt(message),
        throwsA(
          isA<IdentityMismatch>().having(
            (e) => e.ownKeyIsStale,
            'ownKeyIsStale',
            false,
          ),
        ),
      );
    });
  });

  test('a changed key stays pending until it is accepted', () async {
    final vault = KeyVault('alice', store: MemorySecretStore());
    final first = (await IdentityKeys.generate()).public;
    final second = (await IdentityKeys.generate()).public;
    expect((await vault.observe('bob', first)).changed, isFalse);
    await vault.setVerified('bob', true);
    final pending = await vault.observe('bob', second);
    expect(pending.changed, isTrue);
    expect(pending.identity.fingerprint, first.fingerprint);
    // The server going back to the known key is not a change.
    final reverted = await vault.observe('bob', first);
    expect((reverted.changed, reverted.verified), (false, true));
    await vault.observe('bob', second);
    final accepted = await vault.acceptReplacement('bob');
    expect(accepted.identity.fingerprint, second.fingerprint);
    expect((accepted.changed, accepted.verified), (false, false));
  });
}
