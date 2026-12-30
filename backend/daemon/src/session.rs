//! One Tor Browser in one gVisor sandbox, from its start to its end.

use crate::cgroup::Group;
use crate::confine::{normal_oom_score, own_users, read_only};
use crate::desk::{self, Desk};
use crate::{surface, tor, Opts};
use proto::{Decoder, Link, Msg};
use std::collections::BTreeMap;
use std::ffi::{CStr, CString};
use std::fs::{self, File};
use std::io::{Error, ErrorKind, Read, Result};
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixStream;
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

const USER: u32 = 1000;
/// Every session has user ids of its own in the backend qube, and all of its
/// processes run in a user namespace that knows no others, gVisor's own among
/// them. What breaks out of a sandbox is an unknown, unprivileged user there,
/// and a different one from the sessions beside it.
///
/// The image is one file, which gVisor itself reads as a file system. So no
/// directory of the qube is in a sandbox, and no helper stands beside it that
/// could open one. What the browser needs to write to is a tmpfs, filled by
/// gvp-inner, from which nothing can be executed.
const IDS: u32 = 65_536;
const PRIVATE: [(&str, &str); 2] = [("/gvp/private/home", "/home/user"), ("/gvp/private/data", "/opt/tor-browser/Browser/TorBrowser/Data")];
fn first_id(session: u64) -> u32 {
    (16 + (session % 4096) as u32) * IDS // below confine::RELAYS
}
/// The system calls that the X server, the browser and gvp-inner make. gVisor
/// answers every other with ENOSYS before its own code for it is reached. The
/// program in a session is always the same, so the list can be exact;
/// test/syscalls.sh compares it with what a session does, and has to run again
/// for every new Tor Browser.
const SYSCALLS: &str = include_str!("syscalls.txt");
/// Not needed in any test: what the C library can take in place of a call that
/// is in the list, or needs when a program ends itself.
const SPARE_SYSCALLS: [&str; 7] = ["fdatasync", "mkdirat", "mremap", "pipe", "renameat2", "restart_syscall", "tgkill"];
/// Ready to wait: this many intervals in a row with less than this much CPU
/// time (as measured for qtb, see its guest/init/src/qtb-session.c), but not
/// later than the last figure after the first paint.
const QUIET_INTERVAL: Duration = Duration::from_millis(250);
const QUIET_CPU_US: u64 = 12_500;
const QUIET_COUNT: u32 = 4;
const QUIET_CAP: Duration = Duration::from_secs(20);

pub struct Session {
    pub id: u64,
    dir: PathBuf,
    group: Group,
    child: Child,
    /// until it is handed out; then its relay has it
    ctl: Option<UnixStream>,
    input: Decoder,
    fb: File,
    /// where the session asks for its way to tor; nobody listens until it is handed out
    tor: Option<UnixStream>,
    tor_desk: Option<JoinHandle<()>>,
    /// the last message of each kind that describes the window
    window: BTreeMap<u32, Msg>,
}

/// What runsc's status says, which is that of gvp-inner (0, 1 or, when that
/// gives up, SIGABRT), or 128 and the signal that has ended the sandbox.
fn is_break(code: Option<i32>, oom: bool) -> bool {
    const KILLED: i32 = 128 + libc::SIGKILL;
    match code {
        Some(0 | 1) => false,
        Some(KILLED) => !oom,
        _ => true,
    }
}

fn json(s: &str) -> String {
    let esc: String = s.chars().flat_map(|c| if matches!(c, '"' | '\\') { vec!['\\', c] } else { vec![c] }).collect();
    format!("\"{esc}\"")
}

