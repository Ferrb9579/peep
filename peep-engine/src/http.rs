//! The small slice of HTTP/1.1 the engine needs: one request per connection.

use std::io;

use serde_json::{Value, json};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
};

const MAX_HEADER_BYTES: usize = 8 * 1024;
/// Large enough for the sealed keys of a full-size group.
const MAX_BODY_BYTES: usize = 512 * 1024;

pub struct Request {
    head: String,
}

impl Request {
    pub async fn read(stream: &mut TcpStream) -> io::Result<Self> {
        let mut buffer = Vec::with_capacity(2048);
        while !buffer.ends_with(b"\r\n\r\n") {
            if buffer.len() >= MAX_HEADER_BYTES {
                return Err(bad_request("request too large"));
            }
            buffer.push(stream.read_u8().await?);
        }
        String::from_utf8(buffer)
            .map(|head| Self { head })
            .map_err(|_| bad_request("request is not utf-8"))
    }

    #[cfg(test)]
    pub fn from_head(head: &str) -> Self {
        Self { head: head.into() }
    }

    pub async fn read_json(&self, stream: &mut TcpStream) -> io::Result<Value> {
        let length = self
            .header("content-length")
            .and_then(|value| value.parse::<usize>().ok())
            .unwrap_or(0);
        if length > MAX_BODY_BYTES {
            return Err(bad_request("request body too large"));
        }
        let mut body = vec![0_u8; length];
        stream.read_exact(&mut body).await?;
        serde_json::from_slice(&body).map_err(|_| bad_request("request body is not json"))
    }

    pub fn header(&self, name: &str) -> Option<&str> {
        self.head.lines().skip(1).find_map(|line| {
            let (key, value) = line.split_once(':')?;
            key.eq_ignore_ascii_case(name).then(|| value.trim())
        })
    }

    pub fn method(&self) -> &str {
        self.request_line(0).unwrap_or_default()
    }

    pub fn path(&self) -> &str {
        let target = self.request_line(1).unwrap_or("/");
        target.split_once('?').map_or(target, |(path, _)| path)
    }

    pub fn query(&self, name: &str) -> Option<String> {
        let (_, query) = self.request_line(1)?.split_once('?')?;
        query.split('&').find_map(|part| {
            let (key, value) = part.split_once('=')?;
            (key == name && !value.is_empty()).then(|| percent_decode(value))
        })
    }

    pub fn is_websocket(&self) -> bool {
        self.header("upgrade")
            .is_some_and(|value| value.eq_ignore_ascii_case("websocket"))
    }

    fn request_line(&self, index: usize) -> Option<&str> {
        self.head.lines().next()?.split_whitespace().nth(index)
    }
}

pub struct Response {
    status: u16,
    body: Option<Value>,
}

impl Response {
    pub fn ok(body: Value) -> Self {
        Self {
            status: 200,
            body: Some(body),
        }
    }

    pub fn empty() -> Self {
        Self {
            status: 204,
            body: None,
        }
    }

    pub fn error(status: u16, message: &str) -> Self {
        Self {
            status,
            body: Some(json!({"error": message})),
        }
    }

    pub async fn write(&self, stream: &mut TcpStream) -> io::Result<()> {
        let body = self.body.as_ref().map(Value::to_string).unwrap_or_default();
        let content_headers = if self.body.is_some() {
            format!(
                "Content-Type: application/json\r\nContent-Length: {}\r\n",
                body.len()
            )
        } else {
            String::new()
        };
        let response = format!(
            "HTTP/1.1 {} {}\r\n\
             Access-Control-Allow-Origin: *\r\n\
             Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n\
             Access-Control-Allow-Headers: content-type, authorization\r\n\
             Cache-Control: no-store\r\n\
             Connection: close\r\n\
             {content_headers}\r\n{body}",
            self.status,
            status_text(self.status),
        );
        stream.write_all(response.as_bytes()).await
    }

    #[cfg(test)]
    pub fn status(&self) -> u16 {
        self.status
    }

    #[cfg(test)]
    pub fn body(&self) -> &Value {
        self.body.as_ref().unwrap_or(&Value::Null)
    }
}

/// Client mistakes keep their message; anything unexpected is logged and hidden.
impl From<io::Error> for Response {
    fn from(error: io::Error) -> Self {
        let status = match error.kind() {
            io::ErrorKind::InvalidInput | io::ErrorKind::InvalidData => 400,
            io::ErrorKind::PermissionDenied => 403,
            io::ErrorKind::NotFound => 404,
            io::ErrorKind::AlreadyExists => 409,
            _ => {
                eprintln!("internal error: {error}");
                return Self::error(500, "Something went wrong on the server.");
            }
        };
        Self::error(status, &error.to_string())
    }
}

fn bad_request(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

fn status_text(status: u16) -> &'static str {
    match status {
        200 => "OK",
        204 => "No Content",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        409 => "Conflict",
        429 => "Too Many Requests",
        _ => "Internal Server Error",
    }
}

fn percent_decode(value: &str) -> String {
    let bytes = value.as_bytes();
    let mut decoded = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        // Work on bytes: slicing the str could split a multi-byte character.
        let escaped = (bytes[index] == b'%')
            .then(|| bytes.get(index + 1..index + 3))
            .flatten()
            .and_then(|hex| std::str::from_utf8(hex).ok())
            .and_then(|hex| u8::from_str_radix(hex, 16).ok());
        match escaped {
            Some(byte) => {
                decoded.push(byte);
                index += 3;
            }
            None => {
                decoded.push(if bytes[index] == b'+' {
                    b' '
                } else {
                    bytes[index]
                });
                index += 1;
            }
        }
    }
    String::from_utf8_lossy(&decoded).into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_targets_headers_and_malformed_escapes() {
        let request = Request::from_head(
            "GET /ws?token=a%2Bb&contact=%zz%€&empty= HTTP/1.1\r\nUpgrade: WebSocket\r\n\r\n",
        );
        assert_eq!(request.method(), "GET");
        assert_eq!(request.path(), "/ws");
        assert_eq!(request.query("token").as_deref(), Some("a+b"));
        assert_eq!(request.query("contact").as_deref(), Some("%zz%€"));
        assert_eq!(request.query("empty"), None);
        assert!(request.is_websocket());
    }
}
