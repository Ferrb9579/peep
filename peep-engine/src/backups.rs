//! Encrypted archives, uploaded in parts: backups, and histories on their way
//! to a newly linked device. The server cannot read either.

use std::io;

use rusqlite::{OptionalExtension, params};
use serde::Serialize;

use crate::db::{Database, invalid, not_found, require_user_id, to_io_error, unix_seconds};

const MAX_PART_BYTES: usize = 400 * 1024;
const MAX_PARTS: i64 = 1000;
/// Leaves room for the current backup while the next one is uploaded.
const MAX_ACCOUNT_BYTES: i64 = 200 * 1024 * 1024;
const MAX_ID_BYTES: usize = 64;
const ABANDONED_SECONDS: i64 = 24 * 60 * 60;

#[derive(Clone)]
pub struct BackupStore {
    database: Database,
}

#[derive(Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Backup {
    pub key_id: String,
    pub parts: i64,
    pub size: i64,
    pub created_at: i64,
}

/// What an uploaded part belongs to.
pub enum Archive<'a> {
    Backup(&'a str),
    Link(&'a str),
}

impl Archive<'_> {
    fn name(&self) -> io::Result<String> {
        let (kind, id) = match self {
            Self::Backup(id) => ("backup", id),
            Self::Link(id) => ("link", id),
        };
        if id.is_empty() || id.len() > MAX_ID_BYTES {
            return Err(invalid("the upload is invalid"));
        }
        Ok(format!("{kind}:{id}"))
    }
}

impl BackupStore {
    pub fn new(database: Database) -> Self {
        Self { database }
    }

    pub fn put(
        &self,
        username: &str,
        archive: &Archive<'_>,
        part: i64,
        data: &str,
    ) -> io::Result<()> {
        let name = archive.name()?;
        if !(0..MAX_PARTS).contains(&part) || data.is_empty() || data.len() > MAX_PART_BYTES {
            return Err(invalid("the upload is too large"));
        }
        let connection = self.database.lock()?;
        let user_id = require_user_id(&connection, username)?;
        if part == 0 {
            // A new upload; earlier ones that never finished are abandoned.
            connection
                .execute(
                    "DELETE FROM archive_parts WHERE user_id = ?1
                       AND name GLOB substr(?2, 1, instr(?2, ':')) || '*'
                       AND (name = ?2 OR ?2 GLOB 'backup:*')
                       AND NOT EXISTS (SELECT 1 FROM backups
                           WHERE backups.user_id = ?1 AND 'backup:' || upload = name)",
                    params![user_id, name],
                )
                .map_err(to_io_error)?;
        }
        let used: i64 = connection
            .query_row(
                "SELECT COALESCE(SUM(octet_length(data)), 0) FROM archive_parts WHERE user_id = ?1",
                params![user_id],
                |row| row.get(0),
            )
            .map_err(to_io_error)?;
        if used + data.len() as i64 > MAX_ACCOUNT_BYTES {
            return Err(invalid("the upload is too large"));
        }
        connection
            .execute(
                "INSERT OR REPLACE INTO archive_parts (user_id, name, part, data, created_at)
                 VALUES (?1, ?2, ?3, ?4, ?5)",
                params![user_id, name, part, data, unix_seconds()],
            )
            .map_err(to_io_error)?;
        Ok(())
    }

    pub fn get(&self, username: &str, archive: &Archive<'_>, part: i64) -> io::Result<String> {
        let connection = self.database.lock()?;
        let user_id = require_user_id(&connection, username)?;
        connection
            .query_row(
                "SELECT data FROM archive_parts WHERE user_id = ?1 AND name = ?2 AND part = ?3",
                params![user_id, archive.name()?, part],
                |row| row.get(0),
            )
            .optional()
            .map_err(to_io_error)?
            .ok_or_else(|| not_found("that part is missing"))
    }

    pub fn discard(&self, username: &str, archive: &Archive<'_>) -> io::Result<()> {
        let connection = self.database.lock()?;
        let user_id = require_user_id(&connection, username)?;
        connection
            .execute(
                "DELETE FROM archive_parts WHERE user_id = ?1 AND name = ?2",
                params![user_id, archive.name()?],
            )
            .map_err(to_io_error)?;
        Ok(())
    }

    /// Makes a complete upload the account's backup in place of the last one.
    pub fn commit(&self, username: &str, upload: &str, parts: i64, key_id: &str) -> io::Result<()> {
        let name = Archive::Backup(upload).name()?;
        if key_id.is_empty() || key_id.len() > MAX_ID_BYTES {
            return Err(invalid("the backup key is invalid"));
        }
        let mut connection = self.database.lock()?;
        let transaction = connection.transaction().map_err(to_io_error)?;
        let user_id = require_user_id(&transaction, username)?;
        let (stored, last, size): (i64, i64, i64) = transaction
            .query_row(
                "SELECT COUNT(*), COALESCE(MAX(part), -1), COALESCE(SUM(octet_length(data)), 0)
                 FROM archive_parts WHERE user_id = ?1 AND name = ?2",
                params![user_id, name],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            )
            .map_err(to_io_error)?;
        if parts < 1 || stored != parts || last != parts - 1 {
            return Err(invalid("the backup was not uploaded completely"));
        }
        transaction
            .execute(
                "INSERT OR REPLACE INTO backups (user_id, upload, key_id, parts, size, created_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                params![user_id, upload, key_id, parts, size, unix_seconds()],
            )
            .map_err(to_io_error)?;
        transaction
            .execute(
                "DELETE FROM archive_parts
                 WHERE user_id = ?1 AND name GLOB 'backup:*' AND name != ?2",
                params![user_id, name],
            )
            .map_err(to_io_error)?;
        transaction.commit().map_err(to_io_error)
    }

