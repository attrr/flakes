use super::*;
use crate::test_support::TempRoot;

fn nix_env(paths: &Paths, extra: &[&str]) {
    let mut args = vec!["-p".to_string(), "/nix/var/nix/profiles/system".to_string()];
    args.extend(extra.iter().map(|a| a.to_string()));
    run_nix_env(paths, &args).unwrap();
}

fn gen_nums(paths: &Paths) -> Vec<u64> {
    list_generations(&paths.profiles, "system")
        .unwrap()
        .into_iter()
        .map(|g| g.num)
        .collect()
}

#[test]
fn format_utc_known_timestamps() {
    assert_eq!(format_utc(0), "1970-01-01 00:00:00");
    assert_eq!(format_utc(1_700_000_000), "2023-11-14 22:13:20");
}

#[test]
fn set_rollback_and_delete_generations() {
    let tmp = TempRoot::new("prof");
    let paths = &tmp.paths;

    for target in [
        "/nix/store/aaa-g1",
        "/nix/store/bbb-g2",
        "/nix/store/ccc-g3",
    ] {
        nix_env(paths, &["--set", target]);
    }
    assert_eq!(current_generation(&paths.profiles, "system"), Some(3));

    nix_env(paths, &["--rollback"]);
    assert_eq!(current_generation(&paths.profiles, "system"), Some(2));

    nix_env(paths, &["--delete-generations", "3"]);
    assert_eq!(gen_nums(paths), vec![1, 2]);

    nix_env(paths, &["--delete-generations", "old"]);
    assert_eq!(gen_nums(paths), vec![2]);
}
