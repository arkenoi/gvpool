//! A session's way to tor: one qrexec call at a time, and a new one when the
//! session asks because the last has ended (the tor qube was restarted).
//!
//! The session asks on its descriptor 4 with four bytes and gets the same
//! four back, together with a socket: the other end is the new call's stdin
//! and stdout. A socket of its own for each call, so that nothing of one can
//! be taken for a part of the next. Nobody reads the requests before the
//! handout.

use crate::confine;
use std::io::{Error, Read, Result};
use std::os::fd::{AsRawFd, OwnedFd};
use std::os::unix::net::UnixStream;
use std::os::unix::process::CommandExt;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

/// Calls start at least this far apart: each costs dom0 a decision, and the
/// one who asks is not trusted.
const PAUSE: Duration = Duration::from_secs(1);

const SERVICE: &str = "qtb.SocksMux";

/// The command for the first call, or for a later one: that has the argument
/// "again", for which dom0's policy does not start a tor qube that is off.
fn command(words: &[String], first: bool) -> Command {
    let word = |w: &String| if !first && w == SERVICE { format!("{SERVICE}+again") } else { w.clone() };
    let mut cmd = Command::new(&words[0]);
    cmd.args(words[1..].iter().map(word));
    cmd
}

/// Runs it as a user of its own in the group that may use Qubes' devices, like
/// a program that the user of a qube starts.
fn call(words: &[String], session: u64, group: Option<u32>, first: bool) -> Result<(Child, UnixStream)> {
    let (ours, theirs) = UnixStream::pair()?;
    let theirs = OwnedFd::from(theirs);
    let mut cmd = command(words, first);
    cmd.stdin(Stdio::from(theirs.try_clone()?)).stdout(Stdio::from(theirs));
    if let Some(gid) = group {
        let uid = confine::id(confine::TOR_CALLS, session);
        unsafe { cmd.pre_exec(move || if confine::become_user(uid, gid) { Ok(()) } else { Err(Error::last_os_error()) }) };
    }
    let child = cmd.spawn()?;
    Ok((child, ours))
}

fn end(call: &mut Option<Child>) {
    if let Some(mut c) = call.take() {
        let _ = c.kill();
        let _ = c.wait();
    }
}

/// Serves the session's requests until it is gone, and ends the last call.
pub fn serve(words: &[String], session: u64, group: Option<u32>, mut desk: UnixStream) {
    let (mut now, mut last) = (None, None::<Instant>);
    let mut request = [0; 4];
    while desk.read_exact(&mut request).is_ok() {
        end(&mut now);
        if last.is_some() {
            eprintln!("gvpoold: session {session} asks for tor again");
        }
        if last.is_some_and(|t| gone_within(&desk, PAUSE.saturating_sub(t.elapsed()))) {
            break;
        }
        let r = call(words, session, group, last.is_none()).and_then(|(child, socket)| {
            now = Some(child);
            give(&desk, request, &socket)
        });
        last = Some(Instant::now());
        if let Err(e) = r {
            // Without an answer the session would wait for ever, so it is
            // given a socket that has already ended, and asks again.
            eprintln!("gvpoold: session {session}: {}: {e}", words[0]);
            if UnixStream::pair().and_then(|(ended, _)| give(&desk, request, &ended)).is_err() {
                break;
            }
        }
    }
    end(&mut now);
}

/// Waits; true if the session has ended meanwhile.
fn gone_within(desk: &UnixStream, time: Duration) -> bool {
    let mut p = libc::pollfd { fd: desk.as_raw_fd(), events: 0, revents: 0 };
    unsafe { libc::poll(&mut p, 1, time.as_millis() as i32) == 1 }
}

