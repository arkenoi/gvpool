//! Between one proxy and one session.

use crate::session::{flush, Session};
use crate::surface::Surface;
use crate::{Refusal, Shared, PROXY_TIMEOUT};
use proto::{clip, Decoder, Link, Msg};
use std::io::{Error, ErrorKind, Read, Result, Write};
use std::os::fd::AsRawFd;
use std::os::unix::net::UnixStream;
use std::time::{Duration, Instant};

type Rect = (u32, u32, u32, u32);

/// Stop reading from one side while this much waits for the other.
const FULL: usize = 1 << 20;
const MAX_RECTS: usize = 32;

fn bad(e: proto::BadMessage) -> Error {
    Error::new(ErrorKind::InvalidData, format!("sent {e:?}"))
}

pub fn serve(shared: &'static Shared, mut proxy: UnixStream) -> Result<()> {
    // Without a HELLO the proxy tries again, and dom0 starts the qube anew.
    if !shared.enter() {
        return Ok(());
    }
    let ready = greet(shared, &mut proxy);
    let (input, surface, activate) = match ready {
        Ok(Some(r)) => r,
        Ok(None) => {
            shared.leave();
            return Ok(());
        }
        Err(e) => {
            shared.leave();
            return Err(e);
        }
    };
    let mut s = match shared.take() {
        Ok(s) => s,
        Err(refusal) => {
            shared.leave();
            return match refusal {
                Refusal::Busy => {
                    let mut busy = Vec::new();
                    Msg::words(proto::BUSY, &[]).encode(&mut busy);
                    proxy.write_all(&busy)
                }
                Refusal::Other(e) => Err(e),
            };
        }
    };
    shared.lift_when_there(&s);
    let size = (shared.o.width, shared.o.height);
    let r = proxy.set_nonblocking(true).and_then(|()| s.hand_out(&shared.o)).and_then(|()| relay(&mut s, &mut proxy, input, &surface, activate, size));
    drop(proxy); // the window goes first, cleaning up can take a moment
    shared.done(s);
    r
}

/// Everything before the handout: what has come from the proxy, its pages and
/// its ACTIVATE. None: it went away.
fn greet(shared: &Shared, proxy: &mut UnixStream) -> Result<Option<(Decoder, Surface, Msg)>> {
    let end = Instant::now() + PROXY_TIMEOUT;
    let (w, h) = (shared.o.width, shared.o.height);
    let mut hello = Vec::new();
    Msg::words(proto::HELLO, &[proto::VERSION, w, h]).encode(&mut hello);
    proxy.write_all(&hello)?;

    let mut input = Decoder::new(Link::ProxyToBridge);
    let mut surface = None;
    let mut buf = vec![0; 65536];
    let activate = loop {
        let left = end.saturating_duration_since(Instant::now()).max(Duration::from_millis(1));
        proxy.set_read_timeout(Some(left))?;
        match proxy.read(&mut buf)? {
            0 => return Ok(None),
            n => input.push(&buf[..n]),
        }
        // Whatever else a proxy says before there is a session has no addressee.
        let mut found = None;
        while let Some(m) = input.pop().map_err(bad)? {
            match m.ty {
                proto::GRANTS => {
                    let words: Vec<u32> = (0..m.body.len() / 4).map(|i| m.u(i)).collect();
                    let (domid, refs) = words.split_first().ok_or_else(|| Error::new(ErrorKind::InvalidData, "empty GRANTS"))?;
                    surface = Some(match &shared.o.fake_grants {
                        Some(dir) => Surface::from_file(dir, *domid, refs, w, h)?,
                        None => Surface::from_grants(*domid, refs, w, h)?,
                    });
                }
                proto::ACTIVATE => {
                    eprintln!("gvpoold: DBG activate is here");
                    found = Some(m);
                    break;
                }
                _ => {}
            }
        }
        if let Some(m) = found {
            break m;
        }
    };
    let surface = surface.ok_or_else(|| Error::new(ErrorKind::InvalidData, "ACTIVATE before GRANTS"))?;
    Ok(Some((input, surface, activate)))
}

