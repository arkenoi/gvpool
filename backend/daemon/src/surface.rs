//! The pages of a proxy that dom0 shows, and copying into them.
//!
//! The kernel does the copying: `pread` from the X server's frame buffer
//! file straight into the mapped pages. So this program never holds a
//! reference to memory that others write, and a session that truncates its
//! file causes a short read here, not a SIGBUS.

use proto::clip;
use std::fs::{File, OpenOptions};
use std::io::{Error, ErrorKind, Result};
use std::os::fd::AsRawFd;
use std::path::Path;

/// Xvfb -fbdir writes an XWD file: header, window name, 256 colours, pixels.
pub const FB_HEADER: u64 = 160 + 256 * 12;

pub struct Surface {
    base: *mut u8,
    len: usize,
    width: u32,
    height: u32,
}

#[repr(C)]
struct MapGrantRef {
    count: u32,
    pad: u32,
    index: u64,
}
const IOCTL_GNTDEV_MAP_GRANT_REF: libc::c_ulong = 24 << 16 | (b'G' as libc::c_ulong) << 8;

pub fn pages(width: u32, height: u32) -> usize {
    (width as usize * height as usize * 4).div_ceil(4096)
}

/// Asks for what domain `domid` granted: a file and where in it those pages are.
/// This is the only step that needs a right in the qube.
pub fn granted(domid: u32, refs: &[u32], width: u32, height: u32) -> Result<(File, u64)> {
    if refs.len() != pages(width, height) {
        return Err(Error::new(ErrorKind::InvalidData, "wrong number of grant references"));
    }
    let dev = OpenOptions::new().read(true).write(true).open("/dev/xen/gntdev")?;
    // struct ioctl_gntdev_map_grant_ref with its variable-length tail
    let head = std::mem::size_of::<MapGrantRef>() / 8;
    let mut arg = vec![0u64; head + refs.len()];
    for (slot, r) in arg[head..].iter_mut().zip(refs) {
        *slot = u64::from(*r) << 32 | u64::from(domid);
    }
    let req = arg.as_mut_ptr().cast::<MapGrantRef>();
    unsafe {
        (*req).count = refs.len() as u32;
        if libc::ioctl(dev.as_raw_fd(), IOCTL_GNTDEV_MAP_GRANT_REF as _, req) != 0 {
            return Err(Error::last_os_error());
        }
        Ok((dev, (*req).index))
    }
}

/// For tests without Xen: `DIR/<domid>` stands for the granted pages.
pub fn pretended(dir: &Path, domid: u32, refs: &[u32], width: u32, height: u32) -> Result<(File, u64)> {
    if refs.len() != pages(width, height) {
        return Err(Error::new(ErrorKind::InvalidData, "wrong number of grant references"));
    }
    Ok((OpenOptions::new().read(true).write(true).open(dir.join(domid.to_string()))?, 0))
}

impl Surface {
    pub fn map(file: File, offset: u64, width: u32, height: u32) -> Result<Surface> {
        let len = pages(width, height) * 4096;
        let base = unsafe { libc::mmap(std::ptr::null_mut(), len, libc::PROT_READ | libc::PROT_WRITE, libc::MAP_SHARED, file.as_raw_fd(), offset as libc::off_t) };
        if base == libc::MAP_FAILED {
            return Err(Error::last_os_error());
        }
        Ok(Surface { base: base.cast(), len, width, height })
    }

    /// Copies one rectangle, already clipped to the picture.
    pub fn copy(&self, fb: &File, (x, y, w, h): (u32, u32, u32, u32)) -> Result<()> {
        assert!(clip(x as i32, y as i32, w, h, self.width, self.height) == Some((x, y, w, h)));
        let stride = self.width as usize * 4;
        let start = y as usize * stride + x as usize * 4;
        let row = w as usize * 4;
        // Rows that are almost complete are cheaper in one call, gaps included.
        if row * 4 >= stride * 3 || h == 1 {
            return self.read(fb, start, (h as usize - 1) * stride + row);
        }
        (0..h as usize).try_for_each(|i| self.read(fb, start + i * stride, row))
    }

    fn read(&self, fb: &File, mut at: usize, mut len: usize) -> Result<()> {
        assert!(at + len <= self.len);
        while len > 0 {
            let n = unsafe { libc::pread(fb.as_raw_fd(), self.base.add(at).cast(), len, (FB_HEADER + at as u64) as libc::off_t) };
            match n {
                n if n > 0 => (at, len) = (at + n as usize, len - n as usize),
                0 => return Err(Error::new(ErrorKind::UnexpectedEof, "frame buffer file was cut")),
                _ => match Error::last_os_error() {
                    e if e.kind() == ErrorKind::Interrupted => {}
                    e => return Err(e),
                },
            }
        }
        Ok(())
    }
}

impl Drop for Surface {
    fn drop(&mut self) {
        unsafe { libc::munmap(self.base.cast(), self.len) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::FileExt;

    #[test]
    fn copies_exactly_the_rectangle_and_survives_truncation() {
        let dir = std::env::temp_dir().join(format!("gvp-surface-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let (w, h) = (64u32, 40u32);
        let size = pages(w, h) * 4096;
        std::fs::write(dir.join("7"), vec![0; size]).unwrap();
        let px: Vec<u8> = (0..w * h).flat_map(|i| (i + 1).to_le_bytes()).collect();
        let fb = OpenOptions::new().read(true).write(true).create(true).truncate(true).open(dir.join("fb")).unwrap();
        fb.write_all_at(&px, FB_HEADER).unwrap();
        let refs = vec![0; pages(w, h)];
        assert!(pretended(&dir, 7, &refs[1..], w, h).is_err());
        let (f, at) = pretended(&dir, 7, &refs, w, h).unwrap();
        let s = Surface::map(f, at, w, h).unwrap();
        s.copy(&fb, (3, 5, 10, 7)).unwrap();
        let got = std::fs::read(dir.join("7")).unwrap();
        for i in 0..w * h {
            let (x, y) = (i % w, i / w);
            let v = u32::from_le_bytes(got[i as usize * 4..][..4].try_into().unwrap());
            let inside = (3..13).contains(&x) && (5..12).contains(&y);
            assert_eq!(v, if inside { i + 1 } else { 0 }, "at {x},{y}");
        }
        s.copy(&fb, (0, 0, w, h)).unwrap();
        assert_eq!(std::fs::read(dir.join("7")).unwrap()[..px.len()], px[..]);
        fb.set_len(FB_HEADER + 100).unwrap();
        assert_eq!(s.copy(&fb, (0, 0, w, h)).unwrap_err().kind(), ErrorKind::UnexpectedEof);
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
