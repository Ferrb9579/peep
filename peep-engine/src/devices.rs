//! An account's signed-in devices, each with its own queue of messages.
//!
//! A session becomes a *linked* device once it has the account's identity
//! key. Only linked devices receive messages.

use std::io;

use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde::Serialize;

use crate::db::{Database, invalid, not_found, require_user_id, to_io_error, unix_seconds};

const MAX_DEVICES: i64 = 10;
const MAX_KEY_MATERIAL: usize = 16 * 1024;
const REQUEST_SECONDS: i64 = 10 * 60;

/// Queue of an account that has no linked device. The next one takes it over.
pub const NO_DEVICE: &str = "";

/// One queue: a username and one of their devices.
pub type Recipient = (String, String);

#[derive(Clone)]
pub struct DeviceStore {
    database: Database,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Device {
    pub id: String,
    pub name: String,
    pub created_at: i64,
    pub last_used_at: i64,
}

#[derive(Debug, Serialize)]
pub struct LinkRequest {
    pub device: String,
    pub name: String,
    pub request: String,
}

impl DeviceStore {
    pub fn new(database: Database) -> Self {
        Self { database }
    }

    /// Publishes the account's identity key and links the device that has it.
    ///
    /// A different key than the published one is refused unless `replace` is
    /// set. Replacing signs out every other device, whose ids are returned. What
    /// waited for them stays, so that this one can tell the user about
    /// messages it cannot open.
    pub fn publish_identity(
        &self,
        username: &str,
        device: &str,
        public_key: &str,
        replace: bool,
    ) -> io::Result<Vec<String>> {
        let public_key = public_key.trim();
        if public_key.is_empty() || public_key.len() > MAX_KEY_MATERIAL {
            return Err(invalid("public key is invalid"));
        }
        let mut connection = self.database.lock()?;
        let transaction = connection.transaction().map_err(to_io_error)?;
        let user_id = require_user_id(&transaction, username)?;
        let published: Option<String> = transaction
            .query_row(
                "SELECT public_key FROM identity_keys WHERE user_id = ?1",
                params![user_id],
                |row| row.get(0),
            )
            .optional()
            .map_err(to_io_error)?;
        let mut removed = Vec::new();
        if published.as_deref() != Some(public_key) {
            if published.is_some() {
                if !replace {
                    return Err(io::Error::new(
                        io::ErrorKind::AlreadyExists,
                        "this account is set up on another device",
                    ));
                }
                removed = other_sessions(&transaction, user_id, device)?;
                for id in &removed {
                    remove_session(&transaction, username, id)?;
                }
            }
            transaction
                .execute(
                    "INSERT INTO identity_keys (user_id, public_key, updated_at)
                     VALUES (?1, ?2, ?3)
                     ON CONFLICT(user_id) DO UPDATE SET
                         public_key = excluded.public_key, updated_at = excluded.updated_at",
                    params![user_id, public_key, unix_seconds()],
                )
                .map_err(to_io_error)?;
        }
        link(&transaction, username, user_id, device)?;
        transaction.commit().map_err(to_io_error)?;
        Ok(removed)
    }

    pub fn list(&self, username: &str) -> io::Result<Vec<Device>> {
        let connection = self.database.lock()?;
        let mut statement = connection
            .prepare(
                "SELECT sessions.id, name, sessions.created_at, last_used_at FROM sessions
                 JOIN users ON users.id = user_id
                 WHERE username = ?1 AND linked = 1 ORDER BY sessions.created_at",
            )
            .map_err(to_io_error)?;
        statement
            .query_map(params![username], |row| {
                Ok(Device {
                    id: row.get(0)?,
                    name: row.get(1)?,
                    created_at: row.get(2)?,
                    last_used_at: row.get(3)?,
                })
            })
            .map_err(to_io_error)?
            .collect::<Result<_, _>>()
            .map_err(to_io_error)
    }

    /// Where a message for `username` has to be queued.
    pub fn queues(&self, username: &str) -> io::Result<Vec<Recipient>> {
        let devices = linked(&*self.database.lock()?, username)?;
        Ok(if devices.is_empty() {
            vec![(username.to_string(), NO_DEVICE.to_string())]
        } else {
            devices
                .into_iter()
                .map(|device| (username.to_string(), device))
                .collect()
        })
    }

