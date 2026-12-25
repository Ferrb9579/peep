//! Live WebSocket rooms: call signaling, group relay and mailbox delivery.

use std::{
    collections::HashMap,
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
    db::{invalid, not_found, unix_seconds},
    http::{Request, Response},
    mailbox::direct_room,
    schedule::Target,
    websocket::{Incoming, MessageReader, Outgoing, accept_key, write_message},
};

const PING_INTERVAL: Duration = Duration::from_secs(25);
const IDLE_TIMEOUT: Duration = Duration::from_secs(70);
const WRITE_TIMEOUT: Duration = Duration::from_secs(20);

type PeerSender = mpsc::UnboundedSender<Outgoing>;
type RoomMap = HashMap<String, HashMap<String, PeerSender>>;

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
    /// Unique within the room. Accounts may hold several `Notify` sockets.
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

    async fn disconnect(&self, room: &str, peer: &str) {
        let mut rooms = self.rooms.lock().await;
        let current = rooms.get(room).and_then(|peers| peers.get(peer)).cloned();
        if let Some(tx) = current {
            remove_current_peer_and_broadcast(&mut rooms, room, peer, &tx);
        }
    }

    async fn notify(&self, username: &str, event: &Value) {
        let rooms = self.rooms.lock().await;
        broadcast(&rooms, &notify_room(username), "", &event.to_string());
    }
}

