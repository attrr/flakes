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
