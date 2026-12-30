use std::fs;
use std::path::PathBuf;
use std::process;
use std::sync::atomic::{AtomicU64, Ordering};

use crate::paths::Paths;
use crate::store::remove_tree_readonly;
use crate::wire::write_bytes;

static NEXT_ID: AtomicU64 = AtomicU64::new(1);

pub struct TempRoot {
    pub paths: Paths,
}

impl TempRoot {
    pub fn new(tag: &str) -> Self {
        let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
        let root = std::env::temp_dir().join(format!("nix-shim-{tag}-{}-{id}", process::id()));
        let _ = remove_tree_readonly(&root);
        let paths = Paths::from_root(root);
        fs::create_dir_all(&paths.store).unwrap();
        fs::create_dir_all(&paths.refs).unwrap();
        fs::create_dir_all(&paths.meta).unwrap();
        Self { paths }
    }

    pub fn join(&self, rel: &str) -> PathBuf {
        self.paths.root.join(rel)
    }
}

impl Drop for TempRoot {
    fn drop(&mut self) {
        let _ = remove_tree_readonly(&self.paths.root);
    }
}

pub fn make_nar(tokens: &[&[u8]]) -> Vec<u8> {
    let mut nar = Vec::new();
    for tok in tokens {
        write_bytes(&mut nar, tok).unwrap();
    }
    nar
}

pub fn make_regular_nar(contents: &[u8]) -> Vec<u8> {
    make_nar(&[
        b"nix-archive-1",
        b"(",
        b"type",
        b"regular",
        b"contents",
        contents,
        b")",
    ])
}