    pub fn status(&self, username: &str) -> io::Result<Option<Backup>> {
        Ok(self.current(username)?.map(|(_, backup)| backup))
    }

    /// One part of the current backup. `created_at` guards against reading
    /// parts of two different backups.
    pub fn fetch(&self, username: &str, created_at: i64, part: i64) -> io::Result<String> {
        match self.current(username)? {
            Some((upload, backup)) if backup.created_at == created_at => {
                self.get(username, &Archive::Backup(&upload), part)
            }
            _ => Err(not_found("the backup was replaced; please try again")),
        }
    }

    pub fn delete(&self, username: &str) -> io::Result<()> {
        let mut connection = self.database.lock()?;
        let transaction = connection.transaction().map_err(to_io_error)?;
        let user_id = require_user_id(&transaction, username)?;
        for statement in [
            "DELETE FROM backups WHERE user_id = ?1",
            "DELETE FROM archive_parts WHERE user_id = ?1 AND name GLOB 'backup:*'",
        ] {
            transaction
                .execute(statement, params![user_id])
                .map_err(to_io_error)?;
        }
        transaction.commit().map_err(to_io_error)
    }

    pub fn purge_expired(&self) -> io::Result<()> {
        self.database
            .lock()?
            .execute(
                "DELETE FROM archive_parts WHERE created_at < ?1 AND NOT EXISTS (
                     SELECT 1 FROM backups WHERE backups.user_id = archive_parts.user_id
                       AND 'backup:' || upload = name)",
                params![unix_seconds() - ABANDONED_SECONDS],
            )
            .map_err(to_io_error)?;
        Ok(())
    }

    fn current(&self, username: &str) -> io::Result<Option<(String, Backup)>> {
        let connection = self.database.lock()?;
        let user_id = require_user_id(&connection, username)?;
        connection
            .query_row(
                "SELECT upload, key_id, parts, size, created_at FROM backups WHERE user_id = ?1",
                params![user_id],
                |row| {
                    Ok((
                        row.get(0)?,
                        Backup {
                            key_id: row.get(1)?,
                            parts: row.get(2)?,
                            size: row.get(3)?,
                            created_at: row.get(4)?,
                        },
                    ))
                },
            )
            .optional()
            .map_err(to_io_error)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_backup_is_only_replaced_by_a_complete_one() {
        let database = Database::open(":memory:").unwrap();
        database
            .lock()
            .unwrap()
            .execute_batch(
                "INSERT INTO users VALUES (1, 'a@example.com', 'alice', 'x', 1);
                 INSERT INTO users VALUES (2, 'b@example.com', 'bob', 'x', 1);",
            )
            .unwrap();
        let store = BackupStore::new(database);
        let put = |upload: &str, part, data: &str| {
            store
                .put("alice", &Archive::Backup(upload), part, data)
                .unwrap();
        };
        put("one", 0, "a");
        put("one", 1, "b");
        assert!(store.commit("alice", "one", 3, "key").is_err());
        assert_eq!(store.status("alice").unwrap(), None);
        store.commit("alice", "one", 2, "key").unwrap();
        let first = store.status("alice").unwrap().unwrap();
        assert_eq!((first.parts, first.size), (2, 2));
        assert_eq!(store.status("bob").unwrap(), None);

        // Neither an unfinished backup nor a link disturbs it.
        put("two", 0, "c");
        store.put("alice", &Archive::Link("d"), 0, "link").unwrap();
        assert_eq!(store.fetch("alice", first.created_at, 1).unwrap(), "b");
        assert!(store.fetch("alice", first.created_at - 1, 1).is_err());
        assert!(store.get("bob", &Archive::Link("d"), 0).is_err());

        put("three", 0, "d");
        store.commit("alice", "three", 1, "key").unwrap();
        let second = store.status("alice").unwrap().unwrap();
        assert_eq!(store.fetch("alice", second.created_at, 0).unwrap(), "d");
        assert!(store.get("alice", &Archive::Backup("one"), 0).is_err());
        assert!(store.get("alice", &Archive::Backup("two"), 0).is_err());
        assert_eq!(store.get("alice", &Archive::Link("d"), 0).unwrap(), "link");

        store.delete("alice").unwrap();
        assert_eq!(store.status("alice").unwrap(), None);
        assert!(store.get("alice", &Archive::Backup("three"), 0).is_err());
    }
}
