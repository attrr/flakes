mod config;
mod crypto;
mod decompress;
mod gc;
mod http;
mod nar;
mod narinfo;
mod paths;
mod profile;
mod serve;
mod store;
mod substitute;
mod wire;

use std::env;
use std::fs;
use std::io::{self, ErrorKind};
use std::os::unix::ffi::OsStringExt;
use std::path::{Path, PathBuf};
use std::process::{self, Command};
use std::time::Duration;

use paths::Paths;
use store::StoreLock;

fn maybe_reexec_sudo(argv0: &str, args: &[String]) -> io::Result<()> {
    if env::var_os("NIX_SHIM_ROOT").is_some() || env::var_os("NIX_SHIM_NO_SUDO").is_some() {
        return Ok(());
    }
    // Check euid via /proc/self/status to stay free of libc FFI.
    let status = fs::read_to_string("/proc/self/status").unwrap_or_default();
    let is_root = status
        .lines()
        .find(|l| l.starts_with("Uid:"))
        .and_then(|l| l.split_whitespace().nth(2))
        == Some("0");
    if is_root {
        return Ok(());
    }
    let sudo = if Path::new("/var/lib/wrappers/bin/sudo").exists() {
        "/var/lib/wrappers/bin/sudo"
    } else if Path::new("/run/wrappers/bin/sudo").exists() {
        "/run/wrappers/bin/sudo"
    } else {
        "sudo"
    };
    let exe = env::current_exe().unwrap_or_else(|_| PathBuf::from(argv0));
    let subcmd = Path::new(argv0)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("nix-store");
    let st = Command::new(sudo)
        .arg(exe)
        .arg(subcmd)
        .args(args)
        .status()?;
    process::exit(st.code().unwrap_or(1));
}

fn parse_min_age(args: &[String]) -> io::Result<Duration> {
    let mut i = 0;
    while i < args.len() {
        if args[i] == "--min-age" {
            let val = args.get(i + 1).ok_or_else(|| {
                io::Error::new(ErrorKind::InvalidInput, "--min-age requires seconds")
            })?;
            let secs: u64 = val.parse().map_err(|_| {
                io::Error::new(ErrorKind::InvalidInput, format!("invalid --min-age: {val}"))
            })?;
            return Ok(Duration::from_secs(secs));
        }
        i += 1;
    }
    Ok(Duration::ZERO)
}

fn run_nix_store(paths: &Paths, argv0: &str, args: &[String]) -> io::Result<()> {
    let mut do_serve = false;
    let mut writable = false;
    let mut do_gc = false;
    for a in args {
        match a.as_str() {
            "--serve" => do_serve = true,
            "--write" => writable = true,
            "--gc" => do_gc = true,
            _ => {}
        }
    }
    if do_serve {
        if writable {
            maybe_reexec_sudo(argv0, args)?;
        }
        serve::serve(paths, writable)
    } else if do_gc {
        maybe_reexec_sudo(argv0, args)?;
        let min_age = parse_min_age(args)?;
        let _lock = StoreLock::exclusive(paths)?;
        gc::run_gc(paths, min_age)
    } else {
        Err(io::Error::new(
            ErrorKind::InvalidInput,
            format!("unsupported nix-store args: {args:?}"),
        ))
    }
}

fn run_gc_cmd(paths: &Paths, argv0: &str, args: &[String]) -> io::Result<()> {
    maybe_reexec_sudo(argv0, args)?;
    let min_age = parse_min_age(args)?;
    let _lock = StoreLock::exclusive(paths)?;
    if args.iter().any(|a| a == "-d" || a == "--delete-old") {
        profile::delete_all_old_generations(paths)?;
    }
    gc::run_gc(paths, min_age)
}

fn main() {
    let raw_args: Vec<String> = env::args_os()
        .map(|a| {
            let v = a.into_vec();
            String::from_utf8(v)
                .unwrap_or_else(|e| String::from_utf8_lossy(e.as_bytes()).into_owned())
        })
        .collect();
    let argv0 = raw_args.first().map(String::as_str).unwrap_or("nix-shim");
    let bin = Path::new(argv0)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("nix-shim");
    let rest = if raw_args.len() > 1 {
        &raw_args[1..]
    } else {
        &[]
    };

    let paths = Paths::from_env();
    let res = match bin {
        "nix-store" => run_nix_store(&paths, argv0, rest),
        "nix-env" => profile::run_nix_env(&paths, rest),
        "nix-collect-garbage" => run_gc_cmd(&paths, argv0, rest),
        _ => match rest.first().map(String::as_str) {
            Some("nix-store") => run_nix_store(&paths, "nix-store", &rest[1..]),
            Some("nix-env") => profile::run_nix_env(&paths, &rest[1..]),
            Some("nix-collect-garbage") => run_gc_cmd(&paths, "nix-collect-garbage", &rest[1..]),
            Some("register-closure") => match rest.get(1) {
                Some(p) => {
                    StoreLock::shared(&paths)
                        .and_then(|_lock| store::register_closure(&paths, Path::new(p)))
                }
                None => Err(io::Error::new(
                    ErrorKind::InvalidInput,
                    "usage: nix-shim register-closure <registration-file>",
                )),
            },
            _ => Err(io::Error::new(
                ErrorKind::InvalidInput,
                "usage: nix-shim <nix-store|nix-env|nix-collect-garbage|register-closure> [args...]",
            )),
        },
    };

    if let Err(e) = res {
        eprintln!("nix-shim: {e}");
        process::exit(1);
    }
}
