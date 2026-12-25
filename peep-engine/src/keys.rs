//! Public identity keys and sealed group keys. Both are opaque to the server.

use std::io;

use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};

use crate::{
    auth::normalize_username,
    db::{Database, invalid, require_group_member, require_user_id, to_io_error, unix_seconds},
};

const MAX_KEY_MATERIAL: usize = 16 * 1024;

#[derive(Clone)]
pub struct KeyStore {
    database: Database,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MemberPublicKey {
    pub username: String,
    pub public_key: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GroupKeyEnvelopeInput {
    pub username: String,
    pub encrypted_key: String,
    /// Raised whenever the group's key is replaced.
    #[serde(default)]
    pub epoch: i64,
    /// Names the key, so that two devices cannot replace it differently.
    #[serde(default)]
    pub key_id: String,
}

impl KeyStore {
    pub fn new(database: Database) -> Self {
        Self { database }
    }

    pub fn identity_key(&self, username: &str) -> io::Result<MemberPublicKey> {
        let username = normalize_username(username)?;
        let connection = self.database.lock()?;
        let user_id = require_user_id(&connection, &username)?;
        let public_key = connection
            .query_row(
                "SELECT public_key FROM identity_keys WHERE user_id = ?1",
                params![user_id],
                |row| row.get(0),
            )
            .optional()
            .map_err(to_io_error)?;
        Ok(MemberPublicKey {
            username,
            public_key,
        })
    }

    pub fn group_member_public_keys(
        &self,
        requester: &str,
        group_id: &str,
    ) -> io::Result<Vec<MemberPublicKey>> {
        let connection = self.database.lock()?;
        require_group_member(&connection, requester, group_id)?;
        let mut statement = connection
            .prepare(
                "SELECT users.username, identity_keys.public_key
                 FROM group_members
                 JOIN users ON users.id = group_members.user_id
                 LEFT JOIN identity_keys ON identity_keys.user_id = users.id
                 WHERE group_members.group_id = ?1
                 ORDER BY users.username ASC",
            )
            .map_err(to_io_error)?;
        statement
            .query_map(params![group_id], |row| {
                Ok(MemberPublicKey {
                    username: row.get(0)?,
                    public_key: row.get(1)?,
                })
            })
            .map_err(to_io_error)?
            .collect::<Result<_, _>>()
            .map_err(to_io_error)
    }

    pub fn update_group_key_envelopes(
        &self,
        requester: &str,
        group_id: &str,
        envelopes: &[GroupKeyEnvelopeInput],
    ) -> io::Result<()> {
        let mut connection = self.database.lock()?;
        let transaction = connection.transaction().map_err(to_io_error)?;
        require_group_member(&transaction, requester, group_id)?;
        for envelope in envelopes {
            let conflict: bool = transaction
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM group_key_envelopes
                     WHERE group_id = ?1 AND epoch = ?2 AND key_id NOT IN ('', ?3))",
                    params![group_id, envelope.epoch, envelope.key_id],
                    |row| row.get(0),
                )
                .map_err(to_io_error)?;
            if conflict && !envelope.key_id.is_empty() {
                return Err(io::Error::new(
                    io::ErrorKind::AlreadyExists,
                    "another device already replaced this group's key",
                ));
            }
            let username = normalize_username(&envelope.username)?;
            let encrypted_key = validate_key_material(&envelope.encrypted_key, "encrypted key")?;
            let user_id = require_group_member(&transaction, &username, group_id)?;
            transaction
                .execute(
                    "INSERT INTO group_key_envelopes
                         (group_id, user_id, encrypted_key, updated_at, epoch, key_id)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6)
                     ON CONFLICT(group_id, user_id) DO UPDATE SET
                         encrypted_key = excluded.encrypted_key,
                         updated_at = excluded.updated_at,
                         epoch = excluded.epoch,
                         key_id = excluded.key_id
                     WHERE excluded.epoch >= group_key_envelopes.epoch",
                    params![
                        group_id,
                        user_id,
                        encrypted_key,
                        unix_seconds(),
                        envelope.epoch,
                        envelope.key_id,
                    ],
                )
                .map_err(to_io_error)?;
        }
        transaction.commit().map_err(to_io_error)
    }

    pub fn group_key_envelope(&self, username: &str, group_id: &str) -> io::Result<Option<String>> {
        let connection = self.database.lock()?;
        let user_id = require_group_member(&connection, username, group_id)?;
        connection
            .query_row(
                "SELECT encrypted_key FROM group_key_envelopes
                 WHERE group_id = ?1 AND user_id = ?2",
                params![group_id, user_id],
                |row| row.get(0),
            )
            .optional()
            .map_err(to_io_error)
    }
}

fn validate_key_material<'a>(value: &'a str, label: &str) -> io::Result<&'a str> {
    let value = value.trim();
    if value.is_empty() || value.len() > MAX_KEY_MATERIAL {
        return Err(invalid(format!("{label} is invalid")));
    }
    Ok(value)
}
