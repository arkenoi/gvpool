//! Messages between the parts of gvpool.
//!
//! All links (dom0's GUI daemon - proxy - bridge - session) use the header of
//! the Qubes GUI protocol: type, window, length, each 32 bits, little endian.
//! Messages of that protocol keep their numbers and layouts; those above
//! 0x1000 are gvpool's own. Every receiver accepts only the types its sender
//! may send, each with an exact or a maximum length: see [`Link`].

pub const KEYPRESS: u32 = 124;
pub const BUTTON: u32 = 125;
pub const MOTION: u32 = 126;
pub const CROSSING: u32 = 127;
pub const FOCUS: u32 = 128;
pub const MAP: u32 = 132;
/// x, y, width, height, flag. From a session the flag is 1 if the browser
/// itself wants the size, 0 if this answers dom0's CONFIGURE; the proxy looks
/// only at the size.
pub const CONFIGURE: u32 = 134;
pub const SHMIMAGE: u32 = 136;
pub const CLOSE: u32 = 137;
pub const CLIPBOARD_REQ: u32 = 139;
pub const CLIPBOARD_DATA: u32 = 140;
pub const WMNAME: u32 = 141;
pub const KEYMAP_NOTIFY: u32 = 142;
pub const WINDOW_FLAGS: u32 = 145;
pub const CURSOR: u32 = 148;

/// session -> bridge: the browser has painted its window and gone quiet
pub const READY: u32 = 0x2001;
/// proxy -> bridge -> session: dom0 shows this one now; body = keyboard
/// layout as in qubesdb ("us++", may be empty). Sent again when dom0's GUI
/// daemon comes back or the layout changes.
pub const ACTIVATE: u32 = 0x2002;
/// proxy -> bridge -> session, before the first ACTIVATE: the browser shall
/// start at its security level Safer
pub const SAFER: u32 = 0x2003;
/// session -> bridge: the user wants a new identity, and nothing in here is
/// needed any more: another session shall take the place of this one
pub const RENEW: u32 = 0x2004;
/// bridge -> proxy: protocol version, width and height of the picture
pub const HELLO: u32 = 0x3001;
/// proxy -> bridge: own domain id, then one grant reference per page of a
/// width x height picture, 4 bytes per pixel, rows without gaps
pub const GRANTS: u32 = 0x3002;
/// bridge -> proxy: there is no browser, and why; the connection ends
pub const BUSY: u32 = 0x3003;
/// as many as there may be, or no memory for another
pub const BUSY_FULL: u32 = 0;
/// One has broken out of its sandbox, or tried to. There are new ones when
/// all are closed.
pub const BUSY_ALARM: u32 = 1;

// Files. Each direction has at most one transfer at a time, whose content the
// bridge and the proxy pass on without a look: it is what Qubes' own
// qubes.Filecopy says, between the session and another qube. No more than
// FILE_WINDOW bytes of it are on the way without an acknowledgement, so a
// transfer never holds up the picture or the keys for long.
pub const FILE_WINDOW: usize = 131_072;
pub const MAX_FILE_DATA: usize = 16_384;
pub const MAX_FILE_REPLY: usize = 4096;
/// proxy -> session: another qube copies something in; body = its name
pub const IN_BEGIN: u32 = 0x4001;
/// empty: the other qube has ended its side
pub const IN_DATA: u32 = 0x4002;
/// session -> proxy: so many bytes were taken
pub const IN_ACK: u32 = 0x4003;
/// session -> proxy: the answer; the transfer is over
pub const IN_REPLY: u32 = 0x4004;
/// session -> proxy: the user wants to send a file
pub const OUT_BEGIN: u32 = 0x4011;
/// empty: the session gives up, the call shall end
pub const OUT_DATA: u32 = 0x4012;
/// proxy -> session
pub const OUT_ACK: u32 = 0x4013;
/// proxy -> session: a part of the answer; empty: the transfer is over
pub const OUT_REPLY: u32 = 0x4014;