    /// The linked devices of `username` other than `origin`, which need a copy
    /// of what was written there.
    pub fn others(&self, username: &str, origin: &str) -> io::Result<Vec<Recipient>> {
        Ok(linked(&*self.database.lock()?, username)?
            .into_iter()
            .filter(|device| device != origin)
            .map(|device| (username.to_string(), device))
            .collect())
    }

    /// Whether `username` uses no more than one device.
    pub fn is_single(&self, username: &str) -> io::Result<bool> {
        Ok(linked(&*self.database.lock()?, username)?.len() < 2)
    }

    /// Signs out one device. Returns false if it was already gone.
    pub fn remove(&self, username: &str, device: &str) -> io::Result<bool> {
        let mut connection = self.database.lock()?;
        let transaction = connection.transaction().map_err(to_io_error)?;
        let owned: bool = transaction
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM sessions JOIN users ON users.id = user_id
                 WHERE sessions.id = ?1 AND username = ?2)",
                params![device, username],
                |row| row.get(0),
            )
            .map_err(to_io_error)?;
        if owned {
            remove_session(&transaction, username, device)?;
            transaction.commit().map_err(to_io_error)?;
        }
        Ok(owned)
    }

    // -------------------------------------------------------------- linking

    /// A new device asks the others for the account's keys. `request` is
    /// opaque here; a code the user types authenticates it end to end.
    pub fn request_link(&self, username: &str, device: &str, request: &str) -> io::Result<()> {
        if request.is_empty() || request.len() > MAX_KEY_MATERIAL {
            return Err(invalid("the request is invalid"));
        }
        let connection = self.database.lock()?;
        if linked(&connection, username)?.is_empty() {
            return Err(not_found("none of your devices is signed in any more"));
        }
        connection
            .execute(
                "INSERT OR REPLACE INTO link_requests (device, request, created_at, answer)
                 VALUES (?1, ?2, ?3, NULL)",
                params![device, request, unix_seconds()],
            )
            .map_err(to_io_error)?;
        Ok(())
    }

    /// Unanswered requests that have not expired.
    pub fn link_requests(&self, username: &str) -> io::Result<Vec<LinkRequest>> {
        let connection = self.database.lock()?;
        let mut statement = connection
            .prepare(
                "SELECT device, name, request FROM link_requests
                 JOIN sessions ON sessions.id = device
                 JOIN users ON users.id = user_id
                 WHERE username = ?1 AND answer IS NULL AND link_requests.created_at > ?2",
            )
            .map_err(to_io_error)?;
        statement
            .query_map(params![username, unix_seconds() - REQUEST_SECONDS], |row| {
                Ok(LinkRequest {
                    device: row.get(0)?,
                    name: row.get(1)?,
                    request: row.get(2)?,
                })
            })
            .map_err(to_io_error)?
            .collect::<Result<_, _>>()
            .map_err(to_io_error)
    }

    /// Starts queueing messages for a device that was approved, so that none
    /// is lost between copying the history and its first connection.
    pub fn accept_link(&self, username: &str, device: &str) -> io::Result<()> {
        let mut connection = self.database.lock()?;
        let transaction = connection.transaction().map_err(to_io_error)?;
        let user_id = require_request(&transaction, username, device)?;
        link(&transaction, username, user_id, device)?;
        transaction.commit().map_err(to_io_error)
    }

    pub fn answer_link(&self, username: &str, device: &str, answer: &str) -> io::Result<()> {
        if answer.is_empty() || answer.len() > MAX_KEY_MATERIAL {
            return Err(invalid("the answer is invalid"));
        }
        let connection = self.database.lock()?;
        require_request(&connection, username, device)?;
        connection
            .execute(
                "UPDATE link_requests SET answer = ?2 WHERE device = ?1",
                params![device, answer],
            )
            .map_err(to_io_error)?;
        Ok(())
    }

    /// The answer to a device's own request, once there is one.
    pub fn link_answer(&self, username: &str, device: &str) -> io::Result<Option<String>> {
        let connection = self.database.lock()?;
        require_request(&connection, username, device)?;
        connection
            .query_row(
                "SELECT answer FROM link_requests WHERE device = ?1",
                params![device],
                |row| row.get(0),
            )
            .map_err(to_io_error)
    }

    pub fn finish_link(&self, device: &str) -> io::Result<()> {
        self.database
            .lock()?
            .execute(
                "DELETE FROM link_requests WHERE device = ?1",
                params![device],
            )
            .map_err(to_io_error)?;
        Ok(())
    }

    pub fn purge_expired(&self) -> io::Result<()> {
        self.database
            .lock()?
            .execute(
                // Copying a long history takes longer than answering.
                "DELETE FROM link_requests WHERE created_at < ?1",
                params![unix_seconds() - 6 * REQUEST_SECONDS],
            )
            .map_err(to_io_error)?;
        Ok(())
    }
}

