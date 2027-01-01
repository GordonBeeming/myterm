//! Raw TCP connections this server makes for one client, so that a page served here can be shown
//! on the client's screen. One lane carries many of them, each with its own window in both
//! directions, so that a slow or silent one holds up no other. Nothing here ever waits: the
//! frontend's loop drives it.

use std::collections::{BTreeMap, VecDeque};
use std::io::{self, Read, Write};
use std::net::{Shutdown, TcpStream, ToSocketAddrs};
use std::os::fd::AsRawFd;
use std::sync::mpsc;
use std::time::Duration;

const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
/// What either side may send on one connection before the other says it has passed it on.
pub const WINDOW: usize = 256 * 1024;
/// Credit is returned in pieces of at least this, to keep the frames that carry it few.
const GRANT: usize = WINDOW / 8;
const MAX_STREAMS: usize = 256;
const CHUNK: usize = 16 * 1024;

pub enum Tunnel {
    Connecting {
        connected: mpsc::Receiver<io::Result<TcpStream>>,
        outgoing: VecDeque<u8>,
        closing: bool,
    },
    Open {
        stream: TcpStream,
        outgoing: VecDeque<u8>,
        /// The client has finished. What it already sent still goes out.
        closing: bool,
        /// The far end stopped taking data. What it sent before that is still read.
        deaf: bool,
    },
}

/// What happened on one move of a tunnel.
pub enum Progress {
    Nothing,
    Opened,
    Data(Vec<u8>),
    /// Over, with the reason when it failed.
    Ended(Option<String>),
}

impl Tunnel {
    /// Looking the name up and connecting both block, so they happen on a thread of their own.
    pub fn open(host: String, port: u16) -> io::Result<Self> {
        let (reply, connected) = mpsc::sync_channel(1);
        std::thread::Builder::new()
            .name("myterm-tunnel-connect".into())
            .spawn(move || {
                // The client may have gone by the time this answers.
                let _ = reply.send(connect(&host, port));
            })?;
        Ok(Self::Connecting {
            connected,
            outgoing: VecDeque::new(),
            closing: false,
        })
    }

    pub fn send(&mut self, bytes: &[u8]) {
        match self {
            Self::Connecting { outgoing, .. } | Self::Open { outgoing, .. } => outgoing.extend(bytes),
        }
    }

    fn is_deaf(&self) -> bool {
        matches!(self, Self::Open { deaf: true, .. })
    }

    pub fn close(&mut self) {
        match self {
            Self::Connecting { closing, .. } | Self::Open { closing, .. } => *closing = true,
        }
    }

    fn unsent(&self) -> usize {
        match self {
            Self::Connecting { outgoing, .. } | Self::Open { outgoing, .. } => outgoing.len(),
        }
    }

    pub fn has_unsent(&self) -> bool {
        matches!(self, Self::Open { outgoing, .. } if !outgoing.is_empty())
    }

    pub fn is_connecting(&self) -> bool {
        matches!(self, Self::Connecting { .. })
    }

    pub fn poll_entry(&self, can_read: bool) -> libc::pollfd {
        let mut entry = libc::pollfd {
            fd: -1,
            events: 0,
            revents: 0,
        };
        if let Self::Open {
            stream, outgoing, ..
        } = self
        {
            if can_read {
                entry.events |= libc::POLLIN;
            }
            if !outgoing.is_empty() {
                entry.events |= libc::POLLOUT;
            }
            if entry.events != 0 {
                entry.fd = stream.as_raw_fd();
            }
        }
        entry
    }

