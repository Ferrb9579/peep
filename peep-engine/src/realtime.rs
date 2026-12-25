//! Live WebSocket rooms: call signaling, group relay and mailbox delivery.

use std::{
    collections::{HashMap, HashSet},
    io,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};

use serde_json::{Value, json};
use tokio::{
    io::AsyncWriteExt,
    net::{
        TcpStream,
        tcp::{OwnedReadHalf, OwnedWriteHalf},
    },
    sync::{Mutex, mpsc},
    time::{interval, timeout},
};

use crate::{
    AppState,
    auth::normalize_username,
    db::{forbidden, invalid, not_found, unix_seconds},
    devices::{NO_DEVICE, Recipient},
    http::{Request, Response},
    mailbox::direct_room,
    schedule::Target,
    websocket::{Incoming, MessageReader, Outgoing, accept_key, write_message},
};

/// Orders devices by when they were opened or last used.
static NEXT_RANK: AtomicU64 = AtomicU64::new(1);

const PING_INTERVAL: Duration = Duration::from_secs(25);
const IDLE_TIMEOUT: Duration = Duration::from_secs(70);
const WRITE_TIMEOUT: Duration = Duration::from_secs(20);

type PeerSender = mpsc::UnboundedSender<Outgoing>;
type RoomMap = HashMap<String, HashMap<String, Peer>>;

/// One device in one room.
#[derive(Clone)]
struct Peer {
    username: String,
    device: String,
    tx: PeerSender,
    /// Higher for devices that were opened or used more recently.
    rank: u64,
    /// Set during a call, which must not move to another device.
    held: bool,
}

/// Who wrote something, and on which of their devices.
#[derive(Clone, Copy)]
pub struct Sender<'a> {
    username: &'a str,
    device: &'a str,
}

impl<'a> Sender<'a> {
    /// Not from one of the devices, so all of them need a copy.
    pub fn outside(username: &'a str) -> Self {
        Self {
            username,
            device: NO_DEVICE,
        }
    }
}

/// Everyone currently connected, keyed by room and then by peer.
#[derive(Clone, Default)]
pub struct Hub {
    rooms: Arc<Mutex<RoomMap>>,
}

/// What an authenticated socket is allowed to see and send.
#[derive(Clone, Debug, PartialEq)]
enum Channel {
    /// Content-free announcements for one account.
    Notify,
    Direct {
        contact: String,
    },
    Group {
        id: String,
    },
}

struct Connection {
    username: String,
    device: String,
    /// Unique within the room. Devices may hold several `Notify` sockets.
    peer: String,
    room: String,
    channel: Channel,
}

impl Hub {
    pub async fn broadcast_group(&self, group_id: &str, sender: &str, message: Value) {
        let rooms = self.rooms.lock().await;
        broadcast(&rooms, &group_room(group_id), sender, &message.to_string());
    }

    /// Tells everyone in `members` that a group they know about changed.
    pub async fn group_changed(&self, group_id: &str, members: &[String]) {
        let event = json!({"type": "group-changed", "group": group_id});
        for member in members {
            self.notify(member, &event).await;
        }
    }

    /// Stops relaying a group to a former member who still has it open.
    pub async fn leave_group(&self, group_id: &str, username: &str) {
        self.disconnect(&group_room(group_id), username).await;
    }

    /// Hides `contact` from someone they just blocked.
    pub async fn block(&self, contact: &str, blocked: &str) {
        self.disconnect(&direct_room(contact, blocked), blocked)
            .await;
    }

    async fn disconnect(&self, room: &str, username: &str) {
        let mut rooms = self.rooms.lock().await;
        for (key, tx) in connections(&rooms, room, |peer| peer.username == username) {
            leave(&mut rooms, room, &key, &tx);
        }
    }

    /// Ends the connections of devices that were signed out, and tells
    /// everyone talking to `username` how many devices there are now.
    pub async fn devices_removed(&self, state: &AppState, username: &str, removed: &[String]) {
        let mut rooms = self.rooms.lock().await;
        let names: Vec<String> = rooms.keys().cloned().collect();
        for room in names {
            let gone = connections(&rooms, &room, |peer| {
                peer.username == username && removed.contains(&peer.device)
            });
            for (key, tx) in gone {
                leave(&mut rooms, &room, &key, &tx);
                let _ = tx.send(Outgoing::Close);
            }
            if is_direct_room_of(&room, username) {
                let event = json!({"type": "devices", "single": is_single(state, &room)});
                broadcast(&rooms, &room, "", &event.to_string());
            }
        }
        broadcast(
            &rooms,
            &notify_room(username),
            "",
            &json!({"type": "devices-changed"}).to_string(),
        );
    }

    pub async fn notify(&self, username: &str, event: &Value) {
        let rooms = self.rooms.lock().await;
        broadcast(&rooms, &notify_room(username), "", &event.to_string());
    }
}

/// Hands a stored frame to the devices that have the conversation open and
/// announces it to the others.
fn deliver(
    rooms: &RoomMap,
    room: &str,
    sender: &str,
    recipients: &[Recipient],
    frame: &str,
    announcement: Option<&Value>,
) {
    let synced = json!({"type": "mailbox-synced"}).to_string();
    let announcement = announcement.map(Value::to_string);
    for (username, device) in recipients {
        let delivered = rooms
            .get(room)
            .and_then(|peers| peers.get(&peer_key(username, device)))
            .is_some_and(|peer| peer.tx.send(Outgoing::Text(frame.to_string())).is_ok());
        let Some(announcement) = announcement.as_ref().filter(|_| !delivered) else {
            continue;
        };
        // What the user wrote themselves is no reason for a notification.
        let event = if username == sender {
            &synced
        } else {
            announcement
        };
        for peer in rooms.get(&notify_room(username)).into_iter().flatten() {
            if peer.1.device == *device {
                let _ = peer.1.tx.send(Outgoing::Text(event.clone()));
            }
        }
    }
}

