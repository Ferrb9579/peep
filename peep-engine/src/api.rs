//! JSON API. Every endpoint is a POST carrying the session token in its body.

use std::{io, net::IpAddr, time::Duration};

use serde::{Deserialize, de::DeserializeOwned};
use serde_json::{Value, json};
use tokio::net::TcpStream;

use crate::{
    AppState,
    auth::{AuthSession, normalize_username},
    backups::Archive,
    db::{forbidden, invalid, not_found},
    http::{Request, Response},
    keys::GroupKeyEnvelopeInput,
    realtime,
    sfu::{SfuJoinRequest, SfuRole},
};

const MINUTE: Duration = Duration::from_secs(60);
const MAX_STORED_PAYLOAD: usize = 64 * 1024;

/// Until a device has the account's keys it can only get them, or give up.
const AVAILABLE_BEFORE_LINKING: &[&str] = &[
    "/api/session",
    "/api/logout",
    "/api/identity-key/get",
    "/api/identity-key/update",
    "/api/devices/list",
    "/api/link/start",
    "/api/link/status",
    "/api/link/fetch",
    "/api/link/finish",
    "/api/backup/status",
    "/api/backup/fetch",
];

#[derive(Deserialize)]
struct Register {
    email: String,
    username: String,
    password: String,
    /// What to call this device in the list of devices.
    #[serde(default)]
    device: String,
}

