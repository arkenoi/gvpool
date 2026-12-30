//! Between one proxy and one session, in a process of its own.
//!
//! It reads everything that a taken-over browser or proxy sends, so it can do
//! next to nothing: its user exists nowhere else, it sees no file, has no
//! network, and makes only the system calls it needs. It holds the pages of
//! one proxy and the frame buffer of one session, which it may only read.
//! For everything else it asks gvpoold, over its desk.

use crate::desk::{self, Desk};
use crate::surface::Surface;
use crate::{confine, Opts, PROXY_TIMEOUT};
use proto::{clip, Decoder, Link, Msg};
use std::ffi::CString;
use std::fs::File;
use std::io::{Error, ErrorKind, Read, Result, Write};
use std::net::Shutdown;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::net::UnixStream;
use std::os::unix::process::CommandExt;
use std::mem::ManuallyDrop;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

type Rect = (u32, u32, u32, u32);

/// Stop reading from one side while this much waits for the other.
const FULL: usize = 1 << 20;
const MAX_RECTS: usize = 32;
/// first argument of a gvpoold that is a relay
pub const ROLE: &str = "relay";
const DESK: RawFd = 3;
const PROXY: RawFd = 4;
/// more than a session can have said before it was handed out
pub const MAX_WINDOW: usize = 200_000;

/// bytes that failed() says at most
pub const MAX_WHY: usize = 300;

/// Stands before the titles of the others after an ALARM.
const ALARM: &str = "CLOSE THIS: another browser was attacked - ";

const CALLS: [libc::c_long; 29] = [
    libc::SYS_read, libc::SYS_write, libc::SYS_readv, libc::SYS_writev, libc::SYS_recvfrom, libc::SYS_sendto, libc::SYS_recvmsg, libc::SYS_sendmsg,
    libc::SYS_poll, libc::SYS_ppoll, libc::SYS_pread64, libc::SYS_munmap, libc::SYS_mremap, libc::SYS_madvise, libc::SYS_brk, libc::SYS_close,
    libc::SYS_exit, libc::SYS_exit_group, libc::SYS_futex, libc::SYS_clock_gettime, libc::SYS_restart_syscall, libc::SYS_rt_sigreturn,
    libc::SYS_rt_sigprocmask, libc::SYS_sigaltstack, libc::SYS_setsockopt, libc::SYS_getpid, libc::SYS_gettid, libc::SYS_tkill, libc::SYS_shutdown,
];

fn bad(e: proto::BadMessage) -> Error {
    Error::new(ErrorKind::InvalidData, format!("sent {e:?}"))
}

/// Starts the relay for a proxy that has just connected.
pub fn start(o: &Opts, number: u64, proxy: UnixStream) -> Result<(Child, Desk)> {
    let (desk, theirs) = Desk::pair()?;
    let map = format!("0 {} 2\n", confine::id(confine::RELAYS, number));
    let fds = [theirs.as_raw_fd(), proxy.as_raw_fd()];
    let mut cmd = Command::new("/proc/self/exe");
    cmd.arg(ROLE).arg(format!("{}x{}", o.width, o.height)).arg(o.run.join("empty")).env_clear().stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    unsafe {
        cmd.pre_exec(move || {
            let high = fds.map(|f| libc::fcntl(f, libc::F_DUPFD_CLOEXEC, 10));
            let ok = high.iter().zip(DESK..).all(|(h, to)| *h >= 0 && libc::dup2(*h, to) == to);
            let all = libc::CLONE_NEWNS | libc::CLONE_NEWNET | libc::CLONE_NEWIPC | libc::CLONE_NEWUTS | libc::CLONE_NEWCGROUP;
            if ok && confine::own_users(map.as_bytes(), all) && confine::read_only() { Ok(()) } else { Err(Error::last_os_error()) }
        });
    }
    Ok((cmd.spawn()?, desk))
}

/// The rest of the way down, with the program running already: an empty
/// directory for a file system, a user without rights in its own namespace,
/// no files, processes or memory to waste, and the list of system calls.
fn lock(empty: &str) -> Result<()> {
    let empty = CString::new(empty)?;
    let limit = |what, n| unsafe { libc::setrlimit(what, &libc::rlimit { rlim_cur: n, rlim_max: n }) == 0 };
    let ok = unsafe {
        libc::chroot(empty.as_ptr()) == 0
            && libc::chdir(c"/".as_ptr()) == 0
            && libc::setresgid(1, 1, 1) == 0
            && libc::setresuid(1, 1, 1) == 0
            && libc::prctl(libc::PR_SET_DUMPABLE, 0, 0, 0, 0) == 0
            && limit(libc::RLIMIT_NPROC, 0)
            && limit(libc::RLIMIT_NOFILE, 16)
            && limit(libc::RLIMIT_CORE, 0)
            && limit(libc::RLIMIT_FSIZE, 0)
    };
    if ok { confine::only(&CALLS) } else { Err(Error::last_os_error()) }
}

