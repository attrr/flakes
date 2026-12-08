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
