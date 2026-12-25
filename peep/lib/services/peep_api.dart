import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../crypto/identity.dart';
import '../models/device_models.dart';
import '../models/peer_models.dart';

/// A request the server answered with an error, or could not be reached for.
class ApiException implements Exception {
  const ApiException(this.message, [this.statusCode]);

  final String message;

  /// Null when no response arrived.
  final int? statusCode;

  bool get isUnauthorized => statusCode == 401;

  /// Another device of this account got there first.
  bool get isConflict => statusCode == 409;

  @override
  String toString() => message;
}

/// JSON client for the engine that serves [signalingUri].
class PeepApi {
  PeepApi(this.signalingUri, {this.token, this._client});

  final Uri signalingUri;
  final String? token;
  final http.Client? _client;

  Future<AuthSession> register({
    required String email,
    required String username,
    required String password,
    String device = '',
  }) async => AuthSession.fromJson(
    await post('/api/register', {
      'device': device,
      'email': email,
      'username': username,
      'password': password,
    }),
  );

  Future<AuthSession> signIn({
    required String username,
    required String password,
    String device = '',
  }) async => AuthSession.fromJson(
    await post('/api/login', {
      'device': device,
      'username': username,
      'password': password,
    }),
  );

  /// Throws an unauthorized [ApiException] when the session has ended.
  Future<void> checkSession() => post('/api/session');

  Future<void> signOut() => post('/api/logout');

  Future<void> changePassword({
    required String current,
    required String replacement,
  }) => post('/api/password/change', {
    'currentPassword': current,
    'newPassword': replacement,
  });

  /// Shows the server that this device has the account's keys, which makes it
  /// receive messages. Fails with a conflict if the account uses other keys,
  /// unless told to [replace] them, which signs out all other devices.
  Future<void> publishIdentity(
    PublicIdentity identity, {
    bool replace = false,
  }) => post('/api/identity-key/update', {
    'publicKey': identity.encode(),
    'replace': replace,
  });

  /// This account's devices, and the id of this one.
  Future<(List<LinkedDevice>, String)> listDevices() async {
    final response = await post('/api/devices/list');
    return (
      _list(response, 'devices', LinkedDevice.fromJson),
      response['current'] as String,
    );
  }

  Future<void> removeDevice(String device) =>
      post('/api/devices/remove', {'device': device});

  /// Asks this account's other devices for its keys.
  Future<void> requestLink(String request) =>
      post('/api/link/start', {'request': request});

  /// Returns null until another device has answered.
  Future<String?> linkAnswer() async =>
      (await post('/api/link/status'))['answer'] as String?;

  Future<String> fetchLinkPart(int part) async =>
      (await post('/api/link/fetch', {'part': part}))['data'] as String;

  Future<void> finishLink() => post('/api/link/finish');

  /// Devices waiting to be linked, with the request each of them made.
  Future<List<(LinkedDevice, String)>> pendingLinks() async => _list(
    await post('/api/link/pending'),
    'requests',
    (json) => (
      LinkedDevice(id: json['device'] as String, name: json['name'] as String),
      json['request'] as String,
    ),
  );

  Future<void> acceptLink(String device) =>
      post('/api/link/accept', {'device': device});

  Future<void> uploadLinkPart(String device, int part, String data) =>
      post('/api/link/part', {'device': device, 'part': part, 'data': data});

  Future<void> answerLink(String device, String answer) =>
      post('/api/link/answer', {'device': device, 'answer': answer});

  Future<BackupInfo?> backupStatus() async =>
      switch ((await post('/api/backup/status'))['backup']) {
        final Map<String, dynamic> backup => BackupInfo.fromJson(backup),
        _ => null,
      };

  Future<void> uploadBackupPart(String upload, int part, String data) =>
      post('/api/backup/part', {'upload': upload, 'part': part, 'data': data});

  Future<void> commitBackup(
    String upload, {
    required int parts,
    required String keyId,
  }) => post('/api/backup/commit', {
    'upload': upload,
    'parts': parts,
    'keyId': keyId,
  });

  Future<String> fetchBackupPart(BackupInfo backup, int part) async =>
      (await post('/api/backup/fetch', {
            'createdAt': backup.createdAt.millisecondsSinceEpoch ~/ 1000,
            'part': part,
          }))['data']
          as String;

