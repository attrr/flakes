use super::*;
use crate::store::remove_tree_readonly;

fn s(args: &[&str]) -> Vec<String> {
    args.iter().map(|a| a.to_string()).collect()
}

#[test]
fn format_utc_known_timestamps() {
    assert_eq!(format_utc(0), "1970-01-01 00:00:00");
    assert_eq!(format_utc(1_700_000_000), "2023-11-14 22:13:20");
}

#[test]
fn set_rollback_and_delete_generations() {
    let root = std::env::temp_dir().join(format!("nix-shim-prof-test-{}", process::id()));
    let _ = remove_tree_readonly(&root);
    let paths = Paths::from_root(root.clone());

    run_nix_env(
        &paths,
        &s(&[
            "-p",
            "/nix/var/nix/profiles/system",
            "--set",
            "/nix/store/aaa-g1",
        ]),
    )
    .unwrap();
    run_nix_env(
        &paths,
        &s(&[
            "-p",
            "/nix/var/nix/profiles/system",
            "--set",
            "/nix/store/bbb-g2",
        ]),
    )
    .unwrap();
    run_nix_env(
        &paths,
        &s(&[
            "-p",
            "/nix/var/nix/profiles/system",
            "--set",
            "/nix/store/ccc-g3",
        ]),
    )
    .unwrap();

    assert_eq!(current_generation(&paths.profiles, "system"), Some(3));
    run_nix_env(
        &paths,
        &s(&["-p", "/nix/var/nix/profiles/system", "--rollback"]),
    )
    .unwrap();
    assert_eq!(current_generation(&paths.profiles, "system"), Some(2));

    run_nix_env(
        &paths,
        &s(&[
            "-p",
            "/nix/var/nix/profiles/system",
            "--delete-generations",
            "3",
        ]),
    )
    .unwrap();
    let nums: Vec<u64> = list_generations(&paths.profiles, "system")
        .unwrap()
        .into_iter()
        .map(|g| g.num)
        .collect();
    assert_eq!(nums, vec![1, 2]);

    run_nix_env(
        &paths,
        &s(&[
            "-p",
            "/nix/var/nix/profiles/system",
            "--delete-generations",
            "old",
        ]),
    )
    .unwrap();
    let nums: Vec<u64> = list_generations(&paths.profiles, "system")
        .unwrap()
        .into_iter()
        .map(|g| g.num)
        .collect();
    assert_eq!(nums, vec![2]);

    remove_tree_readonly(&root).unwrap();
}
