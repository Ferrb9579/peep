//! Encrypted messages waiting for someone who is offline.
//!
//! Nothing is deleted until the recipient acknowledges it, so a socket that
//! drops mid-delivery cannot lose messages. "Silent" payloads (receipts,
//! attachment chunks) are delivered but never counted as unread or announced.

use std::io;

use rusqlite::{OptionalExtension, params};
use serde::Serialize;
use serde_json::{Value, json};

use crate::db::{Database, to_io_error, unix_seconds};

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
    ) -> io::Result<String> {
        let created_at = unix_seconds();
        let connection = self.database.lock()?;
        connection
            .execute(
                "INSERT INTO mailbox_messages (room, sender, payload, created_at, silent)
                 VALUES (?1, ?2, ?3, ?4, ?5)",
                params![room, sender, payload.to_string(), created_at, silent],
            )
            .map_err(to_io_error)?;
        let id = connection.last_insert_rowid();
        connection
            .execute(
                "DELETE FROM mailbox_messages WHERE room = ?1 AND id <= (
                     SELECT id FROM mailbox_messages WHERE room = ?1
                     ORDER BY id DESC LIMIT 1 OFFSET ?2)",
                params![room, MAX_STORED_MESSAGES_PER_ROOM],
            )
            .map_err(to_io_error)?;
        Ok(stored_frame("stored", id, sender, payload, created_at))
    }

    pub fn pending(&self, room: &str, peer: &str) -> io::Result<Vec<String>> {
        self.frames(
            "stored",
            "SELECT id, sender, payload, created_at FROM mailbox_messages
             WHERE room = ?1 AND sender != ?2 ORDER BY id ASC",
            room,
            peer,
        )
    }

    pub fn acknowledge(&self, room: &str, peer: &str, up_to: i64) -> io::Result<()> {
        self.database
            .lock()?
            .execute(
                "DELETE FROM mailbox_messages WHERE room = ?1 AND sender != ?2 AND id <= ?3",
                params![room, peer, up_to],
            )
            .map_err(to_io_error)?;
        Ok(())
    }

    pub fn list_for_peer(&self, peer: &str) -> io::Result<Vec<MailboxSummary>> {
        // Usernames cannot contain ':', '%' or '*', but '_' is a LIKE wildcard:
        // match rooms with GLOB, which treats it literally.
        let connection = self.database.lock()?;
        let mut statement = connection
            .prepare(
                "SELECT room, sender, COUNT(*), MAX(created_at) FROM mailbox_messages
                 WHERE sender != ?1 AND silent = 0
                   AND (room GLOB 'dm:' || ?1 || ':*' OR room GLOB 'dm:*:' || ?1)
                 GROUP BY room, sender ORDER BY MAX(created_at) DESC",
            )
            .map_err(to_io_error)?;
        statement
            .query_map(params![peer], |row| {
                Ok(MailboxSummary {
                    room: row.get(0)?,
                    contact_username: row.get(1)?,
                    unread_count: row.get(2)?,
                    updated_at: row.get(3)?,
                })
            })
            .map_err(to_io_error)?
            .collect::<Result<_, _>>()
            .map_err(to_io_error)
    }

    /// Returns the newest opaque payload for a direct conversation without
    /// marking it read, so Android can preview it on-device.
    pub fn latest_for_peer_contact(&self, peer: &str, contact: &str) -> io::Result<Option<Value>> {
        let payload = self
            .database
            .lock()?
            .query_row(
                "SELECT payload FROM mailbox_messages
                 WHERE room = ?1 AND sender = ?2 AND silent = 0
                 ORDER BY id DESC LIMIT 1",
                params![direct_room(peer, contact), contact],
                |row| row.get::<_, String>(0),
            )
            .optional()
            .map_err(to_io_error)?;
        payload
            .map(|value| serde_json::from_str(&value).map_err(to_io_error))
            .transpose()
    }

    /// Queues one group payload for every listed member and returns the frame
    /// that delivers it.
    pub fn store_group(
        &self,
        group_id: &str,
        sender: &str,
        payload: &Value,
        silent: bool,
        recipients: &[String],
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
        for recipient in recipients {
            transaction
                .execute(
                    "INSERT INTO group_deliveries (username, group_id, message_id)
                     VALUES (?1, ?2, ?3)",
                    params![recipient, group_id, id],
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

    pub fn pending_group(&self, group_id: &str, peer: &str) -> io::Result<Vec<String>> {
        self.frames(
            "group-stored",
            "SELECT group_messages.id, sender, payload, created_at
             FROM group_deliveries
             JOIN group_messages ON group_messages.id = group_deliveries.message_id
             WHERE group_deliveries.group_id = ?1 AND username = ?2
             ORDER BY group_messages.id ASC",
            group_id,
            peer,
        )
    }

    pub fn acknowledge_group(&self, group_id: &str, peer: &str, up_to: i64) -> io::Result<()> {
        let mut connection = self.database.lock()?;
        let transaction = connection.transaction().map_err(to_io_error)?;
        transaction
            .execute(
                "DELETE FROM group_deliveries
                 WHERE username = ?1 AND group_id = ?2 AND message_id <= ?3",
                params![peer, group_id, up_to],
            )
            .map_err(to_io_error)?;
        transaction
            .execute(
                "DELETE FROM group_messages WHERE group_id = ?1 AND id <= ?2
                   AND NOT EXISTS (SELECT 1 FROM group_deliveries
                                   WHERE message_id = group_messages.id)",
                params![group_id, up_to],
            )
            .map_err(to_io_error)?;
        transaction.commit().map_err(to_io_error)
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
        Ok(())
    }

    fn frames(&self, kind: &str, sql: &str, first: &str, second: &str) -> io::Result<Vec<String>> {
        let connection = self.database.lock()?;
        let mut statement = connection.prepare(sql).map_err(to_io_error)?;
        let rows = statement
            .query_map(params![first, second], |row| {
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

#[cfg(test)]
mod tests {
    use super::*;

    fn store() -> MailboxStore {
        MailboxStore::new(Database::open(":memory:").unwrap())
    }

    #[test]
    fn messages_survive_until_acknowledged() {
        let mailbox = store();
        let room = direct_room("bob", "alice");
        let first: Value = serde_json::from_str(
            &mailbox
                .store(&room, "alice", &json!({"n": 1}), false)
                .unwrap(),
        )
        .unwrap();
        mailbox
            .store(&room, "alice", &json!({"n": 2}), false)
            .unwrap();

        assert_eq!(mailbox.pending(&room, "bob").unwrap().len(), 2);
        assert_eq!(mailbox.pending(&room, "bob").unwrap().len(), 2);
        // A sender can neither read back nor acknowledge their own messages.
        assert!(mailbox.pending(&room, "alice").unwrap().is_empty());
        mailbox.acknowledge(&room, "alice", i64::MAX).unwrap();

        mailbox
            .acknowledge(&room, "bob", first["id"].as_i64().unwrap())
            .unwrap();
        let rest = mailbox.pending(&room, "bob").unwrap();
        assert_eq!(rest.len(), 1);
        assert!(rest[0].contains("\"n\":2"));
    }

    #[test]
    fn unread_counts_skip_silent_payloads_and_lookalike_names() {
        let mailbox = store();
        let room = direct_room("al_ce", "bob");
        mailbox
            .store(&room, "bob", &json!({"text": 1}), false)
            .unwrap();
        mailbox
            .store(&room, "bob", &json!({"receipt": 1}), true)
            .unwrap();

        let summaries = mailbox.list_for_peer("al_ce").unwrap();
        assert_eq!(summaries.len(), 1);
        assert_eq!(summaries[0].unread_count, 1);
        assert_eq!(summaries[0].contact_username, "bob");
        assert!(mailbox.list_for_peer("alice").unwrap().is_empty());
        assert_eq!(
            mailbox.latest_for_peer_contact("al_ce", "bob").unwrap(),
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
        mailbox
            .store_group(
                "g",
                "alice",
                &json!({}),
                false,
                &["bob".into(), "carol".into()],
            )
            .unwrap();
        assert_eq!(mailbox.pending_group("g", "bob").unwrap().len(), 1);
        assert!(mailbox.pending_group("g", "alice").unwrap().is_empty());
        mailbox.acknowledge_group("g", "bob", i64::MAX).unwrap();
        assert!(mailbox.pending_group("g", "bob").unwrap().is_empty());
        assert_eq!(mailbox.pending_group("g", "carol").unwrap().len(), 1);
        mailbox.acknowledge_group("g", "carol", i64::MAX).unwrap();
        let left: i64 = database
            .lock()
            .unwrap()
            .query_row("SELECT COUNT(*) FROM group_messages", [], |row| row.get(0))
            .unwrap();
        assert_eq!(left, 0);
    }
}
