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
const BATCH: i64 = 100;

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
    pub reference: String,
    pub target: Target,
    pub payload: Value,
}

#[derive(Clone)]
pub struct ScheduleStore {
    database: Database,
}

impl ScheduleStore {
    pub fn new(database: Database) -> Self {
        Self { database }
    }

    /// Adds a message, or replaces the sender's one with the same reference.
    pub fn add(
        &self,
        sender: &str,
        reference: &str,
        target: &Target,
        payload: &Value,
        deliver_at: i64,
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
                     (sender, reference, target, is_group, payload, deliver_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                params![
                    sender,
                    reference,
                    target,
                    is_group,
                    payload.to_string(),
                    deliver_at
                ],
            )
            .map_err(to_io_error)?;
        Ok(())
    }

    /// Returns whether the message was still waiting.
    pub fn remove(&self, sender: &str, reference: &str) -> io::Result<bool> {
        let removed = self
            .database
            .lock()?
            .execute(
                "DELETE FROM scheduled_messages WHERE sender = ?1 AND reference = ?2",
                params![sender, reference],
            )
            .map_err(to_io_error)?;
        Ok(removed > 0)
    }

    pub fn due(&self, now: i64) -> io::Result<Vec<Scheduled>> {
        let connection = self.database.lock()?;
        let mut statement = connection
            .prepare_cached(
                "SELECT sender, reference, target, is_group, payload FROM scheduled_messages
                 WHERE deliver_at <= ?1 ORDER BY deliver_at, rowid LIMIT ?2",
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
                        target: if is_group {
                            Target::Group(target)
                        } else {
                            Target::Direct(target)
                        },
                        payload: Value::Null,
                    },
                    row.get::<_, String>(4)?,
                ))
            })
            .map_err(to_io_error)?;
        rows.map(|row| {
            let (mut message, payload) = row.map_err(to_io_error)?;
            message.payload = serde_json::from_str(&payload).map_err(to_io_error)?;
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
            .add("alice", "a", &bob, &json!({"n": 1}), now + 60)
            .unwrap();
        // Uploading again after a lost confirmation must not duplicate it.
        store
            .add("alice", "a", &bob, &json!({"n": 2}), now + 60)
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
    fn schedules_are_limited() {
        let store = ScheduleStore::new(Database::open(":memory:").unwrap());
        let now = unix_seconds();
        let group = Target::Group("g".into());
        let add = |reference: &str, at| store.add("alice", reference, &group, &json!({}), at);
        assert!(add("late", now + 2 * MAX_DELAY_SECONDS).is_err());
        assert!(add("", now).is_err());
        for index in 0..MAX_PER_SENDER {
            add(&index.to_string(), now + 60).unwrap();
        }
        assert!(add("one more", now + 60).is_err());
        assert!(add("5", now + 90).is_ok());
    }
}
