use std::{
    io,
    net::{IpAddr, SocketAddr},
    sync::Arc,
    time::Duration,
};

use serde_json::json;
use tokio::{
    net::{TcpListener, TcpStream},
    sync::mpsc,
    time::{interval, sleep, timeout},
};

mod api;
mod auth;
mod backups;
mod blocks;
mod conference;
mod db;
mod devices;
mod groups;
mod http;
mod keys;
mod mailbox;
mod rate_limit;
mod realtime;
mod schedule;
mod sfu;
mod websocket;

use auth::AuthStore;
use backups::BackupStore;
use blocks::BlockStore;
use conference::ConferenceStore;
use db::Database;
use devices::DeviceStore;
use groups::GroupStore;
use http::Request;
use keys::KeyStore;
use mailbox::MailboxStore;
use rate_limit::RateLimiter;
use realtime::Hub;
use schedule::ScheduleStore;
use sfu::SfuServer;

const REQUEST_TIMEOUT: Duration = Duration::from_secs(15);
const PURGE_INTERVAL: Duration = Duration::from_secs(60 * 60);
const SCHEDULE_INTERVAL: Duration = Duration::from_secs(1);

/// Cheap-to-clone handles shared by every connection.
#[derive(Clone)]
pub struct AppState {
    auth: AuthStore,
    conferences: ConferenceStore,
    groups: GroupStore,
    hub: Hub,
    keys: KeyStore,
    limits: Arc<RateLimiter>,
    mailbox: MailboxStore,
    blocks: BlockStore,
    devices: DeviceStore,
    backups: BackupStore,
    schedule: ScheduleStore,
    sfu: SfuServer,
    /// Read the client address from X-Forwarded-For. Only safe behind a proxy.
    trust_proxy: bool,
}

impl AppState {
    fn new(database: Database) -> io::Result<Self> {
        let hub = Hub::default();
        let (track_ready_tx, mut track_ready_rx) = mpsc::unbounded_channel::<(String, String)>();
        let media_hub = hub.clone();
        tokio::spawn(async move {
            while let Some((group_id, owner)) = track_ready_rx.recv().await {
                let event = json!({"type": "conference-refresh", "from": owner});
                media_hub.broadcast_group(&group_id, &owner, event).await;
            }
        });
        Ok(Self {
            auth: AuthStore::new(database.clone()),
            conferences: ConferenceStore::new(database.clone()),
            groups: GroupStore::new(database.clone()),
            hub,
            keys: KeyStore::new(database.clone()),
            limits: Arc::default(),
            mailbox: MailboxStore::new(database.clone()),
            schedule: ScheduleStore::new(database.clone()),
            devices: DeviceStore::new(database.clone()),
            backups: BackupStore::new(database.clone()),
            blocks: BlockStore::new(database),
            sfu: SfuServer::new(track_ready_tx)?,
            trust_proxy: std::env::var("PEEP_TRUST_PROXY").as_deref() == Ok("1"),
        })
    }
}

#[tokio::main]
async fn main() -> io::Result<()> {
    let addr = std::env::var("PEEP_ENGINE_ADDR").unwrap_or_else(|_| "127.0.0.1:8787".to_string());
    let listener = TcpListener::bind(&addr).await?;
    let state = AppState::new(Database::open_from_env()?)?;

    let purge = state.clone();
    tokio::spawn(async move {
        let mut ticks = interval(PURGE_INTERVAL);
        loop {
            ticks.tick().await;
            for result in [
                purge.auth.purge_expired(),
                purge.mailbox.purge_expired(),
                purge.devices.purge_expired(),
                purge.backups.purge_expired(),
            ] {
                if let Err(error) = result {
                    eprintln!("could not purge expired records: {error}");
                }
            }
        }
    });

    let due = state.clone();
    tokio::spawn(async move {
        let mut ticks = interval(SCHEDULE_INTERVAL);
        loop {
            ticks.tick().await;
            if let Err(error) = realtime::deliver_scheduled(&due).await {
                eprintln!("could not deliver scheduled messages: {error}");
            }
        }
    });

    println!("peep-engine listening on ws://{addr}/ws");
    accept_loop(listener, state).await;
    Ok(())
}

async fn accept_loop(listener: TcpListener, state: AppState) {
    loop {
        match listener.accept().await {
            Ok((stream, address)) => {
                let state = state.clone();
                tokio::spawn(async move {
                    if let Err(error) = handle_connection(stream, address, state).await {
                        eprintln!("connection closed: {error}");
                    }
                });
            }
            Err(error) => {
                // Usually a temporary shortage of file descriptors.
                eprintln!("could not accept a connection: {error}");
                sleep(Duration::from_millis(100)).await;
            }
        }
    }
}

async fn handle_connection(
    mut stream: TcpStream,
    address: SocketAddr,
    state: AppState,
) -> io::Result<()> {
    let request = timeout(REQUEST_TIMEOUT, Request::read(&mut stream)).await??;
    if request.is_websocket() {
        return realtime::serve(stream, &request, state).await;
    }
    let client = client_address(&request, address.ip(), state.trust_proxy);
    timeout(
        2 * REQUEST_TIMEOUT,
        api::serve(stream, &request, client, state),
    )
    .await?
}

/// Proxies append the address they saw, so only the last entry is trustworthy.
fn client_address(request: &Request, socket: IpAddr, trust_proxy: bool) -> IpAddr {
    trust_proxy
        .then(|| request.header("x-forwarded-for"))
        .flatten()
        .and_then(|value| value.rsplit(',').next())
        .and_then(|value| value.trim().parse().ok())
        .unwrap_or(socket)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn forwarded_addresses_are_ignored_unless_trusted() {
        let request =
            Request::from_head("GET / HTTP/1.1\r\nX-Forwarded-For: 6.6.6.6, 9.9.9.9\r\n\r\n");
        let socket: IpAddr = "127.0.0.1".parse().unwrap();
        assert_eq!(client_address(&request, socket, false), socket);
        assert_eq!(
            client_address(&request, socket, true).to_string(),
            "9.9.9.9"
        );
    }
}