  Future<void> deleteBackup() => post('/api/backup/delete');

  /// Returns null when the account has not published a post-quantum identity.
  Future<PublicIdentity?> fetchIdentity(String username) async {
    final response = await post('/api/identity-key/get', {
      'username': username,
    });
    return PublicIdentity.tryDecode(response['publicKey']);
  }

  Future<GroupSummary> createGroup({
    required String name,
    required List<String> members,
  }) async => GroupSummary.fromJson(
    await post('/api/groups/create', {'name': name, 'members': members}),
  );

  Future<List<GroupSummary>> listGroups() async =>
      _list(await post('/api/groups/list'), 'groups', GroupSummary.fromJson);

  Future<void> renameGroup(String groupId, String name) =>
      post('/api/groups/rename', {'groupId': groupId, 'name': name});

  Future<void> addGroupMembers(String groupId, List<String> members) =>
      post('/api/groups/members/add', {'groupId': groupId, 'members': members});

  /// Also how someone leaves a group themselves.
  Future<void> removeGroupMember(String groupId, String username) => post(
    '/api/groups/members/remove',
    {'groupId': groupId, 'username': username},
  );

  Future<Set<String>> listBlocked() async =>
      switch ((await post('/api/blocks/list'))['blocked']) {
        final List<dynamic> names => names.whereType<String>().toSet(),
        _ => const {},
      };

  Future<void> setBlocked(String contact, bool blocked) =>
      post('/api/blocks/set', {'contact': contact, 'blocked': blocked});

  Future<List<MailboxSummary>> listMailbox() async =>
      _list(await post('/api/mailbox/list'), 'chats', MailboxSummary.fromJson);

  Future<Map<String, PublicIdentity?>> groupMemberIdentities(
    String groupId,
  ) async {
    final response = await post('/api/groups/member-keys', {
      'groupId': groupId,
    });
    return Map.fromEntries(
      _list(
        response,
        'members',
        (json) => MapEntry(
          json['username'] as String,
          PublicIdentity.tryDecode(json['publicKey']),
        ),
      ),
    );
  }

  Future<String?> fetchGroupKeyEnvelope(String groupId) async =>
      (await post('/api/groups/key-envelope', {
            'groupId': groupId,
          }))['encryptedKey']
          as String?;

  Future<void> publishGroupKeyEnvelopes(
    String groupId,
    Map<String, String> envelopes, {
    required int epoch,
    required String keyId,
  }) => post('/api/groups/key-envelopes/update', {
    'groupId': groupId,
    'envelopes': [
      for (final MapEntry(:key, :value) in envelopes.entries)
        {
          'username': key,
          'encryptedKey': value,
          'epoch': epoch,
          'keyId': keyId,
        },
    ],
  });

  /// Posts [body] with the session token and returns the decoded object.
  Future<Map<String, dynamic>> post(
    String path, [
    Map<String, dynamic> body = const {},
  ]) async {
    final uri = signalingUri.replace(
      scheme: signalingUri.scheme == 'wss' ? 'https' : 'http',
      path: path,
      query: '',
    );
    final http.Response response;
    try {
      response = await (_client?.post ?? http.post)(
        uri,
        headers: const {'Content-Type': 'application/json'},
        body: jsonEncode({'token': ?token, ...body}),
      ).timeout(const Duration(seconds: 30));
    } on TimeoutException {
      throw const ApiException('The server took too long to respond.');
    } catch (_) {
      throw const ApiException(
        'Could not reach the server. Check your connection and server address.',
      );
    }
    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(response.bodyBytes));
    } on FormatException {
      decoded = null;
    }
    final json = decoded is Map<String, dynamic> ? decoded : null;
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final message = json?['error'];
      throw ApiException(
        message is String
            ? message
            : 'Request failed (${response.statusCode}).',
        response.statusCode,
      );
    }
    if (json == null) {
      throw const ApiException('The server returned an invalid response.');
    }
    return json;
  }

  static List<T> _list<T>(
    Map<String, dynamic> response,
    String key,
    T Function(Map<String, dynamic>) convert,
  ) {
    final values = response[key];
    return values is List
        ? values
              .whereType<Map<String, dynamic>>()
              .map(convert)
              .toList(growable: false)
        : const [];
  }
}
