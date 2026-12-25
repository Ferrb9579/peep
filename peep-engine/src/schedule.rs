//! Encrypted messages that their senders asked to have delivered later.
//!
//! They stay out of the mailbox until they are due, because recipients
//! acknowledge mailbox entries by position and would skip over early ones.

use std::io;

use rusqlite::params;
use serde_json::Value;

use crate::db::{Database, invalid, to_io_error, unix_seconds};

const MAX_PER_SENDER: i64 = 100;
const MAX_DELAY_SECONDS: i64 = 366 * 24 * 60 * 60;
const MAX_REFERENCE_BYTES: usize = 128;
const BATCH: i64 = 20;
/// Enough for ten of the largest attachments once encrypted.
const MAX_PART_BYTES: i64 = 160 * 1024 * 1024;
const MAX_PARTS: i64 = 2000;
const ABANDONED_SECONDS: i64 = 24 * 60 * 60;

#[derive(Clone, Debug, PartialEq)]
pub enum Target {
    Direct(String),
    Group(String),
}

impl Target {
    fn parts(&self) -> (&str, bool) {
        match self {
            Self::Direct(contact) => (contact, false),
            Self::Group(id) => (id, true),
        }
    }
}

#[derive(Debug)]
pub struct Scheduled {
    pub sender: String,
    /// The device it was written on, which already shows it.
    pub device: String,
    pub reference: String,
    pub target: Target,
    pub payload: Value,
    /// Pieces of an attachment that go ahead of [`Self::payload`].
    pub parts: Vec<Value>,
}

#[derive(Clone)]
pub struct ScheduleStore {
    database: Database,
}

impl ScheduleStore {
    pub fn new(database: Database) -> Self {
        Self { database }
    }