    /// One move without waiting, reading no more than `room`, which is what the client will take.
    pub fn advance(&mut self, room: usize) -> Progress {
        match self {
            Self::Connecting {
                connected,
                outgoing,
                closing,
            } => match connected.try_recv() {
                Ok(Ok(stream)) => {
                    let (outgoing, closing) = (std::mem::take(outgoing), *closing);
                    *self = Self::Open {
                        stream,
                        outgoing,
                        closing,
                        deaf: false,
                    };
                    Progress::Opened
                }
                Ok(Err(error)) => Progress::Ended(Some(error.to_string())),
                Err(mpsc::TryRecvError::Empty) => Progress::Nothing,
                Err(mpsc::TryRecvError::Disconnected) => {
                    Progress::Ended(Some("The connection attempt stopped.".into()))
                }
            },
            Self::Open {
                stream,
                outgoing,
                closing,
                deaf,
            } => {
                while !outgoing.is_empty() {
                    match stream.write(outgoing.as_slices().0) {
                        Ok(count) if count > 0 => {
                            outgoing.drain(..count);
                        }
                        Err(error) if retryable(&error) => break,
                        // It may have answered and left, as a server refusing an upload does.
                        // Ending here would throw that answer away; reading finds the end.
                        Ok(_) | Err(_) => {
                            outgoing.clear();
                            *deaf = true;
                        }
                    }
                }
                if *closing && outgoing.is_empty() {
                    // A far end that already left has nothing to be told.
                    let _ = stream.shutdown(Shutdown::Both);
                    return Progress::Ended(None);
                }
                if room == 0 {
                    return Progress::Nothing;
                }
                let mut bytes = [0; CHUNK];
                match stream.read(&mut bytes[..room.min(CHUNK)]) {
                    Ok(0) => Progress::Ended(None),
                    Ok(count) => Progress::Data(bytes[..count].to_vec()),
                    Err(error) if retryable(&error) => Progress::Nothing,
                    Err(error) => Progress::Ended(Some(error.to_string())),
                }
            }
        }
    }
}

struct Stream {
    tunnel: Tunnel,
    /// What the client will still take from this connection.
    room: usize,
    /// Bytes passed on to the far end that the client has not been told about.
    passed: usize,
}

/// What one connection has to tell the client.
pub enum Event {
    Opened(u32),
    Data(u32, Vec<u8>),
    /// The client may send this much more.
    Credit(u32, u32),
    Ended(u32, Option<String>),
}

#[derive(Default)]
pub struct Tunnels {
    streams: BTreeMap<u32, Stream>,
    /// Where the next round starts, so that the busy connections with low numbers do not starve
    /// the others.
    next: u32,
}

impl Tunnels {
    pub fn is_empty(&self) -> bool {
        self.streams.is_empty()
    }

    pub fn is_connecting(&self) -> bool {
        self.streams.values().any(|stream| stream.tunnel.is_connecting())
    }

    pub fn has_unsent(&self) -> bool {
        self.streams.values().any(|stream| stream.tunnel.has_unsent())
    }

    pub fn open(&mut self, id: u32, host: String, port: u16) -> Result<(), String> {
        if self.streams.contains_key(&id) {
            return Err("That connection is already open.".into());
        }
        if self.streams.len() >= MAX_STREAMS {
            return Err("This server has too many connections open. Close one and try again.".into());
        }
        let tunnel = Tunnel::open(host, port).map_err(|error| error.to_string())?;
        self.streams.insert(
            id,
            Stream {
                tunnel,
                room: WINDOW,
                passed: 0,
            },
        );
        Ok(())
    }

    /// Bytes for the far end. One already gone takes nothing, and the client has been told so.
    pub fn send(&mut self, id: u32, bytes: &[u8]) -> Option<Event> {
        let stream = self.streams.get_mut(&id)?;
        if stream.tunnel.is_deaf() {
            // Nowhere to put it, and a sender left waiting for room would never finish.
            stream.passed += bytes.len();
            return None;
        }
        if stream.tunnel.unsent() + bytes.len() > WINDOW {
            self.streams.remove(&id);
            return Some(Event::Ended(id, Some("More was sent than the connection allows.".into())));
        }
        stream.tunnel.send(bytes);
        None
    }

    pub fn allow(&mut self, id: u32, bytes: u32) {
        if let Some(stream) = self.streams.get_mut(&id) {
            stream.room = stream.room.saturating_add(bytes as usize).min(WINDOW);
        }
    }

    pub fn close(&mut self, id: u32) {
        if let Some(stream) = self.streams.get_mut(&id) {
            stream.tunnel.close();
        }
    }

