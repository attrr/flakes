use std::collections::HashMap;
use std::fs;
use std::io::{self, ErrorKind, Read};
use std::path::{Path, PathBuf};
use std::time::Duration;

use crate::crypto::encode_base64;

#[derive(Clone)]
pub struct HttpClient {
    agent: ureq::Agent,
    netrc: HashMap<String, String>,
}

impl HttpClient {
    pub fn new(netrc_file: Option<&PathBuf>) -> io::Result<Self> {
        let tls_config = ureq::tls::TlsConfig::builder()
            .provider(ureq::tls::TlsProvider::NativeTls)
            .root_certs(ureq::tls::RootCerts::PlatformVerifier)
            .build();
        let config = ureq::Agent::config_builder()
            .user_agent("nix-shim/0.1.0")
            .tls_config(tls_config)
            .timeout_connect(Some(Duration::from_secs(15)))
            .timeout_recv_response(Some(Duration::from_secs(30)))
            .timeout_recv_body(Some(Duration::from_secs(300)))
            .max_redirects(10)
            .http_status_as_error(false)
            .build();
        let netrc = netrc_file
            .map(|p| parse_netrc(p))
            .unwrap_or_default();
        Ok(Self {
            agent: config.into(),
            netrc,
        })
    }

    fn auth_header(&self, url: &str) -> Option<&str> {
        if self.netrc.is_empty() {
            return None;
        }
        let host = extract_host(url)?;
        self.netrc
            .get(host.as_str())
            .or_else(|| self.netrc.get("*"))
            .map(String::as_str)
    }

    fn request(&self, url: &str) -> ureq::RequestBuilder<ureq::typestate::WithoutBody> {
        let req = self.agent.get(url);
        if let Some(auth) = self.auth_header(url) {
            req.header("Authorization", auth)
        } else {
            req
        }
    }

    pub fn get_bytes(&self, url: &str, max_bytes: usize) -> io::Result<(u16, Vec<u8>)> {
        let mut resp = self
            .request(url)
            .call()
            .map_err(|e| io::Error::other(format!("HTTP GET {url}: {e}")))?;
        let status = resp.status().as_u16();
        let mut body = Vec::new();
        let mut limited = resp.body_mut().as_reader().take((max_bytes as u64) + 1);
        limited.read_to_end(&mut body)?;
        if body.len() > max_bytes {
            return Err(io::Error::new(
                ErrorKind::InvalidData,
                format!("HTTP response exceeded {max_bytes} bytes: {url}"),
            ));
        }
        Ok((status, body))
    }

    pub fn get_stream<T, F>(&self, url: &str, consumer: F) -> io::Result<T>
    where
        F: FnOnce(&mut dyn Read) -> io::Result<T>,
    {
        let mut resp = self
            .request(url)
            .call()
            .map_err(|e| io::Error::other(format!("HTTP GET {url}: {e}")))?;
        let status = resp.status().as_u16();
        if status != 200 {
            return Err(io::Error::other(format!(
                "HTTP GET {url}: status {status}"
            )));
        }
        let mut reader = resp.body_mut().as_reader();
        consumer(&mut reader)
    }
}

fn extract_host(url: &str) -> Option<String> {
    let uri: ureq::http::Uri = url.parse().ok()?;
    let scheme = uri.scheme_str()?;
    if !scheme.eq_ignore_ascii_case("http") && !scheme.eq_ignore_ascii_case("https") {
        return None;
    }
    let host = uri.host()?;
    let bare = host
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .unwrap_or(host);
    Some(bare.to_string())
}

fn parse_netrc(path: &Path) -> HashMap<String, String> {
    let Ok(text) = fs::read_to_string(path) else {
        return HashMap::new();
    };
    let mut map = HashMap::new();
    let mut cur_machine: Option<String> = None;
    let mut cur_login: Option<String> = None;
    let mut cur_password: Option<String> = None;

    let flush = |map: &mut HashMap<String, String>,
                 machine: &mut Option<String>,
                 login: &mut Option<String>,
                 password: &mut Option<String>| {
        if let (Some(m), Some(u), Some(p)) = (machine.take(), login.take(), password.take()) {
            let token = encode_base64(format!("{u}:{p}").as_bytes());
            map.insert(m, format!("Basic {token}"));
        }
    };

    let mut tokens = text
        .lines()
        .map(|l| l.split('#').next().unwrap_or(""))
        .flat_map(str::split_whitespace);
    while let Some(tok) = tokens.next() {
        match tok {
            "machine" => {
                flush(&mut map, &mut cur_machine, &mut cur_login, &mut cur_password);
                cur_machine = tokens.next().map(str::to_string);
            }
            "default" => {
                flush(&mut map, &mut cur_machine, &mut cur_login, &mut cur_password);
                cur_machine = Some("*".into());
            }
            "login" => cur_login = tokens.next().map(str::to_string),
            "password" => cur_password = tokens.next().map(str::to_string),
            _ => {}
        }
    }
    flush(&mut map, &mut cur_machine, &mut cur_login, &mut cur_password);
    map
}

#[cfg(test)]
mod tests {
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
        fs::write(&tmp, "machine cache.example.org login alice password secret\n").unwrap();
        let m = parse_netrc(&tmp);
        let _ = fs::remove_file(&tmp);
        assert_eq!(
            m.get("cache.example.org").map(String::as_str),
            Some("Basic YWxpY2U6c2VjcmV0")
        );
    }
}
