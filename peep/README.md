# Peep

Peep is a Flutter messaging and calling application with a Rust signaling and
media server. It supports username-based accounts, direct and group conversations
with post-quantum end-to-end encryption, encrypted attachments and voice messages, calls,
screen sharing, several devices per account, encrypted backups, and Android
notifications with inline replies.

## Run locally

Start the engine in a separate terminal:

```sh
cd ../peep-engine
cargo run
```

Start the client from this directory:

```sh
flutter run -d chrome
```

The default engine endpoint is `ws://127.0.0.1:8787/ws` on web and desktop, and
`ws://10.0.2.2:8787/ws` on Android emulators. Set a different endpoint in Connection
settings or at build time:

```sh
flutter run --dart-define=PEEP_SIGNALING_URL=wss://your-server.example/ws
```

Create two accounts, then start a conversation using the other account's username.
Direct messages travel over an encrypted WebRTC data channel when both people have
the chat open, and otherwise wait, encrypted, on the engine for up to 30 days. A
first message can be sent to someone who is offline. Group messages wait for every
member in the same way, and group calls use the engine's SFU. Android release
notification connections require WSS.

You stay signed in between launches. **Settings** has sign-out, password change
(which signs out other devices) and light/dark appearance.

Files of any type can be sent, up to 8 MiB each. Photos, video and audio open in
the chat; everything else, including SVG, is only offered for saving. Received
chunks are bounded and validated first. When a browser runs out of storage, the
oldest files are dropped before any message.

The engine listens on `127.0.0.1:8787` by default (`PEEP_ENGINE_ADDR` overrides this).
Its SQLite path defaults to `peep-mailboxes.sqlite3`; use `PEEP_DB_PATH` or
`PEEP_MAILBOX_PATH` to choose another database. Existing databases are upgraded on
start. Other engine settings:

| Variable | Purpose |
| --- | --- |
| `PEEP_TRUST_PROXY=1` | Rate-limit by `X-Forwarded-For`. Only set it behind a proxy that overwrites that header. |
| `PEEP_STUN_URLS` | Comma-separated STUN servers for group calls; empty disables them. |

The engine speaks plain HTTP and WebSocket: put a TLS-terminating proxy in front of
it for anything but local use. `GET /health` reports whether it is running.

The client accepts `--dart-define` values `PEEP_STUN_URLS`, `PEEP_TURN_URL`,
`PEEP_TURN_USERNAME` and `PEEP_TURN_CREDENTIAL`. Without a TURN server, direct calls
can fail between two restrictive networks; messages still arrive through the engine.

## Devices and backups

An account can be used on up to ten devices. The engine never has the account's
keys, so after signing in, a new device asks where to get them:

- **Use another device** shows a 12-character code. Enter it on a device you
  already use, under **Settings → Devices → Link a device**, and that device hands
  over the keys, chats, files and settings, encrypted. The code is valid for ten
  minutes and is what lets the two devices recognize each other, so only enter one
  you see on a device of your own.
- **Restore from backup** needs the 32-character recovery key.
- **Start fresh** makes new keys. It signs out the other devices, earlier messages
  cannot be read, and contacts are asked to accept the new key.

Messages you send, receive and read then show up on every linked device; one that
was closed catches up on a chat when it is opened. Calls ring on the device where
that chat was used last. **Settings → Devices** also signs out other devices.

**Settings → Backup** stores an encrypted copy of the same contents on the engine
and renews it once a day while Peep is used. The recovery key is made on the device
and never sent. Without it, nobody can open the backup.

- Pins, mutes, stars, deleting only for yourself and accepted contact keys are
  copied when a device is linked, but later changes stay on the device.
- Backups and linking leave out the oldest files once files exceed about 40 MB. In
  a browser, storage is smaller and the oldest files are dropped sooner.
- The engine keeps messages for a device that stays closed for up to 30 days.
- Messages from contacts who still use a version without this support cannot be
  read on a newly linked device. Update the engine and all clients together.