/// The last words, by way of gvpoold: a relay writes to no file and no log.
pub fn failed(why: &str) {
    let desk = ManuallyDrop::new(Desk::new(unsafe { OwnedFd::from_raw_fd(DESK) }));
    let _ = desk.send(desk::FAILED, &why.as_bytes()[..why.len().min(MAX_WHY)], &[]);
}

/// `gvpoold relay WxH EMPTY-DIRECTORY`
pub fn main(size: &str, empty: &str) -> Result<()> {
    std::panic::set_hook(Box::new(|p| failed(&p.to_string())));
    let (w, h) = size.split_once('x').and_then(|(w, h)| Some((w.parse().ok()?, h.parse().ok()?))).ok_or(ErrorKind::InvalidInput)?;
    // the desk stays open to the end, for failed()
    let desk = ManuallyDrop::new(Desk::new(unsafe { OwnedFd::from_raw_fd(DESK) }));
    let proxy = unsafe { UnixStream::from_raw_fd(PROXY) };
    // They were set for the exec; none of these is for anybody else.
    for fd in [DESK, PROXY] {
        unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) };
    }
    lock(empty)?;
    Relay { desk, proxy, w, h, input: Decoder::new(Link::ProxyToBridge), to_proxy: Vec::new(), safer: false, focus: None, alarm: false, title: None }.run()
}

struct Session {
    ctl: UnixStream,
    fb: File,
    input: Decoder,
    /// what it has said before it was handed out: how its window looks
    window: Vec<Msg>,
}

enum End {
    Proxy,
    Session,
    Renew,
}

struct Relay {
    desk: ManuallyDrop<Desk>,
    proxy: UnixStream,
    w: u32,
    h: u32,
    input: Decoder,
    to_proxy: Vec<u8>,
    safer: bool,
    focus: Option<Msg>,
    alarm: bool,
    title: Option<Msg>,
}

impl Relay {
    fn run(mut self) -> Result<()> {
        let Some((surface, mut activate)) = self.greet()? else { return Ok(()) };
        self.desk.send(desk::WANTED, &u32::from(self.safer).to_le_bytes(), &[])?;
        loop {
            let Some(mut s) = self.session()? else { return Ok(()) };
            match self.relay(&mut s, &surface, &mut activate)? {
                End::Proxy => return Ok(()),
                End::Session => return self.desk.send(desk::ENDED, &[], &[]),
                End::Renew => self.desk.send(desk::RENEW, &[], &[])?,
            }
        }
    }

    /// Everything before the handout: what has come from the proxy, its pages
    /// and its ACTIVATE. None: it went away.
    fn greet(&mut self) -> Result<Option<(Surface, Msg)>> {
        let end = Instant::now() + PROXY_TIMEOUT;
        let mut hello = Vec::new();
        Msg::words(proto::HELLO, &[proto::VERSION, self.w, self.h]).encode(&mut hello);
        self.proxy.write_all(&hello)?;
        let mut surface = None;
        let mut buf = vec![0; 65536];
        loop {
            let left = end.saturating_duration_since(Instant::now()).max(Duration::from_millis(1));
            self.proxy.set_read_timeout(Some(left))?;
            match self.proxy.read(&mut buf)? {
                0 => return Ok(None),
                n => self.input.push(&buf[..n]),
            }
            // Whatever else a proxy says before there is a session has no addressee.
            while let Some(m) = self.input.pop().map_err(bad)? {
                match m.ty {
                    proto::GRANTS if surface.is_none() => {
                        self.desk.send(desk::GRANTED, &m.body, &[])?;
                        surface = Some(self.pages()?);
                    }
                    proto::SAFER => self.safer = true,
                    proto::ACTIVATE => {
                        let surface = surface.ok_or_else(|| Error::new(ErrorKind::InvalidData, "ACTIVATE before GRANTS"))?;
                        return Ok(Some((surface, m)));
                    }
                    _ => {}
                }
            }
        }
    }

    /// gvpoold's answer. None: it wants nothing more to do with this relay.
    fn answer(&mut self) -> Result<Option<desk::Packet>> {
        loop {
            match self.desk.recv(MAX_WINDOW)? {
                Some(p) if p.ty == desk::ALARM => self.alarm = true,
                p => return Ok(p),
            }
        }
    }