pub const VERSION: u32 = 2;
pub const HDR: usize = 12;
/// what qubes-guid 4.3 takes at most from a protocol 1.8 agent
pub const MAX_CLIPBOARD: usize = 256_000;
pub const MAX_LAYOUT: usize = 128;
pub const MAX_WIDTH: u32 = 7680;
pub const MAX_HEIGHT: u32 = 4320;
const MAX_REFS: usize = (MAX_WIDTH as usize * MAX_HEIGHT as usize * 4).div_ceil(4096);

/// Which way a stream goes; decides what a receiver accepts.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Link {
    /// untrusted: from inside the sandbox
    SessionToBridge,
    BridgeToSession,
    ProxyToBridge,
}

enum Len {
    Exact(usize),
    Max(usize),
}

fn allowed(link: Link, ty: u32) -> Option<Len> {
    use Len::*;
    let input = match ty {
        KEYPRESS | BUTTON | CONFIGURE => Some(Exact(20)),
        MOTION => Some(Exact(16)),
        CROSSING => Some(Exact(28)),
        FOCUS => Some(Exact(12)),
        CLOSE | CLIPBOARD_REQ => Some(Exact(0)),
        KEYMAP_NOTIFY => Some(Exact(32)),
        WINDOW_FLAGS => Some(Exact(8)),
        CLIPBOARD_DATA => Some(Max(MAX_CLIPBOARD)),
        IN_BEGIN => Some(Max(64)),
        IN_DATA => Some(Max(MAX_FILE_DATA)),
        OUT_ACK => Some(Exact(4)),
        OUT_REPLY => Some(Max(MAX_FILE_REPLY)),
        _ => None,
    };
    match link {
        Link::SessionToBridge => match ty {
            SHMIMAGE => Some(Exact(16)),
            CONFIGURE => Some(Exact(20)),
            WMNAME => Some(Exact(128)),
            CURSOR => Some(Exact(4)),
            WINDOW_FLAGS => Some(Exact(8)),
            CLIPBOARD_DATA => Some(Max(MAX_CLIPBOARD)),
            READY | RENEW | OUT_BEGIN => Some(Exact(0)),
            IN_ACK => Some(Exact(4)),
            IN_REPLY => Some(Max(MAX_FILE_REPLY)),
            OUT_DATA => Some(Max(MAX_FILE_DATA)),
            _ => None,
        },
        Link::BridgeToSession => match ty {
            ACTIVATE => Some(Max(MAX_LAYOUT)),
            SAFER => Some(Exact(0)),
            _ => input,
        },
        Link::ProxyToBridge => match ty {
            GRANTS => Some(Max(4 + 4 * MAX_REFS)),
            ACTIVATE => Some(Max(MAX_LAYOUT)),
            SAFER => Some(Exact(0)),
            _ => input,
        },
    }
}

#[derive(Debug, PartialEq, Eq, Clone)]
pub struct Msg {
    pub ty: u32,
    pub body: Vec<u8>,
}

impl Msg {
    pub fn new(ty: u32, body: Vec<u8>) -> Self {
        Msg { ty, body }
    }
    pub fn words(ty: u32, w: &[u32]) -> Self {
        Msg::new(ty, w.iter().flat_map(|v| v.to_le_bytes()).collect())
    }
    /// the i-th 32-bit word of the body; 0 beyond its end
    pub fn u(&self, i: usize) -> u32 {
        self.body.get(i * 4..i * 4 + 4).map_or(0, |b| u32::from_le_bytes(b.try_into().unwrap()))
    }
    pub fn i(&self, i: usize) -> i32 {
        self.u(i) as i32
    }
    pub fn encode(&self, out: &mut Vec<u8>) {
        out.extend_from_slice(&self.ty.to_le_bytes());
        out.extend_from_slice(&1u32.to_le_bytes()); // gvpool has one window
        out.extend_from_slice(&(self.body.len() as u32).to_le_bytes());
        out.extend_from_slice(&self.body);
    }
}

#[derive(Debug, PartialEq, Eq)]
pub struct BadMessage {
    pub ty: u32,
    pub len: usize,
}

/// Turns a byte stream into messages. After an error the stream is unusable.
pub struct Decoder {
    link: Link,
    buf: Vec<u8>,
    pos: usize,
}

