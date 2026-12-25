//! Encrypted messages waiting for someone who is offline.
//!
//! Each device has its own queue; what an account sends is also queued for its
//! other devices. Nothing is deleted until the device acknowledges it, so a socket that
//! drops mid-delivery cannot lose messages. "Silent" payloads (receipts,
//! attachment chunks) are delivered but never counted as unread or announced.

use std::io;

use rusqlite::{OptionalExtension, params};
use serde::Serialize;
use serde_json::{Value, json};

use crate::{
    db::{Database, to_io_error, unix_seconds},
    devices::Recipient,
};

const MAX_STORED_MESSAGES_PER_ROOM: i64 = 5000;
const RETENTION_SECONDS: i64 = 30 * 24 * 60 * 60;

#[derive(Clone)]
pub struct MailboxStore {
    database: Database,
}

#[derive(Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MailboxSummary {
    pub room: String,
    pub contact_username: String,
    pub unread_count: i64,
    pub updated_at: i64,
}

struct Tables {
    deliveries: &'static str,
    messages: &'static str,
    /// The column naming the conversation.
    room: &'static str,
}

const DIRECT: Tables = Tables {
    deliveries: "mailbox_deliveries",
    messages: "mailbox_messages",
    room: "room",
};
const GROUP: Tables = Tables {
    deliveries: "group_deliveries",
    messages: "group_messages",
    room: "group_id",
};

impl MailboxStore {
    pub fn new(database: Database) -> Self {
        Self { database }
    }

