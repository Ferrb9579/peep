//! Server side of RFC 6455 framing.

use std::io;

use base64::{Engine as _, engine::general_purpose};
use sha1::{Digest, Sha1};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

const WEBSOCKET_GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const MAX_MESSAGE_BYTES: usize = 64 * 1024;

/// A complete message or control frame received from a client.
#[derive(Debug, PartialEq)]
pub enum Incoming {
    Text(String),
    Ping(Vec<u8>),
    Pong,
    Close,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Outgoing {
    Text(String),
    Ping,
    Pong(Vec<u8>),
    /// Ends the connection.
    Close,
}

pub fn accept_key(key: &str) -> String {
    let mut hasher = Sha1::new();
    hasher.update(key.as_bytes());
    hasher.update(WEBSOCKET_GUID.as_bytes());
    general_purpose::STANDARD.encode(hasher.finalize())
}

/// Reads frames and reassembles fragmented text messages.
#[derive(Default)]
pub struct MessageReader {
    partial: Option<Vec<u8>>,
}

impl MessageReader {
    pub async fn next(&mut self, reader: &mut (impl AsyncRead + Unpin)) -> io::Result<Incoming> {
        loop {
            let mut header = [0_u8; 2];
            match reader.read_exact(&mut header).await {
                Ok(_) => {}
                Err(error) if error.kind() == io::ErrorKind::UnexpectedEof => {
                    return Ok(Incoming::Close);
                }
                Err(error) => return Err(error),
            }
            let last = header[0] & 0x80 != 0;
            let opcode = header[0] & 0x0f;
            if header[0] & 0x70 != 0 {
                return Err(protocol_error("unsupported websocket extension"));
            }
            if header[1] & 0x80 == 0 {
                return Err(protocol_error("client frames must be masked"));
            }
            let length = match header[1] & 0x7f {
                126 => u64::from(reader.read_u16().await?),
                127 => reader.read_u64().await?,
                short => u64::from(short),
            };
            let buffered = self.partial.as_ref().map_or(0, Vec::len);
            if length > (MAX_MESSAGE_BYTES - buffered) as u64 {
                return Err(protocol_error("message too large"));
            }
            let mut mask = [0_u8; 4];
            reader.read_exact(&mut mask).await?;
            let mut payload = vec![0_u8; length as usize];
            reader.read_exact(&mut payload).await?;
            for (index, byte) in payload.iter_mut().enumerate() {
                *byte ^= mask[index % 4];
            }

            match opcode {
                0x0 => {
                    let mut message = self
                        .partial
                        .take()
                        .ok_or_else(|| protocol_error("unexpected continuation frame"))?;
                    message.extend(payload);
                    if last {
                        return text(message);
                    }
                    self.partial = Some(message);
                }
                0x1 if self.partial.is_some() => {
                    return Err(protocol_error("expected a continuation frame"));
                }
                0x1 if last => return text(payload),
                0x1 => self.partial = Some(payload),
                0x8 => return Ok(Incoming::Close),
                0x9 if length <= 125 && last => return Ok(Incoming::Ping(payload)),
                0xa => return Ok(Incoming::Pong),
                _ => return Err(protocol_error("unsupported websocket frame")),
            }
        }
    }
}

pub async fn write_message(
    writer: &mut (impl AsyncWrite + Unpin),
    message: &Outgoing,
) -> io::Result<()> {
    let (opcode, bytes): (u8, &[u8]) = match message {
        Outgoing::Text(text) => (0x1, text.as_bytes()),
        Outgoing::Ping => (0x9, &[]),
        Outgoing::Pong(payload) => (0xa, payload),
        Outgoing::Close => (0x8, &[]),
    };
    let mut frame = Vec::with_capacity(bytes.len() + 10);
    frame.push(0x80 | opcode);
    if bytes.len() < 126 {
        frame.push(bytes.len() as u8);
    } else if let Ok(length) = u16::try_from(bytes.len()) {
        frame.push(126);
        frame.extend_from_slice(&length.to_be_bytes());
    } else {
        frame.push(127);
        frame.extend_from_slice(&(bytes.len() as u64).to_be_bytes());
    }
    frame.extend_from_slice(bytes);
    writer.write_all(&frame).await
}

fn text(payload: Vec<u8>) -> io::Result<Incoming> {
    String::from_utf8(payload)
        .map(Incoming::Text)
        .map_err(|_| protocol_error("text frame is not utf-8"))
}

fn protocol_error(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn frame(first: u8, payload: &[u8]) -> Vec<u8> {
        let mut bytes = vec![first, 0x80 | payload.len() as u8, 1, 2, 3, 4];
        bytes.extend(
            payload
                .iter()
                .enumerate()
                .map(|(index, byte)| byte ^ [1, 2, 3, 4][index % 4]),
        );
        bytes
    }

    #[test]
    fn accept_key_matches_rfc_example() {
        assert_eq!(
            accept_key("dGhlIHNhbXBsZSBub25jZQ=="),
            "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
        );
    }

    #[tokio::test]
    async fn reassembles_fragments_around_control_frames() {
        let mut input = frame(0x01, b"hel");
        input.extend(frame(0x89, b"hi"));
        input.extend(frame(0x80, b"lo"));
        let mut input = input.as_slice();
        let mut reader = MessageReader::default();
        assert_eq!(
            reader.next(&mut input).await.unwrap(),
            Incoming::Ping(b"hi".to_vec())
        );
        assert_eq!(
            reader.next(&mut input).await.unwrap(),
            Incoming::Text("hello".into())
        );
        assert_eq!(reader.next(&mut input).await.unwrap(), Incoming::Close);
    }

    #[tokio::test]
    async fn rejects_unmasked_and_oversized_frames() {
        let mut reader = MessageReader::default();
        assert!(
            reader
                .next(&mut [0x81_u8, 0x01, b'a'].as_slice())
                .await
                .is_err()
        );
        let huge = [
            0x81_u8, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
        ];
        assert!(reader.next(&mut huge.as_slice()).await.is_err());
    }
}
