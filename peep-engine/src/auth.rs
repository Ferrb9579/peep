use std::{io, sync::LazyLock};

use argon2::{
    Argon2, PasswordHash, PasswordHasher, PasswordVerifier,
    password_hash::{SaltString, rand_core::OsRng},
};
use rusqlite::{OptionalExtension, params};
use serde::Serialize;

use crate::db::{
    Database, forbidden, hash_token, invalid, random_id, to_io_error, unix_seconds, user_id,
};

const DAY: i64 = 24 * 60 * 60;
/// Sessions expire after this much inactivity.
const SESSION_IDLE_SECONDS: i64 = 60 * DAY;

/// Verified when a username is unknown so that both login failures cost the same.
static DUMMY_HASH: LazyLock<String> =
    LazyLock::new(|| hash_password("not a real password").unwrap_or_default());

#[derive(Clone)]
pub struct AuthStore {
    database: Database,
}

#[derive(Clone, Debug, Serialize)]
pub struct AuthSession {
    pub token: String,
    pub username: String,
    pub email: String,
}

impl AuthStore {
    pub fn new(database: Database) -> Self {
        Self { database }
    }

    pub fn register(&self, email: &str, username: &str, password: &str) -> io::Result<AuthSession> {
        let email = normalize_email(email)?;
        let username = normalize_username(username)?;
        validate_password(password)?;

        // Hash before taking the database lock: Argon2 is deliberately slow.
        let password_hash = hash_password(password)?;
        let created_at = unix_seconds();
        let mut connection = self.database.lock()?;
        let transaction = connection.transaction().map_err(to_io_error)?;

        for (column, value, message) in [
            (
                "username",
                &username,
                "That username is already taken. Choose another username.",
            ),
            (
                "email",
                &email,
                "An account with that email already exists. Sign in instead.",
            ),
        ] {
            let exists: bool = transaction
                .query_row(
                    &format!("SELECT EXISTS(SELECT 1 FROM users WHERE {column} = ?1)"),
                    params![value],
                    |row| row.get(0),
                )
                .map_err(to_io_error)?;
            if exists {
                return Err(io::Error::new(io::ErrorKind::AlreadyExists, message));
            }
        }

        transaction
            .execute(
                "INSERT INTO users (email, username, password_hash, created_at)
                 VALUES (?1, ?2, ?3, ?4)",
                params![email, username, password_hash, created_at],
            )
            .map_err(to_io_error)?;
        let token = insert_session(&transaction, transaction.last_insert_rowid())?;
        transaction.commit().map_err(to_io_error)?;

        Ok(AuthSession {
            token,
            username,
            email,
        })
    }

    pub fn login(&self, username: &str, password: &str) -> io::Result<Option<AuthSession>> {
        let username = normalize_username(username)?;
        let user = self
            .database
            .lock()?
            .query_row(
                "SELECT id, email, password_hash FROM users WHERE username = ?1",
                params![username],
                |row| {
                    Ok((
                        row.get::<_, i64>(0)?,
                        row.get::<_, String>(1)?,
                        row.get::<_, String>(2)?,
                    ))
                },
            )
            .optional()
            .map_err(to_io_error)?;

        let Some((user_id, email, password_hash)) = user else {
            let _ = verify_password(password, &DUMMY_HASH);
            return Ok(None);
        };
        if !verify_password(password, &password_hash)? {
            return Ok(None);
        }
        let token = insert_session(&*self.database.lock()?, user_id)?;
        Ok(Some(AuthSession {
            token,
            username,
            email,
        }))
    }

    /// Resolves a token, extending its idle lifetime at most once per day.
    pub fn session(&self, token: &str) -> io::Result<Option<AuthSession>> {
        let now = unix_seconds();
        let hashed = hash_token(token);
        let connection = self.database.lock()?;
        let found = connection
            .query_row(
                "SELECT users.username, users.email, sessions.last_used_at
                 FROM sessions
                 JOIN users ON users.id = sessions.user_id
                 WHERE sessions.token = ?1 AND sessions.last_used_at > ?2",
                params![hashed, now - SESSION_IDLE_SECONDS],
                |row| {
                    Ok((
                        AuthSession {
                            token: token.to_string(),
                            username: row.get(0)?,
                            email: row.get(1)?,
                        },
                        row.get::<_, i64>(2)?,
                    ))
                },
            )
            .optional()
            .map_err(to_io_error)?;
        let Some((session, last_used_at)) = found else {
            return Ok(None);
        };
        if now - last_used_at > DAY {
            connection
                .execute(
                    "UPDATE sessions SET last_used_at = ?1 WHERE token = ?2",
                    params![now, hashed],
                )
                .map_err(to_io_error)?;
        }
        Ok(Some(session))
    }

    pub fn logout(&self, token: &str) -> io::Result<()> {
        self.database
            .lock()?
            .execute(
                "DELETE FROM sessions WHERE token = ?1",
                params![hash_token(token)],
            )
            .map_err(to_io_error)?;
        Ok(())
    }