    pub fn poll_entries(&self, can_read: bool) -> impl Iterator<Item = libc::pollfd> + '_ {
        self.streams
            .values()
            .map(move |stream| stream.tunnel.poll_entry(can_read && stream.room > 0))
            .filter(|entry| entry.fd >= 0)
    }

    /// One round over the connections. `room` is how much may still be queued for the client.
    pub fn advance(&mut self, mut room: usize) -> Vec<Event> {
        let order: Vec<u32> = self
            .streams
            .range(self.next..)
            .chain(self.streams.range(..self.next))
            .map(|(id, _)| *id)
            .collect();
        let mut events = Vec::new();
        for id in order {
            let Some(stream) = self.streams.get_mut(&id) else {
                continue;
            };
            let unsent = stream.tunnel.unsent();
            let progress = stream.tunnel.advance(stream.room.min(room));
            stream.passed += unsent - stream.tunnel.unsent();
            if stream.passed >= GRANT {
                // Never more than a window, which fits.
                events.push(Event::Credit(id, stream.passed as u32));
                stream.passed = 0;
            }
            match progress {
                Progress::Nothing => {}
                Progress::Opened => events.push(Event::Opened(id)),
                Progress::Data(bytes) => {
                    stream.room -= bytes.len();
                    room = room.saturating_sub(bytes.len());
                    self.next = id.wrapping_add(1);
                    events.push(Event::Data(id, bytes));
                }
                Progress::Ended(error) => {
                    self.streams.remove(&id);
                    events.push(Event::Ended(id, error));
                }
            }
        }
        events
    }
}

fn connect(host: &str, port: u16) -> io::Result<TcpStream> {
    let mut failure = io::Error::new(io::ErrorKind::NotFound, "The host has no address");
    for address in (host, port).to_socket_addrs()? {
        match TcpStream::connect_timeout(&address, CONNECT_TIMEOUT) {
            Ok(stream) => {
                stream.set_nonblocking(true)?;
                stream.set_nodelay(true)?;
                return Ok(stream);
            }
            Err(error) => failure = error,
        }
    }
    Err(failure)
}

fn retryable(error: &io::Error) -> bool {
    matches!(
        error.kind(),
        io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;
    use std::time::Instant;

    /// A local server may answer and leave while the client is still sending, as with an upload
    /// that is refused. What it sent first still has to reach the client.
    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
    fn an_answer_still_unread_survives_a_far_end_that_stops_taking_data() {
        const ANSWER: usize = 4 * WINDOW;
        const LEFT_UNREAD: usize = 96 * 1024;
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let (leave, may_leave) = mpsc::channel::<()>();
        let (gone, has_gone) = mpsc::channel::<()>();
        let server = std::thread::spawn(move || {
            let (mut connection, _) = listener.accept().unwrap();
            connection.write_all(&vec![7; ANSWER]).unwrap();
            may_leave.recv().unwrap();
            connection.shutdown(Shutdown::Read).unwrap();
            drop(connection);
            gone.send(()).unwrap();
        });

        let mut tunnels = Tunnels::default();
        tunnels.open(1, "127.0.0.1".into(), port).unwrap();
        let mut received = 0;
        let mut ended = None;
        let deadline = Instant::now() + Duration::from_secs(20);
        let mut take = |events: Vec<Event>, tunnels: &mut Tunnels, received: &mut usize| {
            for event in events {
                match event {
                    Event::Data(id, bytes) => {
                        *received += bytes.len();
                        tunnels.allow(id, bytes.len() as u32);
                    }
                    Event::Ended(_, error) => ended = Some(error),
                    Event::Opened(_) | Event::Credit(..) => {}
                }
            }
        };
        while received < ANSWER - LEFT_UNREAD {
            assert!(Instant::now() < deadline, "only {received} bytes arrived");
            let events = tunnels.advance(ANSWER - LEFT_UNREAD - received);
            take(events, &mut tunnels, &mut received);
        }
        // Long enough for the rest to be waiting here before the server leaves.
        std::thread::sleep(Duration::from_millis(200));
        leave.send(()).unwrap();
        has_gone.recv().unwrap();

        // The client goes on sending, and reads slowly.
        while !tunnels.is_empty() {
            assert!(Instant::now() < deadline, "the connection did not end");
            assert!(tunnels.send(1, &[1; 1024]).is_none());
            std::thread::sleep(Duration::from_millis(5));
            let events = tunnels.advance(8 * 1024);
            take(events, &mut tunnels, &mut received);
        }
        assert_eq!(received, ANSWER, "ended with {ended:?}");
        server.join().unwrap();
    }
}
