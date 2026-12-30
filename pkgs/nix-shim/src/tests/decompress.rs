use super::*;
use std::io::Cursor;

pub fn compress_xz_for_test(data: &[u8]) -> Vec<u8> {
    use std::io::Write;
    let mut enc = xz2::write::XzEncoder::new(Vec::new(), 1);
    enc.write_all(data).unwrap();
    enc.finish().unwrap()
}

pub fn compress_zstd_for_test(data: &[u8]) -> Vec<u8> {
    zstd::stream::encode_all(data, 1).unwrap()
}

fn decompress(data: Vec<u8>, compression: Compression) -> io::Result<Vec<u8>> {
    let mut out = Vec::new();
    DecompressReader::new(Cursor::new(data), compression)?.read_to_end(&mut out)?;
    Ok(out)
}

#[test]
fn xz_and_zstd_roundtrip() {
    let payload: Vec<u8> = (0..100_000).map(|i| (i % 251) as u8).collect();
    assert_eq!(
        decompress(compress_xz_for_test(&payload), Compression::Xz).unwrap(),
        payload
    );
    assert_eq!(
        decompress(compress_zstd_for_test(&payload), Compression::Zstd).unwrap(),
        payload
    );
}

#[test]
fn rejects_truncated_streams() {
    let payload = b"hello world repeated repeated repeated".repeat(100);

    let mut xz = compress_xz_for_test(&payload);
    xz.truncate(xz.len() / 2);
    assert!(decompress(xz, Compression::Xz).is_err());

    let mut zst = compress_zstd_for_test(&payload);
    zst.truncate(zst.len() / 2);
    assert!(decompress(zst, Compression::Zstd).is_err());
}
