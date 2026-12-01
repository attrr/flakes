use std::ffi::OsStr;
use std::fs::{self, OpenOptions};
use std::io::{self, ErrorKind, Read, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::Path;

use crate::paths::validate_single_component;
use crate::wire::{read_bytes, read_u64_req, skip_padding};

struct CountingReader<'a, R: Read> {
    inner: &'a mut R,
    count: u64,
}

impl<'a, R: Read> Read for CountingReader<'a, R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.inner.read(buf)?;
        self.count += n as u64;
        Ok(n)
    }
}

fn expect_tok<R: Read>(r: &mut R, expected: &[u8]) -> io::Result<()> {
    let got = read_bytes(r)?;
    if got != expected {
        return Err(io::Error::new(
            ErrorKind::InvalidData,
            format!(
                "NAR syntax error: expected {:?}, got {:?}",
                String::from_utf8_lossy(expected),
                String::from_utf8_lossy(&got)
            ),
        ));
    }
    Ok(())
}

pub fn unpack_nar<R: Read>(r: &mut R, dest: &Path, expected_size: u64) -> io::Result<()> {
    let mut cr = CountingReader { inner: r, count: 0 };
    expect_tok(&mut cr, b"nix-archive-1")?;
    unpack_nar_node(&mut cr, dest)?;
    if cr.count != expected_size {
        return Err(io::Error::new(
            ErrorKind::InvalidData,
            format!(
                "NAR size mismatch: expected {expected_size}, consumed {}",
                cr.count
            ),
        ));
    }
    Ok(())
}

fn unpack_nar_node<R: Read>(r: &mut R, dest: &Path) -> io::Result<()> {
    expect_tok(r, b"(")?;
    expect_tok(r, b"type")?;
    let ty = read_bytes(r)?;
    match ty.as_slice() {
        b"regular" => unpack_regular(r, dest),
        b"symlink" => unpack_symlink(r, dest),
        b"directory" => unpack_directory(r, dest),
        other => Err(io::Error::new(
            ErrorKind::InvalidData,
            format!(
                "unknown NAR node type: {:?}",
                String::from_utf8_lossy(other)
            ),
        )),
    }
}

fn unpack_regular<R: Read>(r: &mut R, dest: &Path) -> io::Result<()> {
    let mut executable = false;
    let mut saw_contents = false;
    loop {
        let tok = read_bytes(r)?;
        match tok.as_slice() {
            b"executable" => {
                expect_tok(r, b"")?;
                executable = true;
            }
            b"contents" => {
                let len = read_u64_req(r)?;
                let mut f = OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .open(dest)?;
                copy_exact(r, &mut f, len)?;
                skip_padding(r, len)?;
                saw_contents = true;
            }
            b")" => break,
            other => {
                return Err(io::Error::new(
                    ErrorKind::InvalidData,
                    format!(
                        "unexpected NAR regular token: {:?}",
                        String::from_utf8_lossy(other)
                    ),
                ));
            }
        }
    }
    if !saw_contents {
        return Err(io::Error::new(
            ErrorKind::InvalidData,
            "NAR regular file missing contents",
        ));
    }
    let mode = if executable { 0o555 } else { 0o444 };
    fs::set_permissions(dest, fs::Permissions::from_mode(mode))
}

fn unpack_symlink<R: Read>(r: &mut R, dest: &Path) -> io::Result<()> {
    expect_tok(r, b"target")?;
    let target = read_bytes(r)?;
    expect_tok(r, b")")?;
    symlink(OsStr::from_bytes(&target), dest)
}

fn unpack_directory<R: Read>(r: &mut R, dest: &Path) -> io::Result<()> {
    fs::create_dir(dest)?;
    fs::set_permissions(dest, fs::Permissions::from_mode(0o755))?;
    loop {
        let tok = read_bytes(r)?;
        match tok.as_slice() {
            b")" => break,
            b"entry" => {
                expect_tok(r, b"(")?;
                expect_tok(r, b"name")?;
                let name = read_bytes(r)?;
                validate_single_component(&name)?;
                expect_tok(r, b"node")?;
                let child = dest.join(OsStr::from_bytes(&name));
                unpack_nar_node(r, &child)?;
                expect_tok(r, b")")?;
            }
            other => {
                return Err(io::Error::new(
                    ErrorKind::InvalidData,
                    format!(
                        "unexpected NAR directory token: {:?}",
                        String::from_utf8_lossy(other)
                    ),
                ));
            }
        }
    }
    fs::set_permissions(dest, fs::Permissions::from_mode(0o555))
}

fn copy_exact<R: Read, W: Write>(r: &mut R, w: &mut W, mut remaining: u64) -> io::Result<()> {
    let mut buf = [0u8; 65536];
    while remaining > 0 {
        let want = (remaining as usize).min(buf.len());
        let n = match r.read(&mut buf[..want]) {
            Ok(0) => {
                return Err(io::Error::new(
                    ErrorKind::UnexpectedEof,
                    "truncated NAR file contents",
                ));
            }
            Ok(n) => n,
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        };
        w.write_all(&buf[..n])?;
        remaining -= n as u64;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::remove_tree_readonly;
    use crate::wire::write_bytes;
    use std::io::Cursor;

    fn push(buf: &mut Vec<u8>, s: &[u8]) {
        write_bytes(buf, s).unwrap();
    }

    #[test]
    fn unpack_directory_with_exec_and_symlink() {
        let mut nar = Vec::new();
        for tok in [
            &b"nix-archive-1"[..],
            b"(",
            b"type",
            b"directory",
            b"entry",
            b"(",
            b"name",
            b"bin",
            b"node",
            b"(",
            b"type",
            b"regular",
            b"executable",
            b"",
            b"contents",
            b"#!/bin/sh\n",
            b")",
            b")",
            b"entry",
            b"(",
            b"name",
            b"link",
            b"node",
            b"(",
            b"type",
            b"symlink",
            b"target",
            b"bin",
            b")",
            b")",
            b")",
        ] {
            push(&mut nar, tok);
        }

        let dir = std::env::temp_dir().join(format!("nix-shim-nar-test-{}", std::process::id()));
        let _ = remove_tree_readonly(&dir);

        let len = nar.len() as u64;
        unpack_nar(&mut Cursor::new(nar), &dir, len).unwrap();

        assert_eq!(fs::read_to_string(dir.join("bin")).unwrap(), "#!/bin/sh\n");
        let mode = fs::metadata(dir.join("bin")).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o555);
        assert_eq!(fs::read_link(dir.join("link")).unwrap(), Path::new("bin"));

        remove_tree_readonly(&dir).unwrap();
    }

    #[test]
    fn reject_path_traversal_entry() {
        let mut nar = Vec::new();
        for tok in [
            &b"nix-archive-1"[..],
            b"(",
            b"type",
            b"directory",
            b"entry",
            b"(",
            b"name",
            b"../escape",
            b"node",
            b"(",
            b"type",
            b"regular",
            b"contents",
            b"x",
            b")",
            b")",
            b")",
        ] {
            push(&mut nar, tok);
        }

        let dir = std::env::temp_dir().join(format!("nix-shim-nar-trav-{}", std::process::id()));
        let _ = remove_tree_readonly(&dir);

        let len = nar.len() as u64;
        let err = unpack_nar(&mut Cursor::new(nar), &dir, len).unwrap_err();
        assert_eq!(err.kind(), ErrorKind::InvalidInput);

        let _ = remove_tree_readonly(&dir);
    }
}