/// Stores an encrypted direct payload for the recipient's devices and for the
/// sender's other ones.
pub async fn store_direct(
    state: &AppState,
    sender: Sender<'_>,
    recipient: &str,
    payload: &Value,
    silent: bool,
) -> io::Result<()> {
    let username = sender.username;
    // The sender is not told that they are blocked, so that blocking has no
    // consequences.
    let mut recipients = if state.blocks.is_blocked(recipient, username)? {
        Vec::new()
    } else {
        state.devices.queues(recipient)?
    };
    recipients.extend(state.devices.others(username, sender.device)?);
    if recipients.is_empty() {
        return Ok(());
    }
    let room = direct_room(username, recipient);
    let rooms = state.hub.rooms.lock().await;
    let frame = state
        .mailbox
        .store(&room, username, payload, silent, &recipients)?;
    let event = json!({"type": "mailbox-ready", "room": room, "from": username});
    deliver(
        &rooms,
        &room,
        username,
        &recipients,
        &frame,
        (!silent).then_some(&event),
    );
    Ok(())
}

pub async fn serve(mut stream: TcpStream, request: &Request, state: AppState) -> io::Result<()> {
    let connection = match authorize(request, &state) {
        Ok(Some(connection)) => connection,
        Ok(None) => {
            return Response::error(401, "auth token is invalid")
                .write(&mut stream)
                .await;
        }
        Err(error) => return Response::from(error).write(&mut stream).await,
    };
    let Some(key) = request.header("sec-websocket-key") else {
        return Response::error(400, "missing websocket key")
            .write(&mut stream)
            .await;
    };
    let response = format!(
        "HTTP/1.1 101 Switching Protocols\r\n\
         Upgrade: websocket\r\n\
         Connection: Upgrade\r\n\
         Sec-WebSocket-Accept: {}\r\n\r\n",
        accept_key(key)
    );
    stream.write_all(response.as_bytes()).await?;

    let (reader, writer) = stream.into_split();
    let (tx, rx) = mpsc::unbounded_channel();
    join(&state, &connection, &tx).await?;
    let result = tokio::select! {
        result = read_loop(reader, &state, &connection, &tx) => result,
        result = write_loop(writer, rx) => result,
    };
    let mut rooms = state.hub.rooms.lock().await;
    leave(&mut rooms, &connection.room, &connection.peer, &tx);
    result
}

/// Every socket needs a valid session. Returns `None` when it has none.
fn authorize(request: &Request, state: &AppState) -> io::Result<Option<Connection>> {
    static NEXT_WATCHER: AtomicU64 = AtomicU64::new(0);

    let Some(token) = request.query("token") else {
        return Ok(None);
    };
    let Some(session) = state.auth.session(&token)? else {
        return Ok(None);
    };
    if !session.linked {
        return Err(forbidden("finish setting up this device first"));
    }
    let username = session.username;
    let device = session.device;

    if request.query("watch").as_deref() == Some("1") {
        let watcher = NEXT_WATCHER.fetch_add(1, Ordering::Relaxed);
        return Ok(Some(Connection {
            peer: format!("{username}#{watcher}"),
            device,
            room: notify_room(&username),
            channel: Channel::Notify,
            username,
        }));
    }
    if let Some(id) = request.query("group") {
        state.groups.require_member(&username, &id)?;
        return Ok(Some(Connection {
            peer: peer_key(&username, &device),
            device,
            room: group_room(&id),
            channel: Channel::Group { id },
            username,
        }));
    }
    let contact = request
        .query("contact")
        .ok_or_else(|| invalid("contact username is required"))?;
    let contact = normalize_username(&contact)?;
    if contact == username {
        return Err(invalid("choose another username to contact"));
    }
    if !state.auth.user_exists(&contact)? {
        return Err(not_found("contact username does not exist"));
    }
    // Someone who was blocked waits in a room of their own, where the contact
    // never appears.
    let room = if state.blocks.is_blocked(&contact, &username)? {
        format!("blocked:{username}>{contact}")
    } else {
        direct_room(&username, &contact)
    };
    Ok(Some(Connection {
        peer: peer_key(&username, &device),
        device,
        room,
        channel: Channel::Direct { contact },
        username,
    }))
}

