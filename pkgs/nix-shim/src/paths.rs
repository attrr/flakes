use std::env;
use std::ffi::OsStr;
use std::fs;
use std::io::{self, ErrorKind};
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};

pub const NIX_STORE_PREFIX: &str = "/nix/store/";

pub struct Paths {
    pub root: PathBuf,
    pub store: PathBuf,
    pub refs: PathBuf,
    pub meta: PathBuf,
    pub profiles: PathBuf,
    pub gcroots: PathBuf,
    pub gc_lock: PathBuf,
}

impl Paths {
    pub fn from_root(root: PathBuf) -> Self {
        Self {
            store: root.join("nix/store"),
            refs: root.join("nix/var/nix/refs"),
            meta: root.join("nix/var/nix/meta"),
            profiles: root.join("nix/var/nix/profiles"),
            gcroots: root.join("nix/var/nix/gcroots"),
            gc_lock: root.join("nix/var/nix/gc.lock"),
            root,
        }
    }

    pub fn from_env() -> Self {
        let root = env::var_os("NIX_SHIM_ROOT")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("/"));
        Self::from_root(root)
    }

    pub fn resolve_abs(&self, abs: &str) -> PathBuf {
        let p = Path::new(abs);
        if self.root != Path::new("/") && p.starts_with(&self.root) {
            return p.to_path_buf();
        }
        let rel = abs.strip_prefix('/').unwrap_or(abs);
        self.root.join(rel)
    }

    pub fn store_basename<'a>(&self, store_path: &'a str) -> io::Result<&'a str> {
        let base = store_path.strip_prefix(NIX_STORE_PREFIX).ok_or_else(|| {
            io::Error::new(
                ErrorKind::InvalidInput,
                format!("invalid store path: {store_path}"),
            )
        })?;
        validate_single_component(base.as_bytes())?;
        Ok(base)
    }

    pub fn store_entry(&self, store_path: &str) -> io::Result<PathBuf> {
        Ok(self.store.join(self.store_basename(store_path)?))
    }

    pub fn resolve_to_store_basename(&self, start: &Path) -> Option<String> {
        let mut cur = normalize_lexical(start);
        for _ in 0..32 {
            if let Ok(rel) = cur.strip_prefix(&self.store) {
                if let Some(first) = rel.components().next() {
                    if let Some(s) = first.as_os_str().to_str() {
                        return Some(s.to_string());
                    }
                }
            }
            let target = match fs::read_link(&cur) {
                Ok(t) => t,
                Err(_) => break,
            };
            if target.is_absolute() {
                cur = normalize_lexical(&self.resolve_abs(target.to_str()?));
            } else {
                cur = normalize_lexical(&cur.parent()?.join(target));
            }
        }
        None
    }
}

fn normalize_lexical(path: &Path) -> PathBuf {
    use std::path::Component;
    let mut out = PathBuf::new();
    for comp in path.components() {
        match comp {
            Component::CurDir => {}
            Component::ParentDir => {
                if matches!(out.components().next_back(), Some(Component::Normal(_))) {
                    out.pop();
                }
            }
            other => out.push(other.as_os_str()),
        }
    }
    out
}

pub fn validate_single_component(name: &[u8]) -> io::Result<()> {
    if name.is_empty() || name == b"." || name == b".." || name.contains(&b'/') || name.contains(&0)
    {
        return Err(io::Error::new(
            ErrorKind::InvalidInput,
            format!("invalid path component: {:?}", OsStr::from_bytes(name)),
        ));
    }
    Ok(())
}
