//! Accounts that other accounts do not want to hear from.

use std::io;

use rusqlite::params;

use crate::{
    auth::normalize_username,
    db::{Database, invalid, require_user_id, to_io_error, unix_seconds},
};

const MAX_BLOCKS: i64 = 1000;

#[derive(Clone)]
pub struct BlockStore {
    database: Database,
}

impl BlockStore {
    pub fn new(database: Database) -> Self {
        Self { database }
    }

    pub fn set(&self, username: &str, contact: &str, blocked: bool) -> io::Result<String> {
        let contact = normalize_username(contact)?;
        if contact == username {
            return Err(invalid("you cannot block yourself"));
        }
        let connection = self.database.lock()?;
        require_user_id(&connection, &contact)?;
        if blocked {
            let count: i64 = connection
                .query_row(
                    "SELECT COUNT(*) FROM blocks WHERE username = ?1",
                    params![username],
                    |row| row.get(0),
                )
                .map_err(to_io_error)?;
            if count >= MAX_BLOCKS {
                return Err(invalid("you have blocked too many people"));
            }
            connection.execute(
                "INSERT OR IGNORE INTO blocks (username, blocked, created_at) VALUES (?1, ?2, ?3)",
                params![username, contact, unix_seconds()],
            )
        } else {
            connection.execute(
                "DELETE FROM blocks WHERE username = ?1 AND blocked = ?2",
                params![username, contact],
            )
        }
        .map_err(to_io_error)?;
        Ok(contact)
    }

    pub fn list(&self, username: &str) -> io::Result<Vec<String>> {
        let connection = self.database.lock()?;
        let mut statement = connection
            .prepare("SELECT blocked FROM blocks WHERE username = ?1 ORDER BY blocked")
            .map_err(to_io_error)?;
        statement
            .query_map(params![username], |row| row.get(0))
            .map_err(to_io_error)?
            .collect::<Result<_, _>>()
            .map_err(to_io_error)
    }

    /// Whether `username` blocked `sender`.
    pub fn is_blocked(&self, username: &str, sender: &str) -> io::Result<bool> {
        self.database
            .lock()?
            .prepare_cached("SELECT 1 FROM blocks WHERE username = ?1 AND blocked = ?2")
            .and_then(|mut statement| statement.exists(params![username, sender]))
            .map_err(to_io_error)
    }

    /// Fails if any of `members` does not want to share a group with `owner`.
    pub fn require_welcome(&self, owner: &str, members: &[String]) -> io::Result<()> {
        for member in members {
            let member = normalize_username(member)?;
            if self.is_blocked(&member, owner)? {
                return Err(invalid(format!("{member} cannot be added to this group")));
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::auth::AuthStore;

    #[test]
    fn blocks_belong_to_one_account_and_can_be_lifted() {
        let database = Database::open(":memory:").unwrap();
        let auth = AuthStore::new(database.clone());
        for name in ["alice", "bob"] {
            auth.register(&format!("{name}@example.com"), name, "PeepTest!2026", "")
                .unwrap();
        }
        let blocks = BlockStore::new(database);
        assert!(blocks.set("alice", "alice", true).is_err());
        assert!(blocks.set("alice", "nobody", true).is_err());
        for _ in 0..2 {
            blocks.set("alice", "BOB", true).unwrap();
        }
        assert_eq!(blocks.list("alice").unwrap(), ["bob"]);
        assert!(blocks.is_blocked("alice", "bob").unwrap());
        assert!(!blocks.is_blocked("bob", "alice").unwrap());
        assert!(blocks.require_welcome("bob", &["alice".into()]).is_err());
        assert!(blocks.require_welcome("alice", &["bob".into()]).is_ok());
        blocks.set("alice", "bob", false).unwrap();
        assert!(!blocks.is_blocked("alice", "bob").unwrap());
    }
}