    /// Keeps one piece of an attachment until [`Self::add`] completes it.
    pub fn add_part(
        &self,
        sender: &str,
        reference: &str,
        part: i64,
        payload: &Value,
    ) -> io::Result<()> {
        if reference.is_empty() || reference.len() > MAX_REFERENCE_BYTES {
            return Err(invalid("scheduled message has an invalid reference"));
        }
        if !(0..MAX_PARTS).contains(&part) {
            return Err(invalid("this attachment is too large to schedule"));
        }
        let payload = payload.to_string();
        let now = unix_seconds();
        let connection = self.database.lock()?;
        if part == 0 {
            // The upload starts over; also forget uploads that never finished.
            connection
                .execute(
                    "DELETE FROM scheduled_parts WHERE sender = ?1 AND (reference = ?2
                     OR created_at < ?3 AND NOT EXISTS (
                         SELECT 1 FROM scheduled_messages AS message
                         WHERE message.sender = scheduled_parts.sender
                           AND message.reference = scheduled_parts.reference))",
                    params![sender, reference, now - ABANDONED_SECONDS],
                )
                .map_err(to_io_error)?;
        }
        let used: i64 = connection
            .prepare_cached(
                "SELECT COALESCE(SUM(LENGTH(payload)), 0) FROM scheduled_parts WHERE sender = ?1",
            )
            .and_then(|mut statement| statement.query_row(params![sender], |row| row.get(0)))
            .map_err(to_io_error)?;
        if used + payload.len() as i64 > MAX_PART_BYTES {
            return Err(invalid("your scheduled attachments take up too much space"));
        }
        connection
            .prepare_cached(
                "INSERT OR REPLACE INTO scheduled_parts
                     (sender, reference, part, payload, created_at)
                 VALUES (?1, ?2, ?3, ?4, ?5)",
            )
            .and_then(|mut statement| {
                statement.execute(params![sender, reference, part, payload, now])
            })
            .map_err(to_io_error)?;
        Ok(())
    }

    /// Adds a message, or replaces the sender's one with the same reference.
    pub fn add(
        &self,
        sender: &str,
        reference: &str,
        target: &Target,
        payload: &Value,
        deliver_at: i64,
        device: &str,
    ) -> io::Result<()> {
        if reference.is_empty() || reference.len() > MAX_REFERENCE_BYTES {
            return Err(invalid("scheduled message has an invalid reference"));
        }
        if deliver_at > unix_seconds() + MAX_DELAY_SECONDS {
            return Err(invalid("messages can be scheduled up to a year in advance"));
        }
        let connection = self.database.lock()?;
        let others: i64 = connection
            .query_row(
                "SELECT COUNT(*) FROM scheduled_messages WHERE sender = ?1 AND reference != ?2",
                params![sender, reference],
                |row| row.get(0),
            )
            .map_err(to_io_error)?;
        if others >= MAX_PER_SENDER {
            return Err(invalid(format!(
                "you can have {MAX_PER_SENDER} scheduled messages at a time"
            )));
        }
        let (target, is_group) = target.parts();
        connection
            .execute(
                "INSERT OR REPLACE INTO scheduled_messages
                     (sender, reference, target, is_group, payload, deliver_at, device)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
                params![
                    sender,
                    reference,
                    target,
                    is_group,
                    payload.to_string(),
                    deliver_at,
                    device,
                ],
            )
            .map_err(to_io_error)?;
        Ok(())
    }

    /// Returns whether the message was still waiting.
    pub fn remove(&self, sender: &str, reference: &str) -> io::Result<bool> {
        let connection = self.database.lock()?;
        let removed = connection
            .execute(
                "DELETE FROM scheduled_messages WHERE sender = ?1 AND reference = ?2",
                params![sender, reference],
            )
            .map_err(to_io_error)?;
        connection
            .execute(
                "DELETE FROM scheduled_parts WHERE sender = ?1 AND reference = ?2",
                params![sender, reference],
            )
            .map_err(to_io_error)?;
        Ok(removed > 0)
    }

    pub fn due(&self, now: i64) -> io::Result<Vec<Scheduled>> {
        let connection = self.database.lock()?;
        let mut statement = connection
            .prepare_cached(
                "SELECT sender, reference, target, is_group, payload, device
                 FROM scheduled_messages
                 WHERE deliver_at <= ?1 ORDER BY deliver_at, rowid LIMIT ?2",
            )
            .map_err(to_io_error)?;
        let mut parts = connection
            .prepare_cached(
                "SELECT payload FROM scheduled_parts
                 WHERE sender = ?1 AND reference = ?2 ORDER BY part",
            )
            .map_err(to_io_error)?;
        let rows = statement
            .query_map(params![now, BATCH], |row| {
                let target = row.get(2)?;
                let is_group: bool = row.get(3)?;
                Ok((
                    Scheduled {
                        sender: row.get(0)?,
                        reference: row.get(1)?,
                        device: row.get(5)?,
                        target: if is_group {
                            Target::Group(target)
                        } else {
                            Target::Direct(target)
                        },
                        payload: Value::Null,
                        parts: Vec::new(),
                    },
                    row.get::<_, String>(4)?,
                ))
            })
            .map_err(to_io_error)?;
        rows.map(|row| {
            let (mut message, payload) = row.map_err(to_io_error)?;
            message.payload = serde_json::from_str(&payload).map_err(to_io_error)?;
            message.parts = parts
                .query_map(params![message.sender, message.reference], |row| {
                    row.get::<_, String>(0)
                })
                .map_err(to_io_error)?
                .map(|part| serde_json::from_str(&part.map_err(to_io_error)?).map_err(to_io_error))
                .collect::<io::Result<_>>()?;
            Ok(message)
        })
        .collect()
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    #[test]
    fn messages_wait_until_due_and_belong_to_their_sender() {
        let store = ScheduleStore::new(Database::open(":memory:").unwrap());
        let now = unix_seconds();
        let bob = Target::Direct("bob".into());
        store
            .add("alice", "a", &bob, &json!({"n": 1}), now + 60, "")
            .unwrap();
        // Uploading again after a lost confirmation must not duplicate it.
        store
            .add("alice", "a", &bob, &json!({"n": 2}), now + 60, "")
            .unwrap();
        assert!(store.due(now).unwrap().is_empty());
        let due = store.due(now + 60).unwrap();
        assert_eq!(due.len(), 1);
        assert_eq!(due[0].payload["n"], 2);
        assert_eq!(due[0].target, bob);

        assert!(!store.remove("mallory", "a").unwrap());
        assert!(store.remove("alice", "a").unwrap());
        assert!(!store.remove("alice", "a").unwrap());
    }

    #[test]
    fn attachments_keep_their_order_and_leave_nothing_behind() {
        let store = ScheduleStore::new(Database::open(":memory:").unwrap());
        let now = unix_seconds();
        let bob = Target::Direct("bob".into());
        let upload = |text: &str| {
            for part in 0..3 {
                store
                    .add_part("alice", "file", part, &json!(format!("{text}{part}")))
                    .unwrap();
            }
        };
        store.add_part("alice", "file", 7, &json!("stale")).unwrap();
        upload("old");
        assert!(store.due(now).unwrap().is_empty(), "not complete yet");
        upload("new");
        store
            .add("alice", "file", &bob, &json!("end"), now, "")
            .unwrap();
        let due = store.due(now).unwrap();
        assert_eq!(due[0].parts, ["new0", "new1", "new2"]);
        assert_eq!(due[0].payload, "end");
        assert!(
            store
                .add_part("alice", "file", MAX_PARTS, &json!(1))
                .is_err()
        );

        store.remove("alice", "file").unwrap();
        store
            .add("alice", "file", &bob, &json!("end"), now, "")
            .unwrap();
        assert!(store.due(now).unwrap()[0].parts.is_empty());
    }

    #[test]
    fn schedules_are_limited() {
        let store = ScheduleStore::new(Database::open(":memory:").unwrap());
        let now = unix_seconds();
        let group = Target::Group("g".into());
        let add = |reference: &str, at| store.add("alice", reference, &group, &json!({}), at, "");
        assert!(add("late", now + 2 * MAX_DELAY_SECONDS).is_err());
        assert!(add("", now).is_err());
        for index in 0..MAX_PER_SENDER {
            add(&index.to_string(), now + 60).unwrap();
        }
        assert!(add("one more", now + 60).is_err());
        assert!(add("5", now + 90).is_ok());
    }
}