## Encryption

Each account has an identity key pair for X25519 and ML-KEM-768 (FIPS 203), shared
by its own devices; the engine only stores the public halves. Session keys mix an ephemeral X25519 exchange,
a static X25519 exchange that authenticates the sender, and an ML-KEM-768
encapsulation, through HKDF-SHA-256. An attacker who records traffic today must
break both X25519 and ML-KEM to read it later. Payloads use AES-256-GCM. A group's
key is sealed the same way for each member.

Every device writes with session keys of its own, and each message carries the key
exchange, so any device of the recipient can read it. A second, separate seal gives
the sender's other devices the key of that one message, and proves to them that it
came from the account.

To link a device, the new one publishes a one-time X25519 and ML-KEM-768 key that is
authenticated with the code. The code itself is stretched with a deliberately slow
function and also goes into the key that protects the transfer. A backup is
encrypted in parts with AES-256-GCM under a key derived from the 160-bit recovery key.

The first key seen for a contact is trusted. If it changes, messages pause until
you review and accept the new one. Tap the lock in a chat to compare **safety
numbers** and mark a contact as verified.

What this does not do:

- There is no per-message ratchet. Someone who extracts the keys from a device can
  read messages sent under them, including recorded ones.
- Authentication relies on X25519, so it is not post-quantum. An attacker would
  need a quantum computer at the time of the conversation, not afterwards.
- Direct call media uses WebRTC's DTLS-SRTP between the two devices, with its
  fingerprints authenticated by the encrypted chat. That key exchange is classical.
- Group call audio and video is decrypted and forwarded by the engine's SFU, so
  whoever runs the server could access it.
- The engine sees who talks to whom, when, and how much. It also knows when a
  scheduled message is due and that a silent update, such as a reaction, was sent.
- Deleting a message for everyone asks the other devices to remove it. Someone may
  have read or copied it first, and a modified client can ignore the request.
- When someone leaves a group, its key is replaced once the owner's device is next
  online. Until then the engine alone keeps them out.
- Disappearing messages rely on every device removing them. Anyone can copy or
  photograph a message first, and the server keeps undelivered ones for 30 days.
- App lock hides Peep from someone holding your unlocked device. It does not add
  encryption to what is stored.
- A device that you sign out receives nothing more, but keeps what it has,
  including the account's keys. If it was stolen, change your password, then sign
  in on a new device and choose **Start fresh** to replace the keys.
- The ML-KEM code is a pure Dart package that has not been independently audited.
  `test/crypto_test.dart` checks it against vectors from another implementation.

Versions before this protocol used a different, incompatible key exchange. Both
people need to update, and messages still waiting in the old format cannot be read.
A group from an older version gets a new key when its owner next opens Peep.

## Everyday controls

- Each direct and group conversation keeps its own unsent draft for the current
  signed-in session, including cursor position. Leaving and reopening a chat
  restores it; sending clears it. Drafts are kept in memory and disappear after
  sign-out, app restart, or browser reload.
- On desktop, **Enter** sends and **Shift+Enter** inserts a line. Sending keeps
  the composer focused. Input methods can finish composing before a send.
- Incoming messages follow the latest view when you are already there. While
  reading earlier messages, they leave your position alone and show a new-message
  count. **Jump to latest** catches up.
- **Search messages** filters the open conversation by text, attachment name,
  or sender. **Ctrl/Cmd+F** opens it and **Escape** closes it. Closing search
  restores your previous reading position.
- Sent messages show whether they are waiting, sent, delivered or read, and the
  chat shows when the other person is typing.
- The clock beside **Send** schedules a message, up to a year ahead, and files
  offer **Send later** before they are sent. The
  engine holds the encrypted message and delivers it on time, even when Peep is
  closed. The strip above the composer lists what is waiting, to send now or
  delete. If the contact changes devices, waiting messages can only be read there
  once you have accepted the new key.
