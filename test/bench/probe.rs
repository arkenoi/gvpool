//! Stands in for the browser's network side in the pattern scenario: starts
//! the program given as arguments, then loads pages through the session's
//! SOCKS socket. The tor stand-in notes each request, so the last one tells
//! dom0 how it went: /ok-BYTES or /failed-REQUEST-BYTES. Then it asks for
//! /eat, and when that is answered takes all the memory it can get. When it
//! is cut off instead, it asks for /again until that works. It also
//! "downloads" what is copied into the session.
use std::io::{Read, Result, Write};
use std::os::unix::net::UnixStream;
use std::process::Command;
use std::time::Duration;

const SOCKS: &str = "/run/qtb/socks/socks.sock";
const GATE: &str = "/run/qtb/activated";

fn get(path: &str) -> Result<usize> {
    let host = format!("probe{}.onion", "a".repeat(51));
    let mut s = UnixStream::connect(SOCKS)?;
    s.set_read_timeout((path != "/eat").then_some(Duration::from_secs(30)))?;
    s.write_all(b"\x05\x01\x02")?;
    let mut two = [0; 2];
    s.read_exact(&mut two)?;
    s.write_all(b"\x01\x05probe\x01x")?;
    s.read_exact(&mut two)?;
    let mut request = vec![5, 1, 0, 3, host.len() as u8];
    request.extend_from_slice(host.as_bytes());
    request.extend_from_slice(&[0, 80]);
    s.write_all(&request)?;
    s.read_exact(&mut [0; 10])?;
    s.write_all(format!("GET {path} HTTP/1.1\r\nHost: {host}\r\n\r\n").as_bytes())?;
    let (mut n, mut buf) = (0, [0; 65536]);
    loop {
        match s.read(&mut buf) {
            Ok(0) => return Ok(n),
            Ok(k) => n += k,
            Err(e) => {
                eprintln!("probe: {path}: {e} after {n} bytes");
                return Ok(0);
            }
        }
    }
}

/// Incoming files appear in the downloads, complete, as a browser does it.
fn download() -> Result<()> {
    let home = std::env::var("HOME").unwrap_or("/home/user".into());
    std::fs::create_dir_all(format!("{home}/Downloads"))?;
    let mut sizes = std::collections::HashMap::new();
    loop {
        std::thread::sleep(Duration::from_secs(2));
        let Ok(qubes) = std::fs::read_dir(format!("{home}/QubesIncoming")) else { continue };
        for f in qubes.flatten().filter_map(|d| std::fs::read_dir(d.path()).ok()).flatten().flatten() {
            let to = format!("{home}/Downloads/{}", f.file_name().to_string_lossy());
            // It has its name from the start: complete is what stops growing.
            let size = f.metadata()?.len();
            let complete = sizes.insert(f.path(), size) == Some(size);
            if complete && f.path().is_file() && !std::path::Path::new(&to).exists() {
                std::fs::copy(f.path(), format!("{to}.part"))?;
                std::fs::rename(format!("{to}.part"), to)?;
            }
        }
    }
}

fn main() -> Result<()> {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    let mut child = Command::new(&args[0]).args(&args[1..]).spawn()?;
    std::thread::spawn(download);
    std::thread::spawn(|| -> Result<usize> {
        // Before the handout every connection is dropped.
        while !std::path::Path::new(GATE).exists() {
            std::thread::sleep(Duration::from_millis(50));
        }
        let mut sum = 0;
        for i in 0..12 {
            match get(&if i % 4 == 3 { format!("/big-{i}") } else { format!("/small-{i}") }) {
                Ok(n) if n > 0 => sum += n,
                _ => return get(&format!("/failed-{i}-{sum}")),
            }
        }
        // The image cannot be changed, and nothing that was brought along runs.
        for p in ["/x", "/gvp/x", "/gvp/bin/x", "/etc/qtb/x", "/dev/x", "/sys/x"] {
            if std::fs::write(p, b"x").is_ok() {
                return get("/failed-write");
            }
        }
        for d in ["/tmp", "/run", "/dev/shm", "/home/user", "/opt/tor-browser/Browser/TorBrowser/Data"] {
            let own = format!("{d}/probe");
            if std::path::Path::new(d).exists() && (std::fs::copy("/gvp/bin/probe", &own).is_err() || Command::new(&own).arg("/gvp/bin/probe").spawn().is_ok()) {
                return get("/failed-exec");
            }
            let _ = std::fs::remove_file(&own);
        }
        get(&format!("/ok-{sum}"))?;
        while !get("/eat").is_ok_and(|n| n > 0) {
            while !get("/again").is_ok_and(|n| n > 0) {
                std::thread::sleep(Duration::from_millis(100));
            }
        }
        let mut all = Vec::new();
        loop {
            // black_box: or the compiler leaves the memory out
            all.push(std::hint::black_box(vec![1u8; 4 << 20]));
        }
    });
    child.wait()?;
    Ok(())
}
