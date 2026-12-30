//! The first program in the backend qube when it has gvpool's own kernel
//! (kernel/config), which carries it: finds the qube's disks and starts the
//! system on them, as dracut/simple/init.sh of qubes-linux-utils does for
//! Qubes' kernels, with the same names and the same layout. There are no
//! modules to load, and no shell.
//!
//!   xvda   the system: one partition of a GPT, or the disk itself
//!   xvdc   for this start only: 1 GiB swap, the rest for changes to a
//!          system that is read-only
use std::ffi::CString;
use std::fs::{self, File, OpenOptions};
use std::io;
use std::os::fd::AsRawFd;
use std::os::unix::fs::{symlink, FileExt, PermissionsExt};
use std::path::Path;
use std::time::{Duration, Instant};

const SECTOR: u64 = 512;
const SWAP_START: u64 = 2048;
const SWAP_SECTORS: u64 = 2 << 20;
const PAGE: usize = 4096;
const WAIT: Duration = Duration::from_secs(300);

const BLKROGET: libc::c_ulong = 0x125e;
const BLKRRPART: libc::c_ulong = 0x125f;
const BLKGETSIZE64: libc::c_ulong = 0x8008_1272;

fn main() {
    if let Err(e) = start() {
        // the end of the first program is the end of the qube
        eprintln!("gvp-boot: {e}");
        std::process::exit(1);
    }
}

fn start() -> io::Result<()> {
    for (kind, dir) in [("devtmpfs", "/dev"), ("sysfs", "/sys")] {
        fs::create_dir_all(dir)?;
        mount(kind, dir, kind, libc::MS_NOSUID | libc::MS_NOEXEC)?;
    }
    let root = root_name(&wait_for("/dev/xvda")?)?;
    let volatile = wait_for("/dev/xvdc")?;
    let read_only = is_read_only(&File::open(format!("/dev/{root}"))?)?;
    let disk = OpenOptions::new().read(true).write(true).open(volatile)?;
    disk.write_all_at(&partitions(size(&disk)? / SECTOR, read_only)?, 0)?;
    disk.sync_all()?;
    // the kernel may still look at the disk itself
    retry(|| ioctl(&disk, BLKRRPART, std::ptr::null_mut::<u8>()))?;
    drop(disk);
    write_swap(&wait_for("/dev/xvdc1")?)?;
    fs::create_dir_all("/dev/mapper")?;
    let node = if read_only {
        wait_for("/dev/xvdc2")?;
        let sectors = size(&File::open(format!("/dev/{root}"))?)? / SECTOR;
        snapshot("dmroot", sectors, &format!("/dev/{root} /dev/xvdc2 N 16"))?
    } else {
        root.clone()
    };
    let _ = fs::remove_file("/dev/mapper/dmroot");
    symlink(format!("../{node}"), "/dev/mapper/dmroot")?;

    fs::create_dir_all("/root")?;
    mount("/dev/mapper/dmroot", "/root", "ext4", libc::MS_RDONLY)?;
    if !read_only {
        mount("tmpfs", "/root/run", "tmpfs", libc::MS_NOSUID | libc::MS_NODEV)?;
        fs::set_permissions("/root/run", fs::Permissions::from_mode(0o755))?;
        // udev of the started system makes the name again
        fs::create_dir_all("/root/run/udev/rules.d")?;
        fs::write("/root/run/udev/rules.d/99-qubes-root.rules", format!("KERNEL==\"{root}\", SYMLINK+=\"mapper/dmroot\"\n"))?;
    }
    for dir in ["/sys", "/dev"] {
        check(unsafe { libc::umount2(c(dir).as_ptr(), libc::MNT_DETACH) })?;
    }
    std::env::set_current_dir("/root")?;
    check(unsafe { libc::mount(c(".").as_ptr(), c("/").as_ptr(), std::ptr::null(), libc::MS_MOVE, std::ptr::null()) })?;
    check(unsafe { libc::chroot(c(".").as_ptr()) })?;
    std::env::set_current_dir("/")?;
    let init = c("/sbin/init");
    let args = [init.as_ptr(), std::ptr::null()];
    unsafe { libc::execv(init.as_ptr(), args.as_ptr()) };
    Err(io::Error::last_os_error())
}

/// The partition with the name that Qubes gives it, else the third, else the disk.
fn root_name(disk: &str) -> io::Result<String> {
    let disk = disk.trim_start_matches("/dev/");
    let mut parts: Vec<(u32, String)> = vec![];
    for e in fs::read_dir(format!("/sys/class/block/{disk}"))? {
        let name = e?.file_name().to_string_lossy().into_owned();
        if let Some(n) = name.strip_prefix(disk).and_then(|n| n.parse().ok()) {
            parts.push((n, fs::read_to_string(format!("/sys/class/block/{name}/uevent"))?));
        }
    }
    Ok(match root_partition(&mut parts) {
        Some(n) => format!("{disk}{n}"),
        None => disk.to_string(),
    })
}

