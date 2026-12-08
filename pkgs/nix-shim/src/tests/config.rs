use super::*;

#[test]
fn defaults_and_extras_parse() {
    let paths = Paths::from_root(PathBuf::from("/tmp"));
    let def = CacheConfig::parse("", &paths);
    assert_eq!(def.substituters, vec!["https://cache.nixos.org"]);
    assert_eq!(def.trusted_public_keys.len(), 1);
    assert_eq!(def.trusted_public_keys[0].name, "cache.nixos.org-1");

    let custom = CacheConfig::parse(
        "
        # comment
        extra-substituters = https://mirror.example.org/ file:///ignored
        extra-trusted-public-keys = cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=
        max-substitution-jobs = 4
        ",
        &paths,
    );
    assert_eq!(
        custom.substituters,
        vec!["https://cache.nixos.org", "https://mirror.example.org"]
    );
    assert_eq!(custom.max_jobs, 4);

    let override_all = CacheConfig::parse(
        "substituters = http://127.0.0.1:8080/\ntrusted-public-keys =\n",
        &paths,
    );
    assert_eq!(override_all.substituters, vec!["http://127.0.0.1:8080"]);
    assert!(override_all.trusted_public_keys.is_empty());
}
