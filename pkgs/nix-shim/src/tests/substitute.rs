use super::*;
use crate::config::PublicKey;
use crate::crypto::{encode_base64, sha256, sign_ed25519_for_test};
use crate::decompress::{Compression, compress_xz_for_test, compress_zstd_for_test};
use crate::store::{read_meta, read_refs};
use crate::test_support::{TempRoot, make_regular_nar};
use std::io::{BufRead, BufReader, Write};
use std::net::TcpListener;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;

struct MockCache {
    url: String,
    pubkey: PublicKey,
    stop: Arc<AtomicBool>,
    handle: Option<thread::JoinHandle<()>>,
}

impl Drop for MockCache {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(h) = self.handle.take() {
            let _ = h.join();
        }
    }
}

struct MockCacheBuilder {
    seed: [u8; 32],
    key_name: String,
    pubkey: PublicKey,
    routes: HashMap<String, Vec<u8>>,
}

impl MockCacheBuilder {
    fn new(seed: [u8; 32], key_name: &str) -> Self {
        let (bytes, _) = sign_ed25519_for_test(&seed, b"");
        Self {
            seed,
            key_name: key_name.into(),
            pubkey: PublicKey {
                name: key_name.into(),
                bytes,
            },
            routes: HashMap::new(),
        }
    }

    fn add(
        &mut self,
        base: &str,
        compression: Compression,
        contents: &[u8],
        refs: &[&str],
    ) -> String {
        let sp = format!("/nix/store/{base}");
        let nar = make_regular_nar(contents);
        let (comp_name, ext, body) = match compression {
            Compression::None => ("none", "", nar.clone()),
            Compression::Xz => ("xz", ".xz", compress_xz_for_test(&nar)),
            Compression::Zstd => ("zstd", ".zst", compress_zstd_for_test(&nar)),
        };
        let rel_url = format!("nar/{base}.nar{ext}");
        let nar_hash = sha256(&nar);
        let file_hash = sha256(&body);
        let mut full_refs: Vec<String> = refs.iter().map(|r| format!("/nix/store/{r}")).collect();
        full_refs.sort();
        let fp = format!(
            "1;{sp};{};{};{}",
            format_sha256_nix32(&nar_hash),
            nar.len(),
            full_refs.join(",")
        );
        let (_, sig) = sign_ed25519_for_test(&self.seed, fp.as_bytes());
        let narinfo = format!(
            "StorePath: {sp}\n\
             URL: {rel_url}\n\
             Compression: {comp_name}\n\
             FileHash: {}\n\
             FileSize: {}\n\
             NarHash: {}\n\
             NarSize: {}\n\
             References: {}\n\
             Sig: {}:{}\n",
            format_sha256_nix32(&file_hash),
            body.len(),
            format_sha256_nix32(&nar_hash),
            nar.len(),
            refs.join(" "),
            self.key_name,
            encode_base64(&sig),
        );
        self.routes
            .insert(format!("/{}.narinfo", &base[..32]), narinfo.into_bytes());
        self.routes.insert(format!("/{rel_url}"), body);
        sp
    }

    fn override_route(&mut self, path: &str, body: Vec<u8>) {
        self.routes.insert(path.into(), body);
    }

    fn start(self) -> MockCache {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        listener.set_nonblocking(true).unwrap();
        let stop = Arc::new(AtomicBool::new(false));
        let stop_bg = stop.clone();
        let routes = self.routes;

        let handle = thread::spawn(move || {
            while !stop_bg.load(Ordering::Relaxed) {
                match listener.accept() {
                    Ok((mut stream, _)) => {
                        let _ = stream.set_nonblocking(false);
                        let mut br = BufReader::new(stream.try_clone().unwrap());
                        let mut req_line = String::new();
                        if br.read_line(&mut req_line).unwrap_or(0) == 0 {
                            continue;
                        }
                        loop {
                            let mut hdr = String::new();
                            if br.read_line(&mut hdr).unwrap_or(0) == 0 || hdr == "\r\n" {
                                break;
                            }
                        }
                        let path = req_line.split_whitespace().nth(1).unwrap_or("");
                        if let Some(body) = routes.get(path) {
                            let head = format!(
                                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                                body.len()
                            );
                            let _ = stream.write_all(head.as_bytes());
                            let _ = stream.write_all(body);
                        } else {
                            let _ = stream.write_all(
                                b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                            );
                        }
                    }
                    Err(e) if e.kind() == ErrorKind::WouldBlock => {
                        thread::sleep(std::time::Duration::from_millis(5));
                    }
                    Err(_) => break,
                }
            }
        });

        MockCache {
            url: format!("http://{addr}"),
            pubkey: self.pubkey,
            stop,
            handle: Some(handle),
        }
    }
}