/// Fails unless `device` belongs to `username` and asked to be linked.
fn require_request(connection: &Connection, username: &str, device: &str) -> io::Result<i64> {
    connection
        .query_row(
            "SELECT user_id FROM link_requests
             JOIN sessions ON sessions.id = device
             JOIN users ON users.id = user_id
             WHERE device = ?1 AND username = ?2 AND
                 link_requests.created_at > ?3",
            params![device, username, unix_seconds() - 6 * REQUEST_SECONDS],
            |row| row.get(0),
        )
        .optional()
        .map_err(to_io_error)?
        .ok_or_else(|| not_found("the code has expired; start again on the new device"))
}

fn linked(connection: &Connection, username: &str) -> io::Result<Vec<String>> {
    let mut statement = connection
        .prepare_cached(
            "SELECT sessions.id FROM sessions JOIN users ON users.id = user_id
             WHERE username = ?1 AND linked = 1",
        )
        .map_err(to_io_error)?;
    statement
        .query_map(params![username], |row| row.get(0))
        .map_err(to_io_error)?
        .collect::<Result<_, _>>()
        .map_err(to_io_error)
}

/// Marks a session as linked. A device that was not linked before also gets
/// what still waits for any of the others, which may never come back for it.
fn link(
    transaction: &Transaction<'_>,
    username: &str,
    user_id: i64,
    device: &str,
) -> io::Result<()> {
    let known: bool = transaction
        .query_row(
            "SELECT linked FROM sessions WHERE id = ?1 AND user_id = ?2",
            params![device, user_id],
            |row| row.get(0),
        )
        .map_err(to_io_error)?;
    if !known {
        if linked(transaction, username)?.len() as i64 >= MAX_DEVICES {
            return Err(invalid(format!(
                "you can use {MAX_DEVICES} devices at a time; sign one out first"
            )));
        }
        transaction
            .execute(
                "UPDATE sessions SET linked = 1 WHERE id = ?1",
                params![device],
            )
            .map_err(to_io_error)?;
    }
    for (table, room) in [
        ("mailbox_deliveries", "room"),
        ("group_deliveries", "group_id"),
    ] {
        transaction
            .execute(
                &format!(
                    "INSERT OR IGNORE INTO {table} (username, device, {room}, message_id, quiet)
                     SELECT username, ?2, {room}, message_id, MIN(quiet) FROM {table}
                     WHERE username = ?1 AND (device = '' OR ?3) GROUP BY {room}, message_id"
                ),
                params![username, device, !known],
            )
            .map_err(to_io_error)?;
        transaction
            .execute(
                &format!("DELETE FROM {table} WHERE username = ?1 AND device = ''"),
                params![username],
            )
            .map_err(to_io_error)?;
    }
    Ok(())
}

pub fn other_sessions(
    connection: &Connection,
    user_id: i64,
    device: &str,
) -> io::Result<Vec<String>> {
    let mut statement = connection
        .prepare("SELECT id FROM sessions WHERE user_id = ?1 AND id != ?2")
        .map_err(to_io_error)?;
    statement
        .query_map(params![user_id, device], |row| row.get(0))
        .map_err(to_io_error)?
        .collect::<Result<_, _>>()
        .map_err(to_io_error)
}

