use super::*;
use crate::crypto::{encode_base64, sha256, sign_ed25519_for_test};

#[test]
fn parse_and_verify_narinfo_signature() {
    let sp = "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-hello";
    let nar = b"dummy";
    let digest = sha256(nar);
    let nar_hash_nix32 = format_sha256_nix32(&digest);

    let fp = format!(
        "1;{sp};{nar_hash_nix32};{};/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-dep",
        nar.len()
    );
    let seed = [7u8; 32];
    let (pubk, sig) = sign_ed25519_for_test(&seed, fp.as_bytes());
    let key = PublicKey {
        name: "test-cache-1".into(),
        bytes: pubk,
    };

    let text = format!(
        "StorePath: {sp}\n\
         URL: nar/test.nar.zst\n\
         Compression: zstd\n\
         NarHash: sha256-{}\n\
         NarSize: {}\n\
         References: bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-dep\n\
         Sig: test-cache-1:{}\n",
        encode_base64(&digest),
        nar.len(),
        encode_base64(&sig),
    );

    let info = NarInfo::parse(&text, sp).unwrap();
    assert_eq!(info.compression, Compression::Zstd);
    assert_eq!(info.url, "nar/test.nar.zst");
    assert!(info.verify_sig(std::slice::from_ref(&key)));

    let wrong_key = PublicKey {
        name: "test-cache-1".into(),
        bytes: [0u8; 32],
    };
    assert!(!info.verify_sig(&[wrong_key]));
}

#[test]
fn rejects_unsafe_urls() {
    assert!(sanitize_relative_url("https://evil.example/a.nar").is_err());
    assert!(sanitize_relative_url("../secret").is_err());
    assert!(sanitize_relative_url("//evil.example/a.nar").is_err());
    assert_eq!(
        sanitize_relative_url("nar/abc.nar.xz").unwrap(),
        "nar/abc.nar.xz"
    );
}
