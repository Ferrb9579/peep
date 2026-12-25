import 'package:flutter_test/flutter_test.dart';
import 'package:peep/app/app_preferences.dart';
import 'package:peep/models/chat_preferences.dart';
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

  test('keeps changes, and summarizes only what is shown', () async {
    final store = MemorySecretStore();
    final history = MessageHistory(
      registerAttachment: (attachment) => attachment,
      store: store,
    );
    final later = DateTime.now().add(const Duration(days: 1));
    ChatMessage scheduled(String text) => ChatMessage(
      id: text,
      text: text,
      isLocal: true,
      sentAt: later,
      scheduled: true,
      status: MessageStatus.sent,
    );
    await history.save('dm:alice:bob', [
      _message(1).withText('edited').withReaction('bob', '👍'),
      scheduled('surprise'),
      ChatMessage(
        id: 'event',
        text: '',
        isLocal: true,
        sentAt: DateTime.now(),
        status: MessageStatus.sending,
        event: const ChatEvent(ChatEventKind.delete, target: '1'),
      ),
    ]);
    await history.save('dm:alice:carol', [scheduled('hello carol')]);
    await history.save('dm:alice:dave', [_message(2).asDeleted()]);

    final [message, waiting, event] = await history.load('dm:alice:bob');
    expect((message.text, message.edited), ('edited', true));
    expect(message.reactions, {'bob': '👍'});
    expect((waiting.isWaiting, waiting.isVisible), (true, false));
    expect(event.event!.kind, ChatEventKind.delete);
    expect(event.isVisible, isFalse);
    expect(
      {
        for (final chat in await history.listDirect('alice'))
          chat.contactUsername: chat.lastText,
      },
      {
        'bob': 'edited',
        'carol': 'Scheduled message',
        'dave': 'Message deleted',
      },
    );
  });

  test('only the sender can edit or delete, and anyone can react', () {
    ChatMessage change(
      ChatEventKind kind,
      String author, [
      String value = '',
    ]) => _message(1).after(
      ChatEvent(kind, target: '1', value: value),
      author: author,
      sender: 'alice',
    );
    expect(change(ChatEventKind.edit, 'alice', 'new').text, 'new');
    expect(change(ChatEventKind.edit, 'mallory', 'new').text, 'message 1');
    expect(change(ChatEventKind.edit, 'alice', ' ').edited, isFalse);
    expect(change(ChatEventKind.delete, 'alice').deleted, isTrue);
    expect(change(ChatEventKind.delete, 'mallory').deleted, isFalse);
    final reacted = change(ChatEventKind.react, 'bob', '👍');
    expect(reacted.reactions, {'bob': '👍'});
    expect(reacted.withReaction('bob', '').reactions, isEmpty);
    expect(change(ChatEventKind.react, 'bob', 'x' * 40).reactions, isEmpty);
  });

  test('chat preferences survive a restart and damaged data', () async {
    final store = MemorySecretStore();
    final preferences = AppPreferences(secrets: store);
    expect((await preferences.loadChatPreferences('alice')).readReceipts, true);
    await preferences.saveChatPreferences(
      'alice',
      const ChatPreferences(pinned: {'bob'}, readReceipts: false),
    );
    final loaded = await preferences.loadChatPreferences('alice');
    expect(loaded.pinned, {'bob'});
    expect((loaded.readReceipts, loaded.typingIndicators), (false, true));
    store.values.updateAll((_, _) => 'broken');
    expect((await preferences.loadChatPreferences('alice')).pinned, isEmpty);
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
