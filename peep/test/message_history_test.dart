import 'package:flutter_test/flutter_test.dart';
import 'package:peep/app/app_preferences.dart';
import 'package:peep/models/peer_models.dart';
import 'package:peep/storage/encrypted_store.dart';
import 'package:peep/storage/message_history.dart';

class _SmallStore extends MemorySecretStore {
  @override
  Future<void> write(String key, String value) {
    if (value.length > 2000) throw StateError('quota');
    return super.write(key, value);
  }
}

ChatMessage _message(int index, {MessageStatus? status}) => ChatMessage(
  id: '$index',
  text: 'message $index',
  isLocal: true,
  sentAt: DateTime.utc(2026).add(Duration(minutes: index)),
  status: status,
);

void main() {
  test('round-trips messages and lists only this account', () async {
    final history = MessageHistory(
      registerAttachment: (attachment) => attachment,
      store: MemorySecretStore(),
    );
    await history.save('dm:alice:bob', [
      _message(1, status: MessageStatus.read),
    ]);
    await history.save('dm:bob:carol', [_message(2)]);
    final loaded = (await history.load('dm:alice:bob')).single;
    expect(
      (loaded.id, loaded.text, loaded.status),
      ('1', 'message 1', MessageStatus.read),
    );
    final listed = await history.listDirect('alice');
    expect(listed.single.contactUsername, 'bob');
    expect(listed.single.lastText, 'message 1');
  });

  test('keeps the newest messages when storage is full', () async {
    final history = MessageHistory(
      registerAttachment: (attachment) => attachment,
      store: _SmallStore(),
    );
    await history.save('dm:alice:bob', List.generate(100, _message));
    final loaded = await history.load('dm:alice:bob');
    expect(loaded, isNotEmpty);
    expect(loaded.last.id, '99');
  });

  test('the session is remembered until sign-out', () async {
    final preferences = AppPreferences(secrets: MemorySecretStore());
    final server = Uri.parse('wss://peep.example/ws');
    await preferences.saveSession(
      server,
      const AuthSession(username: 'alice', email: 'a@example.com', token: 't'),
    );
    final (savedServer, session) = (await preferences.loadSession())!;
    expect(
      (savedServer, session.username, session.token),
      (server, 'alice', 't'),
    );
    await preferences.clearSession();
    expect(await preferences.loadSession(), isNull);
  });
}