async fn join(state: &AppState, connection: &Connection, tx: &PeerSender) -> io::Result<()> {
    // Queue the backlog under the room lock: anything stored afterwards is
    // pushed live behind it, so acknowledgements always arrive in order.
    let mut rooms = state.hub.rooms.lock().await;
    let (room, username, device) = (&connection.room, &connection.username, &connection.device);
    let backlog = match &connection.channel {
        Channel::Notify => Vec::new(),
        Channel::Direct { .. } => state.mailbox.pending(room, username, device)?,
        Channel::Group { id } => state.mailbox.pending_group(id, username, device)?,
    };
    let direct = matches!(connection.channel, Channel::Direct { .. });
    let _ = tx.send(Outgoing::Text(
        json!({
            "type": "welcome",
            "room": room,
            "peer": username,
            "existingPeers": others_present(&rooms, room, username),
            "single": direct && is_single(state, room),
        })
        .to_string(),
    ));
    for frame in backlog {
        let _ = tx.send(Outgoing::Text(frame));
    }
    let before = active_peer(&rooms, room, username);
    rooms.entry(room.clone()).or_default().insert(
        connection.peer.clone(),
        Peer {
            username: username.clone(),
            device: device.clone(),
            tx: tx.clone(),
            rank: NEXT_RANK.fetch_add(1, Ordering::Relaxed),
            held: false,
        },
    );
    if direct {
        if active_peer(&rooms, room, username).as_ref() == Some(&connection.peer) {
            announce_active(&rooms, room, username, before.as_ref(), &connection.peer);
        } else {
            let event = json!({"type": "active", "active": false});
            let _ = tx.send(Outgoing::Text(event.to_string()));
        }
    }
    Ok(())
}

/// The device of `username` that takes part in calls and other live exchange.
/// Only one can: a direct connection has exactly two ends.
fn active_peer(rooms: &RoomMap, room: &str, username: &str) -> Option<String> {
    rooms
        .get(room)?
        .iter()
        .filter(|(_, peer)| peer.username == username)
        .max_by_key(|(_, peer)| (peer.held, peer.rank))
        .map(|(key, _)| key.clone())
}

/// `key` was just connected or chosen, so the contact has to connect to it.
fn announce_active(
    rooms: &RoomMap,
    room: &str,
    username: &str,
    before: Option<&String>,
    key: &str,
) {
    if let Some(previous) = before.filter(|previous| *previous != key) {
        let event = json!({"type": "active", "active": false});
        send_to(rooms, room, previous, &event);
    }
    let event = json!({"type": "presence", "event": "joined", "peer": username});
    broadcast(rooms, room, username, &event.to_string());
}

fn send_to(rooms: &RoomMap, room: &str, key: &str, event: &Value) {
    if let Some(peer) = rooms.get(room).and_then(|peers| peers.get(key)) {
        let _ = peer.tx.send(Outgoing::Text(event.to_string()));
    }
}

/// Makes a device the active one, unless another is in a call.
fn activate(rooms: &mut RoomMap, connection: &Connection) {
    let (room, username) = (&connection.room, &connection.username);
    let before = active_peer(rooms, room, username);
    if before.as_ref() == Some(&connection.peer) {
        return;
    }
    let Some(peers) = rooms.get_mut(room) else {
        return;
    };
    if let Some(peer) = peers.get_mut(&connection.peer) {
        peer.rank = NEXT_RANK.fetch_add(1, Ordering::Relaxed);
    }
    if active_peer(rooms, room, username).as_ref() == Some(&connection.peer) {
        become_active(rooms, room, username, &connection.peer);
        announce_active(rooms, room, username, before.as_ref(), &connection.peer);
    }
}

fn become_active(rooms: &RoomMap, room: &str, username: &str, key: &str) {
    let event = json!({
        "type": "active",
        "active": true,
        "existingPeers": others_present(rooms, room, username),
    });
    send_to(rooms, room, key, &event);
}

/// How many people other than `username` have the room open.
fn others_present(rooms: &RoomMap, room: &str, username: &str) -> usize {
    rooms
        .get(room)
        .into_iter()
        .flat_map(|peers| peers.values())
        .filter(|peer| peer.username != username)
        .map(|peer| peer.username.as_str())
        .collect::<HashSet<_>>()
        .len()
}

/// Whether both people in a direct room use one device each. Only then can
/// messages take the direct connection, which reaches a single device.
fn is_single(state: &AppState, room: &str) -> bool {
    room.split(':')
        .skip(1)
        .all(|username| state.devices.is_single(username).unwrap_or(false))
}

fn is_direct_room_of(room: &str, username: &str) -> bool {
    room.starts_with("dm:") && room.split(':').skip(1).any(|name| name == username)
}

fn connections(
    rooms: &RoomMap,
    room: &str,
    test: impl Fn(&Peer) -> bool,
) -> Vec<(String, PeerSender)> {
    rooms
        .get(room)
        .into_iter()
        .flatten()
        .filter(|(_, peer)| test(peer))
        .map(|(key, peer)| (key.clone(), peer.tx.clone()))
        .collect()
}

async fn write_loop(
    mut writer: OwnedWriteHalf,
    mut messages: mpsc::UnboundedReceiver<Outgoing>,
) -> io::Result<()> {
    let mut pings = interval(PING_INTERVAL);
    loop {
        let message = tokio::select! {
            message = messages.recv() => match message {
                Some(message) => message,
                None => return Ok(()),
            },
            _ = pings.tick() => Outgoing::Ping,
        };
        timeout(WRITE_TIMEOUT, write_message(&mut writer, &message)).await??;
        if matches!(message, Outgoing::Close) {
            return Ok(());
        }
    }
}

async fn read_loop(
    mut reader: OwnedReadHalf,
    state: &AppState,
    connection: &Connection,
    tx: &PeerSender,
) -> io::Result<()> {
    let mut messages = MessageReader::default();
    loop {
        match timeout(IDLE_TIMEOUT, messages.next(&mut reader)).await?? {
            Incoming::Close => return Ok(()),
            Incoming::Pong => {}
            Incoming::Ping(payload) => {
                let _ = tx.send(Outgoing::Pong(payload));
            }
            Incoming::Text(raw) => {
                if let Ok(Value::Object(message)) = serde_json::from_str(&raw) {
                    handle_message(state, connection, tx, Value::Object(message)).await?;
                }
            }
        }
    }
}