fn root_partition(parts: &mut [(u32, String)]) -> Option<u32> {
    parts.sort();
    let named = parts.iter().rev().find(|p| p.1.lines().any(|l| l == "PARTNAME=Root filesystem"));
    named.or_else(|| parts.iter().find(|p| p.0 == 3)).map(|p| p.0)
}

/// The first sector of xvdc: swap as 1, the rest as 2 for the changes to a
/// read-only system, or as 3.
fn partitions(sectors: u64, read_only: bool) -> io::Result<[u8; 512]> {
    let rest = SWAP_START + SWAP_SECTORS;
    if sectors <= rest {
        return Err(io::Error::other("xvdc is too small"));
    }
    let mut out = [0; 512];
    let mut entry = |n: usize, kind: u8, start: u64, len: u64| {
        let e = &mut out[446 + 16 * (n - 1)..][..16];
        e[4] = kind;
        e[8..12].copy_from_slice(&(start as u32).to_le_bytes());
        e[12..16].copy_from_slice(&(len.min(u32::MAX as u64) as u32).to_le_bytes());
    };
    entry(1, 0x82, SWAP_START, SWAP_SECTORS);
    entry(if read_only { 2 } else { 3 }, 0x83, rest, sectors - rest);
    out[510..].copy_from_slice(&[0x55, 0xaa]);
    Ok(out)
}

/// What mkswap writes.
fn swap_header(bytes: u64, uuid: [u8; 16]) -> Vec<u8> {
    let mut out = vec![0; PAGE];
    out[1024..1028].copy_from_slice(&1u32.to_le_bytes());
    out[1028..1032].copy_from_slice(&((bytes / PAGE as u64 - 1) as u32).to_le_bytes());
    out[1036..1052].copy_from_slice(&uuid);
    out[PAGE - 10..].copy_from_slice(b"SWAPSPACE2");
    out
}

fn write_swap(path: &str) -> io::Result<()> {
    let f = OpenOptions::new().read(true).write(true).open(path)?;
    let mut uuid = [0; 16];
    check(unsafe { libc::getrandom(uuid.as_mut_ptr().cast(), 16, 0) } as i32)?;
    f.write_all_at(&swap_header(size(&f)?, uuid), 0)?;
    f.sync_all()
}

/// The kernel's interface to device-mapper: include/uapi/linux/dm-ioctl.h.
const DM_HEAD: usize = 312;
const DM_SPEC: usize = 40;

/// A request about the device `name`; `table`: sectors, kind and parameters.
fn dm_request(name: &str, table: Option<(u64, &str, &str)>) -> Vec<u8> {
    let mut out = vec![0; DM_HEAD];
    if let Some((sectors, kind, params)) = table {
        let mut spec = vec![0; DM_SPEC];
        spec[8..16].copy_from_slice(&sectors.to_le_bytes());
        spec[24..24 + kind.len()].copy_from_slice(kind.as_bytes());
        spec.extend(params.as_bytes());
        spec.push(0);
        spec.resize(spec.len().next_multiple_of(8), 0);
        out.extend(spec);
        out[20..24].copy_from_slice(&1u32.to_le_bytes());
    }
    // room for what the kernel answers
    let len = out.len().max(1024);
    out.resize(len, 0);
    out[0..4].copy_from_slice(&4u32.to_le_bytes());
    out[12..16].copy_from_slice(&(len as u32).to_le_bytes());
    out[16..20].copy_from_slice(&(DM_HEAD as u32).to_le_bytes());
    out[48..48 + name.len()].copy_from_slice(name.as_bytes());
    out
}

/// Makes a device that keeps what is written apart, and returns its name in /dev.
fn snapshot(name: &str, sectors: u64, params: &str) -> io::Result<String> {
    const CREATE: libc::c_ulong = 3;
    const RESUME: libc::c_ulong = 6;
    const LOAD: libc::c_ulong = 9;
    let control = OpenOptions::new().read(true).write(true).open(wait_for("/dev/mapper/control")?)?;
    let call = |nr: libc::c_ulong, mut data: Vec<u8>| -> io::Result<Vec<u8>> {
        // _IOWR(0xfd, nr, struct dm_ioctl)
        ioctl(&control, 0xc000_0000 | (DM_HEAD as libc::c_ulong) << 16 | 0xfd00 | nr, data.as_mut_ptr())?;
        Ok(data)
    };
    call(CREATE, dm_request(name, None))?;
    call(LOAD, dm_request(name, Some((sectors, "snapshot", params))))?;
    let done = call(RESUME, dm_request(name, None))?;
    let dev = u64::from_le_bytes(done[40..48].try_into().unwrap());
    let node = format!("dm-{}", (dev & 0xff) | (dev >> 12 & 0xfff00));
    wait_for(&format!("/dev/{node}"))?;
    Ok(node)
}

