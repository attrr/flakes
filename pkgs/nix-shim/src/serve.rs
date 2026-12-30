use std::fs;
use std::io::{self, BufReader, BufWriter, ErrorKind, Read, Write};
use std::process;

use crate::crypto::{Sha256Reader, parse_sha256};
use crate::paths::Paths;
use crate::store::{
    PathMeta, StoreLock, commit_store_path, read_meta, read_refs, remove_tree_readonly,
};
use crate::substitute::substitute_paths;
use crate::wire::{
    read_string, read_strings, read_u64, read_u64_req, write_str, write_strings, write_u64,
};

pub(crate) const SERVE_MAGIC_1: u64 = 0x390c_9deb;
pub(crate) const SERVE_MAGIC_2: u64 = 0x5452_eecb;
pub(crate) const SERVE_VERSION: u64 = 0x0206;

pub(crate) const CMD_QUERY_VALID_PATHS: u64 = 1;
const CMD_QUERY_PATH_INFOS: u64 = 2;
const CMD_ADD_TO_STORE_NAR: u64 = 9;

pub fn serve(paths: &Paths, writable: bool) -> io::Result<()> {
    fs::create_dir_all(&paths.store)?;
    fs::create_dir_all(&paths.refs)?;
    fs::create_dir_all(&paths.meta)?;

    let _lock = if writable {
        Some(StoreLock::shared(paths)?)
    } else {
        None
    };

    let stdin = io::stdin();
    let stdout = io::stdout();
    let mut r = BufReader::with_capacity(65536, stdin.lock());
    let mut w = BufWriter::with_capacity(65536, stdout.lock());

    serve_io(paths, writable, &mut r, &mut w)
}

pub fn serve_io<R: Read, W: Write>(
    paths: &Paths,
    writable: bool,
    r: &mut R,
    w: &mut W,
) -> io::Result<()> {
    let magic = read_u64_req(r)?;
    if magic != SERVE_MAGIC_1 {
        return Err(io::Error::new(
            ErrorKind::InvalidData,
            format!("bad serve magic: {magic:#x}"),
        ));
    }
    let _client_ver = read_u64_req(r)?;

    write_u64(w, SERVE_MAGIC_2)?;
    write_u64(w, SERVE_VERSION)?;
    w.flush()?;

    let mut seq: u64 = 0;

    while let Some(cmd) = read_u64(r)? {
        match cmd {
            CMD_QUERY_VALID_PATHS => handle_query_valid_paths(paths, writable, r, w)?,
            CMD_QUERY_PATH_INFOS => handle_query_path_infos(paths, r, w)?,
            CMD_ADD_TO_STORE_NAR => {
                if !writable {
                    return Err(io::Error::new(
                        ErrorKind::PermissionDenied,
                        "write requested without --write",
                    ));
                }
                seq += 1;
                handle_add_to_store_nar(paths, seq, r, w)?;
            }
            other => {
                return Err(io::Error::new(
                    ErrorKind::Unsupported,
                    format!("unsupported serve command: {other}"),
                ));
            }
        }
    }

    Ok(())
}

fn handle_query_valid_paths<R: Read, W: Write>(
    paths: &Paths,
    writable: bool,
    r: &mut R,
    w: &mut W,
) -> io::Result<()> {
    let _lock = read_u64_req(r)?;
    let substitute = read_u64_req(r)?;
    let requested = read_strings(r)?;

    if writable && substitute != 0 {
        let missing: Vec<String> = requested
            .iter()
            .filter(|sp| {
                paths
                    .store_entry(sp)
                    .is_ok_and(|p| fs::symlink_metadata(&p).is_err())
            })
            .cloned()
            .collect();
        substitute_paths(paths, &missing);
    }

    let mut valid = Vec::new();
    for sp in requested {
        if let Ok(p) = paths.store_entry(&sp) {
            if fs::symlink_metadata(&p).is_ok() {
                valid.push(sp);
            }
        }
    }
    write_strings(w, &valid)?;
    w.flush()
}

fn handle_query_path_infos<R: Read, W: Write>(
    paths: &Paths,
    r: &mut R,
    w: &mut W,
) -> io::Result<()> {
    let requested = read_strings(r)?;
    for sp in requested {
        let Ok(base) = paths.store_basename(&sp) else {
            continue;
        };
        if fs::symlink_metadata(paths.store.join(base)).is_err() {
            continue;
        }
        let Ok(meta) = read_meta(paths, base) else {
            continue;
        };
        let refs = read_refs(paths, base).unwrap_or_default();
        let formatted_hash = if meta.nar_hash.is_empty() || meta.nar_hash.contains(':') {
            meta.nar_hash
        } else {
            format!("sha256:{}", meta.nar_hash)
        };
        write_str(w, &sp)?;
        write_str(w, &meta.deriver)?;
        write_strings(w, &refs)?;
        write_u64(w, meta.nar_size)?;
        write_u64(w, meta.nar_size)?;
        write_str(w, &formatted_hash)?;
        write_str(w, &meta.ca)?;
        write_strings(w, &meta.sigs)?;
    }
    write_str(w, "")?;
    w.flush()
}

fn handle_add_to_store_nar<R: Read, W: Write>(
    paths: &Paths,
    seq: u64,
    r: &mut R,
    w: &mut W,
) -> io::Result<()> {
    let store_path = read_string(r)?;
    let deriver = read_string(r)?;
    let nar_hash = read_string(r)?;
    let refs = read_strings(r)?;
    let _reg_time = read_u64_req(r)?;
    let nar_size = read_u64_req(r)?;
    let _ultimate = read_u64_req(r)?;
    let sigs = read_strings(r)?;
    let ca = read_string(r)?;

    let base = paths.store_basename(&store_path)?.to_string();
    let tmp = paths
        .store
        .join(format!(".nix-shim-tmp-{}-{seq}", process::id()));

    let expected_hash = if nar_hash.is_empty() {
        None
    } else {
        let normalized = if nar_hash.len() == 64 && !nar_hash.contains(':') {
            format!("sha256:{nar_hash}")
        } else {
            nar_hash.clone()
        };
        Some(parse_sha256(&normalized).map_err(|e| {
            io::Error::new(ErrorKind::InvalidData, format!("invalid nar_hash: {e}"))
        })?)
    };

    let mut hasher = Sha256Reader::new(r);
    if let Err(e) = crate::nar::unpack_nar(&mut hasher, &tmp, nar_size) {
        let _ = remove_tree_readonly(&tmp);
        return Err(e);
    }
    let (actual_digest, _) = hasher.finish();
    if let Some(exp) = expected_hash {
        if actual_digest != exp {
            let _ = remove_tree_readonly(&tmp);
            return Err(io::Error::new(
                ErrorKind::InvalidData,
                format!("nar_hash mismatch for {store_path}"),
            ));
        }
    }

    commit_store_path(
        paths,
        &base,
        &tmp,
        &refs,
        &PathMeta {
            deriver,
            nar_size,
            nar_hash,
            ca,
            sigs,
        },
    )?;

    write_u64(w, 1)?;
    w.flush()
}

#[cfg(test)]
#[path = "tests/serve.rs"]
mod tests;
