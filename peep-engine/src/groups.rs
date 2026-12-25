use std::io;

use rusqlite::{Connection, params};
use serde::Serialize;

use crate::{
    auth::normalize_username,
    db::{
        Database, invalid, random_id, require_group_member, require_user_id, to_io_error,
        unix_seconds, user_id,
    },
};

const MAX_GROUP_MEMBERS: usize = 100;

#[derive(Clone)]
pub struct GroupStore {
    database: Database,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GroupSummary {
    pub id: String,
    pub name: String,
    pub owner: String,
    pub members: Vec<String>,
    pub unread_count: i64,
}

impl GroupStore {
    pub fn new(database: Database) -> Self {
        Self { database }
    }

    pub fn create(
        &self,
        owner_username: &str,
        name: &str,
        members: &[String],
    ) -> io::Result<GroupSummary> {
        let owner = normalize_username(owner_username)?;
        let name = normalize_group_name(name)?;
        let created_at = unix_seconds();
        let id = random_id(18);
        let mut usernames = members
            .iter()
            .map(|username| normalize_username(username))
            .collect::<io::Result<Vec<_>>>()?;
        usernames.push(owner.clone());
        usernames.sort();
        usernames.dedup();
        if usernames.len() < 2 {
            return Err(invalid("group must contain at least two users"));
        }
        if usernames.len() > MAX_GROUP_MEMBERS {
            return Err(invalid(format!(
                "group cannot have more than {MAX_GROUP_MEMBERS} members"
            )));
        }

        let mut connection = self.database.lock()?;
        let transaction = connection.transaction().map_err(to_io_error)?;
        let owner_id = require_user_id(&transaction, &owner)?;
        transaction
            .execute(
                "INSERT INTO groups (id, name, owner_user_id, created_at) VALUES (?1, ?2, ?3, ?4)",
                params![id, name, owner_id, created_at],
            )
            .map_err(to_io_error)?;
        for username in &usernames {
            let member_id = require_user_id(&transaction, username)?;
            let role = if member_id == owner_id {
                "owner"
            } else {
                "member"
            };
            transaction
                .execute(
                    "INSERT INTO group_members (group_id, user_id, role, created_at)
                     VALUES (?1, ?2, ?3, ?4)",
                    params![id, member_id, role, created_at],
                )
                .map_err(to_io_error)?;
        }
        transaction.commit().map_err(to_io_error)?;

        Ok(GroupSummary {
            id,
            name: name.to_string(),
            owner,
            members: usernames,
            unread_count: 0,
        })
    }

    pub fn list_for_user(&self, username: &str) -> io::Result<Vec<GroupSummary>> {
        let connection = self.database.lock()?;
        let Some(current_user_id) = user_id(&connection, username)? else {
            return Ok(Vec::new());
        };
        let mut statement = connection
            .prepare(
                "SELECT groups.id, groups.name, owners.username,
                        (SELECT COUNT(*) FROM group_deliveries
                         JOIN group_messages ON group_messages.id = message_id
                         WHERE group_deliveries.username = ?2
                           AND group_deliveries.group_id = groups.id
                           AND silent = 0)
                 FROM groups
                 JOIN group_members ON group_members.group_id = groups.id
                 JOIN users AS owners ON owners.id = groups.owner_user_id
                 WHERE group_members.user_id = ?1
                 ORDER BY groups.created_at DESC",
            )
            .map_err(to_io_error)?;
        let rows = statement
            .query_map(params![current_user_id, username], |row| {
                Ok(GroupSummary {
                    id: row.get(0)?,
                    name: row.get(1)?,
                    owner: row.get(2)?,
                    members: Vec::new(),
                    unread_count: row.get(3)?,
                })
            })
            .map_err(to_io_error)?;
        rows.map(|row| {
            let mut group = row.map_err(to_io_error)?;
            group.members = members_for_group(&connection, &group.id)?;
            Ok(group)
        })
        .collect()
    }

    pub fn members(&self, group_id: &str) -> io::Result<Vec<String>> {
        members_for_group(&*self.database.lock()?, group_id)
    }

    /// Fails with `PermissionDenied` unless `username` belongs to the group.
    pub fn require_member(&self, username: &str, group_id: &str) -> io::Result<()> {
        require_group_member(&*self.database.lock()?, username, group_id).map(|_| ())
    }
}

fn members_for_group(connection: &Connection, group_id: &str) -> io::Result<Vec<String>> {
    let mut statement = connection
        .prepare(
            "SELECT users.username FROM group_members
             JOIN users ON users.id = group_members.user_id
             WHERE group_members.group_id = ?1
             ORDER BY users.username ASC",
        )
        .map_err(to_io_error)?;
    statement
        .query_map(params![group_id], |row| row.get(0))
        .map_err(to_io_error)?
        .collect::<Result<_, _>>()
        .map_err(to_io_error)
}

fn normalize_group_name(name: &str) -> io::Result<&str> {
    let name = name.trim();
    if name.is_empty() || name.len() > 80 {
        return Err(invalid("group name must be 1-80 characters"));
    }
    Ok(name)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::auth::AuthStore;

    #[test]
    fn create_lists_members_and_rejects_partial_unknown_groups() {
        let database = Database::open(":memory:").unwrap();
        let auth = AuthStore::new(database.clone());
        for name in ["owner", "member", "outsider"] {
            auth.register(&format!("{name}@example.com"), name, "PeepTest!2026")
                .expect("user should register");
        }

        let groups = GroupStore::new(database);
        let created = groups
            .create(
                "owner",
                "Backend Team",
                &["MEMBER".to_string(), "member".to_string()],
            )
            .expect("valid group should be created");
        assert_eq!(created.name, "Backend Team");
        assert_eq!(created.owner, "owner");
        assert_eq!(created.members, ["member", "owner"]);
        assert_eq!(groups.list_for_user("owner").unwrap().len(), 1);
        let listed = groups.list_for_user("member").unwrap();
        assert_eq!(listed[0].owner, "owner");
        assert_eq!(listed[0].members, ["member", "owner"]);
        assert!(groups.list_for_user("outsider").unwrap().is_empty());
        assert!(groups.require_member("member", &created.id).is_ok());
        assert_eq!(
            groups
                .require_member("outsider", &created.id)
                .unwrap_err()
                .kind(),
            io::ErrorKind::PermissionDenied
        );

        let error = groups
            .create("owner", "Invalid", &["missing-user".to_string()])
            .expect_err("unknown member must be rejected");
        assert_eq!(error.kind(), io::ErrorKind::NotFound);
        assert_eq!(
            groups.list_for_user("owner").unwrap().len(),
            1,
            "failed creation must not leave a partial group"
        );
    }
}