/// Only known message types are relayed. Server-authored types such as
/// `stored` or `presence` can therefore never be forged by a peer.
async fn handle_message(
    state: &AppState,
    connection: &Connection,
    tx: &PeerSender,
    mut message: Value,
) -> io::Result<()> {
    let kind = message["type"].as_str().unwrap_or_default().to_string();
    let silent = message["silent"] == true;
    let read = message["read"] != false;
    let (username, device) = (&connection.username, &connection.device);
    let sender = Sender { username, device };
    match (&connection.channel, kind.as_str()) {
        (Channel::Direct { contact }, "store") if message["payload"].is_object() => {
            store_direct(state, sender, contact, &message["payload"], silent).await?;
            confirm(tx, &message);
            Ok(())
        }
        (Channel::Direct { contact }, "stored-ack") => match message["upTo"].as_i64() {
            Some(up_to) => {
                let mailbox = &state.mailbox;
                if mailbox.acknowledge(&connection.room, username, device, up_to, read)? {
                    let event = json!({"type": "mailbox-read", "from": contact});
                    state.hub.notify(username, &event).await;
                }
                Ok(())
            }
            None => Ok(()),
        },
        (Channel::Group { id }, "stored-ack") => match message["upTo"].as_i64() {
            Some(up_to) => {
                let mailbox = &state.mailbox;
                if mailbox.acknowledge_group(id, username, device, up_to, read)? {
                    let event = json!({"type": "mailbox-synced"});
                    state.hub.notify(username, &event).await;
                }
                Ok(())
            }
            None => Ok(()),
        },
        (Channel::Group { id }, "group-e2ee") if message["payload"].is_object() => {
            // They may have left the group since they connected.
            state.groups.require_member(username, id)?;
            let payload = &message["payload"];
            if message["transient"] == true {
                let frame = json!({"type": "group-e2ee", "from": username, "payload": payload});
                let rooms = state.hub.rooms.lock().await;
                broadcast(&rooms, &connection.room, username, &frame.to_string());
                return Ok(());
            }
            store_group(state, sender, id, payload, silent).await?;
            confirm(tx, &message);
            Ok(())
        }
        (Channel::Direct { .. } | Channel::Group { .. }, "schedule")
            if message["payload"].is_object() =>
        {
            let target = match &connection.channel {
                Channel::Group { id } => Target::Group(id.clone()),
                Channel::Direct { contact } => Target::Direct(contact.clone()),
                Channel::Notify => return Ok(()),
            };
            let reference = message["ref"].as_str().unwrap_or_default();
            let deliver_at = message["deliverAt"].as_i64().unwrap_or_default();
            match state.schedule.add(
                username,
                reference,
                &target,
                &message["payload"],
                deliver_at,
                device,
            ) {
                Ok(()) => confirm(tx, &message),
                Err(error) if error.kind() == io::ErrorKind::InvalidInput => {
                    reject_schedule(tx, reference, &error);
                }
                Err(error) => return Err(error),
            }
            Ok(())
        }
        (Channel::Direct { .. } | Channel::Group { .. }, "schedule-part")
            if message["payload"].is_object() =>
        {
            let reference = message["ref"].as_str().unwrap_or_default();
            let part = message["part"].as_i64().unwrap_or(-1);
            match state
                .schedule
                .add_part(username, reference, part, &message["payload"])
            {
                Err(error) if error.kind() == io::ErrorKind::InvalidInput => {
                    reject_schedule(tx, reference, &error);
                    Ok(())
                }
                result => result,
            }
        }
        (Channel::Direct { .. } | Channel::Group { .. }, "unschedule") => {
            let reference = message["ref"].as_str().unwrap_or_default();
            let removed = state.schedule.remove(username, reference)?;
            let event = json!({"type": "unscheduled", "ref": reference, "removed": removed});
            let _ = tx.send(Outgoing::Text(event.to_string()));
            Ok(())
        }
        // Browsers cannot see protocol pings, so clients also check for
        // half-open connections themselves.
        (_, "ping") => {
            let _ = tx.send(Outgoing::Text(json!({"type": "pong"}).to_string()));
            Ok(())
        }
        (Channel::Direct { contact }, "offer" | "answer" | "candidate" | "live-e2ee") => {
            message["from"] = json!(username);
            let rooms = state.hub.rooms.lock().await;
            let room = &connection.room;
            if active_peer(&rooms, room, username).as_ref() == Some(&connection.peer)
                && let Some(target) = active_peer(&rooms, room, contact)
            {
                send_to(&rooms, room, &target, &message);
            }
            Ok(())
        }
        (Channel::Direct { .. }, "activate") => {
            activate(&mut *state.hub.rooms.lock().await, connection);
            Ok(())
        }
        (Channel::Direct { .. }, "hold") => {
            let mut rooms = state.hub.rooms.lock().await;
            if let Some(peer) = rooms
                .get_mut(&connection.room)
                .and_then(|peers| peers.get_mut(&connection.peer))
            {
                peer.held = message["held"] == true;
            }
            Ok(())
        }
        (Channel::Group { .. }, "conference-refresh") => {
            message["from"] = json!(username);
            let rooms = state.hub.rooms.lock().await;
            broadcast(&rooms, &connection.room, username, &message.to_string());
            Ok(())
        }
        _ => Ok(()),
    }
}