#[test]
fn substitutes_closure_verifies_sigs_and_prunes_missing_deps() {
    let tmp = TempRoot::new("sub");
    let paths = &tmp.paths;

    let leaf_base = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-leaf";
    let app_base = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-app";
    let dangling_base = "cccccccccccccccccccccccccccccccc-dangling";
    let bad_base = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee-badhash";
    let cyc_a_base = "11111111111111111111111111111111-cyca";
    let cyc_b_base = "22222222222222222222222222222222-cycb";

    let mut builder = MockCacheBuilder::new([9u8; 32], "mock-1");
    let leaf_sp = builder.add(leaf_base, Compression::Xz, b"leaf-content\n", &[]);
    let app_sp = builder.add(app_base, Compression::Zstd, b"app-content\n", &[leaf_base]);
    // Reference missing from both cache and disk -> must be pruned.
    let dangling_sp = builder.add(
        dangling_base,
        Compression::None,
        b"nope",
        &["dddddddddddddddddddddddddddddddd-missing"],
    );
    // Tampered NAR body -> hash verification must reject it and leave no residue.
    let bad_sp = builder.add(bad_base, Compression::None, b"good", &[]);
    builder.override_route(&format!("/nar/{bad_base}.nar"), make_regular_nar(b"evil"));
    // Mutual reference cycle (e.g. multi-output derivations).
    let cyc_a_sp = builder.add(cyc_a_base, Compression::None, b"cyc-a", &[cyc_b_base]);
    let cyc_b_sp = builder.add(cyc_b_base, Compression::None, b"cyc-b", &[cyc_a_base]);

    let cache = builder.start();
    let cfg = CacheConfig {
        substituters: vec![cache.url.clone()],
        trusted_public_keys: vec![cache.pubkey.clone()],
        netrc_file: None,
        max_jobs: 4,
    };

    substitute_paths_with_config(
        paths,
        &[
            app_sp,
            leaf_sp.clone(),
            dangling_sp,
            bad_sp,
            cyc_a_sp,
            cyc_b_sp,
        ],
        &cfg,
    );

    assert_eq!(
        fs::read_to_string(paths.store.join(leaf_base)).unwrap(),
        "leaf-content\n"
    );
    assert_eq!(
        fs::read_to_string(paths.store.join(app_base)).unwrap(),
        "app-content\n"
    );
    assert_eq!(
        fs::read_to_string(paths.store.join(cyc_a_base)).unwrap(),
        "cyc-a"
    );
    assert_eq!(
        fs::read_to_string(paths.store.join(cyc_b_base)).unwrap(),
        "cyc-b"
    );
    assert_eq!(read_refs(paths, app_base).unwrap(), vec![leaf_sp]);
    assert!(!read_meta(paths, app_base).unwrap().sigs.is_empty());

    assert!(!paths.store.join(dangling_base).exists());
    assert!(!paths.store.join(bad_base).exists());
}

#[test]
fn serve_query_valid_paths_triggers_substitution() {
    use crate::serve::{
        CMD_QUERY_VALID_PATHS, SERVE_MAGIC_1, SERVE_MAGIC_2, SERVE_VERSION, serve_io,
    };
    use crate::wire::{read_strings, read_u64_req, write_strings, write_u64};
    use std::io::Cursor;

    let tmp = TempRoot::new("serve-sub");
    let paths = &tmp.paths;

    let base = "ffffffffffffffffffffffffffffffff-fromcache";
    let mut builder = MockCacheBuilder::new([3u8; 32], "serve-cache-1");
    let sp = builder.add(base, Compression::Xz, b"cached!\n", &[]);
    let cache = builder.start();

    let etc_nix = tmp.join("etc/nix");
    fs::create_dir_all(&etc_nix).unwrap();
    fs::write(
        etc_nix.join("nix.conf"),
        format!(
            "substituters = {}\ntrusted-public-keys = serve-cache-1:{}\n",
            cache.url,
            encode_base64(&cache.pubkey.bytes)
        ),
    )
    .unwrap();

    let mut req = Vec::new();
    write_u64(&mut req, SERVE_MAGIC_1).unwrap();
    write_u64(&mut req, 0x0208).unwrap();
    // CMD_QUERY_VALID_PATHS with lock=0, substitute=1
    write_u64(&mut req, CMD_QUERY_VALID_PATHS).unwrap();
    write_u64(&mut req, 0).unwrap();
    write_u64(&mut req, 1).unwrap();
    write_strings(&mut req, std::slice::from_ref(&sp)).unwrap();

    let mut resp = Vec::new();
    serve_io(paths, true, &mut Cursor::new(req), &mut resp).unwrap();

    let mut cur = Cursor::new(resp);
    assert_eq!(read_u64_req(&mut cur).unwrap(), SERVE_MAGIC_2);
    assert_eq!(read_u64_req(&mut cur).unwrap(), SERVE_VERSION);
    assert_eq!(read_strings(&mut cur).unwrap(), vec![sp]);
    assert_eq!(
        fs::read_to_string(paths.store.join(base)).unwrap(),
        "cached!\n"
    );
}