impl Decoder {
    pub fn new(link: Link) -> Self {
        Decoder { link, buf: Vec::new(), pos: 0 }
    }
    pub fn push(&mut self, data: &[u8]) {
        if self.pos > 0 {
            self.buf.drain(..self.pos);
            self.pos = 0;
        }
        self.buf.extend_from_slice(data);
    }
    /// What has come and is not a whole message yet.
    pub fn rest(&self) -> &[u8] {
        &self.buf[self.pos..]
    }
    pub fn pop(&mut self) -> Result<Option<Msg>, BadMessage> {
        let b = &self.buf[self.pos..];
        if b.len() < HDR {
            return Ok(None);
        }
        let word = |i: usize| u32::from_le_bytes(b[i * 4..i * 4 + 4].try_into().unwrap());
        let (ty, len) = (word(0), word(2) as usize);
        let ok = match allowed(self.link, ty) {
            Some(Len::Exact(n)) => len == n,
            Some(Len::Max(n)) => len <= n,
            None => false,
        };
        if !ok {
            return Err(BadMessage { ty, len });
        }
        if b.len() < HDR + len {
            return Ok(None);
        }
        let body = b[HDR..HDR + len].to_vec();
        self.pos += HDR + len;
        Ok(Some(Msg { ty, body }))
    }
}

/// A rectangle cut to a `width` x `height` picture; `None` if nothing is left.
pub fn clip(x: i32, y: i32, w: u32, h: u32, width: u32, height: u32) -> Option<(u32, u32, u32, u32)> {
    let (x0, y0) = (i64::from(x).max(0), i64::from(y).max(0));
    let x1 = (i64::from(x) + i64::from(w)).min(i64::from(width));
    let y1 = (i64::from(y) + i64::from(h)).min(i64::from(height));
    (x1 > x0 && y1 > y0).then(|| (x0 as u32, y0 as u32, (x1 - x0) as u32, (y1 - y0) as u32))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trip_in_pieces() {
        let msgs = [Msg::words(SHMIMAGE, &[1, 2, 3, 4]), Msg::new(CLIPBOARD_DATA, vec![7; 1000]), Msg::new(READY, vec![])];
        let mut bytes = Vec::new();
        msgs.iter().for_each(|m| m.encode(&mut bytes));
        for step in [1, 5, 12, 13, 4096] {
            let (mut d, mut got) = (Decoder::new(Link::SessionToBridge), Vec::new());
            for part in bytes.chunks(step) {
                d.push(part);
                while let Some(m) = d.pop().unwrap() {
                    got.push(m);
                }
            }
            assert_eq!(got, msgs);
        }
    }

    #[test]
    fn wrong_direction_length_or_type_is_refused() {
        let try_one = |link, m: Msg| {
            let (mut d, mut b) = (Decoder::new(link), Vec::new());
            m.encode(&mut b);
            d.push(&b[..HDR]); // decided by the header alone
            d.pop()
        };
        assert!(try_one(Link::SessionToBridge, Msg::words(KEYPRESS, &[0; 5])).is_err());
        assert!(try_one(Link::SessionToBridge, Msg::words(GRANTS, &[0; 5])).is_err());
        assert!(try_one(Link::SessionToBridge, Msg::words(SHMIMAGE, &[0; 3])).is_err());
        assert!(try_one(Link::SessionToBridge, Msg::new(CLIPBOARD_DATA, vec![0; MAX_CLIPBOARD + 1])).is_err());
        assert!(try_one(Link::ProxyToBridge, Msg::words(SHMIMAGE, &[0; 4])).is_err());
        assert!(try_one(Link::BridgeToSession, Msg::words(KEYPRESS, &[0; 5])).unwrap().is_none());
    }

    #[test]
    fn clipping() {
        assert_eq!(clip(-5, -5, 10, 10, 100, 100), Some((0, 0, 5, 5)));
        assert_eq!(clip(95, 95, 10, 10, 100, 100), Some((95, 95, 5, 5)));
        assert_eq!(clip(100, 0, 10, 10, 100, 100), None);
        assert_eq!(clip(i32::MAX, 0, u32::MAX, 1, 100, 100), None);
        assert_eq!(clip(i32::MIN, i32::MIN, u32::MAX, u32::MAX, 100, 100), Some((0, 0, 100, 100)));
        assert_eq!(clip(3, 3, 0, 5, 100, 100), None);
    }
}
