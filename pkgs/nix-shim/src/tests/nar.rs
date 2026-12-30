use super::*;
use crate::test_support::{TempRoot, make_nar};
use std::io::Cursor;

#[test]
fn unpack_directory_with_exec_and_symlink() {
    let nar = make_nar(&[
        b"nix-archive-1",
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
    ]);

    let tmp = TempRoot::new("nar");
    let dir = tmp.join("out");
    let len = nar.len() as u64;
    unpack_nar(&mut Cursor::new(nar), &dir, len).unwrap();

    assert_eq!(fs::read_to_string(dir.join("bin")).unwrap(), "#!/bin/sh\n");
    let mode = fs::metadata(dir.join("bin")).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode, 0o555);
    assert_eq!(fs::read_link(dir.join("link")).unwrap(), Path::new("bin"));
}

#[test]
fn reject_path_traversal_entry() {
    let nar = make_nar(&[
        b"nix-archive-1",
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
    ]);

    let tmp = TempRoot::new("nar-trav");
    let dir = tmp.join("out");
    let len = nar.len() as u64;
    let err = unpack_nar(&mut Cursor::new(nar), &dir, len).unwrap_err();
    assert_eq!(err.kind(), ErrorKind::InvalidInput);
}