#[derive(Deserialize)]
struct Login {
    username: String,
    password: String,
    #[serde(default)]
    device: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ChangePassword {
    current_password: String,
    new_password: String,
}

#[derive(Deserialize)]
struct CreateGroup {
    name: String,
    members: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PublicKey {
    public_key: String,
    #[serde(default)]
    replace: bool,
}

#[derive(Deserialize)]
struct DeviceId {
    device: String,
}

#[derive(Deserialize)]
struct LinkRequest {
    request: String,
}

#[derive(Deserialize)]
struct LinkAnswer {
    device: String,
    answer: String,
}

#[derive(Deserialize)]
struct LinkPart {
    device: String,
    part: i64,
    data: String,
}

#[derive(Deserialize)]
struct Part {
    part: i64,
}

#[derive(Deserialize)]
struct BackupPart {
    upload: String,
    part: i64,
    data: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct BackupCommit {
    upload: String,
    parts: i64,
    key_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct BackupFetch {
    created_at: i64,
    part: i64,
}

#[derive(Deserialize)]
struct Username {
    username: String,
}

#[derive(Deserialize)]
struct Contact {
    contact: String,
}

#[derive(Deserialize)]
struct StorePayload {
    contact: String,
    payload: Value,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Group {
    group_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RenameGroup {
    group_id: String,
    name: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AddMembers {
    group_id: String,
    members: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RemoveMember {
    group_id: String,
    username: String,
}

#[derive(Deserialize)]
struct SetBlock {
    contact: String,
    blocked: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct KeyEnvelopes {
    group_id: String,
    envelopes: Vec<GroupKeyEnvelopeInput>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SfuLeave {
    group_id: String,
    role: Option<String>,
}

pub async fn serve(
    mut stream: TcpStream,
    request: &Request,
    client: IpAddr,
    state: AppState,
) -> io::Result<()> {
    let response = match (request.method(), request.path()) {
        ("OPTIONS", _) => Response::empty(),
        ("GET", "/health") => Response::ok(json!({"status": "ok"})),
        ("POST", path) => match request.read_json(&mut stream).await {
            Ok(body) => dispatch(path, body, client, state).await,
            Err(error) if error.kind() == io::ErrorKind::InvalidData => error.into(),
            Err(error) => return Err(error),
        },
        _ => Response::error(404, "not found"),
    };
    response.write(&mut stream).await
}

async fn dispatch(path: &str, body: Value, client: IpAddr, state: AppState) -> Response {
    match path {
        "/api/register" | "/api/login" => {
            let path = path.to_string();
            // Argon2 would otherwise stall every socket on this worker thread.
            tokio::task::spawn_blocking(move || {
                if path == "/api/register" {
                    register(&body, client, &state)
                } else {
                    login(&body, client, &state)
                }
            })
            .await
            .unwrap_or_else(|error| io::Error::other(error).into())
        }
        _ => {
            let token = body["token"].as_str().unwrap_or_default();
            match state.auth.session(token) {
                Ok(Some(session)) => authenticated(path, body, session, state)
                    .await
                    .unwrap_or_else(Response::from),
                Ok(None) => Response::error(401, "auth token is invalid"),
                Err(error) => error.into(),
            }
        }
    }
}

fn register(body: &Value, client: IpAddr, state: &AppState) -> Response {
    if !state
        .limits
        .allow(&format!("register:{client}"), 20, 60 * MINUTE)
    {
        return too_many_requests();
    }
    parse::<Register>(body)
        .and_then(|input| {
            state.auth.register(
                &input.email,
                &input.username,
                &input.password,
                &input.device,
            )
        })
        .map_or_else(Response::from, |session| Response::ok(json!(session)))
}

fn login(body: &Value, client: IpAddr, state: &AppState) -> Response {
    let input = match parse::<Login>(body) {
        Ok(input) => input,
        Err(error) => return error.into(),
    };
    let account = format!(
        "login:{client}:{}",
        input.username.trim().to_ascii_lowercase()
    );
    if !state
        .limits
        .allow(&format!("login:{client}"), 100, 5 * MINUTE)
        || !state.limits.allow(&account, 10, 5 * MINUTE)
    {
        return too_many_requests();
    }
    match state
        .auth
        .login(&input.username, &input.password, &input.device)
    {
        Ok(Some(session)) => {
            state.limits.clear(&account);
            Response::ok(json!(session))
        }
        Ok(None) => Response::error(401, "Incorrect username or password."),
        Err(error) => error.into(),
    }
}

async fn authenticated(
    path: &str,
    body: Value,
    session: AuthSession,
    state: AppState,
) -> io::Result<Response> {
    let username = session.username.as_str();
    let device = session.device.as_str();
    if !session.linked && !AVAILABLE_BEFORE_LINKING.contains(&path) {
        return Err(forbidden("finish setting up this device first"));
    }
    let result = match path {
        "/api/session" => {
            json!({"username": username, "email": session.email, "device": device})
        }
        "/api/logout" => {
            sign_out(&state, username, device).await?;
            json!({"ok": true})
        }
        "/api/password/change" => {
            let input = parse::<ChangePassword>(&body)?;
            if !state
                .limits
                .allow(&format!("password:{username}"), 10, 5 * MINUTE)
            {
                return Ok(too_many_requests());
            }
            let (auth, changing) = (state.auth.clone(), session.clone());
            let removed = tokio::task::spawn_blocking(move || {
                auth.change_password(&changing, &input.current_password, &input.new_password)
            })
            .await
            .map_err(io::Error::other)??;
            state.hub.devices_removed(&state, username, &removed).await;
            json!({"ok": true})
        }
        "/api/identity-key/update" => {
            let input = parse::<PublicKey>(&body)?;
            let removed = state.devices.publish_identity(
                username,
                device,
                &input.public_key,
                input.replace,
            )?;
            state.hub.devices_removed(&state, username, &removed).await;
            json!({"ok": true})
        }
        "/api/devices/list" => {
            json!({"devices": state.devices.list(username)?, "current": device})
        }
        "/api/devices/remove" => {
            let removed = parse::<DeviceId>(&body)?.device;
            sign_out(&state, username, &removed).await?;
            json!({"ok": true})
        }
        "/api/link/start" => {
            let input = parse::<LinkRequest>(&body)?;
            state
                .devices
                .request_link(username, device, &input.request)?;
            let event = json!({"type": "link-requested"});
            state.hub.notify(username, &event).await;
            json!({"ok": true})
        }
        "/api/link/status" => json!({"answer": state.devices.link_answer(username, device)?}),
        "/api/link/fetch" => {
            let part = parse::<Part>(&body)?.part;
            json!({"data": state.backups.get(username, &Archive::Link(device), part)?})
        }
        "/api/link/finish" => {
            state.devices.finish_link(device)?;
            state.backups.discard(username, &Archive::Link(device))?;
            json!({"ok": true})
        }
        "/api/link/pending" => json!({"requests": state.devices.link_requests(username)?}),
        "/api/link/accept" => {
            let linked = parse::<DeviceId>(&body)?.device;
            state.devices.accept_link(username, &linked)?;
            state.hub.devices_removed(&state, username, &[]).await;
            json!({"ok": true})
        }
        "/api/link/part" => {
            let input = parse::<LinkPart>(&body)?;
            let archive = Archive::Link(&input.device);
            state
                .backups
                .put(username, &archive, input.part, &input.data)?;
            json!({"ok": true})
        }
        "/api/link/answer" => {
            let input = parse::<LinkAnswer>(&body)?;
            state
                .devices
                .answer_link(username, &input.device, &input.answer)?;
            json!({"ok": true})
        }
        "/api/backup/status" => json!({"backup": state.backups.status(username)?}),
        "/api/backup/part" => {
            let input = parse::<BackupPart>(&body)?;
            let archive = Archive::Backup(&input.upload);
            state
                .backups
                .put(username, &archive, input.part, &input.data)?;
            json!({"ok": true})
        }
        "/api/backup/commit" => {
            let input = parse::<BackupCommit>(&body)?;
            state
                .backups
                .commit(username, &input.upload, input.parts, &input.key_id)?;
            json!({"ok": true})
        }
        "/api/backup/fetch" => {
            let input = parse::<BackupFetch>(&body)?;
            json!({"data": state.backups.fetch(username, input.created_at, input.part)?})
        }
        "/api/backup/delete" => {
            state.backups.delete(username)?;
            json!({"ok": true})
        }
        "/api/identity-key/get" => {
            let input = parse::<Username>(&body)?;
            json!(state.keys.identity_key(&input.username)?)
        }
        "/api/mailbox/list" => json!({"chats": state.mailbox.list_for_peer(username, device)?}),
        "/api/mailbox/peek" => {
            let contact = normalize_username(&parse::<Contact>(&body)?.contact)?;
            match state
                .mailbox
                .latest_for_peer_contact(username, device, &contact)?
            {
                Some(payload) => json!({"payload": payload}),
                None => json!({}),
            }
        }
        "/api/mailbox/store" => {
            let input = parse::<StorePayload>(&body)?;
            let contact = normalize_username(&input.contact)?;
            if contact == username
                || !input.payload.is_object()
                || input.payload.to_string().len() > MAX_STORED_PAYLOAD
            {
                return Err(invalid("message is invalid"));
            }
            if !state.auth.user_exists(&contact)? {
                return Err(not_found("contact username does not exist"));
            }
            // Notifications reply on behalf of the app, which then also needs a
            // copy, so this counts as coming from none of the devices.
            let sender = realtime::Sender::outside(username);
            realtime::store_direct(&state, sender, &contact, &input.payload, false).await?;
            json!({"ok": true})
        }
        "/api/groups/create" => {
            let input = parse::<CreateGroup>(&body)?;
            state.blocks.require_welcome(username, &input.members)?;
            json!(state.groups.create(username, &input.name, &input.members)?)
        }
        "/api/groups/rename" => {
            let input = parse::<RenameGroup>(&body)?;
            state
                .groups
                .rename(username, &input.group_id, &input.name)?;
            let members = state.groups.members(&input.group_id)?;
            state.hub.group_changed(&input.group_id, &members).await;
            json!({"ok": true})
        }
        "/api/groups/members/add" => {
            let input = parse::<AddMembers>(&body)?;
            state.blocks.require_welcome(username, &input.members)?;
            state
                .groups
                .add_members(username, &input.group_id, &input.members)?;
            let members = state.groups.members(&input.group_id)?;
            state.hub.group_changed(&input.group_id, &members).await;
            json!({"ok": true})
        }
        "/api/groups/members/remove" => {
            let input = parse::<RemoveMember>(&body)?;
            let member = normalize_username(&input.username)?;
            let group = input.group_id;
            let members = state.groups.members(&group)?;
            state.groups.remove_member(username, &group, &member)?;
            state.hub.leave_group(&group, &member).await;
            state.sfu.leave(&group, &member).await;
            state.hub.group_changed(&group, &members).await;
            json!({"ok": true})
        }
        "/api/blocks/list" => json!({"blocked": state.blocks.list(username)?}),
        "/api/blocks/set" => {
            let input = parse::<SetBlock>(&body)?;
            let contact = state.blocks.set(username, &input.contact, input.blocked)?;
            if input.blocked {
                state.hub.block(username, &contact).await;
            }
            json!({"ok": true})
        }
        "/api/groups/list" => json!({"groups": state.groups.list_for_user(username, device)?}),
        "/api/groups/member-keys" => {
            let group = parse::<Group>(&body)?.group_id;
            json!({"members": state.keys.group_member_public_keys(username, &group)?})
        }
        "/api/groups/key-envelopes/update" => {
            let input = parse::<KeyEnvelopes>(&body)?;
            state
                .keys
                .update_group_key_envelopes(username, &input.group_id, &input.envelopes)?;
            json!({"ok": true})
        }
        "/api/groups/key-envelope" => {
            let group = parse::<Group>(&body)?.group_id;
            json!({"encryptedKey": state.keys.group_key_envelope(username, &group)?})
        }
        "/api/groups/conference/start" => {
            let group = parse::<Group>(&body)?.group_id;
            json!(state.conferences.start(username, &group)?)
        }
        "/api/groups/conference/status" => {
            let group = parse::<Group>(&body)?.group_id;
            json!({"conference": state.conferences.status(username, &group)?})
        }
        "/api/groups/conference/end" => {
            let group = parse::<Group>(&body)?.group_id;
            state.conferences.end(username, &group)?;
            json!({"ok": true})
        }
        "/api/groups/sfu/join" => {
            let input = parse::<SfuJoinRequest>(&body)?;
            state.groups.require_member(username, &input.group_id)?;
            let role = SfuRole::parse(input.role.as_deref())?;
            let answer = state
                .sfu
                .join(&input.group_id, username, role, input.offer)
                .await?;
            json!(answer)
        }
        "/api/groups/sfu/leave" => {
            let input = parse::<SfuLeave>(&body)?;
            match input.role.as_deref().filter(|role| !role.is_empty()) {
                Some(role) => {
                    let role = SfuRole::parse(Some(role))?;
                    state.sfu.leave_role(&input.group_id, username, role).await;
                }
                None => state.sfu.leave(&input.group_id, username).await,
            }
            json!({"ok": true})
        }
        _ => return Ok(Response::error(404, "not found")),
    };
    Ok(Response::ok(result))
}

async fn sign_out(state: &AppState, username: &str, device: &str) -> io::Result<()> {
    if state.devices.remove(username, device)? {
        let removed = [device.to_string()];
        state.hub.devices_removed(state, username, &removed).await;
    }
    Ok(())
}

fn parse<T: DeserializeOwned>(body: &Value) -> io::Result<T> {
    T::deserialize(body).map_err(|error| invalid(format!("request is invalid: {error}")))
}

fn too_many_requests() -> Response {
    Response::error(429, "Too many attempts. Please wait a few minutes.")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::Database;

    const CLIENT: IpAddr = IpAddr::V4(std::net::Ipv4Addr::LOCALHOST);

    async fn call(state: &AppState, path: &str, body: Value) -> Response {
        dispatch(path, body, CLIENT, state.clone()).await
    }

    #[tokio::test]
    async fn failures_have_useful_statuses_and_logins_are_limited() {
        let state = AppState::new(Database::open(":memory:").unwrap()).unwrap();
        let account =
            json!({"email": "a@example.com", "username": "alice", "password": "password123"});
        let session = call(&state, "/api/register", account.clone()).await;
        assert_eq!(session.status(), 200);
        assert_eq!(call(&state, "/api/register", account).await.status(), 409);
        assert_eq!(call(&state, "/api/register", json!({})).await.status(), 400);
        assert_eq!(
            call(&state, "/api/groups/list", json!({"token": "x"}))
                .await
                .status(),
            401
        );
        let token = &session.body()["token"];
        let me = call(&state, "/api/session", json!({"token": token})).await;
        assert_eq!(me.body()["username"], "alice");
        assert!(me.body().get("token").is_none());
        let early = call(&state, "/api/groups/list", json!({"token": token})).await;
        assert_eq!(early.status(), 403, "no keys on this device yet");
        let key = json!({"token": token, "publicKey": "key"});
        let published = call(&state, "/api/identity-key/update", key).await;
        assert_eq!(published.status(), 200);
        let group = json!({"token": token, "groupId": "missing"});
        assert_eq!(
            call(&state, "/api/groups/member-keys", group)
                .await
                .status(),
            403
        );
        let stranger = json!({"token": token, "contact": "nobody", "payload": {}});
        assert_eq!(
            call(&state, "/api/mailbox/store", stranger).await.status(),
            404
        );
        let mut statuses = Vec::new();
        for _ in 0..11 {
            let login = json!({"username": "alice", "password": "wrong"});
            statuses.push(call(&state, "/api/login", login).await.status());
        }
        assert_eq!(statuses[..10], [401; 10]);
        assert_eq!(statuses[10], 429);
    }
}