/// Stores an encrypted direct payload, handing it over at once if the
/// recipient has the conversation open and announcing it otherwise.
pub async fn store_direct(
    state: &AppState,
    sender: &str,
    recipient: &str,
    payload: &Value,
    silent: bool,
) -> io::Result<()> {
    if state.blocks.is_blocked(recipient, sender)? {
        // The sender is not told, so that blocking has no consequences.
        return Ok(());
    }
    let room = direct_room(sender, recipient);
    let frame = state.mailbox.store(&room, sender, payload, silent)?;
    let delivered = {
        let rooms = state.hub.rooms.lock().await;
        rooms
            .get(&room)
            .and_then(|peers| peers.get(recipient))
            .is_some_and(|peer| peer.send(Outgoing::Text(frame)).is_ok())
    };
    if !delivered && !silent {
        let event = json!({"type": "mailbox-ready", "room": room, "from": sender});
        state.hub.notify(recipient, &event).await;
    }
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
    remove_current_peer_and_broadcast(&mut rooms, &connection.room, &connection.peer, &tx);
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
    let username = session.username;

    if request.query("watch").as_deref() == Some("1") {
        let watcher = NEXT_WATCHER.fetch_add(1, Ordering::Relaxed);
        return Ok(Some(Connection {
            peer: format!("{username}#{watcher}"),
            room: notify_room(&username),
            channel: Channel::Notify,
            username,
        }));
    }
    if let Some(id) = request.query("group") {
        state.groups.require_member(&username, &id)?;
        return Ok(Some(Connection {
            peer: username.clone(),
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
        peer: username.clone(),
        room,
        channel: Channel::Direct { contact },
        username,
    }))
}

async fn join(state: &AppState, connection: &Connection, tx: &PeerSender) -> io::Result<()> {
    // Queue the backlog under the room lock: anything stored afterwards is
    // pushed live behind it, so acknowledgements always arrive in order.
    let mut rooms = state.hub.rooms.lock().await;
    let backlog = match &connection.channel {
        Channel::Notify => Vec::new(),
        Channel::Direct { .. } => state
            .mailbox
            .pending(&connection.room, &connection.username)?,
        Channel::Group { id } => state.mailbox.pending_group(id, &connection.username)?,
    };
    let peers = rooms.entry(connection.room.clone()).or_default();
    let existing_peers = peers
        .keys()
        .filter(|peer| **peer != connection.peer)
        .count();
    let _ = tx.send(Outgoing::Text(
        json!({
            "type": "welcome",
            "room": connection.room,
            "peer": connection.username,
            "existingPeers": existing_peers,
        })
        .to_string(),
    ));
    for frame in backlog {
        let _ = tx.send(Outgoing::Text(frame));
    }
    peers.insert(connection.peer.clone(), tx.clone());
    if connection.channel != Channel::Notify {
        let event = json!({"type": "presence", "event": "joined", "peer": connection.username});
        broadcast(
            &rooms,
            &connection.room,
            &connection.peer,
            &event.to_string(),
        );
    }
    Ok(())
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
    let username = &connection.username;
    match (&connection.channel, kind.as_str()) {
        (Channel::Direct { contact }, "store") if message["payload"].is_object() => {
            store_direct(state, username, contact, &message["payload"], silent).await?;
            confirm(tx, &message);
            Ok(())
        }
        (Channel::Direct { .. }, "stored-ack") => match message["upTo"].as_i64() {
            Some(up_to) => state.mailbox.acknowledge(&connection.room, username, up_to),
            None => Ok(()),
        },
        (Channel::Group { id }, "stored-ack") => match message["upTo"].as_i64() {
            Some(up_to) => state.mailbox.acknowledge_group(id, username, up_to),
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
            store_group(state, username, id, payload, silent).await?;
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
        (Channel::Direct { .. }, "offer" | "answer" | "candidate" | "live-e2ee")
        | (Channel::Group { .. }, "conference-refresh") => {
            message["from"] = json!(username);
            let rooms = state.hub.rooms.lock().await;
            broadcast(
                &rooms,
                &connection.room,
                &connection.peer,
                &message.to_string(),
            );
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

/// Stores a copy for every other member until they acknowledge it, handing it
/// over at once to those who are present.
async fn store_group(
    state: &AppState,
    sender: &str,
    group_id: &str,
    payload: &Value,
    silent: bool,
) -> io::Result<()> {
    let room = group_room(group_id);
    let absent = {
        // Keep the lock while storing so nobody can join between the two steps
        // and receive the message twice or out of order.
        let rooms = state.hub.rooms.lock().await;
        let mut recipients = state.groups.members(group_id)?;
        recipients.retain(|member| member != sender);
        let frame = state
            .mailbox
            .store_group(group_id, sender, payload, silent, &recipients)?;
        broadcast(&rooms, &room, sender, &frame);
        let present = rooms.get(&room);
        recipients.retain(|member| !present.is_some_and(|peers| peers.contains_key(member)));
        recipients
    };
    if !silent {
        let event = json!({"type": "group-mailbox-ready", "group": group_id, "from": sender});
        for member in absent {
            state.hub.notify(&member, &event).await;
        }
    }
    Ok(())
}

/// Moves everything that is due into the mailbox. A crash in between delivers
/// a message twice, which recipients recognize by its identifier.
pub async fn deliver_scheduled(state: &AppState) -> io::Result<()> {
    for message in state.schedule.due(unix_seconds())? {
        let (sender, payload) = (&message.sender, &message.payload);
        let pieces = message.parts.iter().map(|part| (part, true));
        for (payload, silent) in pieces.chain([(payload, false)]) {
            match &message.target {
                Target::Direct(contact) => {
                    store_direct(state, sender, contact, payload, silent).await?;
                }
                // Unless they left the group in the meantime.
                Target::Group(id) if state.groups.require_member(sender, id).is_ok() => {
                    store_group(state, sender, id, payload, silent).await?;
                }
                Target::Group(_) => {}
            }
        }
        state.schedule.remove(sender, &message.reference)?;
    }
    Ok(())
}

fn group_room(group_id: &str) -> String {
    format!("group:{group_id}")
}

fn notify_room(username: &str) -> String {
    format!("notify:{username}")
}

fn broadcast(rooms: &RoomMap, room: &str, sender: &str, message: &str) {
    for (peer, tx) in rooms.get(room).into_iter().flatten() {
        if peer != sender {
            let _ = tx.send(Outgoing::Text(message.to_string()));
        }
    }
}

/// Removes a peer only when the closing socket is still the room's current
/// connection for that peer. Keep the removal and leave notification under
/// the same room lock so a reconnect cannot join between them and receive a
/// stale `left` event from its previous socket.
fn remove_current_peer_and_broadcast(
    rooms: &mut RoomMap,
    room: &str,
    peer: &str,
    tx: &PeerSender,
) -> bool {
    let Some(peers) = rooms.get_mut(room) else {
        return false;
    };
    if !peers
        .get(peer)
        .is_some_and(|current| current.same_channel(tx))
    {
        return false;
    }
    peers.remove(peer);
    if peers.is_empty() {
        rooms.remove(room);
    } else {
        let message = json!({"type": "presence", "event": "left", "peer": peer}).to_string();
        broadcast(rooms, room, peer, &message);
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stale_socket_close_does_not_remove_or_announce_replacement_peer() {
        let (old_sender, _old_receiver) = mpsc::unbounded_channel();
        let (replacement_sender, _replacement_receiver) = mpsc::unbounded_channel();
        let (alice_sender, mut alice_receiver) = mpsc::unbounded_channel();
        let mut rooms: RoomMap = HashMap::from([(
            "dm:alice:bob".to_string(),
            HashMap::from([
                ("alice".to_string(), alice_sender),
                ("bob".to_string(), replacement_sender.clone()),
            ]),
        )]);

        assert!(!remove_current_peer_and_broadcast(
            &mut rooms,
            "dm:alice:bob",
            "bob",
            &old_sender,
        ));
        assert!(rooms["dm:alice:bob"]["bob"].same_channel(&replacement_sender));
        assert!(alice_receiver.try_recv().is_err());

        assert!(remove_current_peer_and_broadcast(
            &mut rooms,
            "dm:alice:bob",
            "bob",
            &replacement_sender,
        ));
        let Ok(Outgoing::Text(leave)) = alice_receiver.try_recv() else {
            panic!("current close notifies peers");
        };
        let leave: Value = serde_json::from_str(&leave).expect("leave notification is JSON");
        assert_eq!(leave["type"], "presence");
        assert_eq!(leave["event"], "left");
        assert_eq!(leave["peer"], "bob");
        assert!(!rooms["dm:alice:bob"].contains_key("bob"));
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
        state
            .auth
            .register(&format!("{username}@example.com"), username, "password123")
            .unwrap()
            .token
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
        let bob = register(&state, "bob");
        let (_, mut watcher) = Client::open(address, &format!("token={bob}&watch=1")).await;
        watcher.receive("welcome").await;
        let (_, mut sender) = Client::open(address, &format!("token={alice}&contact=bob")).await;
        sender
            .send(json!({"type": "store", "payload": {"n": 1}}))
            .await;
        assert_eq!(watcher.receive("mailbox-ready").await["from"], "alice");

        // Dropped before acknowledging: the message is delivered again.
        for _ in 0..2 {
            let (_, mut bob) = Client::open(address, &format!("token={bob}&contact=alice")).await;
            assert_eq!(bob.receive("stored").await["payload"]["n"], 1);
        }
        let (_, mut bob) = Client::open(address, &format!("token={bob}&contact=alice")).await;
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
        for _ in 0..100 {
            if state.mailbox.pending("dm:alice:bob", "bob").unwrap().len() == 1 {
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
            state.groups.list_for_user("carol").unwrap()[0].unread_count,
            1
        );
        assert_eq!(
            state.groups.list_for_user("bob").unwrap()[0].unread_count,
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
        assert!(state.mailbox.list_for_peer("alice").unwrap().is_empty());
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
                .pending_group(&group, "bob")
                .unwrap()
                .is_empty()
        );
        let pending = state.mailbox.pending_group(&group, "carol").unwrap();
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
        assert!(state.mailbox.list_for_peer("bob").unwrap().is_empty());
        deliver_scheduled(&state).await.unwrap();
        deliver_scheduled(&state).await.unwrap();
        assert_eq!(watcher.receive("mailbox-ready").await["from"], "alice");
        let pending = state.mailbox.pending("dm:alice:bob", "bob").unwrap();
        assert_eq!(pending.len(), 1);
        assert!(pending[0].contains("due"));
        assert_eq!(state.schedule.due(now + 600).unwrap().len(), 1);
    }
}