/// Reads if poll said so; Some(0) is the end.
fn read(from: &mut UnixStream, polled: &libc::pollfd, buf: &mut [u8]) -> Result<Option<usize>> {
    if polled.revents & !libc::POLLOUT == 0 {
        return Ok(None);
    }
    match from.read(buf) {
        Ok(n) => Ok(Some(n)),
        Err(e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::Interrupted) => Ok(None),
        Err(e) if e.kind() == ErrorKind::ConnectionReset => Ok(Some(0)),
        Err(e) => Err(e),
    }
}

/// Returns when either side is gone.
fn relay(s: &mut Session, proxy: &mut UnixStream, mut input: Decoder, surface: &Surface, activate: Msg, (w, h): (u32, u32)) -> Result<()> {
    let (mut to_proxy, mut to_session) = (Vec::new(), Vec::new());
    let mut rects: Vec<Rect> = Vec::new();
    let mut buf = vec![0; 65536];
    let mut next = Some(activate);
    let mut dbg = 0;
    loop {
        // proxy -> session
        while let Some(m) = next.take().map_or_else(|| input.pop(), |m| Ok(Some(m))).map_err(bad)? {
            match m.ty {
                proto::GRANTS => return Err(Error::new(ErrorKind::InvalidData, "GRANTS sent twice")),
                proto::ACTIVATE => {
                    m.encode(&mut to_session);
                    // dom0 starts with an empty window
                    s.window.values().for_each(|m| m.encode(&mut to_proxy));
                    rects = vec![(0, 0, w, h)];
                }
                _ => m.encode(&mut to_session),
            }
        }
        // session -> proxy
        while let Some(m) = s.pop()? {
            match m.ty {
                proto::SHMIMAGE => {
                    if let Some(r) = clip(m.i(0), m.i(1), m.u(2), m.u(3), w, h) {
                        add(&mut rects, r);
                    }
                }
                proto::READY => {}
                _ => m.encode(&mut to_proxy),
            }
        }
        // What was painted is copied when the proxy has taken everything
        // before it: a slow screen gets fewer pictures, not older ones.
        if dbg < 12 {
            dbg += 1;
            eprintln!("gvpoold: DBG round {dbg}: {} bytes for the proxy, {} pictures", to_proxy.len(), rects.len());
        }
        flush(proxy, &mut to_proxy)?;
        if to_proxy.is_empty() && !rects.is_empty() {
            for r in rects.drain(..) {
                surface.copy(&s.fb, r)?;
                Msg::words(proto::SHMIMAGE, &[r.0, r.1, r.2, r.3]).encode(&mut to_proxy);
            }
            flush(proxy, &mut to_proxy)?;
        }
        flush(&mut s.ctl, &mut to_session)?;

        let want = |out: &Vec<u8>, other: &Vec<u8>| (if out.is_empty() { 0 } else { libc::POLLOUT }) | (if other.len() < FULL { libc::POLLIN } else { 0 });
        let mut fds = [
            libc::pollfd { fd: proxy.as_raw_fd(), events: want(&to_proxy, &to_session), revents: 0 },
            libc::pollfd { fd: s.ctl.as_raw_fd(), events: want(&to_session, &to_proxy), revents: 0 },
        ];
        if unsafe { libc::poll(fds.as_mut_ptr(), 2, -1) } < 0 {
            match Error::last_os_error() {
                e if e.kind() == ErrorKind::Interrupted => continue,
                e => return Err(e),
            }
        }
        match read(proxy, &fds[0], &mut buf)? {
            Some(0) => return Ok(()),
            Some(n) => input.push(&buf[..n]),
            None => {}
        }
        match read(&mut s.ctl, &fds[1], &mut buf)? {
            Some(0) => return Ok(()),
            Some(n) => s.input.push(&buf[..n]),
            None => {}
        }
    }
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
