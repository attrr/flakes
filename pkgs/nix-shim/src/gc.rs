use std::collections::{HashSet, VecDeque};
use std::fs;
use std::io::{self, ErrorKind};
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use std::process;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use crate::paths::Paths;
use crate::store::{dir_size, read_refs, remove_tree_readonly};

const TRASH_PREFIX: &str = ".nix-shim-trash-";

fn collect_symlink_roots(paths: &Paths, dir: &Path, roots: &mut Vec<String>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let p = entry.path();
        let Ok(md) = fs::symlink_metadata(&p) else {
            continue;
        };
        if md.file_type().is_symlink() {
            if let Some(base) = paths.resolve_to_store_basename(&p) {
                roots.push(base);
            }
        } else if md.file_type().is_dir() {
            collect_symlink_roots(paths, &p, roots);
        }
    }
}

fn is_newer_than(path: &Path, min_age: Duration) -> bool {
    if min_age.is_zero() {
        return false;
    }
    let Ok(md) = fs::symlink_metadata(path) else {
        return false;
    };
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    // Check ctime (updated when the path was renamed into /nix/store) as well as mtime.
    let newest = md.ctime().max(md.mtime());
    now.saturating_sub(newest) < min_age.as_secs() as i64
}

fn sweep_orphan_meta(dir: &Path, live: &HashSet<String>, store: &Path) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let fname = entry.file_name();
        let Some(name) = fname.to_str() else { continue };
        if name.starts_with('.') {
            continue;
        }
        if !live.contains(name) && fs::symlink_metadata(store.join(name)).is_err() {
            let _ = fs::remove_file(entry.path());
        }
    }
}

