//! Between gvpoold and one of its relays: packets, with descriptors.
//!
//! relay -> gvpoold: GRANTED domain and references of the picture's pages;
//! WANTED a session, if with a word at level Safer; RENEW: another one in the
//! place of this; ENDED: the session's side has closed.
//! gvpoold -> relay: PAGES offset, with what to map them from; SESSION its
//! first messages, with its socket and its frame buffer; REFUSED reason;
//! ALARM: another session has broken out or tried to.

use std::io::{Error, ErrorKind, Result};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};

pub const GRANTED: u8 = b'g';
pub const WANTED: u8 = b'w';
pub const RENEW: u8 = b'n';
pub const ENDED: u8 = b'e';
/// why the relay ends, in words
pub const FAILED: u8 = b'f';
pub const PAGES: u8 = b'p';
pub const SESSION: u8 = b's';
pub const REFUSED: u8 = b'r';
pub const ALARM: u8 = b'a';

const MAX_FDS: usize = 2;

pub struct Desk(OwnedFd);

pub struct Packet {
    pub ty: u8,
    pub body: Vec<u8>,
    pub fds: Vec<OwnedFd>,
}

impl Packet {
    pub fn words(&self) -> impl Iterator<Item = u32> + '_ {
        self.body.chunks_exact(4).map(|w| u32::from_le_bytes(w.try_into().unwrap()))
    }
}

impl Desk {
    pub fn pair() -> Result<(Desk, OwnedFd)> {
        let mut p = [0; 2];
        if unsafe { libc::socketpair(libc::AF_UNIX, libc::SOCK_SEQPACKET | libc::SOCK_CLOEXEC, 0, p.as_mut_ptr()) } != 0 {
            return Err(Error::last_os_error());
        }
        Ok(unsafe { (Desk(OwnedFd::from_raw_fd(p[0])), OwnedFd::from_raw_fd(p[1])) })
    }

    pub fn new(fd: OwnedFd) -> Desk {
        Desk(fd)
    }

    pub fn try_clone(&self) -> Result<Desk> {
        self.0.try_clone().map(Desk)
    }

    pub fn fd(&self) -> RawFd {
        self.0.as_raw_fd()
    }

    pub fn send(&self, ty: u8, body: &[u8], fds: &[RawFd]) -> Result<()> {
        assert!(fds.len() <= MAX_FDS);
        let bytes = std::mem::size_of_val(fds) as u32;
        let mut iov = [
            libc::iovec { iov_base: (&raw const ty).cast_mut().cast(), iov_len: 1 },
            libc::iovec { iov_base: body.as_ptr().cast_mut().cast(), iov_len: body.len() },
        ];
        let mut space = [0u64; 4];
        let sent = unsafe {
            let mut m: libc::msghdr = std::mem::zeroed();
            m.msg_iov = iov.as_mut_ptr();
            m.msg_iovlen = 2;
            if !fds.is_empty() {
                m.msg_control = space.as_mut_ptr().cast();
                m.msg_controllen = libc::CMSG_SPACE(bytes) as _;
                let c = libc::CMSG_FIRSTHDR(&m);
                (*c).cmsg_level = libc::SOL_SOCKET;
                (*c).cmsg_type = libc::SCM_RIGHTS;
                (*c).cmsg_len = libc::CMSG_LEN(bytes) as _;
                std::ptr::copy_nonoverlapping(fds.as_ptr().cast::<u8>(), libc::CMSG_DATA(c), bytes as usize);
            }
            libc::sendmsg(self.fd(), &m, libc::MSG_NOSIGNAL)
        };
        if sent == 1 + body.len() as isize { Ok(()) } else { Err(Error::last_os_error()) }
    }

    /// The next packet, of at most `max` bytes; None: the other side is gone.
    /// Waits as long as SO_RCVTIMEO of the socket says.
    pub fn recv(&self, max: usize) -> Result<Option<Packet>> {
        let mut buf = vec![0; max + 1];
        let mut iov = libc::iovec { iov_base: buf.as_mut_ptr().cast(), iov_len: buf.len() };
        let mut space = [0u64; 4];
        let mut fds = Vec::new();
        let n = loop {
            unsafe {
                let mut m: libc::msghdr = std::mem::zeroed();
                m.msg_iov = &mut iov;
                m.msg_iovlen = 1;
                m.msg_control = space.as_mut_ptr().cast();
                m.msg_controllen = std::mem::size_of_val(&space) as _;
                let n = libc::recvmsg(self.fd(), &mut m, libc::MSG_CMSG_CLOEXEC);
                if n < 0 {
                    match Error::last_os_error() {
                        e if e.kind() == ErrorKind::Interrupted => continue,
                        e if e.kind() == ErrorKind::ConnectionReset => return Ok(None),
                        e => return Err(e),
                    }
                }
                let c = libc::CMSG_FIRSTHDR(&m);
                if !c.is_null() && (*c).cmsg_level == libc::SOL_SOCKET && (*c).cmsg_type == libc::SCM_RIGHTS {
                    let count = ((*c).cmsg_len as usize - libc::CMSG_LEN(0) as usize) / 4;
                    for i in 0..count {
                        fds.push(OwnedFd::from_raw_fd(libc::CMSG_DATA(c).cast::<RawFd>().add(i).read_unaligned()));
                    }
                }
                if m.msg_flags & (libc::MSG_TRUNC | libc::MSG_CTRUNC) != 0 {
                    return Err(Error::new(ErrorKind::InvalidData, "packet is too long"));
                }
                break n as usize;
            }
        };
        if n == 0 {
            return Ok(None);
        }
        buf.truncate(n);
        let ty = buf.remove(0);
        Ok(Some(Packet { ty, body: buf, fds }))
    }

    pub fn timeout(&self, t: std::time::Duration) -> Result<()> {
        let tv = libc::timeval { tv_sec: t.as_secs() as _, tv_usec: t.subsec_micros() as _ };
        let r = unsafe { libc::setsockopt(self.fd(), libc::SOL_SOCKET, libc::SO_RCVTIMEO, (&raw const tv).cast(), std::mem::size_of_val(&tv) as u32) };
        if r == 0 { Ok(()) } else { Err(Error::last_os_error()) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Write};

    #[test]
    fn packets_with_descriptors() {
        let (a, b) = Desk::pair().unwrap();
        let b = Desk::new(b);
        let (mut r, w) = std::io::pipe().unwrap();
        a.send(SESSION, b"12345678", &[w.as_raw_fd(), w.as_raw_fd()]).unwrap();
        a.send(ALARM, &[], &[]).unwrap();
        drop(w);
        let p = b.recv(8).unwrap().unwrap();
        assert_eq!((p.ty, &p.body[..], p.fds.len()), (SESSION, &b"12345678"[..], 2));
        for fd in p.fds {
            std::fs::File::from(fd).write_all(b"x").unwrap();
        }
        let mut all = String::new();
        r.read_to_string(&mut all).unwrap();
        assert_eq!(all, "xx");
        assert_eq!(b.recv(8).unwrap().unwrap().body, []);
        a.send(GRANTED, &[0; 9], &[]).unwrap();
        assert!(b.recv(8).is_err());
        b.timeout(std::time::Duration::from_millis(10)).unwrap();
        assert!(b.recv(8).is_err());
        drop(a);
        // without a limit: a process that another test is starting has a copy of `a` until its exec
        b.timeout(std::time::Duration::ZERO).unwrap();
        assert!(b.recv(8).unwrap().is_none());
    }
}
