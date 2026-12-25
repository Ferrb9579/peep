use std::io;

use rusqlite::{Connection, OptionalExtension, params};
use serde::Serialize;

use crate::db::{Database, require_group_member, to_io_error, unix_seconds};

#[derive(Clone)]
pub struct ConferenceStore {
    database: Database,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ConferenceSession {
    pub group_id: String,
    pub mode: String,
    pub member_count: i64,
    pub sfu_required: bool,
    pub created_by: String,
    pub created_at: i64,
}

impl ConferenceStore {
    pub fn new(database: Database) -> Self {
        Self { database }
    }

    pub fn start(&self, requester: &str, group_id: &str) -> io::Result<ConferenceSession> {
        let created_at = unix_seconds();
        let connection = self.database.lock()?;
        let requester_id = require_group_member(&connection, requester, group_id)?;
        let member_count = group_member_count(&connection, group_id)?;
        let mode = if member_count <= 2 {
            "peer-to-peer"
        } else {
            "sfu"
        };
        connection
            .execute(
                "INSERT INTO conference_sessions
                     (group_id, mode, created_by_user_id, created_at, active)
                 VALUES (?1, ?2, ?3, ?4, 1)
                 ON CONFLICT(group_id) DO UPDATE SET
                     mode = excluded.mode,
                     created_by_user_id = excluded.created_by_user_id,
                     created_at = excluded.created_at,
                     active = 1",
                params![group_id, mode, requester_id, created_at],
            )
            .map_err(to_io_error)?;
        Ok(ConferenceSession {
            group_id: group_id.to_string(),
            mode: mode.to_string(),
            member_count,
            sfu_required: mode == "sfu",
            created_by: requester.to_string(),
            created_at,
        })
    }

    pub fn status(&self, requester: &str, group_id: &str) -> io::Result<Option<ConferenceSession>> {
        let connection = self.database.lock()?;
        require_group_member(&connection, requester, group_id)?;
        let member_count = group_member_count(&connection, group_id)?;
        connection
            .query_row(
                "SELECT conference_sessions.group_id, conference_sessions.mode,
                        users.username, conference_sessions.created_at
                 FROM conference_sessions
                 JOIN users ON users.id = conference_sessions.created_by_user_id
                 WHERE conference_sessions.group_id = ?1 AND conference_sessions.active = 1",
                params![group_id],
                |row| {
                    let mode: String = row.get(1)?;
                    Ok(ConferenceSession {
                        group_id: row.get(0)?,
                        sfu_required: mode == "sfu",
                        mode,
                        member_count,
                        created_by: row.get(2)?,
                        created_at: row.get(3)?,
                    })
                },
            )
            .optional()
            .map_err(to_io_error)
    }

    pub fn end(&self, requester: &str, group_id: &str) -> io::Result<()> {
        let connection = self.database.lock()?;
        require_group_member(&connection, requester, group_id)?;
        connection
            .execute(
                "UPDATE conference_sessions SET active = 0 WHERE group_id = ?1",
                params![group_id],
            )
            .map_err(to_io_error)?;
        Ok(())
    }
}

fn group_member_count(connection: &Connection, group_id: &str) -> io::Result<i64> {
    connection
        .query_row(
            "SELECT COUNT(*) FROM group_members WHERE group_id = ?1",
            params![group_id],
            |row| row.get(0),
        )
        .map_err(to_io_error)
}