- Each message's menu offers reactions, **Reply**, **Forward**, **Star**, **Copy
  message** and **Delete**, plus **Edit** for your own text. Long press on touch
  screens. Tapping the quote in a reply goes to the original.
- The microphone records a voice message of up to five minutes.
- `*bold*`, `_italic_`, `~struck~` and `` `code` `` are formatted, and web links open.
- **Disappearing messages**, in a chat's menu, removes new messages from every
  device after between five minutes and 30 days. The time counts from sending on
  your device and from arrival on theirs.
- Long press or right-click a chat to pin, mute, archive, block or delete it.
  Muted chats still count unread messages but do not notify. Archived chats come
  back when something new arrives, unless they are muted. Blocked people are not
  told; what they send is dropped.
- Tap a group's name for its members. Anyone can rename it, add people or leave;
  the owner can remove others. New members do not see earlier messages.
- The inbox search also looks through the messages of every chat. **Settings**
  has **Starred messages**, **Blocked people** and **App lock**.
- **Settings → Appearance** changes the theme, color, message size and chat
  background. **Settings** also turns read receipts and the typing indicator off.
  These choices stay on the device.
- **Ctrl/Cmd+K** focuses inbox search. **Escape** clears it; **Reset filters**
  recovers from an empty search/unread view. Refresh and attachment actions
  prevent duplicate requests while pending.
- Call shortcuts: **M** toggles the microphone, **V** the camera, **F** expands
  video, **G** switches layout, and **Escape** exits expanded video. The keyboard
  button lists them on desktop. A reminder stays visible while muted.
- Media settings show unsaved edits, offer **Restore defaults**, and confirm a
  successful save. Screen-only defaults preserve camera and audio preferences.
- Button press, icon, tab, and ringing transitions respect reduced motion.

## Call and media preferences

Incoming calls have an accept/decline screen; outgoing calls show ringing and
can be canceled. An unanswered direct call times out after 60 seconds. Completed
calls show the outcome and conversation duration, with **Call again** (or
**Rejoin call** for groups) and **Back to chat**. Call history records incoming
and outgoing outcomes; ringing time is excluded from the duration.

Tap a video tile to expand it within the app. Pinch or scroll to zoom up to 4×,
drag to pan, double-tap to toggle 2× zoom, or use the zoom/reset buttons. Escape,
the exit button, or system Back restores the participant layout. The expanded
view also closes when that participant's video stops. Direct calls show the
other person with a compact self preview; the layout switch enables balanced
tiles, and group grids adapt to the available space.

Open **Settings → Call & media quality**, or the tuning button in a conversation
or call. Preferences are saved on this device and shared by direct and group calls.

- Data saver, balanced, and high-quality presets.
- Preferred video and audio codecs discovered from the device's WebRTC capabilities.
- Video capture resolution: 360p, 480p, 720p, or 1080p.
- Camera and screen frame-rate limits: every whole value from 1–60 fps.
- Separate screen resolution: original size, 720p, 1080p, 1440p, or 4K.
- Screen bitrate ceiling: 100–20000 kbps; numeric entry supports exact values.
- In-call screen controls: start/stop, pause/resume, change source, and screen quality.
  Canceling a replacement source selection preserves the existing share.
- Camera bitrate ceiling: 250–8000 kbps; audio: 24–256 kbps. All bitrate
  controls accept exact numeric values as well as sliders.
- Audio capture quality requests: 16 or 48 kHz, mono or stereo.
- Echo cancellation, noise suppression, and automatic gain control.

Bitrate and frame-rate limits apply to current outgoing senders. Codec preferences
apply during the next offer/answer negotiation. Camera resolution changes apply
when the camera is acquired again. Screen capture constraints apply live on web;
on native devices, select the source again to apply a new capture resolution.
Pausing disables the screen video sender and track while microphone audio stays
active. Camera and screen settings are saved independently. Audio capture and processing changes apply
when a new microphone track is acquired, usually in the next call. Native capture
support varies by platform; settings are requests rather than guaranteed formats.

