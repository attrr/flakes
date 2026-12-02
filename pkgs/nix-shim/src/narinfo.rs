use crate::config::PublicKey;
use crate::crypto::{decode_base64, format_sha256_nix32, parse_sha256, verify_ed25519};
use crate::decompress::Compression;
use crate::paths::{NIX_STORE_PREFIX, validate_single_component};

#[derive(Debug)]
pub struct NarInfo {
    pub store_path: String,
    pub url: String,
    pub compression: Compression,
    pub file_hash: Option<[u8; 32]>,
    pub file_size: Option<u64>,
    pub nar_hash: [u8; 32],
    pub nar_size: u64,
    pub references: Vec<String>,
    pub deriver: String,
    pub sigs: Vec<String>,
    pub ca: String,
}

impl NarInfo {
    pub fn parse(text: &str, expected_store_path: &str) -> Result<Self, String> {
        let mut store_path = None;
        let mut url = None;
        // Upstream Nix defaults missing Compression to bzip2.
        let mut compression_str: Option<&str> = None;
        let mut file_hash = None;
        let mut file_size = None;
        let mut nar_hash = None;
        let mut nar_size = None;
        let mut references = Vec::new();
        let mut deriver = String::new();
        let mut sigs = Vec::new();
        let mut ca = String::new();

        for line in text.lines() {
            let line = line.trim();
            if line.is_empty() {
                continue;
            }
            let Some((k, v)) = line.split_once(':') else {
                return Err(format!("malformed narinfo line: {line}"));
            };
            let k = k.trim();
            let v = v.trim();
            match k {
                "StorePath" => store_path = Some(v.to_string()),
                "URL" => url = Some(v.to_string()),
                "Compression" => compression_str = Some(v),
                "FileHash" => {
                    if !v.is_empty() {
                        file_hash = Some(parse_sha256(v)?);
                    }
                }
                "FileSize" => {
                    if !v.is_empty() {
                        file_size = Some(
                            v.parse::<u64>()
                                .map_err(|_| format!("invalid FileSize: {v}"))?,
                        );
                    }
                }
                "NarHash" => nar_hash = Some(parse_sha256(v)?),
                "NarSize" => {
                    nar_size = Some(
                        v.parse::<u64>()
                            .map_err(|_| format!("invalid NarSize: {v}"))?,
                    );
                }
                "References" => {
                    for r in v.split_whitespace() {
                        validate_single_component(r.as_bytes())
                            .map_err(|e| format!("invalid reference {r}: {e}"))?;
                        references.push(format!("{NIX_STORE_PREFIX}{r}"));
                    }
                }
                "Deriver" => {
                    if !v.is_empty() && v != "unknown-deriver" {
                        validate_single_component(v.as_bytes())
                            .map_err(|e| format!("invalid deriver {v}: {e}"))?;
                        deriver = format!("{NIX_STORE_PREFIX}{v}");
                    }
                }
                "Sig" => {
                    if !v.is_empty() {
                        sigs.push(v.to_string());
                    }
                }
                "CA" => ca = v.to_string(),
                _ => {}
            }
        }

        let store_path = store_path.ok_or_else(|| "missing StorePath".to_string())?;
        if store_path != expected_store_path {
            return Err(format!(
                "StorePath mismatch: expected {expected_store_path}, got {store_path}"
            ));
        }

        let url = sanitize_relative_url(&url.ok_or_else(|| "missing URL".to_string())?)?;
        let compression = match compression_str {
            Some(c) => Compression::parse(c)
                .ok_or_else(|| format!("unsupported compression: {c}"))?,
            None => return Err("unsupported default compression: bzip2".into()),
        };
        let nar_hash = nar_hash.ok_or_else(|| "missing NarHash".to_string())?;
        let nar_size = nar_size.ok_or_else(|| "missing NarSize".to_string())?;

        Ok(Self {
            store_path,
            url,
            compression,
            file_hash,
            file_size,
            nar_hash,
            nar_size,
            references,
            deriver,
            sigs,
            ca,
        })
    }

    pub fn fingerprint(&self) -> String {
        let mut sorted_refs = self.references.clone();
        sorted_refs.sort();
        sorted_refs.dedup();
        format!(
            "1;{};{};{};{}",
            self.store_path,
            format_sha256_nix32(&self.nar_hash),
            self.nar_size,
            sorted_refs.join(",")
        )
    }

    pub fn verify_sig(&self, trusted_keys: &[PublicKey]) -> bool {
        let fp = self.fingerprint();
        for sig_str in &self.sigs {
            let Some((key_name, sig_b64)) = sig_str.split_once(':') else {
                continue;
            };
            let Ok(raw_sig) = decode_base64(sig_b64) else {
                continue;
            };
            let Ok(sig_bytes) = <[u8; 64]>::try_from(raw_sig) else {
                continue;
            };
            for key in trusted_keys {
                if key.name == key_name && verify_ed25519(&key.bytes, &sig_bytes, fp.as_bytes()) {
                    return true;
                }
            }
        }
        false
    }
}

fn sanitize_relative_url(raw: &str) -> Result<String, String> {
    let rel = raw.strip_prefix('/').unwrap_or(raw);
    if rel.is_empty()
        || rel.contains("://")
        || rel.starts_with('/')
        || rel.bytes().any(|b| b <= 0x20 || b == 0x7f)
    {
        return Err(format!("invalid narinfo URL: {raw}"));
    }
    for seg in rel.split('/') {
        if seg == ".." || seg == "." || seg.is_empty() {
            return Err(format!("unsafe narinfo URL segment in: {raw}"));
        }
    }
    Ok(rel.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::crypto::{Sha256, encode_base64, sign_ed25519_for_test};

    #[test]
    fn parse_and_verify_narinfo_signature() {
        let sp = "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-hello";
        let nar = b"dummy";
        let mut h = Sha256::new().unwrap();
        h.update(nar).unwrap();
        let digest = h.finalize().unwrap();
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
        assert!(info.verify_sig(&[key.clone()]));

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
}
