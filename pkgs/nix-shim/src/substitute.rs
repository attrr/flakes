use std::collections::{HashMap, HashSet, VecDeque};
use std::fs;
use std::io::{self, ErrorKind, Read};
use std::process;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Condvar, Mutex};
use std::thread;

use crate::config::CacheConfig;
use crate::crypto::{Sha256Reader, format_sha256_nix32};
use crate::decompress::DecompressReader;
use crate::http::HttpClient;
use crate::nar::unpack_nar;
use crate::narinfo::NarInfo;
use crate::paths::Paths;
use crate::store::{PathMeta, remove_tree_readonly, write_meta, write_refs};

const MAX_NARINFO_BYTES: usize = 1024 * 1024;
static TMP_SEQ: AtomicU64 = AtomicU64::new(1);

struct Candidate {
    cache_url: String,
    narinfo: NarInfo,
}

pub fn substitute_paths(paths: &Paths, missing: &[String]) {
    if missing.is_empty() {
        return;
    }
    let config = CacheConfig::load(paths);
    substitute_paths_with_config(paths, missing, &config);
}

pub fn substitute_paths_with_config(paths: &Paths, missing: &[String], config: &CacheConfig) {
    if missing.is_empty() || config.substituters.is_empty() || config.trusted_public_keys.is_empty()
    {
        return;
    }

    // Deduplicate requested missing paths while preserving valid store paths only.
    let mut todo = VecDeque::new();
    let mut seen = HashSet::new();
    for sp in missing {
        if store_hash(paths, sp).is_some() && seen.insert(sp.clone()) {
            todo.push_back(sp.clone());
        }
    }
    if todo.is_empty() {
        return;
    }
    let total_missing = todo.len();

    let Ok(client) = HttpClient::new(config.netrc_file.as_ref()) else {
        return;
    };

    // Phase 1: Parallel .narinfo lookup and signature verification.
    let queue = Mutex::new(todo);
    let found: Mutex<HashMap<String, Candidate>> = Mutex::new(HashMap::new());
    let workers = config.max_jobs.min(total_missing).max(1);

    thread::scope(|s| {
        for _ in 0..workers {
            s.spawn(|| {
                loop {
                    let sp = {
                        let mut q = queue.lock().unwrap();
                        match q.pop_front() {
                            Some(x) => x,
                            None => break,
                        }
                    };
                    if let Some(cand) = fetch_signed_narinfo(&client, paths, config, &sp) {
                        found.lock().unwrap().insert(sp, cand);
                    }
                }
            });
        }
    });

    let mut candidates = found.into_inner().unwrap();
    if candidates.is_empty() {
        return;
    }

    // Phase 2: Prune to the maximal subset whose entire reference closure is either
    // already on disk or substitutable, so we never expose a store path with missing refs.
    let mut on_disk: HashSet<String> = HashSet::new();
    let mut checked_disk: HashSet<String> = HashSet::new();
    loop {
        let mut drop_list = Vec::new();
        for (sp, cand) in &candidates {
            let mut ok = true;
            for r in &cand.narinfo.references {
                if r == sp || candidates.contains_key(r) {
                    continue;
                }
                if checked_disk.insert(r.clone()) {
                    if let Ok(entry) = paths.store_entry(r) {
                        if fs::symlink_metadata(entry).is_ok() {
                            on_disk.insert(r.clone());
                        }
                    }
                }
                if !on_disk.contains(r) {
                    ok = false;
                    break;
                }
            }
            if !ok {
                drop_list.push(sp.clone());
            }
        }
        if drop_list.is_empty() {
            break;
        }
        for sp in drop_list {
            candidates.remove(&sp);
        }
    }

    if candidates.is_empty() {
        return;
    }

    // Phase 3: Topological-order parallel download, hash verification, and atomic install.
    struct SchedState {
        candidates: HashMap<String, Candidate>,
        in_degree: HashMap<String, usize>,
        dependents: HashMap<String, Vec<String>>,
        ready: VecDeque<String>,
        in_flight: usize,
        succeeded: usize,
    }

    impl SchedState {
        fn remove_failed_dependents(&mut self, failed_root: &str) {
            let mut stack = vec![failed_root.to_string()];
            while let Some(node) = stack.pop() {
                if let Some(deps) = self.dependents.remove(&node) {
                    for dep in deps {
                        if self.candidates.remove(&dep).is_some() {
                            self.in_degree.remove(&dep);
                            stack.push(dep);
                        }
                    }
                }
            }
        }

        /// Nix permits mutual reference cycles (e.g. multi-output derivations).
        /// Walking inward along remaining candidate references is guaranteed to
        /// hit a cycle member whenever `candidates` is non-empty with no zero-in-degree nodes.
        fn pick_cycle_member(&self) -> Option<String> {
            let mut cur = self.candidates.keys().next()?.clone();
            let mut visited = HashSet::new();
            while visited.insert(cur.clone()) {
                let next = self.candidates.get(&cur).and_then(|c| {
                    c.narinfo
                        .references
                        .iter()
                        .find(|r| *r != &cur && self.candidates.contains_key(*r))
                        .cloned()
                });
                match next {
                    Some(n) => cur = n,
                    None => break,
                }
            }
            Some(cur)
        }
    }

    let mut in_degree: HashMap<String, usize> = HashMap::with_capacity(candidates.len());
    let mut dependents: HashMap<String, Vec<String>> = HashMap::new();
    for (sp, cand) in &candidates {
        let mut deg = 0usize;
        let mut uniq_refs = HashSet::new();
        for r in &cand.narinfo.references {
            if r != sp && candidates.contains_key(r) && uniq_refs.insert(r.as_str()) {
                deg += 1;
                dependents.entry(r.clone()).or_default().push(sp.clone());
            }
        }
        in_degree.insert(sp.clone(), deg);
    }
    let ready: VecDeque<String> = in_degree
        .iter()
        .filter_map(|(sp, &d)| if d == 0 { Some(sp.clone()) } else { None })
        .collect();

    let sched_workers = config.max_jobs.min(candidates.len()).max(1);
    let sched = Mutex::new(SchedState {
        candidates,
        in_degree,
        dependents,
        ready,
        in_flight: 0,
        succeeded: 0,
    });
    let cv = Condvar::new();

    thread::scope(|s| {
        for _ in 0..sched_workers {
            s.spawn(|| {
                loop {
                    let (sp, cand) = {
                        let mut st = sched.lock().unwrap();
                        loop {
                            if let Some(next_sp) = st.ready.pop_front() {
                                if let Some(cand) = st.candidates.remove(&next_sp) {
                                    st.in_degree.remove(&next_sp);
                                    st.in_flight += 1;
                                    break (next_sp, cand);
                                }
                                continue;
                            }
                            if st.in_flight == 0 {
                                if let Some(cyc) = st.pick_cycle_member() {
                                    st.ready.push_back(cyc);
                                    continue;
                                }
                                return;
                            }
                            st = cv.wait(st).unwrap();
                        }
                    };

                    let res = install_candidate(&client, paths, &sp, &cand);

                    let mut st = sched.lock().unwrap();
                    st.in_flight -= 1;
                    match res {
                        Ok(()) => {
                            st.succeeded += 1;
                            if let Some(deps) = st.dependents.remove(&sp) {
                                for dep in deps {
                                    if let Some(d) = st.in_degree.get_mut(&dep) {
                                        *d = d.saturating_sub(1);
                                        if *d == 0 {
                                            st.ready.push_back(dep);
                                        }
                                    }
                                }
                            }
                        }
                        Err(e) => {
                            let base = paths.store_basename(&sp).unwrap_or(&sp);
                            eprintln!("nix-shim: substitute failed for {base}: {e}");
                            st.remove_failed_dependents(&sp);
                        }
                    }
                    cv.notify_all();
                }
            });
        }
    });

    let succeeded = sched.into_inner().unwrap().succeeded;
    if succeeded > 0 {
        eprintln!("nix-shim: substituted {succeeded}/{total_missing} path(s) from binary cache");
    }
}

