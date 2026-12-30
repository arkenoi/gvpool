//! Processes that have less than gvpoold: users of their own, a file system
//! that is only for reading, and for the relay an exact list of system calls.
//!
//! Most of this runs between fork and exec, where only system calls are
//! allowed.

use std::io::{Error, Result, Write};

/// User ids that nobody else in the qube has, one block for each kind.
/// Sessions: see session.rs. They end below this.
pub const RELAYS: u32 = 0x6000_0000;
pub const TOR_CALLS: u32 = 0x6800_0000;
const COUNT: u64 = 100_000;

pub fn id(kind: u32, number: u64) -> u32 {
    kind + 2 * (number % COUNT) as u32
}

/// gvpool.service keeps gvpoold and its helpers from the qube's OOM killer. A
/// session must not inherit that, or everything else in the qube goes first.
/// For between fork and exec: system calls only.
pub fn normal_oom_score() -> bool {
    unsafe {
        let f = libc::open(c"/proc/self/oom_score_adj".as_ptr(), libc::O_WRONLY | libc::O_CLOEXEC);
        f >= 0 && libc::write(f, c"0".as_ptr().cast(), 1) == 1 && libc::close(f) == 0
    }
}

/// Moves this process into a user namespace in which `map` ("0 FIRST COUNT")
/// are all the ids there are, as its root, and into the other namespaces of
/// `flags`, which belong to that. This root has no rights in the qube.
/// For between fork and exec: system calls only.
pub fn own_users(map: &[u8], flags: libc::c_int) -> bool {
    unsafe {
        let (mut go, mut st) = ([0; 2], 0);
        if libc::pipe2(go.as_mut_ptr(), libc::O_CLOEXEC) != 0 {
            return false;
        }
        // The map has to come from outside of the new namespace.
        let helper = libc::fork();
        if helper == 0 {
            libc::close(go[1]);
            let mut byte = 0u8;
            let ok = libc::read(go[0], (&raw mut byte).cast(), 1) == 1 && ["uid_map", "gid_map"].iter().all(|name| {
                let mut path = [0; 40];
                let _ = write!(&mut path[..39], "/proc/{}/{name}", libc::getppid());
                let f = libc::open(path.as_ptr().cast(), libc::O_WRONLY | libc::O_CLOEXEC);
                f >= 0 && libc::write(f, map.as_ptr().cast(), map.len()) == map.len() as isize
            });
            libc::_exit(!ok as i32);
        }
        let ok = helper > 0 && libc::unshare(libc::CLONE_NEWUSER | flags) == 0 && libc::write(go[1], [0u8].as_ptr().cast(), 1) == 1;
        let error = *libc::__errno_location();
        libc::close(go[0]);
        libc::close(go[1]);
        let written = helper > 0 && libc::waitpid(helper, &mut st, 0) == helper && st == 0;
        if !ok {
            *libc::__errno_location() = error;
        }
        ok && written && libc::setgroups(0, std::ptr::null()) == 0 && libc::setresgid(0, 0, 0) == 0 && libc::setresuid(0, 0, 0) == 0
    }
}

/// Nothing of the qube can be written to any more, whoever it belongs to.
/// Needs a mount namespace of `own_users`.
/// For between fork and exec: system calls only.
pub fn read_only() -> bool {
    #[repr(C)]
    struct MountAttr {
        set: u64,
        clear: u64,
        propagation: u64,
        userns: u64,
    }
    const RDONLY: u64 = 1;
    const RECURSIVE: libc::c_int = 0x8000;
    let attr = MountAttr { set: RDONLY, clear: 0, propagation: libc::MS_PRIVATE as u64, userns: 0 };
    unsafe { libc::syscall(libc::SYS_mount_setattr, libc::AT_FDCWD, c"/".as_ptr(), RECURSIVE, &raw const attr, std::mem::size_of::<MountAttr>()) == 0 }
}

/// Another user, who is in one group, and no capabilities after the exec.
/// For between fork and exec: system calls only.
pub fn become_user(uid: u32, gid: u32) -> bool {
    unsafe {
        libc::prctl(libc::PR_CAP_AMBIENT, libc::PR_CAP_AMBIENT_CLEAR_ALL, 0, 0, 0) == 0
            && libc::setgroups(0, std::ptr::null()) == 0
            && libc::setresgid(gid, gid, gid) == 0
            && libc::setresuid(uid, uid, uid) == 0
            && libc::prctl(libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) == 0
    }
}