/// Tells a sender that the message they tagged with `ref` is safely stored.
fn confirm(tx: &PeerSender, message: &Value) {
    if message["ref"].is_string() {
        let event = json!({"type": "store-ack", "ref": message["ref"]});
        let _ = tx.send(Outgoing::Text(event.to_string()));
    }
}

fn reject_schedule(tx: &PeerSender, reference: &str, error: &io::Error) {
    let event = json!({
        "type": "schedule-rejected",
        "ref": reference,
        "error": error.to_string(),
    });
    let _ = tx.send(Outgoing::Text(event.to_string()));
}

/// Stores a copy for every other member and the sender's other devices, until
/// they acknowledge it.
async fn store_group(
    state: &AppState,
    sender: Sender<'_>,
    group_id: &str,
    payload: &Value,
    silent: bool,
) -> io::Result<()> {
    let username = sender.username;
    // Keep the lock while storing so nobody can join between the two steps
    // and receive the message twice or out of order.
    let rooms = state.hub.rooms.lock().await;
    let mut recipients = state.devices.others(username, sender.device)?;
    for member in state.groups.members(group_id)? {
        if member != username {
            recipients.extend(state.devices.queues(&member)?);
        }
    }
    let frame = state
        .mailbox
        .store_group(group_id, username, payload, silent, &recipients)?;
    let event = json!({"type": "group-mailbox-ready", "group": group_id, "from": username});
    deliver(
        &rooms,
        &group_room(group_id),
        username,
        &recipients,
        &frame,
        (!silent).then_some(&event),
    );
    Ok(())
}

/// Moves everything that is due into the mailbox. A crash in between delivers
/// a message twice, which recipients recognize by its identifier.
pub async fn deliver_scheduled(state: &AppState) -> io::Result<()> {
    for message in state.schedule.due(unix_seconds())? {
        let payload = &message.payload;
        let sender = Sender {
            username: &message.sender,
            device: &message.device,
        };
        let pieces = message.parts.iter().map(|part| (part, true));
        for (payload, silent) in pieces.chain([(payload, false)]) {
            match &message.target {
                Target::Direct(contact) => {
                    store_direct(state, sender, contact, payload, silent).await?;
                }
                // Unless they left the group in the meantime.
                Target::Group(id) if state.groups.require_member(sender.username, id).is_ok() => {
                    store_group(state, sender, id, payload, silent).await?;
                }
                Target::Group(_) => {}
            }
        }
        state.schedule.remove(sender.username, &message.reference)?;
    }
    Ok(())
}

fn group_room(group_id: &str) -> String {
    format!("group:{group_id}")
}

fn notify_room(username: &str) -> String {
    format!("notify:{username}")
}

/// Usernames cannot contain '/'.
fn peer_key(username: &str, device: &str) -> String {
    format!("{username}/{device}")
}

/// Sends to everyone in a room except the devices of `sender`.
fn broadcast(rooms: &RoomMap, room: &str, sender: &str, message: &str) {
    for peer in rooms.get(room).into_iter().flat_map(|peers| peers.values()) {
        if peer.username != sender {
            let _ = peer.tx.send(Outgoing::Text(message.to_string()));
        }
    }
}