fn oci_config(o: &Opts, dir: &Path) -> String {
    let mounts: &[(&str, &str, &str)] = &[
        ("/proc", "proc", ""),
        ("/dev", "tmpfs", r#""nosuid","noexec","mode=755""#),
        ("/dev/pts", "devpts", r#""newinstance","ptmxmode=0666","mode=0620""#),
        ("/dev/shm", "tmpfs", r#""nosuid","nodev","noexec","mode=1777""#),
        ("/sys", "sysfs", r#""ro""#),
        ("/run", "tmpfs", r#""nosuid","nodev","noexec","mode=1777""#),
        ("/tmp", "tmpfs", r#""nosuid","nodev","noexec","mode=1777""#),
    ];
    let private = PRIVATE.iter().map(|(_, to)| (*to, "tmpfs", r#""nosuid","nodev","noexec","mode=0700","uid=1000","gid=1000""#));
    let copies: Vec<String> = PRIVATE.iter().map(|(from, to)| json(&format!("{from}:{to}"))).collect();
    let mounts: Vec<String> = mounts.iter().copied().chain(private)
        .map(|(d, t, opt)| format!(r#"{{"destination":{},"type":{t:?},"source":{t:?},"options":[{opt}]}}"#, json(d)))
        .collect();
    let ns: Vec<String> = ["pid", "ipc", "uts", "mount", "network", "user"].iter().map(|n| format!(r#"{{"type":"{n}"}}"#)).collect();
    // the ids of the namespace that runsc runs in: see own_users
    let ids = format!(r#"{{"containerID":0,"hostID":0,"size":{IDS}}}"#);
    let calls: Vec<String> = SYSCALLS.lines().chain(SPARE_SYSCALLS).map(json).collect();
    format!(
        r#"{{"ociVersion":"1.0.2","hostname":"localhost","root":{{"path":{},"readonly":true}},
"annotations":{{"dev.gvisor.spec.rootfs.source":{},"dev.gvisor.spec.rootfs.type":"erofs"}},
"process":{{"terminal":false,"user":{{"uid":{USER},"gid":{USER}}},"cwd":"/","args":["/gvp/bin/gvp-inner","{}x{}x24",{}],
"env":["PATH=/usr/bin:/bin"{}],"noNewPrivileges":true,"capabilities":{{}}}},
"mounts":[{}],"linux":{{"namespaces":[{}],"uidMappings":[{ids}],"gidMappings":[{ids}],
"seccomp":{{"defaultAction":"SCMP_ACT_ERRNO","defaultErrnoRet":{},"architectures":["SCMP_ARCH_X86_64"],"syscalls":[{{"names":[{}],"action":"SCMP_ACT_ALLOW"}}]}}}}}}"#,
        json(dir.join("empty").to_str().unwrap_or("")), json(o.root.to_str().unwrap_or("")), o.width, o.height, copies.join(","),
        if o.tor_control { r#","GVP_TOR_CONTROL=1""# } else { "" }, mounts.join(","), ns.join(","), libc::ENOSYS, calls.join(",")
    )
}

/// The memory that the session's X server draws into. Its size is final: the
/// session, which has it too, can neither shorten it under a copy nor fill
/// the qube with it. The session's memory cgroup pays for the pages, because
/// the session writes them.
fn frame_buffer(w: u32, h: u32) -> Result<File> {
    let fd = unsafe { libc::memfd_create(c"gvpool-fb".as_ptr(), libc::MFD_CLOEXEC | libc::MFD_ALLOW_SEALING) };
    if fd < 0 {
        return Err(Error::last_os_error());
    }
    let fb = unsafe { File::from_raw_fd(fd) };
    fb.set_len(surface::FB_HEADER + 4 * u64::from(w) * u64::from(h))?;
    match unsafe { libc::fcntl(fd, libc::F_ADD_SEALS, libc::F_SEAL_SHRINK | libc::F_SEAL_GROW | libc::F_SEAL_SEAL) } {
        0 => Ok(fb),
        _ => Err(Error::last_os_error()),
    }
}

/// The two places where runsc has to write, in a file system that is only for
/// reading otherwise: its state, in memory, and /proc, for the ids and the OOM
/// score of its own processes.
/// For between fork and exec: system calls only.
fn place_for_state(at: &CStr) -> bool {
    unsafe {
        libc::mount(std::ptr::null(), c"/proc".as_ptr(), std::ptr::null(), libc::MS_REMOUNT | libc::MS_BIND | libc::MS_NOSUID | libc::MS_NODEV | libc::MS_NOEXEC, std::ptr::null()) == 0
            && libc::mount(c"runsc".as_ptr(), at.as_ptr(), c"tmpfs".as_ptr(), libc::MS_NOSUID | libc::MS_NODEV | libc::MS_NOEXEC, c"mode=0700,size=1m,nr_inodes=64".as_ptr().cast()) == 0
    }
}

impl Session {
    /// `urgent` tells whether somebody waits for a session.
    pub fn start(o: &Opts, id: u64, urgent: &dyn Fn() -> bool) -> Result<Session> {
        let dir = o.run.join(format!("session-{id}"));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(dir.join("empty"))?;
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o711))?;
        let ids = first_id(id);
        fs::write(dir.join("config.json"), oci_config(o, &dir))?;
        // Where runsc keeps its state: a tmpfs that only the session's own
        // mount namespace has, and there the one place that can be written to.
        let state = dir.join("runsc");
        fs::create_dir(&state)?;

        let group = o.cgroup.group(&id.to_string(), o.session_mib, o.waiting_mib)?;
        let (ctl, ctl_in) = UnixStream::pair()?;
        let (tor, tor_in) = UnixStream::pair()?;
        let fb = frame_buffer(o.width, o.height)?;
        let log = || -> Result<Stdio> {
            Ok(match &o.session_log {
                Some(d) => fs::OpenOptions::new().append(true).create(true).open(d.join(format!("session-{id}.log")))?.into(),
                None => Stdio::null(),
            })
        };
        let mut cmd = Command::new(&o.runsc);
        cmd.arg("--root").arg(&state)
            // Without directfs a sandbox has neither capabilities nor system calls
            // for files of the qube; it has none, see the image.
            .args(["--platform=systrap", "--network=none", "--ignore-cgroups", "--overlay2=none", "--host-uds=none", "--directfs=false", "run"])
            .args(["-pass-fd=3:3", "-pass-fd=4:4", "-pass-fd=5:5", "-bundle"])
            .arg(&dir).arg(format!("gvp-{id}"))
            .stdin(Stdio::null()).stdout(log()?).stderr(log()?);
        let procs = fs::OpenOptions::new().write(true).open(group.dir.join("cgroup.procs"))?;
        let map = format!("0 {ids} {IDS}\n");
        let at = CString::new(state.as_os_str().as_bytes())?;
        let (fds, procs_fd) = ([ctl_in.as_raw_fd(), tor_in.as_raw_fd(), fb.as_raw_fd()], procs.as_raw_fd());
        unsafe {
            cmd.pre_exec(move || {
                // Into the cgroup first, so that nothing of the session is
                // ever outside. Then 3, 4 and 5, by way of numbers that
                // cannot be in the way.
                let ok = libc::write(procs_fd, c"0".as_ptr().cast(), 1) == 1 && normal_oom_score();
                let high = fds.map(|f| libc::fcntl(f, libc::F_DUPFD_CLOEXEC, 10));
                if ok && high.iter().zip(3..).all(|(h, to)| *h >= 0 && libc::dup2(*h, to) == to)
                    && own_users(map.as_bytes(), libc::CLONE_NEWNS) && read_only() && place_for_state(&at) {
                    Ok(())
                } else {
                    Err(Error::last_os_error())
                }
            });
        }
        let child = match cmd.spawn() {
            Ok(c) => c,
            Err(e) => {
                group.remove();
                let _ = fs::remove_dir_all(&dir);
                return Err(Error::new(e.kind(), format!("{}: {e}", o.runsc.display())));
            }
        };
        drop((ctl_in, tor_in, procs));
        let mut s = Session {
            id, dir, group, child, ctl: Some(ctl), input: Decoder::new(Link::SessionToBridge), fb,
            tor: Some(tor), tor_desk: None, window: BTreeMap::new(),
        };
        match s.prepare(o.start_timeout, urgent) {
            Ok(()) => Ok(s),
            Err(e) => {
                s.broken(Duration::from_millis(500)); // says so
                s.end();
                Err(e)
            }
        }
    }

    fn prepare(&mut self, limit: Duration, urgent: &dyn Fn() -> bool) -> Result<()> {
        self.wait_until_quiet(limit, urgent)?;
        self.group.freeze(true)
    }

    pub fn alive(&mut self) -> bool {
        matches!(self.child.try_wait(), Ok(None))
    }

    /// Has gVisor itself come to an end, other than because the memory was
    /// used up? The program in a session is always the same, and gVisor goes
    /// on while that runs: something has tried to get out, and the filter
    /// around gVisor or its own checks have stopped it. The same if gvp-inner
    /// was ended by a signal. `patience`: for a sandbox that is about to end.
    pub fn broken(&mut self, patience: Duration) -> bool {
        let begin = Instant::now();
        let status = loop {
            match self.child.try_wait() {
                Ok(Some(st)) => break st,
                Ok(None) if begin.elapsed() < patience => std::thread::sleep(Duration::from_millis(20)),
                _ => return false,
            }
        };
        let oom = self.group.oom_kills() > 0;
        // a signal: runsc itself was ended, which is in the group as well
        let broken = is_break(status.code().or(status.signal().map(|s| 128 + s)), oom);
        if broken || oom {
            eprintln!("gvpoold: session {}: gVisor ended, {status}{}", self.id, if oom { ", out of memory" } else { "" });
        }
        broken
    }

    pub fn cgroup(&self) -> &std::path::Path {
        &self.group.dir
    }

    pub fn cpu_secs(&self) -> f32 {
        self.group.cpu().unwrap_or(0) as f32 / 1e6
    }

    fn wait_until_quiet(&mut self, limit: Duration, urgent: &dyn Fn() -> bool) -> Result<()> {
        let begin = Instant::now();
        let mut ctl = self.ctl.take().ok_or(ErrorKind::NotFound)?;
        let (mut painted, mut quiet, mut cpu, mut full_share) = (None::<Instant>, 0, 0, false);
        loop {
            // Beside busy browsers the small share could last until the limit.
            if !full_share && (begin.elapsed() > limit / 3 || urgent()) {
                self.group.full_share()?;
                full_share = true;
            }
            // Messages are read all the time, or painting would wait for us.
            let next = Instant::now() + QUIET_INTERVAL;
            while let Some(left) = next.checked_duration_since(Instant::now()).filter(|d| !d.is_zero()) {
                ctl.set_read_timeout(Some(left))?;
                let mut buf = [0; 16384];
                match ctl.read(&mut buf) {
                    Ok(0) => return Err(Error::other("session ended while starting")),
                    Ok(n) => self.input.push(&buf[..n]),
                    Err(e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::Interrupted) => {}
                    Err(e) => return Err(e),
                }
                while let Some(m) = self.pop()? {
                    if m.ty == proto::READY {
                        painted = Some(Instant::now());
                    }
                }
            }
            let now = self.group.cpu()?;
            quiet = if painted.is_some() && now - cpu < QUIET_CPU_US { quiet + 1 } else { 0 };
            cpu = now;
            if quiet >= QUIET_COUNT || painted.is_some_and(|t| t.elapsed() > QUIET_CAP) {
                self.ctl = Some(ctl);
                return Ok(());
            }
            if begin.elapsed() > limit {
                return Err(Error::new(ErrorKind::TimedOut, "session does not get ready"));
            }
        }
    }

    /// The next message, remembered if it describes the window.
    fn pop(&mut self) -> Result<Option<Msg>> {
        let m = self.input.pop().map_err(|e| Error::new(ErrorKind::InvalidData, format!("session sent {e:?}")))?;
        if let Some(m) = m.as_ref().filter(|m| matches!(m.ty, proto::CONFIGURE | proto::WMNAME | proto::CURSOR)) {
            self.window.insert(m.ty, m.clone());
        }
        Ok(m)
    }

    /// Lets the session run, gives it to a relay and opens its way to tor.
    /// Before this nothing reads the other end of its descriptor 4, and after
    /// it gvpoold reads nothing more of what the session says.
    pub fn hand_out(&mut self, o: &'static Opts, desk: &Desk) -> Result<()> {
        self.group.full_share()?;
        self.group.freeze(false)?;
        let ctl = self.ctl.take().ok_or(ErrorKind::NotFound)?;
        let fb = File::open(format!("/proc/self/fd/{}", self.fb.as_raw_fd()))?; // for reading only
        let mut said = Vec::new();
        self.window.values().for_each(|m| m.encode(&mut said));
        said.extend_from_slice(self.input.rest());
        desk.send(desk::SESSION, &said, &[ctl.as_raw_fd(), fb.as_raw_fd()])?;
        if let Some(desk) = self.tor.take() {
            let id = self.id;
            self.tor_desk = Some(std::thread::spawn(move || tor::serve(&o.tor_command, id, o.tor_group, desk)));
        }
        Ok(())
    }

    /// Kills whatever is left and removes every trace.
    pub fn end(mut self) {
        self.group.remove();
        let _ = self.child.wait();
        if let Some(desk) = self.tor_desk.take() {
            let _ = desk.join(); // it ends with the session, and its call with it
        }
        if let Err(e) = fs::remove_dir_all(&self.dir) {
            eprintln!("gvpoold: {}: {e}", self.dir.display());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    #[test]
    fn what_counts_as_a_break() {
        let sig = |s| Some(128 + s);
        assert_eq!([Some(0), Some(1), sig(libc::SIGKILL), sig(libc::SIGSYS), sig(libc::SIGSEGV), Some(2), None].map(|c| is_break(c, false)), [false, false, true, true, true, true, true]);
        assert_eq!([sig(libc::SIGKILL), sig(libc::SIGSYS)].map(|c| is_break(c, true)), [false, true]);
    }

    #[test]
    fn the_frame_buffer_keeps_its_size() {
        let mut fb = frame_buffer(800, 600).unwrap();
        let all = vec![1; surface::FB_HEADER as usize + 800 * 600 * 4];
        fb.write_all(&all).unwrap();
        assert!(fb.write_all(&[1]).is_err());
        assert!(fb.set_len(0).is_err() && fb.set_len(1 << 30).is_err());
        assert_eq!(fb.metadata().unwrap().len(), all.len() as u64);
        assert!(unsafe { libc::fcntl(fb.as_raw_fd(), libc::F_ADD_SEALS, libc::F_SEAL_WRITE) } < 0);
    }
}
