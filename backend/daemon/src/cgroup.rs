//! One cgroup (version 2) per session: memory limit, CPU share,
//! freezer, kill.

use std::fs;
use std::io::{Error, Result};
use std::path::{Path, PathBuf};

#[derive(Default)]
pub struct Parent {
    dir: PathBuf,
    limits: bool,
}

pub struct Group {
    pub dir: PathBuf,
    limits: bool,
}

/// CPU weights: a session that is being prepared must not slow down the one
/// that was just handed out, which is when a refill happens.
const REFILL: &str = "10";
const FULL: &str = "100";

fn put(dir: &Path, file: &str, value: &str) -> Result<()> {
    let p = dir.join(file);
    fs::write(&p, value).map_err(|e| Error::new(e.kind(), format!("{}: {e}", p.display())))
}

impl Parent {
    /// Uses this process's own cgroup, which systemd has to delegate
    /// (`Delegate=yes`). A group with controllers for its children may not
    /// hold processes itself, so the daemon moves into a child of its own.
    pub fn own(limits: bool) -> Result<Parent> {
        let text = fs::read_to_string("/proc/self/cgroup")?;
        let path = text.lines().find_map(|l| l.strip_prefix("0::/")).ok_or_else(|| Error::other("no cgroup v2"))?;
        Parent::at(&Path::new("/sys/fs/cgroup").join(path), limits)
    }

    pub fn at(dir: &Path, limits: bool) -> Result<Parent> {
        let own = dir.join("daemon");
        fs::create_dir_all(&own)?;
        put(&own, "cgroup.procs", "0")?;
        if limits {
            put(dir, "cgroup.subtree_control", "+cpu +memory +pids")?;
        }
        // left over from a daemon that was killed
        for e in fs::read_dir(dir)?.flatten().filter(|e| e.file_name().to_string_lossy().starts_with("session-")) {
            Group { dir: e.path(), limits }.remove();
        }
        Ok(Parent { dir: dir.into(), limits })
    }

    /// `mem_mib`: the limit; `waiting_mib`: until `Group::lift` the group
    /// is slowed down when it wants more than this.
    pub fn group(&self, name: &str, mem_mib: u64, waiting_mib: u64) -> Result<Group> {
        let g = Group { dir: self.dir.join(format!("session-{name}")), limits: self.limits };
        fs::create_dir(&g.dir)?;
        if self.limits {
            put(&g.dir, "memory.max", &(mem_mib << 20).to_string())?;
            put(&g.dir, "memory.high", &(waiting_mib << 20).to_string())?;
            // Without this the limit would not hold where the qube has swap.
            match put(&g.dir, "memory.swap.max", "0") {
                Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e),
                _ => {}
            }
            // the whole session ends, not a part of it
            put(&g.dir, "memory.oom.group", "1")?;
            put(&g.dir, "pids.max", "4096")?;
            put(&g.dir, "cpu.weight", REFILL)?;
        }
        Ok(g)
    }
}

impl Group {
    pub fn freeze(&self, on: bool) -> Result<()> {
        put(&self.dir, "cgroup.freeze", if on { "1" } else { "0" })
    }

    pub fn full_share(&self) -> Result<()> {
        if self.limits { put(&self.dir, "cpu.weight", FULL) } else { Ok(()) }
    }

    /// From now on only the limit holds.
    pub fn lift(dir: &Path) -> Result<()> {
        put(dir, "memory.high", "max")
    }

    /// How many processes of the group its memory limit, or the qube's, has ended.
    pub fn oom_kills(&self) -> u64 {
        let text = fs::read_to_string(self.dir.join("memory.events")).unwrap_or_default();
        text.lines().find_map(|l| l.strip_prefix("oom_kill ")?.parse().ok()).unwrap_or(0)
    }

    /// CPU time used so far, microseconds
    pub fn cpu(&self) -> Result<u64> {
        let s = fs::read_to_string(self.dir.join("cpu.stat"))?;
        s.lines().find_map(|l| l.strip_prefix("usage_usec ")?.parse().ok()).ok_or_else(|| Error::other("no usage_usec"))
    }

    /// Kills everything in the group and removes it.
    pub fn remove(&self) {
        let _ = put(&self.dir, "cgroup.kill", "1");
        for _ in 0..500 {
            match fs::remove_dir(&self.dir) {
                Err(e) if e.raw_os_error() == Some(libc::EBUSY) => std::thread::sleep(std::time::Duration::from_millis(10)),
                Err(e) if e.kind() != std::io::ErrorKind::NotFound => return eprintln!("gvpoold: {}: {e}", self.dir.display()),
                _ => return,
            }
        }
        eprintln!("gvpoold: {} does not get empty", self.dir.display());
    }
}