/// Removes a peer only when the closing socket is still the room's current
/// connection for that peer. Keep the removal and leave notification under
/// the same room lock so a reconnect cannot join between them and receive a
/// stale `left` event from its previous socket.
fn leave(rooms: &mut RoomMap, room: &str, key: &str, tx: &PeerSender) -> bool {
    let Some(username) = rooms
        .get(room)
        .and_then(|peers| peers.get(key))
        .filter(|current| current.tx.same_channel(tx))
        .map(|peer| peer.username.clone())
    else {
        return false;
    };
    let was_active = active_peer(rooms, room, &username).as_deref() == Some(key);
    if let Some(peers) = rooms.get_mut(room) {
        peers.remove(key);
        if peers.is_empty() {
            rooms.remove(room);
            return true;
        }
    }
    if !was_active || room.starts_with("notify:") {
        return true;
    }
    match active_peer(rooms, room, &username) {
        // Another device takes over.
        Some(next) if room.starts_with("dm:") => {
            become_active(rooms, room, &username, &next);
            announce_active(rooms, room, &username, None, &next);
        }
        Some(_) => {}
        None => {
            let event = json!({"type": "presence", "event": "left", "peer": username});
            broadcast(rooms, room, &username, &event.to_string());
        }
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stale_socket_close_does_not_remove_or_announce_replacement_peer() {
        let peer = |username: &str, tx: &PeerSender| Peer {
            username: username.into(),
            device: "1".into(),
            tx: tx.clone(),
            rank: 0,
            held: false,
        };
        let (old_sender, _old_receiver) = mpsc::unbounded_channel();
        let (replacement_sender, _replacement_receiver) = mpsc::unbounded_channel();
        let (alice_sender, mut alice_receiver) = mpsc::unbounded_channel();
        let room = "dm:alice:bob";
        let mut rooms: RoomMap = HashMap::from([(
            room.to_string(),
            HashMap::from([
                ("alice/1".to_string(), peer("alice", &alice_sender)),
                ("bob/1".to_string(), peer("bob", &replacement_sender)),
            ]),
        )]);

        assert!(!leave(&mut rooms, room, "bob/1", &old_sender));
        assert!(rooms[room]["bob/1"].tx.same_channel(&replacement_sender));
        assert!(alice_receiver.try_recv().is_err());

        assert!(leave(&mut rooms, room, "bob/1", &replacement_sender));
        let Ok(Outgoing::Text(left)) = alice_receiver.try_recv() else {
            panic!("current close notifies peers");
        };
        let left: Value = serde_json::from_str(&left).expect("leave notification is JSON");
        assert_eq!(left["type"], "presence");
        assert_eq!(left["event"], "left");
        assert_eq!(left["peer"], "bob");
        assert!(!rooms[room].contains_key("bob/1"));
    }

    struct Client {
        reader: OwnedReadHalf,
        writer: OwnedWriteHalf,
    }

    impl Client {
        async fn open(address: std::net::SocketAddr, query: &str) -> (String, Self) {
            use tokio::io::AsyncReadExt;
            let mut stream = TcpStream::connect(address).await.unwrap();
            let request = format!(
                "GET /ws?{query} HTTP/1.1\r\nUpgrade: websocket\r\nSec-WebSocket-Key: a\r\n\r\n"
            );
            stream.write_all(request.as_bytes()).await.unwrap();
            let mut head = Vec::new();
            while !head.ends_with(b"\r\n\r\n") {
                head.push(stream.read_u8().await.unwrap());
            }
            let (reader, writer) = stream.into_split();
            let status = String::from_utf8(head).unwrap()[9..12].to_string();
            (status, Self { reader, writer })
        }

        async fn send(&mut self, message: Value) {
            let bytes = message.to_string().into_bytes();
            let mut frame = vec![0x81, 0xfe];
            frame.extend((bytes.len() as u16).to_be_bytes());
            frame.extend([0; 4]);
            frame.extend(bytes);
            self.writer.write_all(&frame).await.unwrap();
        }

        /// Next message of the wanted type, skipping everything else.
        async fn receive(&mut self, kind: &str) -> Value {
            use tokio::io::AsyncReadExt;
            timeout(Duration::from_secs(5), async {
                loop {
                    let opcode = self.reader.read_u8().await.unwrap() & 0x0f;
                    let length = match self.reader.read_u8().await.unwrap() {
                        126 => self.reader.read_u16().await.unwrap() as usize,
                        short => short as usize,
                    };
                    let mut payload = vec![0; length];
                    self.reader.read_exact(&mut payload).await.unwrap();
                    if opcode != 0x1 {
                        continue;
                    }
                    let message: Value = serde_json::from_slice(&payload).unwrap();
                    if message["type"] == kind {
                        return message;
                    }
                }
            })
            .await
            .unwrap_or_else(|_| panic!("no {kind} message arrived"))
        }
    }

    async fn server() -> (std::net::SocketAddr, AppState) {
        let state = AppState::new(crate::db::Database::open(":memory:").unwrap()).unwrap();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        tokio::spawn(crate::accept_loop(listener, state.clone()));
        (address, state)
    }

    fn register(state: &AppState, username: &str) -> String {
        let email = format!("{username}@example.com");
        let session = state
            .auth
            .register(&email, username, "password123", "")
            .unwrap();
        publish(state, username, &session.device);
        session.token
    }

    fn publish(state: &AppState, username: &str, device: &str) {
        state
            .devices
            .publish_identity(username, device, "key", false)
            .unwrap();
    }

    /// Signs in on another device that has the account's key.
    fn second_device(state: &AppState, username: &str) -> String {
        let login = state.auth.login(username, "password123", "").unwrap();
        let session = login.unwrap();
        publish(state, username, &session.device);
        session.token
    }

    fn device(state: &AppState, token: &str) -> String {
        state.auth.session(token).unwrap().unwrap().device
    }

    #[tokio::test]
    async fn anonymous_sockets_cannot_reach_someone_elses_mailbox() {
        let (address, _) = server().await;
        for query in ["room=dm:alice:bob&peer=bob", "token=nope&contact=bob"] {
            assert_eq!(Client::open(address, query).await.0, "401");
        }
    }

    #[tokio::test]
    async fn direct_messages_wait_for_acknowledgement_and_cannot_be_forged() {
        let (address, state) = server().await;
        let alice = register(&state, "alice");
        let token = register(&state, "bob");
        let (_, mut watcher) = Client::open(address, &format!("token={token}&watch=1")).await;
        watcher.receive("welcome").await;
        let (_, mut sender) = Client::open(address, &format!("token={alice}&contact=bob")).await;
        sender
            .send(json!({"type": "store", "payload": {"n": 1}}))
            .await;
        assert_eq!(watcher.receive("mailbox-ready").await["from"], "alice");

        // Dropped before acknowledging: the message is delivered again.
        for _ in 0..2 {
            let (_, mut bob) = Client::open(address, &format!("token={token}&contact=alice")).await;
            assert_eq!(bob.receive("stored").await["payload"]["n"], 1);
        }
        let (_, mut bob) = Client::open(address, &format!("token={token}&contact=alice")).await;
        let first = bob.receive("stored").await;
        // A stored message reaches an open conversation without reconnecting,
        // and forged server messages are dropped on the way.
        sender
            .send(json!({"type": "stored", "id": 9, "payload": {"n": "forged"}}))
            .await;
        sender
            .send(json!({"type": "store", "payload": {"n": 2}}))
            .await;
        let second = bob.receive("stored").await;
        assert_eq!(second["payload"]["n"], 2);
        bob.send(json!({"type": "stored-ack", "upTo": first["id"]}))
            .await;
        let device = device(&state, &token);
        for _ in 0..100 {
            if state
                .mailbox
                .pending("dm:alice:bob", "bob", &device)
                .unwrap()
                .len()
                == 1
            {
                return;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        panic!("acknowledged message was not deleted");
    }

    #[tokio::test]
    async fn group_messages_reach_present_and_absent_members() {
        let (address, state) = server().await;
        let tokens = ["alice", "bob", "carol"].map(|name| register(&state, name));
        let group = state
            .groups
            .create("alice", "Trio", &["bob".into(), "carol".into()])
            .unwrap()
            .id;
        let outsider = register(&state, "mallory");
        let (status, _) = Client::open(address, &format!("token={outsider}&group={group}")).await;
        assert_eq!(status, "403");

        let query = |index: usize| format!("token={}&group={group}", tokens[index]);
        let (_, mut alice) = Client::open(address, &query(0)).await;
        let (_, mut bob) = Client::open(address, &query(1)).await;
        bob.receive("welcome").await;
        alice
            .send(json!({"type": "group-e2ee", "payload": {"n": 0}, "transient": true}))
            .await;
        alice
            .send(json!({"type": "group-e2ee", "payload": {"n": 1}, "ref": "one"}))
            .await;
        assert_eq!(alice.receive("store-ack").await["ref"], "one");
        assert_eq!(bob.receive("group-e2ee").await["payload"]["n"], 0);
        let live = bob.receive("group-stored").await;
        assert_eq!(live["from"], "alice");
        assert_eq!(live["payload"]["n"], 1);
        bob.send(json!({"type": "stored-ack", "upTo": live["id"]}))
            .await;
        bob.send(json!({"type": "ping"})).await;
        bob.receive("pong").await;

        let (_, mut carol) = Client::open(address, &query(2)).await;
        assert_eq!(carol.receive("group-stored").await["payload"]["n"], 1);
        assert_eq!(
            state
                .groups
                .list_for_user("carol", &device(&state, &tokens[2]))
                .unwrap()[0]
                .unread_count,
            1
        );
        assert_eq!(
            state
                .groups
                .list_for_user("bob", &device(&state, &tokens[1]))
                .unwrap()[0]
                .unread_count,
            0
        );
    }

    #[tokio::test]
    async fn blocked_people_are_ignored_without_noticing() {
        let (address, state) = server().await;
        let alice = register(&state, "alice");
        let bob = register(&state, "bob");
        let query = format!("token={bob}&contact=alice");
        let (_, mut watcher) = Client::open(address, &format!("token={alice}&contact=bob")).await;
        watcher.receive("welcome").await;
        let (_, mut open) = Client::open(address, &query).await;
        assert_eq!(watcher.receive("presence").await["event"], "joined");
        state.blocks.set("alice", "bob", true).unwrap();
        state.hub.block("alice", "bob").await;
        assert_eq!(watcher.receive("presence").await["event"], "left");

        let (_, mut again) = Client::open(address, &query).await;
        assert_eq!(again.receive("welcome").await["existingPeers"], 0);
        for client in [&mut open, &mut again] {
            client
                .send(json!({"type": "store", "payload": {}, "ref": "x"}))
                .await;
            client.receive("store-ack").await;
        }
        assert!(
            state
                .mailbox
                .list_for_peer("alice", &device(&state, &alice))
                .unwrap()
                .is_empty()
        );
    }

    #[tokio::test]
    async fn former_members_hear_and_say_nothing_more() {
        let (address, state) = server().await;
        let tokens = ["alice", "bob", "carol"].map(|name| register(&state, name));
        let members = ["bob".to_string(), "carol".to_string()];
        let group = state.groups.create("alice", "Trio", &members).unwrap().id;
        let query = |index: usize| format!("token={}&group={group}", tokens[index]);
        let (_, mut alice) = Client::open(address, &query(0)).await;
        let (_, mut bob) = Client::open(address, &query(1)).await;
        bob.receive("welcome").await;
        bob.send(json!({"type": "schedule", "ref": "late", "deliverAt": 0, "payload": {}}))
            .await;
        bob.receive("store-ack").await;

        state.groups.remove_member("alice", &group, "bob").unwrap();
        state.hub.leave_group(&group, "bob").await;
        deliver_scheduled(&state).await.unwrap();
        bob.send(json!({"type": "group-e2ee", "payload": {"n": "bob"}}))
            .await;
        alice
            .send(json!({"type": "group-e2ee", "payload": {"n": "alice"}, "ref": "a"}))
            .await;
        alice.receive("store-ack").await;
        assert!(
            state
                .mailbox
                .pending_group(&group, "bob", &device(&state, &tokens[1]))
                .unwrap()
                .is_empty()
        );
        let pending = state
            .mailbox
            .pending_group(&group, "carol", &device(&state, &tokens[2]))
            .unwrap();
        assert_eq!(pending.len(), 1);
        assert!(pending[0].contains("alice"));
    }

    #[tokio::test]
    async fn scheduled_messages_are_delivered_when_due_unless_cancelled() {
        let (address, state) = server().await;
        let alice = register(&state, "alice");
        let bob = register(&state, "bob");
        let (_, mut sender) = Client::open(address, &format!("token={alice}&contact=bob")).await;
        let now = unix_seconds();
        for (reference, deliver_at) in [("due", now), ("later", now + 600), ("gone", now)] {
            sender
                .send(json!({
                    "type": "schedule",
                    "ref": reference,
                    "deliverAt": deliver_at,
                    "payload": {"n": reference},
                }))
                .await;
            assert_eq!(sender.receive("store-ack").await["ref"], reference);
        }
        for removed in [true, false] {
            sender
                .send(json!({"type": "unschedule", "ref": "gone"}))
                .await;
            assert_eq!(sender.receive("unscheduled").await["removed"], removed);
        }
        sender
            .send(json!({
                "type": "schedule",
                "ref": "never",
                "deliverAt": i64::MAX,
                "payload": {},
            }))
            .await;
        assert_eq!(sender.receive("schedule-rejected").await["ref"], "never");

        let (_, mut watcher) = Client::open(address, &format!("token={bob}&watch=1")).await;
        watcher.receive("welcome").await;
        assert!(
            state
                .mailbox
                .list_for_peer("bob", &device(&state, &bob))
                .unwrap()
                .is_empty()
        );
        deliver_scheduled(&state).await.unwrap();
        deliver_scheduled(&state).await.unwrap();
        assert_eq!(watcher.receive("mailbox-ready").await["from"], "alice");
        let pending = state
            .mailbox
            .pending("dm:alice:bob", "bob", &device(&state, &bob))
            .unwrap();
        assert_eq!(pending.len(), 1);
        assert!(pending[0].contains("due"));
        assert_eq!(state.schedule.due(now + 600).unwrap().len(), 1);
    }

    #[tokio::test]
    async fn every_device_gets_messages_and_one_takes_calls() {
        let (address, state) = server().await;
        let alice = register(&state, "alice");
        let phone = register(&state, "bob");
        let to_bob = format!("token={alice}&contact=bob");
        let (_, mut sender) = Client::open(address, &to_bob).await;
        assert_eq!(sender.receive("welcome").await["single"], true);
        let laptop = second_device(&state, "bob");
        state.hub.devices_removed(&state, "bob", &[]).await;
        assert_eq!(sender.receive("devices").await["single"], false);

        let to_alice = |token: &str| format!("token={token}&contact=alice");
        let (_, mut first) = Client::open(address, &to_alice(&phone)).await;
        first.receive("welcome").await;
        assert_eq!(sender.receive("presence").await["event"], "joined");
        let (_, mut second) = Client::open(address, &to_alice(&laptop)).await;
        assert_eq!(second.receive("welcome").await["existingPeers"], 1);
        assert_eq!(first.receive("active").await["active"], false);
        assert_eq!(sender.receive("presence").await["event"], "joined");

        // Both get the message, and what the laptop writes reaches the phone.
        let store = |n: i64| json!({"type": "store", "payload": {"n": n}});
        sender.send(store(1)).await;
        let received = first.receive("stored").await;
        assert_eq!(second.receive("stored").await["id"], received["id"]);
        second.send(store(2)).await;
        let own = first.receive("stored").await;
        assert_eq!(
            (&own["from"], &own["payload"]["n"]),
            (&json!("bob"), &json!(2))
        );
        assert_eq!(sender.receive("stored").await["payload"]["n"], 2);

        // Live signals only pass between the devices in use.
        let live = |n: i64| json!({"type": "live-e2ee", "payload": {"n": n}});
        first.send(live(3)).await;
        second.send(live(4)).await;
        assert_eq!(sender.receive("live-e2ee").await["payload"]["n"], 4);
        first.send(json!({"type": "activate"})).await;
        assert_eq!(first.receive("active").await["existingPeers"], 1);
        assert_eq!(second.receive("active").await["active"], false);
        sender.send(live(5)).await;
        assert_eq!(first.receive("live-e2ee").await["payload"]["n"], 5);

        // A call stays where it is.
        first.send(json!({"type": "hold", "held": true})).await;
        first.send(json!({"type": "ping"})).await;
        first.receive("pong").await;
        second.send(json!({"type": "activate"})).await;
        second.send(json!({"type": "ping"})).await;
        second.receive("pong").await;
        sender.send(live(6)).await;
        assert_eq!(first.receive("live-e2ee").await["payload"]["n"], 6);

        // Signing the phone out hands over to the laptop.
        let removed = device(&state, &phone);
        state.devices.remove("bob", &removed).unwrap();
        state.hub.devices_removed(&state, "bob", &[removed]).await;
        assert_eq!(second.receive("active").await["active"], true);
        assert_eq!(sender.receive("devices").await["single"], true);
        assert_eq!(Client::open(address, &to_alice(&phone)).await.0, "401");
    }

    #[tokio::test]
    async fn reading_on_one_device_clears_the_others() {
        let (address, state) = server().await;
        let alice = register(&state, "alice");
        let phone = register(&state, "bob");
        let laptop = second_device(&state, "bob");
        let (_, mut watcher) = Client::open(address, &format!("token={laptop}&watch=1")).await;
        watcher.receive("welcome").await;
        let (_, mut sender) = Client::open(address, &format!("token={alice}&contact=bob")).await;
        sender.send(json!({"type": "store", "payload": {}})).await;
        watcher.receive("mailbox-ready").await;
        let laptop = device(&state, &laptop);
        let unread = || state.mailbox.list_for_peer("bob", &laptop).unwrap()[0].unread_count;
        let (_, mut reader) = Client::open(address, &format!("token={phone}&contact=alice")).await;
        let id = reader.receive("stored").await["id"].clone();
        reader
            .send(json!({"type": "stored-ack", "upTo": id, "read": false}))
            .await;
        reader.send(json!({"type": "ping"})).await;
        reader.receive("pong").await;
        assert_eq!(unread(), 1);
        reader.send(json!({"type": "stored-ack", "upTo": id})).await;
        assert_eq!(watcher.receive("mailbox-read").await["from"], "alice");
        assert_eq!(unread(), 0);
    }
}