    /// Replaces the password and signs out every other device.
    pub fn change_password(
        &self,
        session: &AuthSession,
        current: &str,
        replacement: &str,
    ) -> io::Result<()> {
        validate_password(replacement)?;
        let password_hash: String = self
            .database
            .lock()?
            .query_row(
                "SELECT password_hash FROM users WHERE username = ?1",
                params![session.username],
                |row| row.get(0),
            )
            .map_err(to_io_error)?;
        if !verify_password(current, &password_hash)? {
            return Err(forbidden("Your current password is incorrect."));
        }
        let replacement_hash = hash_password(replacement)?;
        let mut connection = self.database.lock()?;
        let transaction = connection.transaction().map_err(to_io_error)?;
        transaction
            .execute(
                "UPDATE users SET password_hash = ?1 WHERE username = ?2",
                params![replacement_hash, session.username],
            )
            .map_err(to_io_error)?;
        transaction
            .execute(
                "DELETE FROM sessions
                 WHERE user_id = (SELECT id FROM users WHERE username = ?1) AND token != ?2",
                params![session.username, hash_token(&session.token)],
            )
            .map_err(to_io_error)?;
        transaction.commit().map_err(to_io_error)
    }

    pub fn user_exists(&self, username: &str) -> io::Result<bool> {
        let username = normalize_username(username)?;
        Ok(user_id(&*self.database.lock()?, &username)?.is_some())
    }

    pub fn purge_expired(&self) -> io::Result<()> {
        self.database
            .lock()?
            .execute(
                "DELETE FROM sessions WHERE last_used_at <= ?1",
                params![unix_seconds() - SESSION_IDLE_SECONDS],
            )
            .map_err(to_io_error)?;
        Ok(())
    }
}

fn insert_session(connection: &rusqlite::Connection, user_id: i64) -> io::Result<String> {
    let token = random_id(32);
    let now = unix_seconds();
    connection
        .execute(
            "INSERT INTO sessions (token, user_id, created_at, last_used_at)
             VALUES (?1, ?2, ?3, ?3)",
            params![hash_token(&token), user_id, now],
        )
        .map_err(to_io_error)?;
    Ok(token)
}

fn normalize_email(email: &str) -> io::Result<String> {
    let email = email.trim().to_ascii_lowercase();
    if !email.contains('@') || email.len() > 254 {
        return Err(invalid("email is invalid"));
    }
    Ok(email)
}

pub fn normalize_username(username: &str) -> io::Result<String> {
    let username = username.trim().to_ascii_lowercase();
    let valid = (3..=32).contains(&username.len())
        && username
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-');
    if !valid {
        return Err(invalid(
            "username must be 3-32 chars using letters, numbers, _ or -",
        ));
    }
    Ok(username)
}

fn validate_password(password: &str) -> io::Result<()> {
    // The upper bound keeps Argon2 input, and therefore login cost, bounded.
    if !(8..=1024).contains(&password.len()) {
        return Err(invalid("password must be at least 8 characters"));
    }
    Ok(())
}

fn hash_password(password: &str) -> io::Result<String> {
    let salt = SaltString::generate(&mut OsRng);
    Argon2::default()
        .hash_password(password.as_bytes(), &salt)
        .map(|hash| hash.to_string())
        .map_err(|error| io::Error::other(error.to_string()))
}

fn verify_password(password: &str, password_hash: &str) -> io::Result<bool> {
    let parsed =
        PasswordHash::new(password_hash).map_err(|error| io::Error::other(error.to_string()))?;
    Ok(Argon2::default()
        .verify_password(password.as_bytes(), &parsed)
        .is_ok())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn store() -> AuthStore {
        AuthStore::new(Database::open(":memory:").unwrap())
    }

    #[test]
    fn duplicate_registration_is_readable_and_keeps_original_account() {
        let store = store();
        store
            .register("alice@example.invalid", "alice", "password123")
            .unwrap();
        let duplicate_username = store
            .register("other@example.invalid", "ALICE", "different123")
            .unwrap_err();
        assert_eq!(duplicate_username.kind(), io::ErrorKind::AlreadyExists);
        assert!(
            duplicate_username
                .to_string()
                .contains("username is already taken")
        );
        let duplicate_email = store
            .register("alice@example.invalid", "other", "different123")
            .unwrap_err();
        assert!(duplicate_email.to_string().contains("email already exists"));
        assert!(store.login("alice", "password123").unwrap().is_some());
        assert!(store.login("alice", "different123").unwrap().is_none());
        store
            .register("other@example.invalid", "other", "different123")
            .unwrap();
    }

    #[test]
    fn logout_password_change_and_expiry_revoke_sessions() {
        let store = store();
        let first = store
            .register("alice@example.invalid", "alice", "password123")
            .unwrap();
        let second = store.login("alice", "password123").unwrap().unwrap();
        store.logout(&second.token).unwrap();
        assert!(store.session(&second.token).unwrap().is_none());

        let third = store.login("alice", "password123").unwrap().unwrap();
        assert_eq!(
            store
                .change_password(&first, "wrong", "newpassword1")
                .unwrap_err()
                .kind(),
            io::ErrorKind::PermissionDenied
        );
        store
            .change_password(&first, "password123", "newpassword1")
            .unwrap();
        assert!(store.session(&first.token).unwrap().is_some());
        assert!(store.session(&third.token).unwrap().is_none());
        assert!(store.login("alice", "password123").unwrap().is_none());

        store
            .database
            .lock()
            .unwrap()
            .execute("UPDATE sessions SET last_used_at = 1", [])
            .unwrap();
        assert!(store.session(&first.token).unwrap().is_none());
    }
}