    /// Stores one payload and returns the frame that delivers it.
    pub fn store(
        &self,
        room: &str,
        sender: &str,
        payload: &Value,
        silent: bool,
        recipients: &[Recipient],
    ) -> io::Result<String> {
        let created_at = unix_seconds();
        let mut database = self.database.lock()?;
        let connection = database.transaction().map_err(to_io_error)?;
        connection
            .execute(
                "INSERT INTO mailbox_messages (room, sender, payload, created_at, silent)
                 VALUES (?1, ?2, ?3, ?4, ?5)",
                params![room, sender, payload.to_string(), created_at, silent],
            )
            .map_err(to_io_error)?;
        let id = connection.last_insert_rowid();
        for (username, device) in recipients {
            connection
                .execute(
                    "INSERT INTO mailbox_deliveries (username, device, room, message_id)
                     VALUES (?1, ?2, ?3, ?4)",
                    params![username, device, room, id],
                )
                .map_err(to_io_error)?;
        }
        connection
            .execute(
                "DELETE FROM mailbox_messages WHERE room = ?1 AND id <= (
                     SELECT id FROM mailbox_messages WHERE room = ?1
                     ORDER BY id DESC LIMIT 1 OFFSET ?2)",
                params![room, MAX_STORED_MESSAGES_PER_ROOM],
            )
            .map_err(to_io_error)?;
        connection.commit().map_err(to_io_error)?;
        Ok(stored_frame("stored", id, sender, payload, created_at))
    }

    pub fn pending(&self, room: &str, username: &str, device: &str) -> io::Result<Vec<String>> {
        self.frames(
            "stored",
            "SELECT id, sender, payload, created_at FROM mailbox_deliveries
             JOIN mailbox_messages ON id = message_id
             WHERE mailbox_deliveries.room = ?1 AND username = ?2 AND device = ?3
             ORDER BY id ASC",
            room,
            username,
            device,
        )
    }

    /// Removes what `device` has received. If the user also `read` it, their
    /// other devices no longer count it as unread; returns whether that
    /// changed anything.
    pub fn acknowledge(
        &self,
        room: &str,
        username: &str,
        device: &str,
        up_to: i64,
        read: bool,
    ) -> io::Result<bool> {
        self.acknowledge_in(&DIRECT, room, username, device, up_to, read)
    }

    fn acknowledge_in(
        &self,
        tables: &Tables,
        room: &str,
        username: &str,
        device: &str,
        up_to: i64,
        read: bool,
    ) -> io::Result<bool> {
        let Tables {
            deliveries,
            messages,
            room: column,
        } = tables;
        let mut connection = self.database.lock()?;
        let transaction = connection.transaction().map_err(to_io_error)?;
        transaction
            .execute(
                &format!(
                    "DELETE FROM {deliveries} WHERE username = ?1 AND device = ?2
                       AND {column} = ?3 AND message_id <= ?4"
                ),
                params![username, device, room, up_to],
            )
            .map_err(to_io_error)?;
        let quieted = if read {
            transaction
                .execute(
                    &format!(
                        "UPDATE {deliveries} SET quiet = 1 WHERE username = ?1
                           AND {column} = ?2 AND message_id <= ?3 AND quiet = 0"
                    ),
                    params![username, room, up_to],
                )
                .map_err(to_io_error)?
        } else {
            0
        };
        transaction
            .execute(
                &format!(
                    "DELETE FROM {messages} WHERE {column} = ?1 AND id <= ?2
                       AND NOT EXISTS (SELECT 1 FROM {deliveries} WHERE message_id = id)"
                ),
                params![room, up_to],
            )
            .map_err(to_io_error)?;
        transaction.commit().map_err(to_io_error)?;
        Ok(quieted > 0)
    }

    /// Conversations with something waiting for `device`. The unread count is
    /// zero when the user wrote or read all of it on another device.
    pub fn list_for_peer(&self, username: &str, device: &str) -> io::Result<Vec<MailboxSummary>> {
        let connection = self.database.lock()?;
        let mut statement = connection
            .prepare(
                "SELECT mailbox_deliveries.room, SUM(sender != ?1 AND quiet = 0), MAX(created_at)
                 FROM mailbox_deliveries JOIN mailbox_messages ON id = message_id
                 WHERE username = ?1 AND device = ?2 AND silent = 0
                 GROUP BY mailbox_deliveries.room ORDER BY MAX(created_at) DESC",
            )
            .map_err(to_io_error)?;
        statement
            .query_map(params![username, device], |row| {
                let room: String = row.get(0)?;
                Ok(MailboxSummary {
                    contact_username: contact_in(&room, username).to_string(),
                    room,
                    unread_count: row.get(1)?,
                    updated_at: row.get(2)?,
                })
            })
            .map_err(to_io_error)?
            .collect::<Result<_, _>>()
            .map_err(to_io_error)
    }

    /// Returns the newest opaque payload for a direct conversation without
    /// marking it read, so Android can preview it on-device.
    pub fn latest_for_peer_contact(
        &self,
        peer: &str,
        device: &str,
        contact: &str,
    ) -> io::Result<Option<Value>> {
        let payload = self
            .database
            .lock()?
            .query_row(
                "SELECT payload FROM mailbox_deliveries JOIN mailbox_messages ON id = message_id
                 WHERE mailbox_deliveries.room = ?1 AND username = ?2 AND device = ?3
                   AND sender = ?4 AND silent = 0 AND quiet = 0
                 ORDER BY id DESC LIMIT 1",
                params![direct_room(peer, contact), peer, device, contact],
                |row| row.get::<_, String>(0),
            )
            .optional()
            .map_err(to_io_error)?;
        payload
            .map(|value| serde_json::from_str(&value).map_err(to_io_error))
            .transpose()
    }

    /// Queues one group payload for every listed device and returns the frame
    /// that delivers it.
    pub fn store_group(
        &self,
        group_id: &str,
        sender: &str,
        payload: &Value,
        silent: bool,
        recipients: &[Recipient],
    ) -> io::Result<String> {
        let created_at = unix_seconds();
        let mut connection = self.database.lock()?;
        let transaction = connection.transaction().map_err(to_io_error)?;
        transaction
            .execute(
                "INSERT INTO group_messages (group_id, sender, payload, silent, created_at)
                 VALUES (?1, ?2, ?3, ?4, ?5)",
                params![
                    group_id,
                    sender,
                    payload.to_string(),
                    silent,
                    unix_seconds()
                ],
            )
            .map_err(to_io_error)?;
        let id = transaction.last_insert_rowid();
        for (username, device) in recipients {
            transaction
                .execute(
                    "INSERT INTO group_deliveries (username, device, group_id, message_id)
                     VALUES (?1, ?2, ?3, ?4)",
                    params![username, device, group_id, id],
                )
                .map_err(to_io_error)?;
        }
        transaction
            .execute(
                "DELETE FROM group_messages WHERE group_id = ?1 AND id <= (
                     SELECT id FROM group_messages WHERE group_id = ?1
                     ORDER BY id DESC LIMIT 1 OFFSET ?2)",
                params![group_id, MAX_STORED_MESSAGES_PER_ROOM],
            )
            .map_err(to_io_error)?;
        transaction.commit().map_err(to_io_error)?;
        Ok(stored_frame(
            "group-stored",
            id,
            sender,
            payload,
            created_at,
        ))
    }

    pub fn pending_group(
        &self,
        group_id: &str,
        username: &str,
        device: &str,
    ) -> io::Result<Vec<String>> {
        self.frames(
            "group-stored",
            "SELECT id, sender, payload, created_at FROM group_deliveries
             JOIN group_messages ON id = message_id
             WHERE group_deliveries.group_id = ?1 AND username = ?2 AND device = ?3
             ORDER BY id ASC",
            group_id,
            username,
            device,
        )
    }

    /// Like [`Self::acknowledge`], for a group.
    pub fn acknowledge_group(
        &self,
        group_id: &str,
        username: &str,
        device: &str,
        up_to: i64,
        read: bool,
    ) -> io::Result<bool> {
        self.acknowledge_in(&GROUP, group_id, username, device, up_to, read)
    }

    pub fn purge_expired(&self) -> io::Result<()> {
        let cutoff = unix_seconds() - RETENTION_SECONDS;
        let connection = self.database.lock()?;
        for table in ["mailbox_messages", "group_messages"] {
            connection
                .execute(
                    &format!("DELETE FROM {table} WHERE created_at < ?1"),
                    params![cutoff],
                )
                .map_err(to_io_error)?;
        }
        // Left behind when a device that never fetched them was signed out.
        for Tables {
            deliveries,
            messages,
            ..
        } in [DIRECT, GROUP]
        {
            connection
                .execute(
                    &format!(
                        "DELETE FROM {messages} WHERE NOT EXISTS (
                             SELECT 1 FROM {deliveries} WHERE message_id = id)"
                    ),
                    [],
                )
                .map_err(to_io_error)?;
        }
        Ok(())
    }

    fn frames(
        &self,
        kind: &str,
        sql: &str,
        room: &str,
        username: &str,
        device: &str,
    ) -> io::Result<Vec<String>> {
        let connection = self.database.lock()?;
        let mut statement = connection.prepare(sql).map_err(to_io_error)?;
        let rows = statement
            .query_map(params![room, username, device], |row| {
                Ok((
                    row.get::<_, i64>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, String>(2)?,
                    row.get::<_, i64>(3)?,
                ))
            })
            .map_err(to_io_error)?;
        rows.map(|row| {
            let (id, sender, payload, created_at) = row.map_err(to_io_error)?;
            let payload = serde_json::from_str(&payload).map_err(to_io_error)?;
            Ok(stored_frame(kind, id, &sender, &payload, created_at))
        })
        .collect()
    }
}

