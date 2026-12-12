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

#[test]
fn xz_and_zstd_roundtrip() {
    let payload: Vec<u8> = (0..100_000).map(|i| (i % 251) as u8).collect();

    let xz = compress_xz_for_test(&payload);
    let mut decoded = Vec::new();
    DecompressReader::new(Cursor::new(xz), Compression::Xz)
        .unwrap()
        .read_to_end(&mut decoded)
        .unwrap();
    assert_eq!(decoded, payload);

    let zst = compress_zstd_for_test(&payload);
    let mut decoded = Vec::new();
    DecompressReader::new(Cursor::new(zst), Compression::Zstd)
        .unwrap()
        .read_to_end(&mut decoded)
        .unwrap();
    assert_eq!(decoded, payload);
}

#[test]
fn rejects_truncated_streams() {
    let payload = b"hello world repeated repeated repeated".repeat(100);

    let mut xz = compress_xz_for_test(&payload);
    xz.truncate(xz.len() / 2);
    let mut out = Vec::new();
    assert!(
        DecompressReader::new(Cursor::new(xz), Compression::Xz)
            .unwrap()
            .read_to_end(&mut out)
            .is_err()
    );

    let mut zst = compress_zstd_for_test(&payload);
    zst.truncate(zst.len() / 2);
    let mut out = Vec::new();
    assert!(
        DecompressReader::new(Cursor::new(zst), Compression::Zstd)
            .unwrap()
            .read_to_end(&mut out)
            .is_err()
    );
}
