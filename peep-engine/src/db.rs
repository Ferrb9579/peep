//! Shared SQLite connection, schema and small helpers used by every store.

use std::{
    io,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, MutexGuard},
    time::{SystemTime, UNIX_EPOCH},
};

use argon2::password_hash::rand_core::{OsRng, RngCore};
use base64::{Engine as _, engine::general_purpose};
use rusqlite::{Connection, OptionalExtension, params};
use sha2::{Digest, Sha256};

const DEFAULT_DATABASE_PATH: &str = "peep-mailboxes.sqlite3";

const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS users (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    email TEXT NOT NULL UNIQUE,
    username TEXT NOT NULL UNIQUE,
    password_hash TEXT NOT NULL,
    created_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS sessions (
    token TEXT PRIMARY KEY,
    user_id INTEGER NOT NULL,
    created_at INTEGER NOT NULL,
    FOREIGN KEY(user_id) REFERENCES users(id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS idx_users_username ON users(username);
CREATE INDEX IF NOT EXISTS idx_sessions_user_id ON sessions(user_id);
CREATE TABLE IF NOT EXISTS mailbox_messages (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    room TEXT NOT NULL,
    sender TEXT NOT NULL,
    payload TEXT NOT NULL,
    created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_mailbox_room_id ON mailbox_messages(room, id);
CREATE INDEX IF NOT EXISTS idx_mailbox_room_sender ON mailbox_messages(room, sender);
CREATE TABLE IF NOT EXISTS groups (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    owner_user_id INTEGER NOT NULL,
    created_at INTEGER NOT NULL,
    FOREIGN KEY(owner_user_id) REFERENCES users(id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS group_members (
    group_id TEXT NOT NULL,
    user_id INTEGER NOT NULL,
    role TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY(group_id, user_id),
    FOREIGN KEY(group_id) REFERENCES groups(id) ON DELETE CASCADE,
    FOREIGN KEY(user_id) REFERENCES users(id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS idx_group_members_user_id ON group_members(user_id);
CREATE TABLE IF NOT EXISTS identity_keys (
    user_id INTEGER PRIMARY KEY,
    public_key TEXT NOT NULL,
    updated_at INTEGER NOT NULL,
    FOREIGN KEY(user_id) REFERENCES users(id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS group_key_envelopes (
    group_id TEXT NOT NULL,
    user_id INTEGER NOT NULL,
    encrypted_key TEXT NOT NULL,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY(group_id, user_id),
    FOREIGN KEY(group_id) REFERENCES groups(id) ON DELETE CASCADE,
    FOREIGN KEY(user_id) REFERENCES users(id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS conference_sessions (
    group_id TEXT PRIMARY KEY,
    mode TEXT NOT NULL,
    created_by_user_id INTEGER NOT NULL,
    created_at INTEGER NOT NULL,
    active INTEGER NOT NULL,
    FOREIGN KEY(group_id) REFERENCES groups(id) ON DELETE CASCADE,
    FOREIGN KEY(created_by_user_id) REFERENCES users(id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS group_messages (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    group_id TEXT NOT NULL,
    sender TEXT NOT NULL,
    payload TEXT NOT NULL,
    silent INTEGER NOT NULL,
    created_at INTEGER NOT NULL,
    FOREIGN KEY(group_id) REFERENCES groups(id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS group_deliveries (
    username TEXT NOT NULL,
    group_id TEXT NOT NULL,
    message_id INTEGER NOT NULL,
    PRIMARY KEY(username, group_id, message_id),
    FOREIGN KEY(message_id) REFERENCES group_messages(id) ON DELETE CASCADE
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS idx_group_deliveries_message ON group_deliveries(message_id);
CREATE INDEX IF NOT EXISTS idx_group_messages_group ON group_messages(group_id, id);
CREATE TABLE IF NOT EXISTS scheduled_messages (
    sender TEXT NOT NULL,
    reference TEXT NOT NULL,
    target TEXT NOT NULL,
    is_group INTEGER NOT NULL,
    payload TEXT NOT NULL,
    deliver_at INTEGER NOT NULL,
    PRIMARY KEY(sender, reference)
);
CREATE INDEX IF NOT EXISTS idx_scheduled_deliver_at ON scheduled_messages(deliver_at);
CREATE TABLE IF NOT EXISTS scheduled_parts (
    sender TEXT NOT NULL,
    reference TEXT NOT NULL,
    part INTEGER NOT NULL,
    payload TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY(sender, reference, part)
);
CREATE TABLE IF NOT EXISTS blocks (
    username TEXT NOT NULL,
    blocked TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY(username, blocked)
) WITHOUT ROWID;
";

/// One WAL connection shared by all stores. Statements are short, so a single
/// mutex is simpler and safer than coordinating several writers.
#[derive(Clone)]
pub struct Database {
    connection: Arc<Mutex<Connection>>,
}

impl Database {
    pub fn open_from_env() -> io::Result<Self> {
        let path = std::env::var("PEEP_MAILBOX_PATH")
            .or_else(|_| std::env::var("PEEP_DB_PATH"))
            .map(PathBuf::from)
            .unwrap_or_else(|_| PathBuf::from(DEFAULT_DATABASE_PATH));
        println!("sqlite path: {}", path.display());
        Self::open(path)
    }

    pub fn open(path: impl AsRef<Path>) -> io::Result<Self> {
        let path = path.as_ref();
        if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
            std::fs::create_dir_all(parent)?;
        }
        let mut connection = Connection::open(path).map_err(to_io_error)?;
        connection
            .execute_batch("PRAGMA journal_mode = WAL; PRAGMA foreign_keys = ON;")
            .map_err(to_io_error)?;
        connection.execute_batch(SCHEMA).map_err(to_io_error)?;
        migrate(&mut connection)?;
        Ok(Self {
            connection: Arc::new(Mutex::new(connection)),
        })
    }

    pub fn lock(&self) -> io::Result<MutexGuard<'_, Connection>> {
        self.connection
            .lock()
            .map_err(|_| io::Error::other("sqlite connection lock poisoned"))
    }
}

/// Upgrades databases created before `user_version` was tracked.
fn migrate(connection: &mut Connection) -> io::Result<()> {
    let version: i64 = connection
        .query_row("PRAGMA user_version", [], |row| row.get(0))
        .map_err(to_io_error)?;
    if version < 1 {
        migrate_sessions(connection)?;
    }
    if version < 2 {
        // Counts how often a group's key was replaced.
        connection
            .execute_batch(
                "BEGIN;
                 ALTER TABLE group_key_envelopes ADD COLUMN epoch INTEGER NOT NULL DEFAULT 0;
                 PRAGMA user_version = 2;
                 COMMIT;",
            )
            .map_err(to_io_error)?;
    }
    if version < 3 {
        connection.execute_batch(DEVICES).map_err(to_io_error)?;
    }
    Ok(())
}

/// Gives every signed-in device its own queue. Before, an account had one
/// queue and a message was deleted once any device had it.
const DEVICES: &str = "
BEGIN;
ALTER TABLE sessions ADD COLUMN id TEXT NOT NULL DEFAULT '';
ALTER TABLE sessions ADD COLUMN name TEXT NOT NULL DEFAULT '';
ALTER TABLE sessions ADD COLUMN linked INTEGER NOT NULL DEFAULT 0;
UPDATE sessions SET id = lower(hex(randomblob(12))), linked = 1;
CREATE UNIQUE INDEX idx_sessions_id ON sessions(id);
CREATE TABLE mailbox_deliveries (
    username TEXT NOT NULL,
    device TEXT NOT NULL,
    room TEXT NOT NULL,
    message_id INTEGER NOT NULL,
    quiet INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY(username, device, room, message_id),
    FOREIGN KEY(message_id) REFERENCES mailbox_messages(id) ON DELETE CASCADE
) WITHOUT ROWID;
CREATE INDEX idx_mailbox_deliveries_message ON mailbox_deliveries(message_id);
INSERT INTO mailbox_deliveries (username, device, room, message_id)
    SELECT CASE WHEN room GLOB 'dm:' || sender || ':*'
        THEN substr(room, length(sender) + 5)
        ELSE substr(room, 4, length(room) - length(sender) - 4) END, '', room, id
    FROM mailbox_messages;
CREATE TABLE device_group_deliveries (
    username TEXT NOT NULL,
    device TEXT NOT NULL,
    group_id TEXT NOT NULL,
    message_id INTEGER NOT NULL,
    quiet INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY(username, device, group_id, message_id),
    FOREIGN KEY(message_id) REFERENCES group_messages(id) ON DELETE CASCADE
) WITHOUT ROWID;
INSERT INTO device_group_deliveries (username, device, group_id, message_id)
    SELECT username, '', group_id, message_id FROM group_deliveries;
DROP TABLE group_deliveries;
ALTER TABLE device_group_deliveries RENAME TO group_deliveries;
CREATE INDEX idx_group_deliveries_message ON group_deliveries(message_id);
ALTER TABLE scheduled_messages ADD COLUMN device TEXT NOT NULL DEFAULT '';
ALTER TABLE group_key_envelopes ADD COLUMN key_id TEXT NOT NULL DEFAULT '';
CREATE TABLE link_requests (
    device TEXT PRIMARY KEY,
    request TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    answer TEXT
);
CREATE TABLE archive_parts (
    user_id INTEGER NOT NULL,
    name TEXT NOT NULL,
    part INTEGER NOT NULL,
    data TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY(user_id, name, part),
    FOREIGN KEY(user_id) REFERENCES users(id) ON DELETE CASCADE
);
CREATE TABLE backups (
    user_id INTEGER PRIMARY KEY,
    upload TEXT NOT NULL,
    key_id TEXT NOT NULL,
    parts INTEGER NOT NULL,
    size INTEGER NOT NULL,
    created_at INTEGER NOT NULL,
    FOREIGN KEY(user_id) REFERENCES users(id) ON DELETE CASCADE
);
PRAGMA user_version = 3;
COMMIT;
";

fn migrate_sessions(connection: &mut Connection) -> io::Result<()> {
    let transaction = connection.transaction().map_err(to_io_error)?;
    transaction
        .execute_batch(
            "ALTER TABLE mailbox_messages ADD COLUMN silent INTEGER NOT NULL DEFAULT 0;
             ALTER TABLE sessions ADD COLUMN last_used_at INTEGER NOT NULL DEFAULT 0;
             UPDATE sessions SET last_used_at = created_at;",
        )
        .map_err(to_io_error)?;
    // Session tokens used to be stored verbatim. Hash them in place so existing
    // sign-ins survive while a leaked database no longer grants access.
    let tokens = {
        let mut statement = transaction
            .prepare("SELECT token FROM sessions")
            .map_err(to_io_error)?;
        statement
            .query_map([], |row| row.get::<_, String>(0))
            .map_err(to_io_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(to_io_error)?
    };
    for token in tokens {
        transaction
            .execute(
                "UPDATE sessions SET token = ?1 WHERE token = ?2",
                params![hash_token(&token), token],
            )
            .map_err(to_io_error)?;
    }
    transaction
        .execute_batch("PRAGMA user_version = 1;")
        .map_err(to_io_error)?;
    transaction.commit().map_err(to_io_error)
}

pub fn hash_token(token: &str) -> String {
    general_purpose::URL_SAFE_NO_PAD.encode(Sha256::digest(token.as_bytes()))
}

pub fn random_id(bytes: usize) -> String {
    let mut buffer = vec![0_u8; bytes];
    OsRng.fill_bytes(&mut buffer);
    general_purpose::URL_SAFE_NO_PAD.encode(buffer)
}

pub fn unix_seconds() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |elapsed| elapsed.as_secs() as i64)
}

pub fn to_io_error(error: impl std::error::Error + Send + Sync + 'static) -> io::Error {
    io::Error::other(error)
}

pub fn invalid(message: impl Into<String>) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message.into())
}

pub fn not_found(message: impl Into<String>) -> io::Error {
    io::Error::new(io::ErrorKind::NotFound, message.into())
}

pub fn forbidden(message: impl Into<String>) -> io::Error {
    io::Error::new(io::ErrorKind::PermissionDenied, message.into())
}

pub fn user_id(connection: &Connection, username: &str) -> io::Result<Option<i64>> {
    connection
        .query_row(
            "SELECT id FROM users WHERE username = ?1",
            params![username],
            |row| row.get(0),
        )
        .optional()
        .map_err(to_io_error)
}

pub fn require_user_id(connection: &Connection, username: &str) -> io::Result<i64> {
    user_id(connection, username)?
        .ok_or_else(|| not_found(format!("username does not exist: {username}")))
}

/// Resolves `username` and fails unless they belong to `group_id`.
pub fn require_group_member(
    connection: &Connection,
    username: &str,
    group_id: &str,
) -> io::Result<i64> {
    let user_id = require_user_id(connection, username)?;
    let member: bool = connection
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM group_members WHERE group_id = ?1 AND user_id = ?2)",
            params![group_id, user_id],
            |row| row.get(0),
        )
        .map_err(to_io_error)?;
    if member {
        Ok(user_id)
    } else {
        Err(forbidden("user is not a member of this group"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn legacy_plaintext_sessions_are_hashed_and_keep_working() {
        let path = std::env::temp_dir().join(format!("peep-migrate-{}.sqlite3", random_id(8)));
        {
            let legacy = Connection::open(&path).unwrap();
            legacy.execute_batch(SCHEMA).unwrap();
            legacy
                .execute_batch(
                    "INSERT INTO users VALUES (1, 'a@example.com', 'alice', 'x', 1);
                     INSERT INTO mailbox_messages VALUES (7, 'dm:alice:bob', 'bob', '{}', 1);",
                )
                .unwrap();
            legacy
                .execute(
                    "INSERT INTO sessions VALUES ('legacy-token', 1, ?1)",
                    params![unix_seconds()],
                )
                .unwrap();
        }
        for _ in 0..2 {
            let database = Database::open(&path).unwrap();
            let stored: String = database
                .lock()
                .unwrap()
                .query_row("SELECT token FROM sessions", [], |row| row.get(0))
                .unwrap();
            assert_eq!(stored, hash_token("legacy-token"));
            let auth = crate::auth::AuthStore::new(database.clone());
            assert_eq!(
                auth.session("legacy-token").unwrap().unwrap().username,
                "alice"
            );
            assert!(auth.session(&stored).unwrap().is_none());
            let device = auth.session("legacy-token").unwrap().unwrap().device;
            crate::devices::DeviceStore::new(database.clone())
                .publish_identity("alice", &device, "key", false)
                .unwrap();
            let mailbox = crate::mailbox::MailboxStore::new(database);
            let pending = mailbox.pending("dm:alice:bob", "alice", &device).unwrap();
            assert_eq!(pending.len(), 1);
        }
        for suffix in ["", "-shm", "-wal"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", path.display()));
        }
    }
}
