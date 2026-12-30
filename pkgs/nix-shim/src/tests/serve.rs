use super::*;
use crate::crypto::sha256;
use crate::test_support::{TempRoot, make_regular_nar};
use crate::wire::read_u64_req;
use std::io::Cursor;

#[test]
fn serve_handshake_query_and_add_nar() {
    let tmp = TempRoot::new("serve");
    let paths = &tmp.paths;

    let sp = "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-hello".to_string();
    let nar = make_regular_nar(b"hi\n");
    let nar_hash_hex: String = sha256(&nar).iter().map(|b| format!("{b:02x}")).collect();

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
    write_str(&mut req, &nar_hash_hex).unwrap();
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
    serve_io(paths, true, &mut Cursor::new(req), &mut resp).unwrap();

    let mut cur = Cursor::new(resp);
    assert_eq!(read_u64_req(&mut cur).unwrap(), SERVE_MAGIC_2);
    assert_eq!(read_u64_req(&mut cur).unwrap(), SERVE_VERSION);
    assert_eq!(read_strings(&mut cur).unwrap(), Vec::<String>::new());
    assert_eq!(read_u64_req(&mut cur).unwrap(), 1);
    assert_eq!(read_strings(&mut cur).unwrap(), vec![sp]);
    assert_eq!(
        fs::read_to_string(paths.store.join("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-hello")).unwrap(),
        "hi\n"
    );
}
