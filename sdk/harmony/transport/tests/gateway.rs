// Tungstenite supplies the callback signature, including its HTTP rejection response.
#![allow(clippy::result_large_err)]

use std::fs;
use std::net::{TcpListener, TcpStream};
use std::os::unix::fs::DirBuilderExt;
use std::path::PathBuf;
use std::process::Command;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use newim_harmony_transport::{Connection, Event, Failure, Gateway, SubmitError};
use rustls::pki_types::{CertificateDer, PrivateKeyDer, pem::PemObject};
use rustls::{ServerConfig, ServerConnection, StreamOwned};
use tungstenite::handshake::server::{Request, Response};
use tungstenite::http::HeaderValue;
use tungstenite::protocol::{CloseFrame, frame::coding::CloseCode};
use tungstenite::{Error, Message};

const SUBSCRIPTION: &str = r#"{"conversationId":"test","afterSeq":"0"}"#;
const FRAME: &str = r#"{"text":"共享会话"}"#;
static NEXT_FIXTURE: AtomicUsize = AtomicUsize::new(0);

struct Fixture {
    root: PathBuf,
    ca: Vec<u8>,
    config: Arc<ServerConfig>,
}

impl Fixture {
    fn setup() -> Self {
        let marker = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let id = NEXT_FIXTURE.fetch_add(1, Ordering::Relaxed);
        let root =
            std::env::temp_dir().join(format!("newim-wss-{}-{marker}-{id}", std::process::id()));
        fs::DirBuilder::new().mode(0o700).create(&root).unwrap();
        let openssl = |args: &[&str]| {
            let result = Command::new("openssl")
                .current_dir(&root)
                .args(args)
                .output()
                .unwrap();
            assert!(result.status.success(), "openssl failed");
        };
        openssl(&[
            "req",
            "-x509",
            "-newkey",
            "rsa:2048",
            "-nodes",
            "-subj",
            "/CN=NewIM test root",
            "-days",
            "1",
            "-addext",
            "basicConstraints=critical,CA:TRUE",
            "-out",
            "ca.pem",
            "-keyout",
            "ca.key",
        ]);
        openssl(&[
            "req",
            "-new",
            "-newkey",
            "rsa:2048",
            "-nodes",
            "-subj",
            "/CN=localhost",
            "-out",
            "leaf.csr",
            "-keyout",
            "leaf.key",
        ]);
        fs::write(
            root.join("extensions"),
            "subjectAltName=DNS:localhost\nextendedKeyUsage=serverAuth\n",
        )
        .unwrap();
        openssl(&[
            "x509",
            "-req",
            "-CA",
            "ca.pem",
            "-CAkey",
            "ca.key",
            "-CAcreateserial",
            "-in",
            "leaf.csr",
            "-days",
            "1",
            "-extfile",
            "extensions",
            "-out",
            "leaf.pem",
        ]);
        let cert = CertificateDer::from_pem_file(root.join("leaf.pem")).unwrap();
        let key = PrivateKeyDer::from_pem_file(root.join("leaf.key")).unwrap();
        let config =
            ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
                .with_safe_default_protocol_versions()
                .unwrap()
                .with_no_client_auth()
                .with_single_cert(vec![cert], key)
                .unwrap();
        Self {
            ca: fs::read(root.join("ca.pem")).unwrap(),
            root,
            config: Arc::new(config),
        }
    }