/// Sends `answer` with a descriptor.
fn give(to: &UnixStream, mut answer: [u8; 4], socket: &UnixStream) -> Result<()> {
    let mut iov = libc::iovec { iov_base: answer.as_mut_ptr().cast(), iov_len: answer.len() };
    let mut space = [0u64; 4]; // aligned, and larger than one descriptor needs
    let sent = unsafe {
        let mut m: libc::msghdr = std::mem::zeroed();
        m.msg_iov = &mut iov;
        m.msg_iovlen = 1;
        m.msg_control = space.as_mut_ptr().cast();
        m.msg_controllen = libc::CMSG_SPACE(4) as _;
        let c = libc::CMSG_FIRSTHDR(&m);
        (*c).cmsg_level = libc::SOL_SOCKET;
        (*c).cmsg_type = libc::SCM_RIGHTS;
        (*c).cmsg_len = libc::CMSG_LEN(4) as _;
        libc::CMSG_DATA(c).cast::<i32>().write_unaligned(socket.as_raw_fd());
        libc::sendmsg(to.as_raw_fd(), &m, libc::MSG_NOSIGNAL)
    };
    if sent == 4 { Ok(()) } else { Err(Error::last_os_error()) }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::os::fd::FromRawFd;

    /// The answer to one request, with its socket.
    fn answer(from: &UnixStream) -> ([u8; 4], UnixStream) {
        let mut a = [0u8; 4];
        let mut iov = libc::iovec { iov_base: a.as_mut_ptr().cast(), iov_len: 4 };
        let mut space = [0u64; 4];
        let socket = unsafe {
            let mut m: libc::msghdr = std::mem::zeroed();
            m.msg_iov = &mut iov;
            m.msg_iovlen = 1;
            m.msg_control = space.as_mut_ptr().cast();
            m.msg_controllen = std::mem::size_of_val(&space) as _;
            assert_eq!(libc::recvmsg(from.as_raw_fd(), &mut m, 0), 4);
            UnixStream::from_raw_fd(libc::CMSG_DATA(libc::CMSG_FIRSTHDR(&m)).cast::<i32>().read_unaligned())
        };
        (a, socket)
    }

    fn all(mut s: UnixStream) -> String {
        let mut t = String::new();
        s.read_to_string(&mut t).unwrap();
        t
    }

    fn with(words: &[&str], f: impl FnOnce(UnixStream)) {
        let words: Vec<String> = words.iter().map(|w| w.to_string()).collect();
        let (desk, session) = UnixStream::pair().unwrap();
        let t = std::thread::spawn(move || serve(&words, 1, None, desk));
        f(session);
        t.join().unwrap(); // it ends with the session
    }

    #[test]
    fn one_call_at_a_time_and_not_too_often() {
        with(&["/bin/sh", "-c", "echo $0; exec cat", "qtb.SocksMux"], |mut s| {
            // a session that asks three times before it takes anything
            let begin = Instant::now();
            s.write_all(b"aaaabbbbcccc").unwrap();
            let (a, first) = answer(&s);
            let (b, second) = answer(&s);
            let (c, mut third) = answer(&s);
            assert_eq!((&a, &b, &c), (b"aaaa", b"bbbb", b"cccc"));
            assert!(begin.elapsed() >= PAUSE * 2);
            // only the last call is still there; it answers
            all(first);
            all(second);
            third.write_all(b"hello").unwrap();
            let mut text = [0; 24];
            third.read_exact(&mut text).unwrap();
            assert_eq!(&text, b"qtb.SocksMux+again\nhello");
            // and ends with the session
            drop(s);
            all(third);
        });
    }

    #[test]
    fn the_first_call_is_told_from_later_ones() {
        with(&["/bin/echo", "@default", "qtb.SocksMux"], |mut s| {
            for want in ["@default qtb.SocksMux\n", "@default qtb.SocksMux+again\n"] {
                s.write_all(b"next").unwrap();
                assert_eq!(all(answer(&s).1), want);
            }
        });
    }

    #[test]
    fn a_command_that_does_not_start_is_a_call_that_ended() {
        with(&["/nonexistent"], |mut s| {
            s.write_all(b"next").unwrap();
            assert_eq!(all(answer(&s).1), "");
        });
    }
}
