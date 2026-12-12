use super::*;

#[test]
fn parses_host_and_netrc() {
    assert_eq!(
        extract_host("https://cache.nixos.org:443/abc.narinfo").as_deref(),
        Some("cache.nixos.org")
    );
    assert_eq!(
        extract_host("http://[::1]:8080/test").as_deref(),
        Some("::1")
    );
    assert_eq!(
        extract_host("HTTPS://user:pass@cache.example.org?x=1").as_deref(),
        Some("cache.example.org")
    );
    assert_eq!(extract_host("file:///nix/store/foo"), None);

    let tmp = std::env::temp_dir().join(format!("nix-shim-netrc-{}", std::process::id()));
    fs::write(
        &tmp,
        "machine cache.example.org login alice password secret\n",
    )
    .unwrap();
    let m = parse_netrc(&tmp);
    let _ = fs::remove_file(&tmp);
    assert_eq!(
        m.get("cache.example.org").map(String::as_str),
        Some("Basic YWxpY2U6c2VjcmV0")
    );
}