fn store_hash<'a>(paths: &Paths, store_path: &'a str) -> Option<&'a str> {
    let base = paths.store_basename(store_path).ok()?;
    let bytes = base.as_bytes();
    if bytes.len() <= 33 || bytes[32] != b'-' {
        return None;
    }
    Some(&base[..32])
}

fn fetch_signed_narinfo(
    client: &HttpClient,
    paths: &Paths,
    config: &CacheConfig,
    store_path: &str,
) -> Option<Candidate> {
    let hash = store_hash(paths, store_path)?;
    for cache_url in &config.substituters {
        let url = format!("{cache_url}/{hash}.narinfo");
        let (status, body) = match client.get_bytes(&url, MAX_NARINFO_BYTES) {
            Ok(r) => r,
            Err(_) => continue,
        };
        if status != 200 {
            continue;
        }
        let Ok(text) = std::str::from_utf8(&body) else {
            continue;
        };
        let Ok(narinfo) = NarInfo::parse(text, store_path) else {
            continue;
        };
        if !narinfo.verify_sig(&config.trusted_public_keys) {
            continue;
        }
        return Some(Candidate {
            cache_url: cache_url.clone(),
            narinfo,
        });
    }
    None
}

fn install_candidate(
    client: &HttpClient,
    paths: &Paths,
    store_path: &str,
    cand: &Candidate,
) -> io::Result<()> {
    let base = paths.store_basename(store_path)?.to_string();
    let dest = paths.store.join(&base);
    if fs::symlink_metadata(&dest).is_ok() {
        return Ok(());
    }

    let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = paths
        .store
        .join(format!(".nix-shim-tmp-{}-sub-{seq}", process::id()));
    let url = format!("{}/{}", cand.cache_url, cand.narinfo.url);

    let narinfo = &cand.narinfo;
    let unpack_res = client.get_stream(&url, |raw| {
        let mut file_hasher = Sha256Reader::new(raw)?;
        let (nar_digest, nar_bytes) = {
            let mut decomp = DecompressReader::new(&mut file_hasher, narinfo.compression)?;
            let mut nar_hasher = Sha256Reader::new(&mut decomp)?;
            unpack_nar(&mut nar_hasher, &tmp, narinfo.nar_size)?;
            let mut extra = [0u8; 1];
            if nar_hasher.read(&mut extra)? != 0 {
                return Err(io::Error::new(
                    ErrorKind::InvalidData,
                    "trailing uncompressed bytes after NAR",
                ));
            }
            nar_hasher.finish()?
        };
        // Drain any remaining compressed stream trailer so FileHash covers the full body.
        io::copy(&mut file_hasher, &mut io::sink())?;
        let (file_digest, file_bytes) = file_hasher.finish()?;

        if nar_bytes != narinfo.nar_size {
            return Err(io::Error::new(
                ErrorKind::InvalidData,
                format!("NarSize mismatch: expected {}, got {nar_bytes}", narinfo.nar_size),
            ));
        }
        if nar_digest != narinfo.nar_hash {
            return Err(io::Error::new(ErrorKind::InvalidData, "NarHash mismatch"));
        }
        if let Some(expected_file_size) = narinfo.file_size {
            if file_bytes != expected_file_size {
                return Err(io::Error::new(
                    ErrorKind::InvalidData,
                    format!("FileSize mismatch: expected {expected_file_size}, got {file_bytes}"),
                ));
            }
        }
        if let Some(expected_file_hash) = narinfo.file_hash {
            if file_digest != expected_file_hash {
                return Err(io::Error::new(ErrorKind::InvalidData, "FileHash mismatch"));
            }
        }
        Ok(())
    });

    if let Err(e) = unpack_res {
        let _ = remove_tree_readonly(&tmp);
        return Err(e);
    }

    // Write refs and meta before exposing `/nix/store/<base>` so GC metadata is never missing.
    let meta_res = write_refs(paths, &base, &narinfo.references).and_then(|()| {
        write_meta(
            paths,
            &base,
            &PathMeta {
                deriver: narinfo.deriver.clone(),
                nar_size: narinfo.nar_size,
                nar_hash: format_sha256_nix32(&narinfo.nar_hash),
                ca: narinfo.ca.clone(),
                sigs: narinfo.sigs.clone(),
            },
        )
    });
    if let Err(e) = meta_res {
        let _ = remove_tree_readonly(&tmp);
        return Err(e);
    }

    if fs::symlink_metadata(&dest).is_ok() {
        let _ = remove_tree_readonly(&tmp);
    } else if let Err(e) = fs::rename(&tmp, &dest) {
        let _ = remove_tree_readonly(&tmp);
        if fs::symlink_metadata(&dest).is_err() {
            return Err(e);
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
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

    fn spawn_mock_cache(routes: HashMap<String, Vec<u8>>) -> (String, Arc<AtomicBool>, thread::JoinHandle<()>) {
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
        let mut full_refs: Vec<String> = refs
            .iter()
            .map(|r| format!("/nix/store/{r}"))
            .collect();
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
        assert_eq!(fs::read_to_string(paths.store.join(base)).unwrap(), "cached!\n");

        remove_tree_readonly(&root).unwrap();
    }
}