Compatible codecs remain available as fallbacks. The remote peer or group server,
hardware, and network conditions determine actual delivered quality. A bitrate
ceiling controls outgoing media, not incoming bandwidth. The implementation uses
[`setCodecPreferences` and sender `setParameters`](https://www.w3.org/TR/webrtc/)
rather than editing codec lists in SDP.

## Code organization

- `lib/main.dart`: chooses the screen to show and owns the text fields.
- `lib/app/`: the controller for the session, open conversation and calls, app
  lock, and remembered preferences.
- `lib/account/`: linked devices, backups, and the archive both are made of.
- `lib/crypto/`: identities, key exchange, sessions, and contact trust.
- `lib/messaging/`: platform-independent messaging: queueing, delivery, receipts,
  attachments, group keys, and reconnection.
- `lib/services/peep_api.dart`: the engine's HTTP API.
- `lib/peer.dart`: the conditional export selecting native, web, or stub transport.
- `lib/ui/`: account, inbox, conversation, call, and media-settings screens, plus
  the shared theme, branding, and avatars. Screens communicate through callbacks.
- `lib/media/`: immutable preferences, local persistence, codec ordering, and
  platform-specific WebRTC codec/sender configuration.
- `lib/models/conversation_id.dart`: canonical direct-conversation identifiers.
- `lib/models/call_session.dart`: call outcomes, direction, and duration tracking.
- `lib/storage/`: secure local message-history storage.
- `../peep-engine/src/`: HTTP and WebSocket front end, stores for accounts, groups,
  keys, devices, backups, blocks, mailboxes and scheduled messages, and the SFU.
- `android/app/src/main/kotlin/`: notifications, inline replies, and screen sharing.

Keep native, web, and stub APIs aligned when changing platform-facing features.
Presentation code should depend on `peer.dart` rather than repeating conditional
imports. Do not put sample conversations into the production application.

## Verify changes

```sh
(cd ../peep-engine && cargo test && cargo build)
flutter analyze
flutter test
flutter build web --release
flutter build apk --debug
```

`test/engine_test.dart` and `test/devices_test.dart` run real clients against the
engine binary built above and are skipped if it is missing. `test/alignment_test.dart` measures
whether icons and the text beside them line up on every screen and sheet, so add new
ones there. Other tests cover encryption, inbox navigation/search, group-creation errors, account
validation, call participants, the composer, media presets, codec fallbacks, and
preservation of negotiated sender parameters.

A separate development gallery uses sample data and the real screen widgets:

```sh
flutter run -d web-server -t tool/ui_preview.dart --web-port 8899
```

For a browser WebRTC loopback check without camera or microphone access:

```sh
flutter run -d web-server -t tool/media_smoke.dart --web-port 8898
```

Open the printed URL. The check creates synthetic video/audio, establishes a local
peer connection, verifies preferred-codec ordering and sender limits, then changes
bitrate and frame-rate limits on the negotiated connection. It releases its tracks
and connections after completion. This does not validate physical-device capture
or a production SFU/network deployment.

For headed testing of the real application with synthetic devices:

```sh
flutter run -d web-server -t tool/headed_qa.dart --web-port 8902 \
  --dart-define=PEEP_SIGNALING_URL=ws://127.0.0.1:8877/ws
```

Use an isolated engine database and separate browser origins/ports for each test
account. This entrypoint replaces browser capture with generated audio/video,
keeps the production UI and transports, and displays a QA banner. Add
`?media=denied` to reject the first capture request, `?media=missing` to reject
every request, or `?media=missing-video` to allow audio and reject camera/screen
capture. It never requests a physical camera or microphone. The production
entrypoint remains `lib/main.dart`.