/// Ends a session. What waits for the last linked device is kept for the next.
pub fn remove_session(
    transaction: &Transaction<'_>,
    username: &str,
    device: &str,
) -> io::Result<()> {
    let devices = linked(transaction, username)?;
    let last = devices == [device];
    for table in ["mailbox_deliveries", "group_deliveries"] {
        if last {
            transaction
                .execute(
                    &format!(
                        "UPDATE OR REPLACE {table} SET device = ''
                         WHERE username = ?1 AND device = ?2"
                    ),
                    params![username, device],
                )
                .map_err(to_io_error)?;
        }
        transaction
            .execute(
                &format!("DELETE FROM {table} WHERE username = ?1 AND device = ?2"),
                params![username, device],
            )
            .map_err(to_io_error)?;
    }
    for (statement, value) in [
        ("DELETE FROM link_requests WHERE device = ?1", device),
        ("DELETE FROM sessions WHERE id = ?1", device),
    ] {
        transaction
            .execute(statement, params![value])
            .map_err(to_io_error)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;
    use crate::{auth::AuthStore, mailbox::MailboxStore};

    struct Fixture {
        auth: AuthStore,
        devices: DeviceStore,
        mailbox: MailboxStore,
    }

    const ROOM: &str = "dm:alice:bob";

    impl Fixture {
        fn new() -> (Self, String) {
            let database = Database::open(":memory:").unwrap();
            let fixture = Self {
                auth: AuthStore::new(database.clone()),
                devices: DeviceStore::new(database.clone()),
                mailbox: MailboxStore::new(database),
            };
            let first = fixture
                .auth
                .register("a@example.com", "alice", "password123", "Phone")
                .unwrap()
                .device;
            fixture
                .devices
                .publish_identity("alice", &first, "key", false)
                .unwrap();
            (fixture, first)
        }

        fn sign_in(&self) -> String {
            self.auth
                .login("alice", "password123", "Laptop")
                .unwrap()
                .unwrap()
                .device
        }

        fn write(&self, n: i64) {
            let queues = self.devices.queues("alice").unwrap();
            self.mailbox
                .store(ROOM, "bob", &json!({ "n": n }), false, &queues)
                .unwrap();
        }

        fn waiting(&self, device: &str) -> usize {
            self.mailbox.pending(ROOM, "alice", device).unwrap().len()
        }
    }

    #[test]
    fn every_linked_device_has_its_own_queue() {
        let (fixture, phone) = Fixture::new();
        fixture.write(1);
        let laptop = fixture.sign_in();
        fixture.write(2);
        assert_eq!(fixture.waiting(&laptop), 0, "not linked yet");

        fixture
            .devices
            .request_link("alice", &laptop, "please")
            .unwrap();
        assert_eq!(
            fixture.devices.link_requests("alice").unwrap()[0].name,
            "Laptop"
        );
        assert!(fixture.devices.link_requests("bob").unwrap().is_empty());
        assert!(fixture.devices.accept_link("bob", &laptop).is_err());
        fixture.devices.accept_link("alice", &laptop).unwrap();
        assert_eq!(fixture.waiting(&laptop), 2, "what the phone has not read");
        assert!(
            fixture
                .devices
                .link_answer("alice", &laptop)
                .unwrap()
                .is_none()
        );
        fixture
            .devices
            .answer_link("alice", &laptop, "keys")
            .unwrap();
        assert!(fixture.devices.link_requests("alice").unwrap().is_empty());
        assert_eq!(
            fixture
                .devices
                .link_answer("alice", &laptop)
                .unwrap()
                .as_deref(),
            Some("keys")
        );

        fixture
            .mailbox
            .acknowledge(ROOM, "alice", &phone, i64::MAX, false)
            .unwrap();
        assert_eq!((fixture.waiting(&phone), fixture.waiting(&laptop)), (0, 2));
    }

    #[test]
    fn messages_outlive_the_last_device_and_a_replaced_key() {
        let (fixture, phone) = Fixture::new();
        fixture.write(1);
        assert!(!fixture.devices.remove("bob", &phone).unwrap());
        assert!(fixture.devices.remove("alice", &phone).unwrap());
        fixture.write(2);
        let next = fixture.sign_in();
        assert_eq!(
            fixture
                .devices
                .publish_identity("alice", &next, "other", false)
                .unwrap_err()
                .kind(),
            io::ErrorKind::AlreadyExists
        );
        fixture
            .devices
            .publish_identity("alice", &next, "key", false)
            .unwrap();
        assert_eq!(fixture.waiting(&next), 2);

        let fresh = fixture.sign_in();
        assert_eq!(
            fixture
                .devices
                .publish_identity("alice", &fresh, "other", true)
                .unwrap(),
            [next]
        );
        assert_eq!(fixture.waiting(&fresh), 2);
        assert_eq!(fixture.devices.list("alice").unwrap().len(), 1);
    }
}