    fn pages(&mut self) -> Result<Surface> {
        match self.answer()? {
            Some(mut p) if p.ty == desk::PAGES && p.fds.len() == 1 && p.body.len() == 8 => {
                Surface::map(p.fds.remove(0).into(), u64::from_le_bytes(p.body[..].try_into().unwrap()), self.w, self.h)
            }
            _ => Err(Error::other("no pages")),
        }
    }

    /// None: there is none, and the proxy knows.
    fn session(&mut self) -> Result<Option<Session>> {
        match self.answer()? {
            Some(mut p) if p.ty == desk::SESSION && p.fds.len() == 2 => {
                let fb = p.fds.remove(1).into();
                let ctl = UnixStream::from(p.fds.remove(0));
                let mut input = Decoder::new(Link::SessionToBridge);
                input.push(&p.body);
                Ok(Some(Session { ctl, fb, input, window: vec![] }))
            }
            Some(p) if p.ty == desk::REFUSED => {
                Msg::new(proto::BUSY, p.body).encode(&mut self.to_proxy);
                self.proxy.write_all(&self.to_proxy)?;
                // What it has sent and nobody has read would take this
                // message along when the socket is closed.
                self.proxy.shutdown(Shutdown::Write)?;
                self.proxy.set_read_timeout(Some(Duration::from_secs(1)))?;
                while self.proxy.read(&mut [0; 4096]).is_ok_and(|n| n > 0) {}
                Ok(None)
            }
            _ => Ok(None),
        }
    }

    /// The title, with a warning in front of it if there is a reason.
    fn say_title(&mut self) {
        let Some(m) = &self.title else { return };
        let mut m = m.clone();
        if self.alarm {
            // both end within the field: it is 128 bytes, the last of them 0
            let mut t = ALARM.as_bytes().to_vec();
            t.extend(m.body.iter().take_while(|b| **b != 0));
            t.resize(127, 0);
            t.push(0);
            m.body = t;
        }
        m.encode(&mut self.to_proxy);
    }

    /// Returns when either side is gone, or the session has served.
    fn relay(&mut self, s: &mut Session, surface: &Surface, activate: &mut Msg) -> Result<End> {
        let (w, h) = (self.w, self.h);
        let mut to_session = Vec::new();
        let mut rects: Vec<Rect> = vec![(0, 0, w, h)];
        let mut buf = vec![0; 65536];
        if self.safer {
            Msg::new(proto::SAFER, vec![]).encode(&mut to_session);
        }
        activate.encode(&mut to_session);
        if let Some(f) = &self.focus {
            f.encode(&mut to_session);
        }
        loop {
            // proxy -> session
            while let Some(m) = self.input.pop().map_err(bad)? {
                match m.ty {
                    proto::GRANTS => return Err(Error::new(ErrorKind::InvalidData, "GRANTS sent twice")),
                    proto::SAFER => {}
                    proto::ACTIVATE => {
                        m.encode(&mut to_session);
                        *activate = m;
                        // dom0 starts with an empty window
                        s.window.iter().for_each(|m| m.encode(&mut self.to_proxy));
                        self.say_title();
                        rects = vec![(0, 0, w, h)];
                    }
                    _ => {
                        m.encode(&mut to_session);
                        if m.ty == proto::FOCUS {
                            self.focus = Some(m);
                        }
                    }
                }
            }
            // session -> proxy
            while let Some(m) = s.input.pop().map_err(bad)? {
                match m.ty {
                    proto::SHMIMAGE => {
                        if let Some(r) = clip(m.i(0), m.i(1), m.u(2), m.u(3), w, h) {
                            add(&mut rects, r);
                        }
                    }
                    proto::READY => {}
                    proto::RENEW => return Ok(End::Renew),
                    proto::WMNAME => {
                        self.title = Some(m);
                        self.say_title();
                    }
                    _ => {
                        m.encode(&mut self.to_proxy);
                        if matches!(m.ty, proto::CONFIGURE | proto::CURSOR) {
                            s.window.retain(|o| o.ty != m.ty);
                            s.window.push(m);
                        }
                    }
                }
            }
            // What was painted is copied when the proxy has taken everything
            // before it: a slow screen gets fewer pictures, not older ones.
            flush(&self.proxy, &mut self.to_proxy)?;
            if self.to_proxy.is_empty() && !rects.is_empty() {
                for r in rects.drain(..) {
                    surface.copy(&s.fb, r)?;
                    Msg::words(proto::SHMIMAGE, &[r.0, r.1, r.2, r.3]).encode(&mut self.to_proxy);
                }
                flush(&self.proxy, &mut self.to_proxy)?;
            }
            flush(&s.ctl, &mut to_session)?;

            let want = |out: &Vec<u8>, other: &Vec<u8>| (if out.is_empty() { 0 } else { libc::POLLOUT }) | (if other.len() < FULL { libc::POLLIN } else { 0 });
            let mut fds = [
                libc::pollfd { fd: self.proxy.as_raw_fd(), events: want(&self.to_proxy, &to_session), revents: 0 },
                libc::pollfd { fd: s.ctl.as_raw_fd(), events: want(&to_session, &self.to_proxy), revents: 0 },
                libc::pollfd { fd: self.desk.fd(), events: libc::POLLIN, revents: 0 },
            ];
            if unsafe { libc::poll(fds.as_mut_ptr(), 3, -1) } < 0 {
                match Error::last_os_error() {
                    e if e.kind() == ErrorKind::Interrupted => continue,
                    e => return Err(e),
                }
            }
            if fds[2].revents != 0 {
                match self.desk.recv(0)? {
                    Some(p) if p.ty == desk::ALARM => {
                        self.alarm = true;
                        self.say_title();
                    }
                    _ => return Ok(End::Proxy),
                }
            }
            match read(&self.proxy, &fds[0], &mut buf)? {
                Some(0) => return Ok(End::Proxy),
                Some(n) => self.input.push(&buf[..n]),
                None => {}
            }
            match read(&s.ctl, &fds[1], &mut buf)? {
                Some(0) => return Ok(End::Session),
                Some(n) => s.input.push(&buf[..n]),
                None => {}
            }
        }
    }
}

