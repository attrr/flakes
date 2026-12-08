use std::env;
use std::fs;
use std::path::PathBuf;

use crate::crypto::decode_base64;
use crate::paths::Paths;

const DEFAULT_SUBSTITUTER: &str = "https://cache.nixos.org";
const DEFAULT_PUBLIC_KEY: &str =
    "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=";
const DEFAULT_MAX_JOBS: usize = 8;

#[derive(Clone, Debug)]
pub struct PublicKey {
    pub name: String,
    pub bytes: [u8; 32],
}

impl PublicKey {
    pub fn parse(s: &str) -> Option<Self> {
        let (name, b64) = s.split_once(':')?;
        if name.is_empty() {
            return None;
        }
        let raw = decode_base64(b64).ok()?;
        let bytes: [u8; 32] = raw.try_into().ok()?;
        Some(Self {
            name: name.to_string(),
            bytes,
        })
    }
}

#[derive(Clone, Debug)]
pub struct CacheConfig {
    pub substituters: Vec<String>,
    pub trusted_public_keys: Vec<PublicKey>,
    pub netrc_file: Option<PathBuf>,
    pub max_jobs: usize,
}

impl CacheConfig {
    pub fn load(paths: &Paths) -> Self {
        let conf_path = if let Some(p) = env::var_os("NIX_SHIM_CONF").filter(|v| !v.is_empty()) {
            PathBuf::from(p)
        } else if let Some(dir) = env::var_os("NIX_CONF_DIR").filter(|v| !v.is_empty()) {
            PathBuf::from(dir).join("nix.conf")
        } else {
            paths.resolve_abs("/etc/nix/nix.conf")
        };

        let text = fs::read_to_string(&conf_path).unwrap_or_default();
        Self::parse(&text, paths)
    }

    pub fn parse(text: &str, paths: &Paths) -> Self {
        let mut substituters = vec![DEFAULT_SUBSTITUTER.to_string()];
        let mut key_strs = vec![DEFAULT_PUBLIC_KEY.to_string()];
        let mut netrc_file = None;
        let mut max_jobs = DEFAULT_MAX_JOBS;

        for raw_line in text.lines() {
            let line = raw_line.split('#').next().unwrap_or("").trim();
            if line.is_empty() {
                continue;
            }
            let Some((raw_k, raw_v)) = line.split_once('=') else {
                continue;
            };
            let key = raw_k.trim();
            let val = raw_v.trim();
            match key {
                "substituters" => {
                    substituters = val.split_whitespace().map(str::to_string).collect();
                }
                "extra-substituters" => {
                    substituters.extend(val.split_whitespace().map(str::to_string));
                }
                "trusted-public-keys" => {
                    key_strs = val.split_whitespace().map(str::to_string).collect();
                }
                "extra-trusted-public-keys" => {
                    key_strs.extend(val.split_whitespace().map(str::to_string));
                }
                "netrc-file" => {
                    if val.is_empty() {
                        netrc_file = None;
                    } else {
                        netrc_file = Some(paths.resolve_abs(val));
                    }
                }
                "max-substitution-jobs" => {
                    if let Ok(n) = val.parse::<usize>() {
                        max_jobs = n.clamp(1, 32);
                    }
                }
                _ => {}
            }
        }

        let mut norm_subs = Vec::new();
        for s in substituters {
            let trimmed = s.trim_end_matches('/');
            if (trimmed.starts_with("https://") || trimmed.starts_with("http://"))
                && !norm_subs.iter().any(|x| x == trimmed)
            {
                norm_subs.push(trimmed.to_string());
            }
        }

        let trusted_public_keys = key_strs
            .iter()
            .filter_map(|k| PublicKey::parse(k))
            .collect();

        Self {
            substituters: norm_subs,
            trusted_public_keys,
            netrc_file,
            max_jobs,
        }
    }
}

#[cfg(test)]
#[path = "tests/config.rs"]
mod tests;
