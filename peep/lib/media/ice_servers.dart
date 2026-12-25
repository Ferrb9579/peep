/// STUN and TURN servers used for calls, configurable at build time:
///
/// `--dart-define=PEEP_STUN_URLS=stun:stun.example.com:3478`
/// `--dart-define=PEEP_TURN_URL=turn:turn.example.com:3478`
/// `--dart-define=PEEP_TURN_USERNAME=... --dart-define=PEEP_TURN_CREDENTIAL=...`
library;

const _stunUrls = String.fromEnvironment(
  'PEEP_STUN_URLS',
  defaultValue: 'stun:stun.l.google.com:19302',
);
const _turnUrl = String.fromEnvironment('PEEP_TURN_URL');
const _turnUsername = String.fromEnvironment('PEEP_TURN_USERNAME');
const _turnCredential = String.fromEnvironment('PEEP_TURN_CREDENTIAL');

List<Map<String, dynamic>> get iceServers => [
  for (final url in _stunUrls.split(','))
    if (url.trim().isNotEmpty) {'urls': url.trim()},
  if (_turnUrl.isNotEmpty)
    {
      'urls': _turnUrl,
      'username': _turnUsername,
      'credential': _turnCredential,
    },
];
