use super::*;

pub fn sign_ed25519_for_test(seed: &[u8; 32], msg: &[u8]) -> ([u8; 32], [u8; 64]) {
    use ed25519_dalek::{Signer, SigningKey};
    let sk = SigningKey::from_bytes(seed);
    let pk = sk.verifying_key().to_bytes();
    let sig = sk.sign(msg).to_bytes();
    (pk, sig)
}

#[test]
fn sha256_and_nix_base32_roundtrip() {
    let h = Sha256::new().unwrap().finalize().unwrap();
    let nix32 = format_sha256_nix32(&h);
    assert_eq!(
        nix32,
        "sha256:0mdqa9w1p6cmli6976v4wi0sw9r4p5prkj7lzfd1877wk11c9c73"
    );
    assert_eq!(parse_sha256(&nix32).unwrap(), h);

    let sri = format!("sha256-{}", encode_base64(&h));
    assert_eq!(sri, "sha256-47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=");
    assert_eq!(parse_sha256(&sri).unwrap(), h);

    let hex = "sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
    assert_eq!(parse_sha256(hex).unwrap(), h);
}

#[test]
fn ed25519_sign_and_verify() {
    let seed = [0x42u8; 32];
    let msg =
        b"1;/nix/store/aaa-test;sha256:0mdqa9w1p6cmli6976v4wi0sw9r4p5prkj7lzfd1877wk11c9c73;0;";
    let (pubkey, mut sig) = sign_ed25519_for_test(&seed, msg);
    assert!(verify_ed25519(&pubkey, &sig, msg));
    assert!(!verify_ed25519(&pubkey, &sig, b"tampered"));
    sig[0] ^= 0xff;
    assert!(!verify_ed25519(&pubkey, &sig, msg));
}

#[test]
fn base64_rejects_midstream_and_noncanonical_padding() {
    assert_eq!(decode_base64("Zg==").unwrap(), b"f");
    assert_eq!(decode_base64("Zm8=").unwrap(), b"fo");
    assert!(decode_base64("Zg==Zg==").is_err());
    assert!(decode_base64("Zh==").is_err());
    assert!(decode_base64("Zm9=").is_err());
}
