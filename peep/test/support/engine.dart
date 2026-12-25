// The real engine, and devices that talk to it. Build it first: cargo build
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:peep/crypto/key_vault.dart';
import 'package:peep/messaging/group_keys.dart';
import 'package:peep/messaging/messenger.dart';
import 'package:peep/models/peer_models.dart';
import 'package:peep/services/peep_api.dart';
import 'package:peep/storage/encrypted_store.dart';

final engineBinary = File('../peep-engine/target/debug/peep-engine');

/// Appears to come from its own address, like a separate household.
class FromAddress extends http.BaseClient {
  FromAddress(this.address);
  final String address;
  final _client = http.Client();
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _client.send(request..headers['X-Forwarded-For'] = address);
  @override
  void close() => _client.close();
}

class NoTransport implements PeerTransport {
  final calls = <String>[];
  var replacements = 0;
  final signals = <Map<String, dynamic>>[];
  @override
  bool get channelOpen => false;
  @override
  void onCallControl(String kind) => calls.add(kind);
  @override
  Future<void> onContactLeft({bool replaced = false}) async {
    if (replaced) replacements++;
  }

  @override
  Future<void> onJoined({required bool contactPresent}) async {}
  @override
  Future<void> onSignal(Map<String, dynamic> signal) async =>
      signals.add(signal);
  @override
  Future<void> sendOnChannel(String data) async {}
}

/// One conversation open on one device.
class Screen {
  final messages = <ChatMessage>[];
  final transport = NoTransport();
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

class Device {
  Device(this.api, this.name) {
    vault = KeyVault(name, store: store);
  }

  final PeepApi api;
  final String name;
  final store = MemorySecretStore();
  late final KeyVault vault;

  Future<void> publish({bool replace = false}) async =>
      api.publishIdentity((await vault.identity()).public, replace: replace);

  /// The same account after its local data was lost.
  Future<Device> reinstalled() async {
    final device = Device(api, name);
    await device.publish(replace: true);
    return device;
  }

  Future<Screen> chatWith(
    Device other, {
    List<ChatMessage> history = const [],
  }) async {
    final screen = Screen()..messages.addAll(history);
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

  Future<Screen> openGroup(GroupSummary group) async {
    final screen = Screen();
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

Future<void> until(bool Function() condition, String what) async {
  final deadline = DateTime.now().add(const Duration(seconds: 8));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('Timed out: $what');
    await Future<void>.delayed(const Duration(milliseconds: 15));
  }
}

/// Starts an engine for the tests in one file.
class TestEngine {
  TestEngine() {
    setUpAll(() async {
      if (!engineBinary.existsSync()) return;
      final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = socket.port;
      await socket.close();
      data = await Directory.systemTemp.createTemp('peep-engine-test');
      engine = await Process.start(
        engineBinary.path,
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
      if (!engineBinary.existsSync()) return;
      engine.kill();
      await engine.exitCode;
      await data.delete(recursive: true);
    });
  }

  late final Process engine;
  late final Directory data;
  late final Uri uri;
  var _accounts = 0;

  /// Each caller appears to come from its own address, as they are limited.
  Future<T> _asVisitor<T>(Future<T> Function(PeepApi api) action) async {
    final household = FromAddress('10.0.0.${++_accounts}');
    try {
      return await action(PeepApi(uri, client: household));
    } finally {
      household.close();
    }
  }

  Future<Device> join(String prefix) async {
    final name = '$prefix$_accounts';
    final session = await _asVisitor(
      (api) => api.register(
        email: '$name@example.com',
        username: name,
        password: 'correct horse',
        device: 'First',
      ),
    );
    final device = Device(PeepApi(uri, token: session.token), name);
    await device.publish();
    return device;
  }

  /// Signs in to an account on another device, which has no keys yet.
  Future<Device> signIn(Device account, String name) async {
    final session = await _asVisitor(
      (api) => api.signIn(
        username: account.name,
        password: 'correct horse',
        device: name,
      ),
    );
    return Device(PeepApi(uri, token: session.token), account.name);
  }

  /// The same with the account's keys, as after linking.
  Future<Device> linked(Device account) async {
    final device = await signIn(account, 'Second');
    await device.vault.adoptIdentity(await account.vault.identity());
    await device.publish();
    return device;
  }
}

const needsEngine = 'Build the engine first: cd ../peep-engine && cargo build';