/// Caller must hold `StoreLock::exclusive`.
pub fn run_gc(paths: &Paths, min_age: Duration) -> io::Result<()> {
    let mut roots = Vec::new();
    collect_symlink_roots(paths, &paths.profiles, &mut roots);
    collect_symlink_roots(paths, &paths.gcroots, &mut roots);
    for runtime_root in ["/run/current-system", "/run/booted-system"] {
        let p = paths.resolve_abs(runtime_root);
        if let Some(base) = paths.resolve_to_store_basename(&p) {
            roots.push(base);
        }
    }

    if roots.is_empty() {
        return Err(io::Error::new(
            ErrorKind::InvalidInput,
            "refusing to GC: no live roots found",
        ));
    }

    let mut live: HashSet<String> = HashSet::new();
    let mut queue: VecDeque<String> = VecDeque::new();
    for r in roots {
        if live.insert(r.clone()) {
            queue.push_back(r);
        }
    }

    while let Some(base) = queue.pop_front() {
        let refs = read_refs(paths, &base).map_err(|e| {
            io::Error::new(
                e.kind(),
                format!(
                    "refusing to GC: missing refs metadata for live path {base} ({})",
                    paths.refs.join(&base).display()
                ),
            )
        })?;
        for r in refs {
            if let Ok(dep_base) = paths.store_basename(&r) {
                if live.insert(dep_base.to_string()) {
                    queue.push_back(dep_base.to_string());
                }
            }
        }
    }

    let mut removed_count = 0u64;
    let mut freed_bytes = 0u64;
    let mut seq = 0u64;
    let pid = process::id();

    for entry in fs::read_dir(&paths.store)? {
        let entry = entry?;
        let fname = entry.file_name();
        let Some(name) = fname.to_str() else { continue };
        let p = entry.path();

        // Finish removing any trash entries left by a previously interrupted GC.
        if name.starts_with(TRASH_PREFIX) {
            freed_bytes += dir_size(&p);
            remove_tree_readonly(&p)?;
            continue;
        }
        if name == ".links" || name.starts_with(".nix-shim-tmp-") {
            continue;
        }
        if live.contains(name) || is_newer_than(&p, min_age) {
            continue;
        }

        // Atomically move the dead store path out of sight before recursive deletion so a crash
        // mid-delete never leaves a half-deleted path visible to `QueryValidPaths`.
        seq += 1;
        let trash = paths.store.join(format!("{TRASH_PREFIX}{pid}-{seq}"));
        freed_bytes += dir_size(&p);
        fs::rename(&p, &trash)?;
        let _ = fs::remove_file(paths.refs.join(name));
        let _ = fs::remove_file(paths.meta.join(name));
        remove_tree_readonly(&trash)?;
        removed_count += 1;
    }

    sweep_orphan_meta(&paths.refs, &live, &paths.store);
    sweep_orphan_meta(&paths.meta, &live, &paths.store);

    eprintln!(
        "{removed_count} store paths deleted, {:.2} MiB freed",
        freed_bytes as f64 / (1024.0 * 1024.0)
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::profile::run_nix_env;
    use crate::store::write_refs;

    #[test]
    fn gc_keeps_reachable_and_prunes_dead_and_trash() {
        let root = std::env::temp_dir().join(format!("nix-shim-gc-test-{}", process::id()));
        let _ = remove_tree_readonly(&root);
        let paths = Paths::from_root(root.clone());
        fs::create_dir_all(&paths.store).unwrap();

        for name in ["aaa-top", "bbb-dep", "ccc-dead"] {
            fs::write(paths.store.join(name), name).unwrap();
        }
        fs::write(paths.store.join(".nix-shim-trash-999-1"), "leftover").unwrap();
        write_refs(&paths, "aaa-top", &["/nix/store/bbb-dep".to_string()]).unwrap();
        write_refs(&paths, "bbb-dep", &[]).unwrap();
        write_refs(&paths, "ccc-dead", &[]).unwrap();
        write_refs(&paths, "ddd-orphan-ref", &[]).unwrap();

        run_nix_env(
            &paths,
            &[
                "-p".into(),
                "/nix/var/nix/profiles/system".into(),
                "--set".into(),
                "/nix/store/aaa-top".into(),
            ],
        )
        .unwrap();

        run_gc(&paths, Duration::ZERO).unwrap();
        assert!(paths.store.join("aaa-top").exists());
        assert!(paths.store.join("bbb-dep").exists());
        assert!(!paths.store.join("ccc-dead").exists());
        assert!(!paths.store.join(".nix-shim-trash-999-1").exists());
        assert!(!paths.refs.join("ddd-orphan-ref").exists());

        remove_tree_readonly(&root).unwrap();
    }

    #[test]
    fn gc_respects_min_age_grace_window() {
        let root = std::env::temp_dir().join(format!("nix-shim-gc-age-{}", process::id()));
        let _ = remove_tree_readonly(&root);
        let paths = Paths::from_root(root.clone());
        fs::create_dir_all(&paths.store).unwrap();

        fs::write(paths.store.join("aaa-top"), "top").unwrap();
        fs::write(paths.store.join("bbb-fresh"), "fresh").unwrap();
        write_refs(&paths, "aaa-top", &[]).unwrap();
        write_refs(&paths, "bbb-fresh", &[]).unwrap();

        run_nix_env(
            &paths,
            &[
                "-p".into(),
                "/nix/var/nix/profiles/system".into(),
                "--set".into(),
                "/nix/store/aaa-top".into(),
            ],
        )
        .unwrap();

        run_gc(&paths, Duration::from_secs(600)).unwrap();
        assert!(paths.store.join("bbb-fresh").exists());

        run_gc(&paths, Duration::ZERO).unwrap();
        assert!(!paths.store.join("bbb-fresh").exists());

        remove_tree_readonly(&root).unwrap();
    }

    #[test]
    fn gc_refuses_when_refs_missing() {
        let root = std::env::temp_dir().join(format!("nix-shim-gc-norefs-{}", process::id()));
        let _ = remove_tree_readonly(&root);
        let paths = Paths::from_root(root.clone());
        fs::create_dir_all(&paths.store).unwrap();
        fs::write(paths.store.join("aaa-top"), "top").unwrap();

        run_nix_env(
            &paths,
            &[
                "-p".into(),
                "/nix/var/nix/profiles/system".into(),
                "--set".into(),
                "/nix/store/aaa-top".into(),
            ],
        )
        .unwrap();

        let err = run_gc(&paths, Duration::ZERO).unwrap_err();
        assert_eq!(err.kind(), ErrorKind::NotFound);
        assert!(paths.store.join("aaa-top").exists());

        remove_tree_readonly(&root).unwrap();
    }
}
