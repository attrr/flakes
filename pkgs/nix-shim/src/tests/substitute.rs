use super::*;
use crate::config::PublicKey;
use crate::crypto::{Sha256, encode_base64, sign_ed25519_for_test};
use crate::decompress::{compress_xz_for_test, compress_zstd_for_test};
use crate::store::{read_meta, read_refs};
use crate::wire::write_bytes;
use std::io::{BufRead, BufReader, Write};
use std::net::TcpListener;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;

fn make_regular_nar(contents: &[u8]) -> Vec<u8> {
    let mut nar = Vec::new();
    for tok in [
        &b"nix-archive-1"[..],
        b"(",
        b"type",
        b"regular",
        b"contents",
        contents,
        b")",
    ] {
        write_bytes(&mut nar, tok).unwrap();
    }
    nar
}

fn sha256_bytes(data: &[u8]) -> [u8; 32] {
    let mut h = Sha256::new().unwrap();
    h.update(data).unwrap();
    h.finalize().unwrap()
}

fn spawn_mock_cache(
    routes: HashMap<String, Vec<u8>>,
) -> (String, Arc<AtomicBool>, thread::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    listener.set_nonblocking(true).unwrap();
    let stop = Arc::new(AtomicBool::new(false));
    let stop_bg = stop.clone();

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

    (format!("http://{addr}"), stop, handle)
}

fn build_signed_narinfo(
    seed: &[u8; 32],
    key_name: &str,
    store_path: &str,
    url: &str,
    compression: &str,
    nar: &[u8],
    compressed: &[u8],
    refs: &[&str],
) -> (PublicKey, String) {
    let nar_hash = sha256_bytes(nar);
    let file_hash = sha256_bytes(compressed);
    let mut full_refs: Vec<String> = refs.iter().map(|r| format!("/nix/store/{r}")).collect();
    full_refs.sort();
    let fp = format!(
        "1;{store_path};{};{};{}",
        format_sha256_nix32(&nar_hash),
        nar.len(),
        full_refs.join(",")
    );
    let (pubk, sig) = sign_ed25519_for_test(seed, fp.as_bytes());
    let text = format!(
        "StorePath: {store_path}\n\
         URL: {url}\n\
         Compression: {compression}\n\
         FileHash: {}\n\
         FileSize: {}\n\
         NarHash: {}\n\
         NarSize: {}\n\
         References: {}\n\
         Sig: {key_name}:{}\n",
        format_sha256_nix32(&file_hash),
        compressed.len(),
        format_sha256_nix32(&nar_hash),
        nar.len(),
        refs.join(" "),
        encode_base64(&sig),
    );
    (
        PublicKey {
            name: key_name.into(),
            bytes: pubk,
        },
        text,
    )
}

#[test]
fn substitutes_closure_verifies_sigs_and_prunes_missing_deps() {
    let root = std::env::temp_dir().join(format!("nix-shim-sub-test-{}", process::id()));
    let _ = remove_tree_readonly(&root);
    let paths = Paths::from_root(root.clone());
    fs::create_dir_all(&paths.store).unwrap();
    fs::create_dir_all(&paths.refs).unwrap();
    fs::create_dir_all(&paths.meta).unwrap();

    let seed = [9u8; 32];
    let leaf_base = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-leaf";
    let leaf_sp = format!("/nix/store/{leaf_base}");
    let leaf_nar = make_regular_nar(b"leaf-content\n");
    let leaf_xz = compress_xz_for_test(&leaf_nar);
    let (pubk, leaf_ni) = build_signed_narinfo(
        &seed,
        "mock-1",
        &leaf_sp,
        "nar/leaf.nar.xz",
        "xz",
        &leaf_nar,
        &leaf_xz,
        &[],
    );

    let app_base = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-app";
    let app_sp = format!("/nix/store/{app_base}");
    let app_nar = make_regular_nar(b"app-content\n");
    let app_zst = compress_zstd_for_test(&app_nar);
    let (_, app_ni) = build_signed_narinfo(
        &seed,
        "mock-1",
        &app_sp,
        "nar/app.nar.zst",
        "zstd",
        &app_nar,
        &app_zst,
        &[leaf_base],
    );

    // Path whose reference is missing from both cache and disk -> must be pruned.
    let dangling_base = "cccccccccccccccccccccccccccccccc-dangling";
    let dangling_sp = format!("/nix/store/{dangling_base}");
    let dangling_nar = make_regular_nar(b"nope");
    let (_, dangling_ni) = build_signed_narinfo(
        &seed,
        "mock-1",
        &dangling_sp,
        "nar/dangling.nar",
        "none",
        &dangling_nar,
        &dangling_nar,
        &["dddddddddddddddddddddddddddddddd-missing"],
    );

    // Path with tampered NAR body -> hash verification must reject it and leave no residue.
    let bad_base = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee-badhash";
    let bad_sp = format!("/nix/store/{bad_base}");
    let bad_nar = make_regular_nar(b"good");
    let (_, bad_ni) = build_signed_narinfo(
        &seed,
        "mock-1",
        &bad_sp,
        "nar/bad.nar",
        "none",
        &bad_nar,
        &bad_nar,
        &[],
    );

    // Mutual reference cycle (e.g. multi-output derivations).
    let cyc_a_base = "11111111111111111111111111111111-cyca";
    let cyc_a_sp = format!("/nix/store/{cyc_a_base}");
    let cyc_b_base = "22222222222222222222222222222222-cycb";
    let cyc_b_sp = format!("/nix/store/{cyc_b_base}");
    let cyc_a_nar = make_regular_nar(b"cyc-a");
    let cyc_b_nar = make_regular_nar(b"cyc-b");
    let (_, cyc_a_ni) = build_signed_narinfo(
        &seed,
        "mock-1",
        &cyc_a_sp,
        "nar/cyca.nar",
        "none",
        &cyc_a_nar,
        &cyc_a_nar,
        &[cyc_b_base],
    );
    let (_, cyc_b_ni) = build_signed_narinfo(
        &seed,
        "mock-1",
        &cyc_b_sp,
        "nar/cycb.nar",
        "none",
        &cyc_b_nar,
        &cyc_b_nar,
        &[cyc_a_base],
    );

    let mut routes = HashMap::new();
    routes.insert(
        "/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.narinfo".into(),
        leaf_ni.into_bytes(),
    );
    routes.insert("/nar/leaf.nar.xz".into(), leaf_xz);
    routes.insert(
        "/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.narinfo".into(),
        app_ni.into_bytes(),
    );
    routes.insert("/nar/app.nar.zst".into(), app_zst);
    routes.insert(
        "/cccccccccccccccccccccccccccccccc.narinfo".into(),
        dangling_ni.into_bytes(),
    );
    routes.insert("/nar/dangling.nar".into(), dangling_nar);
    routes.insert(
        "/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee.narinfo".into(),
        bad_ni.into_bytes(),
    );
    routes.insert("/nar/bad.nar".into(), make_regular_nar(b"evil"));
    routes.insert(
        "/11111111111111111111111111111111.narinfo".into(),
        cyc_a_ni.into_bytes(),
    );
    routes.insert("/nar/cyca.nar".into(), cyc_a_nar);
    routes.insert(
        "/22222222222222222222222222222222.narinfo".into(),
        cyc_b_ni.into_bytes(),
    );
    routes.insert("/nar/cycb.nar".into(), cyc_b_nar);

    let (cache_url, stop, server) = spawn_mock_cache(routes);
    let cfg = CacheConfig {
        substituters: vec![cache_url],
        trusted_public_keys: vec![pubk],
        netrc_file: None,
        max_jobs: 4,
    };

    substitute_paths_with_config(
        &paths,
        &[
            app_sp.clone(),
            leaf_sp.clone(),
            dangling_sp.clone(),
            bad_sp.clone(),
            cyc_a_sp.clone(),
            cyc_b_sp.clone(),
        ],
        &cfg,
    );

    stop.store(true, Ordering::Relaxed);
    server.join().unwrap();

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
    assert_eq!(read_refs(&paths, app_base).unwrap(), vec![leaf_sp]);
    assert!(!read_meta(&paths, app_base).unwrap().sigs.is_empty());

    // Dangling-ref and bad-hash paths must NOT be installed.
    assert!(!paths.store.join(dangling_base).exists());
    assert!(!paths.store.join(bad_base).exists());

    remove_tree_readonly(&root).unwrap();
}

