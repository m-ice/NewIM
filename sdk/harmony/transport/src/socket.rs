use std::io::{self, Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::sync::Arc;
use std::time::{Duration, Instant};

use rustls::pki_types::{CertificateDer, ServerName, pem::PemObject};
use rustls::{ClientConfig, ClientConnection, RootCertStore, StreamOwned};
use tungstenite::client::{IntoClientRequest, client_with_config};
use tungstenite::handshake::HandshakeError;
use tungstenite::http::{HeaderValue, StatusCode, Uri, header};
use tungstenite::protocol::WebSocketConfig;
use tungstenite::{Error, WebSocket};

use crate::{Cancel, Failure};

pub(crate) const SUBPROTOCOL: &str = "newim.v1";
const GATEWAY_PATH: &str = "/api/v1/gateway";
const OPEN_TIMEOUT: Duration = Duration::from_secs(8);
const READ_INTERVAL: Duration = Duration::from_millis(150);
const WRITE_TIMEOUT: Duration = Duration::from_secs(3);
const MAX_ADDRESSES: usize = 8;
const MAX_FRAME_BYTES: usize = 1024 * 1024;
const MAX_BEARER_BYTES: usize = 4096;
const MAX_CA_BYTES: usize = 512 * 1024;

type Socket = WebSocket<StreamOwned<ClientConnection, DeadlineSocket>>;

#[derive(Clone)]
pub struct Gateway {
    endpoint: Uri,
    hostname: ServerName<'static>,
    host: String,
    port: u16,
    tls: Arc<ClientConfig>,
}

impl Gateway {
    /// Uses the same HTTPS origin as the HTTP session and a trusted PEM bundle.
    pub fn new(origin: &str, pem: &[u8]) -> Result<Self, Failure> {
        if origin.len() > 1024 || origin.contains('#') {
            return Err(Failure::Protocol);
        }
        let uri: Uri = origin.parse().map_err(|_| Failure::Protocol)?;
        let authority = uri.authority().ok_or(Failure::Protocol)?;
        if uri.scheme_str() != Some("https")
            || uri.path() != "/"
            || uri.query().is_some()
            || authority.as_str().contains('@')
        {
            return Err(Failure::Protocol);
        }
        let authority_host = authority.host();
        let port = match authority.as_str().strip_prefix(authority_host) {
            Some("") => 443,
            Some(suffix) if suffix.starts_with(':') => authority
                .port_u16()
                .filter(|port| *port != 0)
                .ok_or(Failure::Protocol)?,
            _ => return Err(Failure::Protocol),
        };
        let host = authority_host
            .trim_start_matches('[')
            .trim_end_matches(']')
            .to_owned();
        let hostname = ServerName::try_from(host.clone()).map_err(|_| Failure::Protocol)?;
        let endpoint = format!("wss://{authority}{GATEWAY_PATH}")
            .parse::<Uri>()
            .map_err(|_| Failure::Protocol)?;
        Ok(Self {
            endpoint,
            hostname,
            host,
            port,
            tls: config(pem)?,
        })
    }

    pub(crate) fn connect(&self, bearer: HeaderValue, cancel: &Cancel) -> Result<Socket, Failure> {
        let deadline = Instant::now() + OPEN_TIMEOUT;
        let socket = self.tcp(deadline, cancel)?;
        cancel.attach(&socket).map_err(|_| Failure::Temporary)?;
        let tls = ClientConnection::new(self.tls.clone(), self.hostname.clone())
            .map_err(|_| Failure::Protocol)?;
        let stream = StreamOwned::new(
            tls,
            DeadlineSocket {
                socket,
                deadline: Some(deadline),
            },
        );
        let mut request = self
            .endpoint
            .clone()
            .into_client_request()
            .map_err(|_| Failure::Protocol)?;
        request.headers_mut().insert(header::AUTHORIZATION, bearer);
        request.headers_mut().insert(
            header::SEC_WEBSOCKET_PROTOCOL,
            HeaderValue::from_static(SUBPROTOCOL),
        );
        let limits = WebSocketConfig::default()
            .read_buffer_size(16 * 1024)
            .write_buffer_size(0)
            .max_write_buffer_size(16 * 1024)
            .max_message_size(Some(MAX_FRAME_BYTES))
            .max_frame_size(Some(MAX_FRAME_BYTES));
        let (mut socket, response) =
            client_with_config(request, stream, Some(limits)).map_err(|error| match error {
                HandshakeError::Failure(error) => failure(error),
                HandshakeError::Interrupted(_) => Failure::Temporary,
            })?;
        let mut protocols = response
            .headers()
            .get_all(header::SEC_WEBSOCKET_PROTOCOL)
            .iter();
        if protocols.next() != Some(&HeaderValue::from_static(SUBPROTOCOL))
            || protocols.next().is_some()
        {
            return Err(Failure::Protocol);
        }
        socket.get_mut().sock.deadline = None;
        Ok(socket)
    }

    fn tcp(&self, deadline: Instant, cancel: &Cancel) -> Result<TcpStream, Failure> {
        let addresses = (self.host.as_str(), self.port)
            .to_socket_addrs()
            .map_err(|_| Failure::Temporary)?;
        for address in addresses.take(MAX_ADDRESSES) {
            if cancel.stopped() {
                return Err(Failure::Temporary);
            }
            let wait = remaining(deadline).map_err(|_| Failure::Temporary)?;
            if let Ok(socket) =
                TcpStream::connect_timeout(&address, wait.min(Duration::from_secs(3)))
            {
                socket.set_nodelay(true).map_err(|_| Failure::Temporary)?;
                return Ok(socket);
            }
        }
        Err(Failure::Temporary)
    }
}

fn config(pem: &[u8]) -> Result<Arc<ClientConfig>, Failure> {
    if pem.is_empty() || pem.len() > MAX_CA_BYTES {
        return Err(Failure::Protocol);
    }
    let mut roots = RootCertStore::empty();
    for cert in CertificateDer::pem_slice_iter(pem) {
        roots
            .add(cert.map_err(|_| Failure::Protocol)?)
            .map_err(|_| Failure::Protocol)?;
    }
    if roots.is_empty() {
        return Err(Failure::Protocol);
    }
    let mut config =
        ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions()
            .map_err(|_| Failure::Protocol)?
            .with_root_certificates(roots)
            .with_no_client_auth();
    config.alpn_protocols.push(b"http/1.1".to_vec());
    Ok(Arc::new(config))
}

pub(crate) fn authorization(bearer: &str) -> Result<HeaderValue, Failure> {
    if bearer.is_empty()
        || bearer.len() > MAX_BEARER_BYTES
        || !bearer
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-._~+/=".contains(&b))
    {
        return Err(Failure::Protocol);
    }
    let mut value =
        HeaderValue::from_str(&format!("Bearer {bearer}")).map_err(|_| Failure::Protocol)?;
    value.set_sensitive(true);
    Ok(value)
}

pub(crate) fn failure(error: Error) -> Failure {
    match error {
        Error::Http(response) if response.status() == StatusCode::UNAUTHORIZED => {
            Failure::Unauthorized
        }
        Error::Http(response)
            if response.status() == StatusCode::TOO_MANY_REQUESTS
                || response.status().is_server_error() =>
        {
            Failure::Temporary
        }
        Error::Io(error) if error.kind() != io::ErrorKind::InvalidData => Failure::Temporary,
        Error::ConnectionClosed | Error::AlreadyClosed => Failure::Temporary,
        _ => Failure::Protocol,
    }
}

fn remaining(deadline: Instant) -> io::Result<Duration> {
    deadline
        .checked_duration_since(Instant::now())
        .filter(|left| !left.is_zero())
        .ok_or_else(|| io::ErrorKind::TimedOut.into())
}

pub(crate) struct DeadlineSocket {
    socket: TcpStream,
    deadline: Option<Instant>,
}

impl DeadlineSocket {
    fn timeout(&self, max: Duration) -> io::Result<Duration> {
        self.deadline
            .map(remaining)
            .transpose()
            .map(|left| left.unwrap_or(max))
    }
}

impl Read for DeadlineSocket {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        self.socket
            .set_read_timeout(Some(self.timeout(READ_INTERVAL)?))?;
        self.socket.read(buffer)
    }
}

impl Write for DeadlineSocket {
    fn write(&mut self, buffer: &[u8]) -> io::Result<usize> {
        self.socket
            .set_write_timeout(Some(self.timeout(WRITE_TIMEOUT)?))?;
        self.socket.write(buffer)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.socket.flush()
    }
}
