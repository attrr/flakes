use super::*;
use crate::profile::run_nix_env;
use crate::store::write_refs;
use crate::test_support::TempRoot;

fn set_system_profile(paths: &Paths, target: &str) {
    run_nix_env(
        paths,
        &[
            "-p".into(),
            "/nix/var/nix/profiles/system".into(),
            "--set".into(),
            target.into(),
        ],
    )
    .unwrap();
}

#[test]
fn gc_keeps_reachable_and_prunes_dead_and_trash() {
    let tmp = TempRoot::new("gc");
    let paths = &tmp.paths;

    for name in ["aaa-top", "bbb-dep", "ccc-dead"] {
        fs::write(paths.store.join(name), name).unwrap();
    }
    fs::write(paths.store.join(".nix-shim-trash-999-1"), "leftover").unwrap();
    write_refs(paths, "aaa-top", &["/nix/store/bbb-dep".to_string()]).unwrap();
    write_refs(paths, "bbb-dep", &[]).unwrap();
    write_refs(paths, "ccc-dead", &[]).unwrap();
    write_refs(paths, "ddd-orphan-ref", &[]).unwrap();

    set_system_profile(paths, "/nix/store/aaa-top");

    run_gc(paths, Duration::ZERO).unwrap();
    assert!(paths.store.join("aaa-top").exists());
    assert!(paths.store.join("bbb-dep").exists());
    assert!(!paths.store.join("ccc-dead").exists());
    assert!(!paths.store.join(".nix-shim-trash-999-1").exists());
    assert!(!paths.refs.join("ddd-orphan-ref").exists());
}

#[test]
fn gc_respects_min_age_grace_window() {
    let tmp = TempRoot::new("gc-age");
    let paths = &tmp.paths;

    fs::write(paths.store.join("aaa-top"), "top").unwrap();
    fs::write(paths.store.join("bbb-fresh"), "fresh").unwrap();
    write_refs(paths, "aaa-top", &[]).unwrap();
    write_refs(paths, "bbb-fresh", &[]).unwrap();

    set_system_profile(paths, "/nix/store/aaa-top");

    run_gc(paths, Duration::from_secs(600)).unwrap();
    assert!(paths.store.join("bbb-fresh").exists());

    run_gc(paths, Duration::ZERO).unwrap();
    assert!(!paths.store.join("bbb-fresh").exists());
}

#[test]
fn gc_refuses_when_refs_missing() {
    let tmp = TempRoot::new("gc-norefs");
    let paths = &tmp.paths;
    fs::write(paths.store.join("aaa-top"), "top").unwrap();

    set_system_profile(paths, "/nix/store/aaa-top");

    let err = run_gc(paths, Duration::ZERO).unwrap_err();
    assert_eq!(err.kind(), ErrorKind::NotFound);
    assert!(paths.store.join("aaa-top").exists());
}
