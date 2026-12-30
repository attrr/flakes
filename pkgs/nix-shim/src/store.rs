use std::fmt::Write as _;
use std::fs::{self, File, OpenOptions};
use std::io::{self, ErrorKind};
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process;

use crate::paths::Paths;

/// Advisory flock on `/nix/var/nix/gc.lock` serializing GC against store writes and profile edits.
pub struct StoreLock {
    _file: File,
}

impl StoreLock {
    fn open(paths: &Paths) -> io::Result<File> {
        if let Some(parent) = paths.gc_lock.parent() {
            fs::create_dir_all(parent)?;
        }
        OpenOptions::new()
            .create(true)
            .read(true)
            .write(true)
            .truncate(false)
            .open(&paths.gc_lock)
    }

    pub fn shared(paths: &Paths) -> io::Result<Self> {
        let f = Self::open(paths)?;
        f.lock_shared()?;
        Ok(Self { _file: f })
    }

    pub fn exclusive(paths: &Paths) -> io::Result<Self> {
        let f = Self::open(paths)?;
        f.lock()?;
        Ok(Self { _file: f })
    }
}

#[derive(Default)]
pub struct PathMeta {
    pub deriver: String,
    pub nar_size: u64,
    pub nar_hash: String,
    pub ca: String,
    pub sigs: Vec<String>,
}

pub fn write_atomic(path: &Path, content: &[u8]) -> io::Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let fname = path.file_name().and_then(|s| s.to_str()).unwrap_or("file");
    let tmp = path.with_file_name(format!(".{fname}.tmp.{}", process::id()));
    fs::write(&tmp, content)?;
    fs::rename(&tmp, path)
}

pub fn write_refs(paths: &Paths, base: &str, refs: &[String]) -> io::Result<()> {
    let mut buf = String::new();
    for r in refs {
        buf.push_str(r);
        buf.push('\n');
    }
    write_atomic(&paths.refs.join(base), buf.as_bytes())
}

pub fn read_refs(paths: &Paths, base: &str) -> io::Result<Vec<String>> {
    let text = fs::read_to_string(paths.refs.join(base))?;
    Ok(text
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .map(str::to_string)
        .collect())
}

pub fn write_meta(paths: &Paths, base: &str, meta: &PathMeta) -> io::Result<()> {
    let mut buf = String::new();
    let _ = writeln!(buf, "deriver={}", meta.deriver);
    let _ = writeln!(buf, "nar_size={}", meta.nar_size);
    let _ = writeln!(buf, "nar_hash={}", meta.nar_hash);
    let _ = writeln!(buf, "ca={}", meta.ca);
    for s in &meta.sigs {
        let _ = writeln!(buf, "sig={s}");
    }
    write_atomic(&paths.meta.join(base), buf.as_bytes())
}

pub fn read_meta(paths: &Paths, base: &str) -> io::Result<PathMeta> {
    let text = fs::read_to_string(paths.meta.join(base))?;
    let mut meta = PathMeta::default();
    for line in text.lines() {
        let Some((k, v)) = line.split_once('=') else {
            continue;
        };
        match k {
            "deriver" => meta.deriver = v.to_string(),
            "nar_size" => meta.nar_size = v.parse().unwrap_or(0),
            "nar_hash" => meta.nar_hash = v.to_string(),
            "ca" => meta.ca = v.to_string(),
            "sig" => meta.sigs.push(v.to_string()),
            _ => {}
        }
    }
    Ok(meta)
}

/// Writes refs and metadata before atomically renaming `tmp` into `/nix/store/<base>`,
/// ensuring a crash never exposes a store path without GC metadata, and cleans up `tmp`
/// on failure or concurrent install.
pub fn commit_store_path(
    paths: &Paths,
    base: &str,
    tmp: &Path,
    refs: &[String],
    meta: &PathMeta,
) -> io::Result<()> {
    if let Err(e) = write_refs(paths, base, refs).and_then(|()| write_meta(paths, base, meta)) {
        let _ = remove_tree_readonly(tmp);
        return Err(e);
    }

    let dest = paths.store.join(base);
    if fs::symlink_metadata(&dest).is_ok() {
        let _ = remove_tree_readonly(tmp);
    } else if let Err(e) = fs::rename(tmp, &dest) {
        let _ = remove_tree_readonly(tmp);
        if fs::symlink_metadata(&dest).is_err() {
            return Err(e);
        }
    }
    Ok(())
}

pub fn remove_tree_readonly(path: &Path) -> io::Result<()> {
    let md = match fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(e),
    };
    if md.file_type().is_dir() {
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o700));
        for entry in fs::read_dir(path)? {
            let entry = entry?;
            remove_tree_readonly(&entry.path())?;
        }
        fs::remove_dir(path)
    } else {
        fs::remove_file(path)
    }
}

pub fn dir_size(path: &Path) -> u64 {
    let Ok(md) = fs::symlink_metadata(path) else {
        return 0;
    };
    if md.file_type().is_dir() {
        let mut total = md.len();
        if let Ok(entries) = fs::read_dir(path) {
            for e in entries.flatten() {
                total += dir_size(&e.path());
            }
        }
        total
    } else {
        md.len()
    }
}

/// Imports `${closure}/registration` metadata so GC can trace bootstrapped store paths.
pub fn register_closure(paths: &Paths, reg_path: &Path) -> io::Result<()> {
    let text = fs::read_to_string(reg_path)?;
    let mut lines = text.lines();
    let mut count = 0usize;
    while let Some(sp) = lines.next() {
        let sp = sp.trim();
        if sp.is_empty() {
            continue;
        }
        let nar_hash = lines.next().unwrap_or("").trim().to_string();
        let nar_size: u64 = lines.next().unwrap_or("0").trim().parse().unwrap_or(0);
        let deriver = lines.next().unwrap_or("").trim().to_string();
        let num_refs: usize = lines.next().unwrap_or("0").trim().parse().unwrap_or(0);
        let mut refs = Vec::with_capacity(num_refs);
        for _ in 0..num_refs {
            if let Some(r) = lines.next() {
                refs.push(r.trim().to_string());
            }
        }
        let base = paths.store_basename(sp)?;
        write_refs(paths, base, &refs)?;
        write_meta(
            paths,
            base,
            &PathMeta {
                deriver,
                nar_size,
                nar_hash,
                ca: String::new(),
                sigs: Vec::new(),
            },
        )?;
        count += 1;
    }
    eprintln!("nix-shim: registered {count} store path(s)");
    Ok(())
}
