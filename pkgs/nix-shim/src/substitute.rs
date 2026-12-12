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
                format!(
                    "NarSize mismatch: expected {}, got {nar_bytes}",
                    narinfo.nar_size
                ),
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
#[path = "tests/substitute.rs"]
mod tests;
