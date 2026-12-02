use std::io::{self, Read};

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use ed25519_dalek::{Signature, Verifier, VerifyingKey};
use sha2::{Digest, Sha256 as Sha256Hasher};

pub struct Sha256 {
    inner: Sha256Hasher,
}

impl Sha256 {
    pub fn new() -> io::Result<Self> {
        Ok(Self {
            inner: Sha256Hasher::new(),
        })
    }

    pub fn update(&mut self, data: &[u8]) -> io::Result<()> {
        self.inner.update(data);
        Ok(())
    }

    pub fn finalize(self) -> io::Result<[u8; 32]> {
        Ok(self.inner.finalize().into())
    }
}

pub struct Sha256Reader<R> {
    inner: R,
    hasher: Sha256,
    bytes: u64,
}

impl<R: Read> Sha256Reader<R> {
    pub fn new(inner: R) -> io::Result<Self> {
        Ok(Self {
            inner,
            hasher: Sha256::new()?,
            bytes: 0,
        })
    }

    pub fn finish(self) -> io::Result<([u8; 32], u64)> {
        let digest = self.hasher.finalize()?;
        Ok((digest, self.bytes))
    }
}

impl<R: Read> Read for Sha256Reader<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.inner.read(buf)?;
        if n > 0 {
            self.hasher.update(&buf[..n])?;
            self.bytes += n as u64;
        }
        Ok(n)
    }
}

pub fn verify_ed25519(pubkey: &[u8; 32], sig: &[u8; 64], msg: &[u8]) -> bool {
    let Ok(vk) = VerifyingKey::from_bytes(pubkey) else {
        return false;
    };
    let sig = Signature::from_bytes(sig);
    vk.verify(msg, &sig).is_ok()
}

pub fn decode_base64(s: &str) -> Result<Vec<u8>, String> {
    BASE64.decode(s).map_err(|e| e.to_string())
}

pub fn encode_base64(data: &[u8]) -> String {
    BASE64.encode(data)
}

const NIX32_ALPHABET: &[u8; 32] = b"0123456789abcdfghijklmnpqrsvwxyz";

pub fn encode_nix_base32(bytes: &[u8]) -> String {
    let len = (bytes.len() * 8 + 4) / 5;
    let mut out = String::with_capacity(len);
    for n in (0..len).rev() {
        let b = n * 5;
        let i = b / 8;
        let j = b % 8;
        let mut c = bytes[i] >> j;
        if j > 0 && i + 1 < bytes.len() {
            c |= bytes[i + 1] << (8 - j);
        }
        out.push(NIX32_ALPHABET[(c & 0x1f) as usize] as char);
    }
    out
}

pub fn decode_nix_base32(s: &str) -> Result<Vec<u8>, String> {
    let src = s.as_bytes();
    let out_len = (src.len() * 5) / 8;
    let mut out = vec![0u8; out_len];
    for (n, &ch) in src.iter().rev().enumerate() {
        let digit = NIX32_ALPHABET
            .iter()
            .position(|&c| c == ch)
            .ok_or_else(|| format!("invalid nix base32 char: {:?}", ch as char))?
            as u16;
        let b = n * 5;
        let i = b / 8;
        let j = b % 8;
        let v = digit << j;
        if i >= out_len {
            if v != 0 {
                return Err("non-zero trailing nix base32 bits".into());
            }
            continue;
        }
        out[i] |= (v & 0xff) as u8;
        let hi = (v >> 8) as u8;
        if hi != 0 {
            if i + 1 >= out_len {
                return Err("overflow in nix base32 decode".into());
            }
            out[i + 1] |= hi;
        }
    }
    Ok(out)
}

fn decode_hex(s: &str) -> Result<Vec<u8>, String> {
    if s.len() % 2 != 0 {
        return Err("odd hex length".into());
    }
    let mut out = Vec::with_capacity(s.len() / 2);
    for pair in s.as_bytes().chunks_exact(2) {
        let hi = hex_nibble(pair[0])?;
        let lo = hex_nibble(pair[1])?;
        out.push((hi << 4) | lo);
    }
    Ok(out)
}

fn hex_nibble(b: u8) -> Result<u8, String> {
    match b {
        b'0'..=b'9' => Ok(b - b'0'),
        b'a'..=b'f' => Ok(b - b'a' + 10),
        b'A'..=b'F' => Ok(b - b'A' + 10),
        _ => Err(format!("invalid hex byte: {b}")),
    }
}

pub fn parse_sha256(s: &str) -> Result<[u8; 32], String> {
    let raw = if let Some(b64) = s.strip_prefix("sha256-") {
        decode_base64(b64)?
    } else if let Some(rest) = s.strip_prefix("sha256:") {
        match rest.len() {
            52 => decode_nix_base32(rest)?,
            64 => decode_hex(rest)?,
            44 => decode_base64(rest)?,
            _ => return Err(format!("unexpected sha256 length: {}", rest.len())),
        }
    } else {
        return Err(format!("unsupported hash format: {s}"));
    };
    raw.try_into()
        .map_err(|v: Vec<u8>| format!("expected 32-byte sha256, got {} bytes", v.len()))
}

pub fn format_sha256_nix32(digest: &[u8; 32]) -> String {
    format!("sha256:{}", encode_nix_base32(digest))
}

#[cfg(test)]
pub fn sign_ed25519_for_test(seed: &[u8; 32], msg: &[u8]) -> ([u8; 32], [u8; 64]) {
    use ed25519_dalek::{Signer, SigningKey};
    let sk = SigningKey::from_bytes(seed);
    let pk = sk.verifying_key().to_bytes();
    let sig = sk.sign(msg).to_bytes();
    (pk, sig)
}

#[cfg(test)]
mod tests {
    use super::*;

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
        let msg = b"1;/nix/store/aaa-test;sha256:0mdqa9w1p6cmli6976v4wi0sw9r4p5prkj7lzfd1877wk11c9c73;0;";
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
}