#[test]
fn serve_query_valid_paths_triggers_substitution() {
    use crate::serve::serve_io;
    use crate::wire::{read_strings, read_u64_req, write_strings, write_u64};
    use std::io::Cursor;

    let root = std::env::temp_dir().join(format!("nix-shim-serve-sub-{}", process::id()));
    let _ = remove_tree_readonly(&root);
    let paths = Paths::from_root(root.clone());
    fs::create_dir_all(&paths.store).unwrap();
    fs::create_dir_all(&paths.refs).unwrap();
    fs::create_dir_all(&paths.meta).unwrap();

    let seed = [3u8; 32];
    let base = "ffffffffffffffffffffffffffffffff-fromcache";
    let sp = format!("/nix/store/{base}");
    let nar = make_regular_nar(b"cached!\n");
    let xz = compress_xz_for_test(&nar);
    let (pubk, ni) = build_signed_narinfo(
        &seed,
        "serve-cache-1",
        &sp,
        "nar/fromcache.nar.xz",
        "xz",
        &nar,
        &xz,
        &[],
    );

    let mut routes = HashMap::new();
    routes.insert(
        "/ffffffffffffffffffffffffffffffff.narinfo".into(),
        ni.into_bytes(),
    );
    routes.insert("/nar/fromcache.nar.xz".into(), xz);
    let (cache_url, stop, server) = spawn_mock_cache(routes);

    let etc_nix = root.join("etc/nix");
    fs::create_dir_all(&etc_nix).unwrap();
    fs::write(
        etc_nix.join("nix.conf"),
        format!(
            "substituters = {cache_url}\ntrusted-public-keys = serve-cache-1:{}\n",
            encode_base64(&pubk.bytes)
        ),
    )
    .unwrap();

    let mut req = Vec::new();
    write_u64(&mut req, 0x390c_9deb).unwrap();
    write_u64(&mut req, 0x0208).unwrap();
    // CMD_QUERY_VALID_PATHS with lock=0, substitute=1
    write_u64(&mut req, 1).unwrap();
    write_u64(&mut req, 0).unwrap();
    write_u64(&mut req, 1).unwrap();
    write_strings(&mut req, std::slice::from_ref(&sp)).unwrap();

    let mut resp = Vec::new();
    serve_io(&paths, true, &mut Cursor::new(req), &mut resp).unwrap();

    stop.store(true, Ordering::Relaxed);
    server.join().unwrap();

    let mut cur = Cursor::new(resp);
    assert_eq!(read_u64_req(&mut cur).unwrap(), 0x5452_eecb);
    assert_eq!(read_u64_req(&mut cur).unwrap(), 0x0206);
    assert_eq!(read_strings(&mut cur).unwrap(), vec![sp]);
    assert_eq!(
        fs::read_to_string(paths.store.join(base)).unwrap(),
        "cached!\n"
    );

    remove_tree_readonly(&root).unwrap();
}