/// Reads if poll said so; Some(0) is the end.
fn read(from: &UnixStream, polled: &libc::pollfd, buf: &mut [u8]) -> Result<Option<usize>> {
    if polled.revents & !libc::POLLOUT == 0 {
        return Ok(None);
    }
    let n = unsafe { libc::recv(from.as_raw_fd(), buf.as_mut_ptr().cast(), buf.len(), libc::MSG_DONTWAIT) };
    match Error::last_os_error() {
        _ if n >= 0 => Ok(Some(n as usize)),
        e if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::Interrupted) => Ok(None),
        e if e.kind() == ErrorKind::ConnectionReset => Ok(Some(0)),
        e => Err(e),
    }
}

/// Writes what fits; the rest stays in `out`.
fn flush(to: &UnixStream, out: &mut Vec<u8>) -> Result<()> {
    while !out.is_empty() {
        let n = unsafe { libc::send(to.as_raw_fd(), out.as_ptr().cast(), out.len(), libc::MSG_DONTWAIT | libc::MSG_NOSIGNAL) };
        match Error::last_os_error() {
            _ if n > 0 => drop(out.drain(..n as usize)),
            e if e.kind() == ErrorKind::WouldBlock => return Ok(()),
            e if e.kind() == ErrorKind::Interrupted => {}
            // the next read tells which side is gone
            e if matches!(e.kind(), ErrorKind::BrokenPipe | ErrorKind::ConnectionReset) => {
                out.clear();
                return Ok(());
            }
            e => return Err(e),
        }
    }
    Ok(())
}

/// Adds a rectangle to those still to be copied; when there are many, one
/// that covers all takes their place.
fn add(rects: &mut Vec<Rect>, r: Rect) {
    let inside = |a: Rect, b: Rect| a.0 >= b.0 && a.1 >= b.1 && a.0 + a.2 <= b.0 + b.2 && a.1 + a.3 <= b.1 + b.3;
    if rects.iter().any(|&o| inside(r, o)) {
        return;
    }
    rects.retain(|&o| !inside(o, r));
    rects.push(r);
    if rects.len() > MAX_RECTS {
        let (x0, y0) = (rects.iter().map(|r| r.0).min().unwrap(), rects.iter().map(|r| r.1).min().unwrap());
        let (x1, y1) = (rects.iter().map(|r| r.0 + r.2).max().unwrap(), rects.iter().map(|r| r.1 + r.3).max().unwrap());
        *rects = vec![(x0, y0, x1 - x0, y1 - y0)];
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rectangles_are_merged() {
        let mut v = vec![];
        add(&mut v, (10, 10, 20, 20));
        add(&mut v, (12, 12, 5, 5));
        assert_eq!(v, [(10, 10, 20, 20)]);
        add(&mut v, (0, 0, 100, 100));
        assert_eq!(v, [(0, 0, 100, 100)]);
        let mut v = vec![];
        (0..=MAX_RECTS as u32).for_each(|i| add(&mut v, (i * 10, 5, 3, 3)));
        assert_eq!(v, [(0, 5, MAX_RECTS as u32 * 10 + 3, 3)]);
    }
}