fn is_read_only(f: &File) -> io::Result<bool> {
    let mut n: libc::c_int = 0;
    ioctl(f, BLKROGET, &mut n)?;
    Ok(n != 0)
}

fn size(f: &File) -> io::Result<u64> {
    let mut n = 0u64;
    ioctl(f, BLKGETSIZE64, &mut n)?;
    Ok(n)
}

fn wait_for(path: &str) -> io::Result<String> {
    let end = Instant::now() + WAIT;
    while !Path::new(path).exists() {
        if Instant::now() > end {
            return Err(io::Error::other(format!("{path} does not come")));
        }
        std::thread::sleep(Duration::from_millis(5));
    }
    Ok(path.to_string())
}

fn retry(mut f: impl FnMut() -> io::Result<()>) -> io::Result<()> {
    let end = Instant::now() + Duration::from_secs(5);
    loop {
        match f() {
            Err(e) if e.raw_os_error() == Some(libc::EBUSY) && Instant::now() < end => std::thread::sleep(Duration::from_millis(10)),
            r => return r,
        }
    }
}

fn mount(what: &str, dir: &str, kind: &str, flags: libc::c_ulong) -> io::Result<()> {
    let r = check(unsafe { libc::mount(c(what).as_ptr(), c(dir).as_ptr(), c(kind).as_ptr(), flags, std::ptr::null()) });
    r.map_err(|e| io::Error::other(format!("{what} on {dir}: {e}")))
}

fn ioctl<T>(f: &File, nr: libc::c_ulong, arg: *mut T) -> io::Result<()> {
    check(unsafe { libc::ioctl(f.as_raw_fd(), nr as _, arg) })
}

fn check(r: i32) -> io::Result<()> {
    if r < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn c(s: &str) -> CString {
    CString::new(s).unwrap()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Write};
    use std::os::unix::fs::OpenOptionsExt;

    #[test]
    fn finds_the_system() {
        let p = |n, name: &str| (n, format!("DEVTYPE=partition\nPARTNAME={name}\nPARTN={n}\n"));
        assert_eq!(root_partition(&mut [p(1, "EFI System"), p(10, "Root filesystem"), p(2, "Root filesystem")]), Some(10));
        assert_eq!(root_partition(&mut [p(3, "x"), p(1, "y")]), Some(3));
        assert_eq!(root_partition(&mut [p(1, "y")]), None);
        assert_eq!(root_partition(&mut []), None);
    }

    /// sfdisk and swaplabel, where they are, read what was written.
    #[test]
    fn disks_as_others_read_them() {
        let file = std::env::temp_dir().join(format!("gvp-boot-{}", std::process::id()));
        let sectors = 10 << 21;
        for (read_only, last) in [(true, 2), (false, 3)] {
            let f = OpenOptions::new().read(true).write(true).create(true).truncate(true).mode(0o600).open(&file).unwrap();
            f.set_len(sectors * SECTOR).unwrap();
            f.write_all_at(&partitions(sectors, read_only).unwrap(), 0).unwrap();
            let Ok(out) = std::process::Command::new("sfdisk").arg("--dump").arg(&file).output() else { continue };
            let text = String::from_utf8(out.stdout).unwrap();
            let lines: Vec<String> = text.lines().filter(|l| l.contains("start=")).map(|l| l.replace(' ', "")).collect();
            assert_eq!(lines.len(), 2, "{text}");
            assert!(lines[0].contains("1:start=2048,size=2097152,type=82"), "{text}");
            assert!(lines[1].contains(&format!("{last}:start=2099200,size={},type=83", sectors - 2099200)), "{text}");
        }
        let mut f = File::create(&file).unwrap();
        f.write_all(&swap_header(1 << 30, [7; 16])).unwrap();
        f.set_len(1 << 30).unwrap();
        if let Ok(out) = std::process::Command::new("blkid").arg("-p").arg(&file).output() {
            let text = String::from_utf8(out.stdout).unwrap();
            assert!(text.contains("TYPE=\"swap\"") && text.contains("07070707-0707"), "{text}");
        }
        let mut start = vec![0; 4096];
        File::open(&file).unwrap().read_exact(&mut start).unwrap();
        assert_eq!(&start[4086..], b"SWAPSPACE2");
        fs::remove_file(&file).unwrap();
        assert!(partitions(1000, true).is_err());
    }

    #[test]
    fn device_mapper_requests() {
        let r = dm_request("dmroot", Some((1000, "snapshot", "/dev/a /dev/b N 16")));
        assert_eq!(r.len(), 1024);
        assert_eq!(&r[48..55], b"dmroot\0");
        assert_eq!(r[20], 1);
        assert_eq!(u64::from_le_bytes(r[320..328].try_into().unwrap()), 1000);
        assert_eq!(&r[336..345], b"snapshot\0");
        assert_eq!(&r[352..371], b"/dev/a /dev/b N 16\0");
    }
}