fn stored_frame(kind: &str, id: i64, sender: &str, payload: &Value, created_at: i64) -> String {
    json!({
        "type": kind,
        "id": id,
        "from": sender,
        "payload": payload,
        "storedAt": created_at,
    })
    .to_string()
}

pub fn direct_room(first: &str, second: &str) -> String {
    if first <= second {
        format!("dm:{first}:{second}")
    } else {
        format!("dm:{second}:{first}")
    }
}

/// The other person in a direct room. Usernames cannot contain ':'.
fn contact_in<'a>(room: &'a str, username: &str) -> &'a str {
    room.split(':')
        .skip(1)
        .find(|name| *name != username)
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn store() -> MailboxStore {
        MailboxStore::new(Database::open(":memory:").unwrap())
    }

    fn to(username: &str, device: &str) -> Recipient {
        (username.into(), device.into())
    }

    #[test]
    fn messages_survive_until_acknowledged() {
        let mailbox = store();
        let room = direct_room("bob", "alice");
        let recipients = [to("bob", "phone"), to("bob", "laptop"), to("alice", "tv")];
        let first: Value = serde_json::from_str(
            &mailbox
                .store(&room, "alice", &json!({"n": 1}), false, &recipients)
                .unwrap(),
        )
        .unwrap();
        mailbox
            .store(&room, "alice", &json!({"n": 2}), false, &recipients)
            .unwrap();

        let pending = |device: &str| mailbox.pending(&room, "bob", device).unwrap();
        assert_eq!(pending("phone").len(), 2);
        assert_eq!(pending("phone").len(), 2);
        // A sender cannot acknowledge for someone else.
        mailbox
            .acknowledge(&room, "alice", "phone", i64::MAX, true)
            .unwrap();
        let first = first["id"].as_i64().unwrap();
        mailbox
            .acknowledge(&room, "bob", "phone", first, false)
            .unwrap();
        let rest = pending("phone");
        assert_eq!(rest.len(), 1);
        assert!(rest[0].contains("\"n\":2"));

        // Another device still gets both, but reading one is enough.
        let unread = |device: &str| mailbox.list_for_peer("bob", device).unwrap()[0].unread_count;
        assert_eq!((pending("laptop").len(), unread("laptop")), (2, 2));
        assert!(
            mailbox
                .acknowledge(&room, "bob", "phone", first, true)
                .unwrap()
        );
        assert_eq!((pending("laptop").len(), unread("laptop")), (2, 1));
        let own = mailbox.list_for_peer("alice", "tv").unwrap();
        assert_eq!(
            (own[0].contact_username.as_str(), own[0].unread_count),
            ("bob", 0)
        );
    }

    #[test]
    fn unread_counts_skip_silent_payloads_and_lookalike_names() {
        let mailbox = store();
        let room = direct_room("al_ce", "bob");
        let recipients = [to("al_ce", "")];
        for (payload, silent) in [(json!({"text": 1}), false), (json!({"receipt": 1}), true)] {
            mailbox
                .store(&room, "bob", &payload, silent, &recipients)
                .unwrap();
        }

        let summaries = mailbox.list_for_peer("al_ce", "").unwrap();
        assert_eq!(summaries.len(), 1);
        assert_eq!(summaries[0].unread_count, 1);
        assert_eq!(summaries[0].contact_username, "bob");
        assert!(mailbox.list_for_peer("alice", "").unwrap().is_empty());
        assert_eq!(
            mailbox.latest_for_peer_contact("al_ce", "", "bob").unwrap(),
            Some(json!({"text": 1}))
        );
    }

    #[test]
    fn group_messages_are_kept_per_absent_member() {
        let database = Database::open(":memory:").unwrap();
        database
            .lock()
            .unwrap()
            .execute_batch(
                "INSERT INTO users VALUES (1, 'a@example.com', 'alice', 'x', 1);
                 INSERT INTO groups VALUES ('g', 'Group', 1, 1);",
            )
            .unwrap();
        let mailbox = MailboxStore::new(database.clone());
        let recipients = [to("bob", ""), to("carol", "")];
        mailbox
            .store_group("g", "alice", &json!({}), false, &recipients)
            .unwrap();
        let pending = |name: &str| mailbox.pending_group("g", name, "").unwrap().len();
        assert_eq!((pending("bob"), pending("alice")), (1, 0));
        mailbox
            .acknowledge_group("g", "bob", "", i64::MAX, true)
            .unwrap();
        assert_eq!((pending("bob"), pending("carol")), (0, 1));
        mailbox
            .acknowledge_group("g", "carol", "", i64::MAX, true)
            .unwrap();
        let left: i64 = database
            .lock()
            .unwrap()
            .query_row("SELECT COUNT(*) FROM group_messages", [], |row| row.get(0))
            .unwrap();
        assert_eq!(left, 0);
    }
}
