use std::fs;
use std::io::{self, BufReader, BufWriter, ErrorKind, Read, Write};
use std::process;

use crate::nar::unpack_nar;
use crate::paths::Paths;
use crate::store::{
    PathMeta, StoreLock, read_meta, read_refs, remove_tree_readonly, write_meta, write_refs,
};
use crate::substitute::substitute_paths;
use crate::wire::{
    read_string, read_strings, read_u64, read_u64_req, write_str, write_strings, write_u64,
};

const SERVE_MAGIC_1: u64 = 0x390c_9deb;
const SERVE_MAGIC_2: u64 = 0x5452_eecb;
const SERVE_VERSION: u64 = 0x0206;

const CMD_QUERY_VALID_PATHS: u64 = 1;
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
                    .map(|p| fs::symlink_metadata(&p).is_err())
                    .unwrap_or(false)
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
    let dest = paths.store.join(&base);
    let tmp = paths
        .store
        .join(format!(".nix-shim-tmp-{}-{seq}", process::id()));

    if let Err(e) = unpack_nar(r, &tmp, nar_size) {
        let _ = remove_tree_readonly(&tmp);
        return Err(e);
    }

    // Write refs and meta before exposing the store path so a crash never leaves
    // a visible `/nix/store/<base>` without GC reference metadata.
    if let Err(e) = write_refs(paths, &base, &refs).and_then(|()| {
        write_meta(
            paths,
            &base,
            &PathMeta {
                deriver,
                nar_size,
                nar_hash,
                ca,
                sigs,
            },
        )
    }) {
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

    write_u64(w, 1)?;
    w.flush()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::wire::{read_u64_req, write_bytes};
    use std::io::Cursor;

    #[test]
    fn serve_handshake_query_and_add_nar() {
        let root = std::env::temp_dir().join(format!("nix-shim-serve-test-{}", process::id()));
        let _ = remove_tree_readonly(&root);
        let paths = Paths::from_root(root.clone());
        fs::create_dir_all(&paths.store).unwrap();
        fs::create_dir_all(&paths.refs).unwrap();
        fs::create_dir_all(&paths.meta).unwrap();

        let sp = "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-hello".to_string();
        let mut nar = Vec::new();
        for tok in [
            &b"nix-archive-1"[..],
            b"(",
            b"type",
            b"regular",
            b"contents",
            b"hi\n",
            b")",
        ] {
            write_bytes(&mut nar, tok).unwrap();
        }

        let mut req = Vec::new();
        write_u64(&mut req, SERVE_MAGIC_1).unwrap();
        write_u64(&mut req, 0x0208).unwrap();
        // QueryValidPaths (missing)
        write_u64(&mut req, CMD_QUERY_VALID_PATHS).unwrap();
        write_u64(&mut req, 0).unwrap();
        write_u64(&mut req, 0).unwrap();
        write_strings(&mut req, std::slice::from_ref(&sp)).unwrap();
        // AddToStoreNar
        write_u64(&mut req, CMD_ADD_TO_STORE_NAR).unwrap();
        write_str(&mut req, &sp).unwrap();
        write_str(&mut req, "").unwrap();
        write_str(&mut req, "deadbeef").unwrap();
        write_strings(&mut req, &[]).unwrap();
        write_u64(&mut req, 0).unwrap();
        write_u64(&mut req, nar.len() as u64).unwrap();
        write_u64(&mut req, 0).unwrap();
        write_strings(&mut req, &[]).unwrap();
        write_str(&mut req, "").unwrap();
        req.extend_from_slice(&nar);
        // QueryValidPaths (now present)
        write_u64(&mut req, CMD_QUERY_VALID_PATHS).unwrap();
        write_u64(&mut req, 0).unwrap();
        write_u64(&mut req, 0).unwrap();
        write_strings(&mut req, std::slice::from_ref(&sp)).unwrap();

        let mut resp = Vec::new();
        serve_io(&paths, true, &mut Cursor::new(req), &mut resp).unwrap();

        let mut cur = Cursor::new(resp);
        assert_eq!(read_u64_req(&mut cur).unwrap(), SERVE_MAGIC_2);
        assert_eq!(read_u64_req(&mut cur).unwrap(), SERVE_VERSION);
        assert_eq!(read_strings(&mut cur).unwrap(), Vec::<String>::new());
        assert_eq!(read_u64_req(&mut cur).unwrap(), 1);
        assert_eq!(read_strings(&mut cur).unwrap(), vec![sp]);
        assert_eq!(
            fs::read_to_string(paths.store.join("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-hello"))
                .unwrap(),
            "hi\n"
        );

        remove_tree_readonly(&root).unwrap();
    }
}