    fn listen(
        &self,
        host: &str,
        run: impl FnOnce(StreamOwned<ServerConnection, TcpStream>) + Send + 'static,
    ) -> (Connection, thread::JoinHandle<()>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let origin = format!("https://{host}:{}", listener.local_addr().unwrap().port());
        let config = self.config.clone();
        let server = thread::spawn(move || {
            listener.set_nonblocking(true).unwrap();
            let deadline = Instant::now() + Duration::from_secs(4);
            let tcp = loop {
                match listener.accept() {
                    Ok((tcp, _)) => break tcp,
                    Err(e)
                        if e.kind() == std::io::ErrorKind::WouldBlock
                            && Instant::now() < deadline =>
                    {
                        thread::sleep(Duration::from_millis(10))
                    }
                    _ => panic!("TLS fixture received no connection"),
                }
            };
            tcp.set_nonblocking(false).unwrap();
            tcp.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
            tcp.set_write_timeout(Some(Duration::from_secs(3))).unwrap();
            run(StreamOwned::new(
                ServerConnection::new(config).unwrap(),
                tcp,
            ));
        });
        let gateway = Gateway::new(&origin, &self.ca).unwrap();
        (
            Connection::start(gateway, "synthetic-connection-only").unwrap(),
            server,
        )
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

fn allow(
    request: &Request,
    mut response: Response,
) -> Result<Response, tungstenite::handshake::server::ErrorResponse> {
    assert_eq!(request.uri().path(), "/api/v1/gateway");
    assert!(request.uri().query().is_none());
    assert!(!request.headers().contains_key("origin"));
    assert_eq!(
        request.headers().get("authorization").unwrap(),
        "Bearer synthetic-connection-only"
    );
    assert_eq!(
        request.headers().get("sec-websocket-protocol").unwrap(),
        "newim.v1"
    );
    response.headers_mut().insert(
        "sec-websocket-protocol",
        HeaderValue::from_static("newim.v1"),
    );
    Ok(response)
}

fn take(client: &mut Connection) -> Event {
    let deadline = Instant::now() + Duration::from_secs(4);
    loop {
        if let Some(event) = client.next_event() {
            return event;
        }
        assert!(Instant::now() < deadline, "no socket event");
        thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn verified_tls_gateway_lifecycle() {
    let fixture = Fixture::setup();
    let (mut client, server) = fixture.listen("localhost", |stream| {
        let mut socket = tungstenite::accept_hdr(stream, allow).unwrap();
        assert_eq!(socket.read().unwrap().into_text().unwrap(), SUBSCRIPTION);
        socket.send(Message::Ping(vec![5].into())).unwrap();
        assert_eq!(socket.read().unwrap(), Message::Pong(vec![5].into()));
        socket.send(Message::text(FRAME)).unwrap();
        socket
            .close(Some(CloseFrame {
                code: CloseCode::Policy,
                reason: "session_revoked".into(),
            }))
            .unwrap();
    });
    assert!(matches!(take(&mut client), Event::Opened));
    assert_eq!(
        client.subscribe("x".repeat(1025)),
        Err(SubmitError::Invalid)
    );
    client.subscribe(SUBSCRIPTION.into()).unwrap();
    assert!(matches!(take(&mut client), Event::Subscribed));
    assert!(matches!(take(&mut client), Event::Text(text) if text==FRAME));
    assert!(
        matches!(take(&mut client), Event::Closed{code:1008,reason} if reason=="session_revoked")
    );
    server.join().unwrap();
    assert!(client.next_event().is_none());
}

#[test]
fn trusted_peer_rejections_and_cancel() {
    let fixture = Fixture::setup();
    let (mut wrong_name, server) = fixture.listen("127.0.0.1", |stream| {
        assert!(tungstenite::accept_hdr(stream, allow).is_err());
    });
    assert!(matches!(
        take(&mut wrong_name),
        Event::Failed(Failure::Protocol)
    ));
    server.join().unwrap();

    let (mut expired, server) = fixture.listen("localhost", |stream| {
        let callback = |_: &Request, _: Response| {
            Err(tungstenite::http::Response::builder()
                .status(401)
                .body(None)
                .unwrap())
        };
        assert!(tungstenite::accept_hdr(stream, callback).is_err());
    });
    assert!(matches!(
        take(&mut expired),
        Event::Failed(Failure::Unauthorized)
    ));
    server.join().unwrap();

    let (mut canceled, server) = fixture.listen("localhost", |stream| {
        let mut socket = tungstenite::accept_hdr(stream, allow).unwrap();
        match socket.read() {
            Err(Error::Io(error)) => {
                assert!(!matches!(
                    error.kind(),
                    std::io::ErrorKind::TimedOut | std::io::ErrorKind::WouldBlock
                ));
            }
            Err(Error::ConnectionClosed | Error::Protocol(_)) => {}
            _ => panic!("cancellation did not close the socket"),
        }
    });
    assert!(matches!(take(&mut canceled), Event::Opened));
    drop(canceled);
    server.join().unwrap();
}

#[test]
fn refuses_insecure_or_ambiguous_origin() {
    let fixture = Fixture::setup();
    assert!(Gateway::new("https://localhost", &fixture.ca).is_ok());
    for value in [
        "http://localhost",
        "https://user@localhost",
        "https://localhost:/",
        "https://localhost/path",
        "https://localhost/?",
        "https://localhost/#fragment",
    ] {
        assert!(matches!(
            Gateway::new(value, &fixture.ca),
            Err(Failure::Protocol)
        ));
    }
}