/// The group that may use Qubes' devices, as a qube's normal user does.
pub fn qubes_group() -> Option<u32> {
    let text = std::fs::read_to_string("/etc/group").ok()?;
    text.lines().find_map(|l| l.strip_prefix("qubes:")?.split(':').nth(1)?.parse().ok())
}

/// Ends this process with SIGSYS at any system call that is not in `allowed`,
/// and when it asks for memory that can be executed.
pub fn only(allowed: &[libc::c_long]) -> Result<()> {
    const LOAD: u16 = (libc::BPF_LD | libc::BPF_W | libc::BPF_ABS) as u16;
    const EQUAL: u16 = (libc::BPF_JMP | libc::BPF_JEQ | libc::BPF_K) as u16;
    const ANY_BIT: u16 = (libc::BPF_JMP | libc::BPF_JSET | libc::BPF_K) as u16;
    const RETURN: u16 = (libc::BPF_RET | libc::BPF_K) as u16;
    const X86_64: u32 = 0xc000_003e;
    let op = |code, k, jt, jf| libc::sock_filter { code, k, jt, jf };
    let kill = op(RETURN, libc::SECCOMP_RET_KILL_PROCESS, 0, 0);
    let allow = op(RETURN, libc::SECCOMP_RET_ALLOW, 0, 0);
    // struct seccomp_data: number, architecture, ip (8 bytes), arguments of 8 bytes
    let mut p = vec![op(LOAD, 4, 0, 0), op(EQUAL, X86_64, 1, 0), kill, op(LOAD, 0, 0, 0)];
    for n in allowed {
        p.extend([op(EQUAL, *n as u32, 0, 1), allow]);
    }
    p.extend([op(EQUAL, libc::SYS_mmap as u32, 0, 3), op(LOAD, 16 + 2 * 8, 0, 0), op(ANY_BIT, libc::PROT_EXEC as u32, 1, 0), allow, kill]);
    let prog = libc::sock_fprog { len: p.len() as u16, filter: p.as_mut_ptr() };
    let ok = unsafe {
        libc::prctl(libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) == 0 && libc::prctl(libc::PR_SET_SECCOMP, libc::SECCOMP_MODE_FILTER, &raw const prog) == 0
    };
    if ok { Ok(()) } else { Err(Error::last_os_error()) }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::process::{CommandExt, ExitStatusExt};
    use std::process::Command;

    #[test]
    fn a_session_does_not_inherit_the_oom_score() {
        let score = |normal: bool| {
            let mut cmd = Command::new("cat");
            cmd.arg("/proc/self/oom_score_adj");
            // 500 stands for the service's -900, which only root may set
            unsafe { cmd.pre_exec(move || {
                std::fs::write("/proc/self/oom_score_adj", "500")?;
                if !normal || normal_oom_score() { Ok(()) } else { Err(Error::last_os_error()) }
            }) };
            String::from_utf8(cmd.output().unwrap().stdout).unwrap()
        };
        assert_eq!((score(false).trim(), score(true).trim()), ("500", "0"));
    }

    #[test]
    fn only_the_listed_calls() {
        let ends = |f: fn()| unsafe {
            match libc::fork() {
                0 => {
                    if only(&[libc::SYS_exit_group, libc::SYS_getuid]).is_ok() {
                        f();
                    }
                    libc::_exit(0)
                }
                pid => {
                    let mut st = 0;
                    libc::waitpid(pid, &mut st, 0);
                    std::process::ExitStatus::from_raw(st).signal()
                }
            }
        };
        assert_eq!(ends(|| { let _ = unsafe { libc::getuid() }; }), None);
        assert_eq!(ends(|| { let _ = unsafe { libc::getppid() }; }), Some(libc::SIGSYS));
        assert_eq!(ends(|| { let _ = unsafe { libc::mmap(std::ptr::null_mut(), 4096, libc::PROT_READ, libc::MAP_PRIVATE | libc::MAP_ANONYMOUS, -1, 0) }; }), None);
        assert_eq!(ends(|| { let _ = unsafe { libc::mmap(std::ptr::null_mut(), 4096, libc::PROT_READ | libc::PROT_EXEC, libc::MAP_PRIVATE | libc::MAP_ANONYMOUS, -1, 0) }; }), Some(libc::SIGSYS));
    }
}
