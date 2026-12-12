mod ffi;
mod socket;

use std::io::{self, ErrorKind};
use std::net::{Shutdown, TcpStream};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::mpsc::{Receiver, SyncSender, TryRecvError, TrySendError, sync_channel};
use std::sync::{Arc, Mutex};
use std::thread;

use tungstenite::http::HeaderValue;
use tungstenite::{Error, Message};

pub use socket::Gateway;

const MAX_CONNECTIONS: usize = 8;
const MAX_SUBSCRIPTION_BYTES: usize = 1024;
const EVENT_QUEUE: usize = 8;
static OPEN_CONNECTIONS: AtomicUsize = AtomicUsize::new(0);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Failure {
    Temporary,
    Unauthorized,
    Protocol,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SubmitError {
    Invalid,
    Busy,
    Closed,
}

#[derive(PartialEq, Eq)]
pub enum Event {
    Opened,
    Subscribed,
    Text(String),
    Closed { code: u16, reason: String },
    Failed(Failure),
}

pub struct Connection {
    cancel: Arc<Cancel>,
    subscription: SyncSender<String>,
    events: Receiver<Event>,
    terminal: Arc<Mutex<Option<Event>>>,
}

impl Connection {
    /// Starts a direct WSS connection. I/O and certificate validation run on the socket worker.
    pub fn start(gateway: Gateway, bearer: &str) -> Result<Self, Failure> {
        let bearer = socket::authorization(bearer)?;
        let permit = ConnectionPermit::acquire()?;
        let cancel = Arc::new(Cancel::default());
        let terminal = Arc::new(Mutex::new(None));
        let (subscription, writes) = sync_channel(1);
        let (outputs, events) = sync_channel(EVENT_QUEUE);
        let stop = cancel.clone();
        let last = terminal.clone();
        thread::Builder::new()
            .name("newim-wss".to_string())
            .spawn(move || {
                let _permit = permit;
                let event =
                    run(gateway, bearer, &stop, writes, &outputs).unwrap_or_else(Event::Failed);
                stop.detach();
                if !stop.stopped() {
                    *last.lock().unwrap() = Some(event);
                }
            })
            .map_err(|_| Failure::Temporary)?;
        Ok(Self {
            cancel,
            subscription,
            events,
            terminal,
        })
    }

    pub fn subscribe(&self, text: String) -> Result<(), SubmitError> {
        if text.is_empty() || text.len() > MAX_SUBSCRIPTION_BYTES {
            return Err(SubmitError::Invalid);
        }
        self.subscription
            .try_send(text)
            .map_err(|error| match error {
                TrySendError::Full(_) => SubmitError::Busy,
                TrySendError::Disconnected(_) => SubmitError::Closed,
            })
    }

    pub fn next_event(&mut self) -> Option<Event> {
        match self.events.try_recv() {
            Ok(event) => Some(event),
            Err(TryRecvError::Empty) => None,
            Err(TryRecvError::Disconnected) => self.terminal.lock().unwrap().take(),
        }
    }
}

impl Drop for Connection {
    fn drop(&mut self) {
        self.cancel.stop();
    }
}

fn run(
    gateway: Gateway,
    bearer: HeaderValue,
    cancel: &Cancel,
    writes: Receiver<String>,
    events: &SyncSender<Event>,
) -> Result<Event, Failure> {
    let mut socket = gateway.connect(bearer, cancel)?;
    publish(events, Event::Opened)?;
    let mut subscribed = false;
    while !cancel.stopped() {
        match writes.try_recv() {
            Ok(text) => {
                if subscribed {
                    return Err(Failure::Protocol);
                }
                socket
                    .send(Message::Text(text.into()))
                    .map_err(socket::failure)?;
                subscribed = true;
                publish(events, Event::Subscribed)?;
            }
            Err(TryRecvError::Empty) => {}
            Err(TryRecvError::Disconnected) => return Err(Failure::Temporary),
        }
        match socket.read() {
            Ok(Message::Text(text)) if subscribed => {
                publish(events, Event::Text(text.as_str().to_owned()))?
            }
            Ok(Message::Ping(_)) => socket.flush().map_err(socket::failure)?,
            Ok(Message::Pong(_)) => {}
            Ok(Message::Close(frame)) => {
                let _ = socket.flush();
                return Ok(frame.map_or(
                    Event::Closed {
                        code: 1005,
                        reason: String::new(),
                    },
                    |frame| Event::Closed {
                        code: frame.code.into(),
                        reason: frame.reason.as_str().to_owned(),
                    },
                ));
            }
            Ok(_) => return Err(Failure::Protocol),
            Err(Error::Io(err))
                if matches!(err.kind(), ErrorKind::TimedOut | ErrorKind::WouldBlock) => {}
            Err(err) => return Err(socket::failure(err)),
        }
    }
    Err(Failure::Temporary)
}

fn publish(sender: &SyncSender<Event>, event: Event) -> Result<(), Failure> {
    sender.try_send(event).map_err(|_| Failure::Temporary)
}

struct ConnectionPermit;

impl ConnectionPermit {
    fn acquire() -> Result<Self, Failure> {
        OPEN_CONNECTIONS
            .fetch_update(Ordering::Relaxed, Ordering::Relaxed, |n| {
                (n < MAX_CONNECTIONS).then_some(n + 1)
            })
            .map_err(|_| Failure::Temporary)?;
        Ok(Self)
    }
}

impl Drop for ConnectionPermit {
    fn drop(&mut self) {
        OPEN_CONNECTIONS.fetch_sub(1, Ordering::Relaxed);
    }
}

#[derive(Default)]
pub(crate) struct Cancel {
    stopped: AtomicBool,
    socket: Mutex<Option<TcpStream>>,
}

impl Cancel {
    fn stopped(&self) -> bool {
        self.stopped.load(Ordering::Acquire)
    }

    fn attach(&self, socket: &TcpStream) -> io::Result<()> {
        let mut attached = self.socket.lock().unwrap();
        if self.stopped() {
            return Err(io::ErrorKind::Interrupted.into());
        }
        *attached = Some(socket.try_clone()?);
        Ok(())
    }

    fn detach(&self) {
        self.socket.lock().unwrap().take();
    }

    fn stop(&self) {
        self.stopped.store(true, Ordering::Release);
        if let Some(socket) = self.socket.lock().unwrap().take() {
            let _ = socket.shutdown(Shutdown::Both);
        }
    }
}
